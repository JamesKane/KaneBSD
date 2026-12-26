// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import Elf
import KernelFoundation
import Security
import Synchronization
import Vfs

// Steps 3 to 5 of `execve`: the file is found and understood, and the new program's memory is
// made and filled (docs/lld/process-lifecycle.md, Execve). `lib/elf` judges the bytes; here
// they are read, and held against the process's limits. Steps 3 and 4 fail with an error that
// the caller gets. From the new space on stock has destroyed the old program, so that every
// failure there kills the process.

/// Where the file is.
public enum ProgramSource: ~Copyable {
    /// Its path, without a zero.
    case path(Table<UInt8>)
    /// `fexecve`.
    case descriptor(Int32)
}

/// A file that has been looked at, up to the headers that say what it is.
private struct ElfProgram: ~Copyable {
    let executable: Executable
    let page: Table<UInt8>
    /// The program headers, where they are not in the page. Else empty.
    let headers: Table<UInt8>
    let header: ElfHeader
}

/// All that steps 3 and 4 found, with the arguments. Nothing of the process has changed.
struct PreparedProgram: ~Copyable {
    private var program: ElfProgram
    /// The interpreter's path, without a zero. Empty: there is none.
    var interpreter: Table<UInt8>
    var brand: ElfBrand
    /// `p_comm`.
    var name: InlineArray<20, UInt8>
    var arguments: ProgramArguments
    /// The file's path for `AT_EXECPATH`, with its zero. Empty: there is none.
    var path: Table<UInt8>

    fileprivate init(
        _ program: consuming ElfProgram, _ interpreter: consuming Table<UInt8>, _ brand: ElfBrand,
        _ name: InlineArray<20, UInt8>, _ arguments: consuming ProgramArguments, _ path: consuming Table<UInt8>
    ) {
        self.program = program
        self.interpreter = interpreter
        self.brand = brand
        self.name = name
        self.arguments = arguments
        self.path = path
    }

    var attributes: FileAttributes { program.executable.attributes }

    consuming func end(_ context: inout Sleepable) {
        let program = self.program
        program.executable.end(&context)
    }

    /// The program's file, which the new image runs. The arguments go.
    consuming func takeFile() -> RunningFile {
        let program = self.program
        return program.executable.running()
    }
}

private var machine: ElfMachine {
    #if arch(x86_64)
    .amd64
    #elseif arch(arm64)
    .arm64
    #elseif arch(riscv64)
    .riscv64
    #endif
}

private var pageBytes: UInt64 { 4096 }

/// As `refusing` is for a filesystem, for a call: the error of `body` is the call's.
func raising<T: ~Copyable>(_ body: () throws(Errno) -> T) throws(Failure) -> T {
    do throws(Errno) { return try body() } catch { throw .errno(error) }
}

/// `NT_FREEBSD_FCTL_ASLR_DISABLE`.
private var featureNoRandomisation: UInt32 { 1 }

private func pageUp(_ value: UInt64) -> UInt64 {
    value > UInt64.max - 4095 ? ~UInt64(4095) : (value + 4095) & ~4095
}

// MARK: Step 3, the file

/// The file at `path`, checked as stock's `exec_check_permissions`.
@inline(never) private func openProgram(
    at path: borrowing Table<UInt8>, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Executable {
    let vnode = try walk(from: nil, path.contiguousBytes, .none, caller, &context)
    return try openForExecution(vnode, caller, &context)
}

/// `fgetvp_exec`: a descriptor that was opened to run or to read, and not to write.
@inline(never) private func openProgram(
    of descriptor: Int32, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Executable {
    let file = try raising { () throws(Errno) in
        try caller.files.object.file(Descriptor(descriptor), .CAP_FEXECVE, &context)
    }
    let mode = file.object.mode
    let may = (mode.contains(.read) || mode.contains(.run)) && !mode.contains(.write)
    let vnode = may ? file.vnodeUse() : nil
    file.end(&context)
    if !may { throw .errno(.EBADF) }
    guard let vnode else { throw .errno(.EINVAL) }
    return try openForExecution(vnode, caller, &context)
}

/// The whole of a range of the file, `EIO` when it is shorter.
private func read(
    _ executable: borrowing Executable, _ range: ElfFileRange, _ context: inout Sleepable
) throws(Failure) -> Table<UInt8> {
    var bytes = try raising { () throws(Errno) in try zeroBytes(range.length) }
    var span = bytes.mutableContiguousBytes
    if try executable.read(at: range.offset, into: &span, &context) != range.length { throw .errno(.EIO) }
    return bytes
}

/// The first page, with zeros after a shorter file's end.
private func readFirstPage(
    _ executable: borrowing Executable, _ context: inout Sleepable
) throws(Failure) -> Table<UInt8> {
    var bytes = try raising { () throws(Errno) in try zeroBytes(Int(pageBytes)) }
    var span = bytes.mutableContiguousBytes
    _ = try executable.read(at: 0, into: &span, &context)
    return bytes
}

private func errno(of error: ElfError) -> Failure { .errno(error.errno) }

private func elfHeader(of page: borrowing Table<UInt8>) throws(Failure) -> ElfHeader {
    do throws(ElfError) {
        return try ElfHeader(page: page.contiguousBytes, for: machine)
    } catch {
        throw errno(of: error)
    }
}

/// The header of a file and its program headers. Takes the file over.
@inline(never) private func readHeaders(
    _ executable: consuming Executable, _ page: consuming Table<UInt8>, _ context: inout Sleepable
) throws(Failure) -> ElfProgram {
    var headers: Table<UInt8>? = nil
    var header: ElfHeader? = nil
    do throws(Failure) {
        let found = try elfHeader(of: page)
        if let wanted = found.programHeadersToRead {
            headers = try read(executable, wanted, &context)
        } else {
            headers = try raising { () throws(Errno) in try zeroBytes(0) }
        }
        header = found
    } catch {
        executable.end(&context)
        throw error
    }
    return ElfProgram(executable: executable, page: page, headers: headers.take()!, header: header!)
}

/// The same for an interpreter's file, whose first page is read first. Takes it over.
@inline(never) private func readInterpreter(
    _ executable: consuming Executable, _ context: inout Sleepable
) throws(Failure) -> ElfProgram {
    var page: Table<UInt8>? = nil
    do throws(Failure) {
        page = try readFirstPage(executable, &context)
    } catch {
        executable.end(&context)
        throw error
    }
    return try readHeaders(executable, page.take()!, &context)
}

@_lifetime(borrow program)
private func elfImage(of program: borrowing ElfProgram, _ role: ElfRole) throws(Failure) -> ElfImage {
    do throws(ElfError) {
        return try ElfImage(
            program.header, page: program.page.contiguousBytes, table: program.headers.contiguousBytes,
            fileSize: program.executable.size, role: role)
    } catch {
        throw errno(of: error)
    }
}

// MARK: Step 4, what it says of itself

/// The interpreter's path, without its zero. Empty without one.
@inline(never) private func interpreterPath(
    of program: borrowing ElfProgram, _ context: inout Sleepable
) throws(Failure) -> Table<UInt8> {
    let image = try elfImage(of: program, .program)
    do throws(Errno) {
        switch image.interpreter {
        case nil: return try zeroBytes(0)
        case .page(let range): return try copy(of: program.page.contiguousBytes.extracting(range))
        case .read: break
        }
    } catch {
        throw .errno(error)
    }
    guard case .read(let range) = image.interpreter else { panic("an interpreter's path that moved") }
    return try readPath(program.executable, range, &context)
}

@inline(never) private func readPath(
    _ executable: borrowing Executable, _ range: ElfFileRange, _ context: inout Sleepable
) throws(Failure) -> Table<UInt8> {
    let bytes = try read(executable, range, &context)
    return try pathBytes(bytes)
}

/// A path that was read, up to its first zero.
private func pathBytes(_ bytes: borrowing Table<UInt8>) throws(Failure) -> Table<UInt8> {
    do throws(Errno) {
        return try copy(of: bytes.contiguousBytes.extracting(0..<ElfImage.pathLength(bytes.contiguousBytes)))
    } catch {
        throw .errno(error)
    }
}

/// A segment of notes. A read that fails is no error: stock goes on without the segment,
/// which an empty table says.
@inline(never) private func notes(
    of executable: borrowing Executable, _ range: ElfFileRange, _ context: inout Sleepable
) throws(Failure) -> Table<UInt8> {
    do throws(Failure) {
        return try read(executable, range, &context)
    } catch {
        if case .interrupted = error { throw error }
    }
    return try raising { () throws(Errno) in try zeroBytes(0) }
}

private func give(_ search: inout ElfNoteSearch, table: borrowing Table<UInt8>, _ image: borrowing ElfImage) {
    give(&search, table.contiguousBytes, image)
}

/// Apart, so that the span is a parameter here: the compiler counts references for a span of
/// a table that it makes and passes on in one function.
@inline(never) private func give(_ search: inout ElfNoteSearch, _ bytes: RawSpan, _ image: borrowing ElfImage) {
    search.give(bytes, image)
}

/// The program's ABI, from its notes and its header.
@inline(never) private func brand(
    of program: borrowing ElfProgram, _ interpreter: borrowing Table<UInt8>, _ context: inout Sleepable
) throws(Failure) -> ElfBrand {
    let image = try elfImage(of: program, .program)
    var search = ElfNoteSearch()
    while let wanted = search.next(image) {
        let bytes = try notes(of: program.executable, wanted, &context)
        give(&search, table: bytes, image)
    }
    do throws(ElfError) {
        return try search.brand(image, path: interpreter.contiguousBytes)
    } catch {
        throw errno(of: error)
    }
}

/// The last name of a path, for `p_comm`: at most 19 bytes.
private func commandName(_ path: RawSpan) -> InlineArray<20, UInt8> {
    var start = 0, end = path.byteCount
    while end > 0 && path.load(fromByteOffset: end - 1, as: UInt8.self) == UInt8(ascii: "/") { end -= 1 }
    for index in 0..<end where path.load(fromByteOffset: index, as: UInt8.self) == UInt8(ascii: "/") {
        start = index + 1
    }
    var name = InlineArray<20, UInt8>(repeating: 0)
    for index in 0..<min(end - start, 19) { name[index] = path.load(fromByteOffset: start + index, as: UInt8.self) }
    return name
}

private func copy(of bytes: RawSpan, zeros: Int = 0) throws(Errno) -> Table<UInt8> {
    var table = try Table<UInt8>(capacity: bytes.byteCount + zeros)
    for index in 0..<bytes.byteCount { try table.append(bytes.load(fromByteOffset: index, as: UInt8.self)) }
    for _ in 0..<zeros { try table.append(0) }
    return table
}

/// `/dev/fd/N`, the name that a script gets which was run by its descriptor.
private func descriptorPath(_ descriptor: Int32) throws(Errno) -> Table<UInt8> {
    var digits = InlineArray<11, UInt8>(repeating: 0)
    var count = 0
    var left = UInt32(bitPattern: descriptor)
    repeat {
        digits[count] = UInt8(ascii: "0") + UInt8(left % 10)
        left /= 10
        count += 1
    } while left != 0
    let start = ("/dev/fd/" as StaticString).bytes
    var path = try Table<UInt8>(capacity: start.byteCount + count)
    for index in 0..<start.byteCount { try path.append(start.load(fromByteOffset: index, as: UInt8.self)) }
    while count > 0 {
        count -= 1
        try path.append(digits[count])
    }
    return path
}

/// What the first page of the file says: a script's line, or an executable.
private enum Looked: ~Copyable {
    case elf(ElfProgram)
    /// The interpreter's path. The arguments have its line's parts.
    case script(Table<UInt8>)
}

/// The interpreter of a script, whose line's parts go into `arguments`, or nil for a file
/// that is none. `script` is the name that the file is given to an interpreter by.
@inline(never) private func scriptLine(
    of executable: borrowing Executable, _ page: borrowing Table<UInt8>, script: borrowing Table<UInt8>,
    isInterpreter: Bool, _ arguments: inout ProgramArguments
) throws(Failure) -> Table<UInt8>? {
    let line: ShellLine?
    do throws(ShellLineError) {
        line = try ShellLine.read(page: page.contiguousBytes, fileSize: executable.size, isInterpreter: isInterpreter)
    } catch {
        throw .errno(error.errno)
    }
    guard let line else { return nil }
    do throws(Errno) {
        return try interpret(line, page.contiguousBytes, script: script.contiguousBytes, &arguments)
    } catch {
        throw .errno(error)
    }
}

/// The line's parts into `arguments`, and the interpreter's path. The spans come as
/// parameters: with a table's span made in the caller's closure the compiler counts
/// references.
@inline(never) private func interpret(
    _ line: ShellLine, _ page: RawSpan, script: RawSpan, _ arguments: inout ProgramArguments
) throws(Errno) -> Table<UInt8> {
    let interpreter = try copy(of: page.extracting(line.interpreter))
    let argument = line.argument ?? line.interpreter
    try arguments.interpret(
        page.extracting(line.interpreter), page.extracting(argument), hasArgument: line.argument != nil, script: script)
    return interpreter
}

/// One turn of stock's `interpret:`. Takes the file over.
@inline(never) private func look(
    _ executable: consuming Executable, script: borrowing Table<UInt8>, isInterpreter: Bool,
    _ arguments: inout ProgramArguments, _ context: inout Sleepable
) throws(Failure) -> Looked {
    var interpreter: Table<UInt8>? = nil
    var page: Table<UInt8>? = nil
    do throws(Failure) {
        let first = try readFirstPage(executable, &context)
        interpreter = try scriptLine(
            of: executable, first, script: script, isInterpreter: isInterpreter, &arguments)
        page = consume first
    } catch {
        executable.end(&context)
        throw error
    }
    if let interpreter = interpreter.take() {
        executable.end(&context)
        return .script(interpreter)
    }
    return .elf(try readHeaders(executable, page.take()!, &context))
}

/// Steps 3 and 4.
@inline(never) func prepareProgram(
    _ source: consuming ProgramSource, _ arguments: consuming ProgramArguments, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> PreparedProgram {
    var arguments = arguments
    var descriptor: Int32? = nil
    var path: Table<UInt8>
    switch consume source {
    case .path(let given): path = given
    case .descriptor(let number):
        descriptor = number
        path = try raising { () throws(Errno) in try descriptorPath(number) }
    }
    var isInterpreter = false
    while true {
        // Stock: an interpreter's path is not looked up in capability mode.
        if isInterpreter && caller.credential.object.isInCapabilityMode { throw .errno(.ECAPMODE) }
        let isByDescriptor = descriptor != nil && !isInterpreter
        let executable = isByDescriptor
            ? try openProgram(of: descriptor!, caller, &context) : try openProgram(at: path, caller, &context)
        switch try look(executable, script: path, isInterpreter: isInterpreter, &arguments, &context) {
        case .script(let interpreter):
            path = interpreter
            isInterpreter = true
        case .elf(let program):
            return try finish(program, isByDescriptor ? nil : consume path, arguments, &context)
        }
    }
}

private func commandName(of path: borrowing Table<UInt8>) -> InlineArray<20, UInt8> {
    commandName(path.contiguousBytes)
}

/// A path with its zero, as `AT_EXECPATH` has it.
private func terminated(_ path: borrowing Table<UInt8>) throws(Failure) -> Table<UInt8> {
    do throws(Errno) { return try copy(of: path.contiguousBytes, zeros: 1) } catch { throw .errno(error) }
}

/// Stock reads what a program says of itself. `path` is nil for a file that was run by its
/// descriptor, whose name stock has from its name cache; we have none. Takes the file over.
@inline(never) private func finish(
    _ program: consuming ElfProgram, _ path: consuming Table<UInt8>?, _ arguments: consuming ProgramArguments,
    _ context: inout Sleepable
) throws(Failure) -> PreparedProgram {
    var interpreter: Table<UInt8>? = nil
    var found: ElfBrand? = nil
    var executablePath: Table<UInt8>? = nil
    var name = InlineArray<20, UInt8>(repeating: 0)
    do throws(Failure) {
        let wanted = try interpreterPath(of: program, &context)
        found = try brand(of: program, wanted, &context)
        interpreter = consume wanted
        var given = path
        if let taken = given.take() {
            name = commandName(of: taken)
            executablePath = try terminated(taken)
        } else {
            name = commandName(("(fexecv)" as StaticString).bytes)
            executablePath = try raising { () throws(Errno) in try zeroBytes(0) }
        }
    } catch {
        program.executable.end(&context)
        throw error
    }
    return PreparedProgram(program, interpreter.take()!, found!, name, arguments, executablePath.take()!)
}

// MARK: Step 5, the memory

/// What step 5 made.
struct LoadedProgram: ~Copyable {
    var space: Use<AddressSpace>
    var interpreter: RunningFile?
    var start: ProgramStart
    /// `RLIMIT_STACK`'s new current value, where the program asks for more than it is.
    var stackLimit: UInt64?
}

/// The limits that stock holds a program against.
private struct Bounds: BitwiseCopyable {
    var data, dataMost, stack, stackMost, memory: UInt64
    var textMost, stackIsa: UInt64

    init(_ limits: borrowing Ref<Limits>, _ isa: ExecveBounds) {
        textMost = isa.text
        stackIsa = isa.stack
        data = limits.object[.data].current
        dataMost = min(limits.object[.data].maximum, isa.data)
        stack = min(limits.object[.stack].current, isa.stack)
        stackMost = min(limits.object[.stack].maximum, isa.stack)
        memory = limits.object[.addressSpace].current
    }
}

/// What holds for this program: `exec_elf64_imgact`'s decisions.
private func randomisation(_ header: ElfHeader, _ isMovable: Bool, _ brand: ElfBrand) -> Randomisation {
    // Relaxed: a switch, and nothing hangs on it.
    let on = Randomisation(rawValue: programRandomisation.load(ordering: .relaxed))
    if (brand.featureControl ?? 0) & featureNoRandomisation != 0 { return Randomisation(rawValue: 0) }
    let moved = isMovable && on.contains(.positionIndependent)
    if !(on.contains(.enable) && !header.isShared) && !moved { return Randomisation(rawValue: 0) }
    var result = on & (.stack | .sharedPage) | .enable
    if moved { result = result | .positionIndependent }
    return result
}

/// Stock's `rnd_base`. `ENOEXEC` when there is no room to choose from.
private func randomBase(
    _ lowest: UInt64, _ highest: UInt64, alignment: UInt64, _ context: inout Sleepable
) throws(Errno) -> UInt64 {
    if lowest >= highest || highest - lowest <= alignment { throw .ENOEXEC }
    var base = pageUp(lowest) &+ randomWord(&context) % (highest - lowest)
    base &= ~(alignment - 1)
    if base >= highest { base -= alignment }
    return base
}

private func protection(_ protection: ElfProtection) -> Protection {
    var result = Protection.none
    if protection.contains(.read) { result = result.union(.read) }
    if protection.contains(.write) { result = result.union(.write) }
    if protection.contains(.execute) { result = result.union(.execute) }
    return result
}

/// `elf64_load_section`: one segment's mappings, and the part of a page that is copied.
@inline(never) private func map(
    _ segment: ElfSegment, of executable: borrowing Executable, _ object: borrowing Use<MemoryObject>,
    into space: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Failure) {
    if segment.file.length != 0 {
        var request = MapRequest<KernelWorld>(
            .exclusive(segment.file.address >> 12), pages: segment.file.length >> 12, protection(segment.protection))
        request.object = object.share()
        request.offset = segment.file.offset >> 12
        do throws(Errno) { _ = try space.object.map(request, &context) } catch { throw .errno(error) }
    }
    if segment.zeroLength != 0 {
        try raising { () throws(Errno) in
            _ = try space.object.map(
                MapRequest(.exclusive(segment.zeroAddress >> 12), pages: segment.zeroLength >> 12,
                           protection(segment.protection)), &context)
        }
    }
    if segment.copyLength != 0 {
        let bytes = try read(executable, ElfFileRange(offset: segment.copyOffset, length: Int(segment.copyLength)),
                             &context)
        try raising { () throws(Errno) in
            try space.object.write(bytes.contiguousBytes, at: segment.zeroAddress, &context)
        }
    }
}

/// All segments of a file, moved by `base`.
@inline(never) private func mapSegments(
    of program: borrowing ElfProgram, _ role: ElfRole, at base: UInt64, into space: borrowing Use<AddressSpace>,
    _ context: inout Sleepable
) throws(Failure) {
    let object: Use<MemoryObject>
    do throws(Errno) { object = try program.executable.memory(&context) } catch { throw .errno(error) }
    do throws(Failure) {
        let image = try elfImage(of: program, role)
        for index in 0..<program.header.programHeaderCount {
            let segment: ElfSegment?
            do throws(ElfError) { segment = try image.segment(at: index, base: base) } catch { throw errno(of: error) }
            if let segment { try map(segment, of: program.executable, object, into: space, &context) }
        }
    } catch {
        object.end(&context)
        throw error
    }
    object.end(&context)
}

private func layout(
    of program: borrowing ElfProgram, _ role: ElfRole, at base: UInt64
) throws(Failure) -> ElfLayout {
    let image = try elfImage(of: program, role)
    do throws(ElfError) { return try image.load(base: base) } catch { throw errno(of: error) }
}

/// Where the program goes, and what stock has then worked out of it.
private struct Placed: BitwiseCopyable {
    var layout: ElfLayout
    var base: UInt64
    var start: ProgramStart
    /// `PT_GNU_STACK` has a size.
    var asksForStack: Bool
}

extension PreparedProgram {
    fileprivate borrowing func place(_ bounds: Bounds, _ context: inout Sleepable) throws(Failure) -> Placed {
        let image = try elfImage(of: program, .program)
        let header = program.header
        let isMovable = header.isShared && image.isRelocatable
        var start = ProgramStart()
        start.randomise = randomisation(header, isMovable, brand)
        start.flags = header.flags
        start.headerCount = header.programHeaderCount
        if let stack = image.stack { start.stackProtection = stack.protection.rawValue }
        let asked = (image.stack?.size ?? 0) & ~4095
        start.stackSize = asked == 0 ? bounds.stackIsa : min(asked, bounds.stackMost)

        // The top of a program's memory: its last page is the shared page's.
        let top = (AddressSpace.endPage - 1) << 12
        let highest = start.randomise.contains(.stack) ? top : top - bounds.stackMost
        let mapSize = image.mapSize
        if highest <= pageBytes || mapSize >= highest - pageBytes { throw .errno(.ENOEXEC) }
        var base: UInt64 = 0
        if isMovable {
            base = machine.pieBase
            if start.randomise.contains(.positionIndependent) {
                let (lowest, overflow) = (pageBytes + mapSize).addingReportingOverflow(bounds.dataMost)
                if overflow { throw .errno(.ENOEXEC) }
                let alignment = image.alignment
                base = try raising { () throws(Errno) in
                    try randomBase(lowest, highest / 2, alignment: alignment, &context)
                }
            }
        }
        let loaded = try layout(of: program, .program, at: base)
        if loaded.dataSize > bounds.data || loaded.textSize > bounds.textMost || loaded.totalSize > bounds.memory {
            throw .errno(.ENOMEM)
        }
        let (dataEnd, overflow) = loaded.dataAddress.addingReportingOverflow(bounds.dataMost)
        start.heapEnd = min(overflow ? top : pageUp(dataEnd), top)
        start.entry = loaded.entry
        start.programEntry = loaded.entry
        start.programHeaders = loaded.programHeaders
        start.base = base
        return Placed(layout: loaded, base: base, start: start, asksForStack: asked != 0)
    }

    /// Step 5 but for the stack and the shared page, which are the format's. The space in
    /// the result is the caller's to end.
    @inline(never) borrowing func load(
        _ isa: ExecveBounds, _ caller: borrowing FileCaller, _ context: inout Sleepable
    ) throws(Failure) -> LoadedProgram {
        let bounds = Bounds(caller.limits, isa)
        let placed = try place(bounds, &context)
        var mapLimits = MapLimits()
        var stackLimit: UInt64? = nil
        mapLimits.addressSpace = bounds.memory
        mapLimits.stack = bounds.stack
        if placed.asksForStack && placed.start.stackSize > bounds.stack {
            stackLimit = placed.start.stackSize
            mapLimits.stack = placed.start.stackSize
        }
        let endPage = AddressSpace.endPage
        let heapEnd = min(placed.start.heapEnd >> 12, endPage - 1)
        let mapLayout = MapLayout(
            first: 1, end: endPage, text: min(placed.layout.textAddress >> 12, heapEnd), heapEnd: heapEnd)
        let space = try raising { () throws(Errno) in try AddressSpace.make(mapLayout, mapLimits) }
        // For `break`.
        space.object.setDataSegment(
            start: placed.layout.dataAddress >> 12, pages: placed.layout.dataSize >> 12, &context)
        var start = placed.start
        start.stackLimit = mapLimits.stack
        var interpreterFile: RunningFile? = nil
        do throws(Failure) {
            try mapSegments(of: program, .program, at: placed.base, into: space, &context)
            if interpreter.count != 0 {
                interpreterFile = try loadInterpreter(bounds, &start, caller, into: space, &context)
            }
        } catch {
            space.end(&context)
            throw error
        }
        return LoadedProgram(space: space, interpreter: interpreterFile, start: start, stackLimit: stackLimit)
    }

    /// `__elfN(load_interp_file)`, by the caller's credential and from its directories.
    @inline(never) private borrowing func loadInterpreter(
        _ bounds: Bounds, _ start: inout ProgramStart, _ caller: borrowing FileCaller,
        into space: borrowing Use<AddressSpace>, _ context: inout Sleepable
    ) throws(Failure) -> RunningFile {
        if caller.credential.object.isInCapabilityMode { throw .errno(.ECAPMODE) }
        let executable = try openProgram(at: interpreter, caller, &context)
        let file = try readInterpreter(executable, &context)
        do throws(Failure) {
            var base: UInt64 = 0
            if file.header.isShared {
                base = start.heapEnd
                if start.randomise.contains(.enable) {
                    let top = (AddressSpace.endPage - 1) << 12
                    let highest = start.randomise.contains(.stack) ? top : top - bounds.stackMost
                    let lowest = start.heapEnd
                    base = try raising { () throws(Errno) in
                        try randomBase(lowest, highest / 2 + lowest / 2, alignment: pageBytes, &context)
                    }
                }
            }
            let loaded = try layout(of: file, .interpreter, at: base)
            try mapSegments(of: file, .interpreter, at: base, into: space, &context)
            start.base = loaded.firstPage
            start.entry = loaded.entry
        } catch {
            file.executable.end(&context)
            throw error
        }
        return file.executable.running()
    }
}
