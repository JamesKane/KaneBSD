// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore
import Synchronization

/// Boots a kernel in QEMU as a real machine does it: UEFI firmware, then FreeBSD's
/// loader.efi, then the kernel in /boot/kernel. Every kernel gets the same machine.
struct Machine {
    static let firmware = "/usr/share/edk2"
    let isa: ISA
    /// Tells apart machines of one ISA that run at the same time.
    var name = "machine"
    /// arm64 only: firmware, and so the kernel, runs at EL2, as on real boards.
    var isAtEL2 = false
    /// RAM, in QEMU's words. Nil is 2 GiB. Any other is a sparse file, so that it may be
    /// more than this machine has.
    var memory: String?
    /// Whether the loader preloads an archive for the root filesystem.
    var preloadsRoot = false

    /// Apart from the build's own directories, since it is emptied for each boot.
    var directory: String { "build/\(isa)/qemu/\(name)" }

    private var efiName: String {
        switch isa {
        case .amd64: "BOOTX64.EFI"
        case .arm64: "BOOTAA64.EFI"
        case .riscv64: "BOOTRISCV64.EFI"
        }
    }

    private var qemu: (program: String, arguments: [String], code: String, variables: String) {
        switch isa {
        case .amd64:
            ("qemu-system-x86_64", ["-machine", "q35", "-accel", "kvm", "-accel", "tcg", "-cpu", "max"],
             "ovmf/OVMF_CODE.fd", "ovmf/OVMF_VARS.fd")
        case .arm64:
            // Not "max": with it, stock's pkg loops for ever while it installs a package.
            ("qemu-system-aarch64", ["-machine", "virt,gic-version=3" + (isAtEL2 ? ",virtualization=on" : ""), "-cpu", "neoverse-n1"],
             "aarch64/QEMU_EFI-pflash.raw", "aarch64/vars-template-pflash.raw")
        case .riscv64:
            // No countdown of the firmware's before it starts the loader: about one in 45 stood
            // still in it for 65 seconds, which a test's time does not have.
            ("qemu-system-riscv64", ["-machine", "virt,acpi=off", "-cpu", "max", "-boot", "menu=on,splash-time=0"],
             "riscv/RISCV_VIRT_CODE.fd", "riscv/RISCV_VIRT_VARS.fd")
        }
    }

    private static let loaderSettings = """
        autoboot_delay="-1"
        beastie_disable="YES"
        loader_color="NO"
        boot_serial="YES"

        """

    /// How a boot of our kernel ended.
    enum Ending {
        /// What it wrote, from its own first line to the one that was waited for.
        case reached(String)
        /// Its report of a panic. `symbolise` names the addresses in it. `dump` is the file
        /// with its crash dump, when it wrote one.
        case panicked(PanicReport, dump: String?)
    }

    /// Boots `kernel` from an EFI system partition that has only the loader and it, until
    /// it writes `ending` or panics. `settings` are more lines for loader.conf.
    func boot(kernel: String, settings: String = "", from beginning: String, to ending: String,
              timeout: Duration) throws -> Ending {
        let drive = try makeKernelDrive(kernel: kernel, settings: settings)
        let expectsDump = settings.contains("debug.kane.dump_memory")
        let socket = "\(directory)/qmp.sock"
        var panickedAt: ContinuousClock.Instant?
        return try run(drive: drive, waitingFor: "'\(ending)'", timeout: timeout,
                       extra: ["-qmp", "unix:\(socket),server=on,wait=off"]) { text -> Ending? in
            if let report = PanicReport(console: text) {
                // A report that stops in its middle is given a moment, and then taken as it
                // is. So is a dump's line, which comes after the report.
                let first = panickedAt ?? .now
                panickedAt = first
                let place = DumpPlace(console: text)
                let isWaiting = !report.isComplete || expectsDump && place == nil && !text.contains(DumpPlace.none)
                guard !isWaiting || .now - first > .seconds(expectsDump ? 20 : 2) else { return nil }
                return .panicked(report, dump: try place.map { try fetch($0, through: socket) })
            }
            guard let start = text.range(of: beginning),
                  let end = text.range(of: ending, range: start.lowerBound..<text.endIndex) else { return nil }
            return .reached(String(text[start.lowerBound..<end.upperBound]))
        }
    }

    /// Takes the dump out of the machine's memory, into the machine's directory.
    private func fetch(_ place: DumpPlace, through socket: String) throws -> String {
        let file = "\(directory)/dump"
        let monitor = try Connection(to: socket)
        _ = try monitor.command("qmp_capabilities")
        try monitor.command("pmemsave", "{\"val\": \(place.address), \"size\": \(place.size), \"filename\": \"\(file)\"}")
        return file
    }

    /// Boots `kernel` and types on its serial line: each step waits for its text after the
    /// place where the last one was, and then sends. Returns all the console, once `ending`
    /// is there after the last step.
    func converse(kernel: String, settings: String, steps: [(after: String, send: String)], ending: String,
                  timeout: Duration) throws -> String {
        let drive = try makeKernelDrive(kernel: kernel, settings: settings)
        var step = 0
        var passed = 0
        let serial = SerialLine()
        return try run(drive: drive, waitingFor: "'\(ending)' after what was typed", timeout: timeout,
                       serialLine: serial) { text -> String? in
            let rest = text.utf8.dropFirst(passed)
            let wanted = step < steps.count ? steps[step].after : ending
            guard let found = String(decoding: rest, as: UTF8.self).range(of: wanted) else { return nil }
            guard step < steps.count else { return text }
            passed += String(decoding: rest, as: UTF8.self)[..<found.upperBound].utf8.count
            try serial.send(steps[step].send)
            step += 1
            return nil
        }
    }

    /// An EFI system partition with the loader and `kernel`, as a drive of QEMU's.
    private func makeKernelDrive(kernel: String, settings: String) throws -> String {
        let files = FileManager.default
        try makeEmptyDirectory()
        let esp = "\(directory)/esp"
        let loader = try FreeBSD(isa)
        try loader.buildLoaderIfNeeded()
        try placeLoader("\(loader.loaderDirectory)/loader.efi", in: esp)
        try files.copyItem(atPath: "\(loader.loaderDirectory)/boot", toPath: "\(esp)/boot")
        try files.createDirectory(atPath: "\(esp)/boot/kernel", withIntermediateDirectories: true)
        try files.copyItem(atPath: kernel, toPath: "\(esp)/boot/kernel/kernel")
        let root = preloadsRoot ? try placeRootArchive(in: esp) : ""
        try (Self.loaderSettings + root + settings).write(toFile: "\(esp)/boot/loader.conf", atomically: true, encoding: .utf8)
        return "read-only=on,file=fat:\(esp)"
    }

    /// Puts the root's archive by the kernel, and returns the lines of loader.conf that have
    /// it preloaded. `KANE_ROOT_ARCHIVE` names another archive than the test's, or with
    /// `none` preloads nothing.
    private func placeRootArchive(in esp: String) throws -> String {
        let other = ProcessInfo.processInfo.environment["KANE_ROOT_ARCHIVE"]
        if other == "none" { return "" }
        let path = "\(esp)/boot/root.tar"
        if let other {
            try FileManager.default.copyItem(atPath: other, toPath: path)
        } else {
            try Data(TestArchive.bytes()).write(to: URL(fileURLWithPath: path))
        }
        // The kernel checks the test's archive for what it knows is in it.
        return """
            root_archive_load="YES"
            root_archive_name="/boot/root.tar"
            root_archive_type="root_archive"
            vfs.root.mountfrom="tmpfs:tmpfs"
            debug.kane.root_test="\(other == nil ? 1 : 0)"

            """
    }

    /// Boots the stock installation from a disk, with `kernel` in place of its own if one is
    /// given, and has `init` run `script` with /rescue/sh before it does anything else.
    func run(script: String, kernel: String?, timeout: Duration) throws -> Transcript {
        try makeEmptyDirectory()
        // consmute keeps the kernel's own messages out of the script's lines.
        let runner = try write("run", """
            PATH=/rescue:/sbin:/bin:/usr/sbin:/usr/bin HOME=/root; export PATH HOME
            sysctl kern.consmute=1 >/dev/null 2>&1
            echo; echo "\(Transcript.begin)"
            sh /kb/script </dev/null 2>&1
            echo "\(Transcript.end)$?"
            while :; do sleep 60; done

            """)
        let disk = try makeDisk(files: ["./kb/run": runner, "./kb/script": script], kernel: kernel, freeSpace: "10%",
                                settings: "init_shell=\"/rescue/sh\"\n")
        return try run(drive: "snapshot=on,file=\(disk)", waitingFor: "the script's end", timeout: timeout, look: findTranscript)
    }

    /// Boots stock FreeBSD to its login prompts and runs tests/measure/scenario.sh, all
    /// under tests/measure/contract.d. The machine reaches the network through this one.
    /// Returns the directory with the trace and the logs.
    func measure(timeout: Duration) throws -> String {
        try makeEmptyDirectory()
        let source = "tests/measure"
        let disk = try makeDisk(
            files: ["./kb/run": "\(source)/start.sh", "./kb/contract.d": "\(source)/contract.d",
                    "./kb/scenario": "\(source)/scenario.sh", "./etc/rc.conf": "\(source)/rc.conf",
                    "./etc/rc.local": "\(source)/rc.local",
                    "./etc/fstab": try write("fstab", "/dev/gpt/root\t/\tufs\trw\t1\t1\n")],
            kernel: nil, freeSpace: "2g", settings: "dtraceall_load=\"YES\"\n")
        let results = "\(directory)/results"
        try FileManager.default.createDirectory(atPath: results, withIntermediateDirectories: true)
        try execute("truncate", ["-s", "64M", "\(directory)/results.tar"])
        _ = try run(drive: "snapshot=on,file=\(disk)", waitingFor: "the scenario's end", timeout: timeout, extra: [
            "-netdev", "user,id=net", "-device", "virtio-net-pci,netdev=net",
            "-drive", "if=none,id=results,format=raw,file=\(directory)/results.tar",
            "-device", "virtio-blk-pci,drive=results",
        ], look: findTranscript)
        try execute("tar", ["-xf", "\(directory)/results.tar", "-C", results])
        return results
    }

    private func findTranscript(_ console: String) throws -> Transcript? {
        if let transcript = Transcript(console: console) { return transcript }
        if let reason = reasonItStopped(console: console) { throw Failure(message: reason) }
        return nil
    }

    private func write(_ name: String, _ text: String) throws -> String {
        try text.write(toFile: "\(directory)/\(name)", atomically: true, encoding: .utf8)
        return "\(directory)/\(name)"
    }

    /// A disk as an installation has it: an EFI system partition with the loader, and a
    /// UFS root. `files` says which file of this machine goes to each path. `init` runs
    /// /kb/run first.
    private func makeDisk(files: [String: String], kernel: String?, freeSpace: String, settings: String) throws -> String {
        let oracle = try FreeBSD(isa)
        try oracle.buildOracleIfNeeded()
        let here = FileManager.default.currentDirectoryPath
        let work = "\(here)/\(directory)"
        let installed = "\(here)/\(oracle.oracleDirectory)/root"

        try placeLoader("\(installed)/boot/loader.efi", in: "\(work)/esp")
        _ = try write("loader.conf", Self.loaderSettings + settings + """
            vfs.root.mountfrom="ufs:/dev/gpt/root"
            init_script="/kb/run"

            """)

        var manifest = Manifest(metalog: try String(contentsOfFile: "\(oracle.oracleDirectory)/METALOG", encoding: .utf8))
        manifest.addDirectory("./kb")
        for (path, file) in files { manifest.place("\(here)/\(file)", at: path, mode: "0644") }
        manifest.place("\(work)/loader.conf", at: "./boot/loader.conf", mode: "0644")
        if let kernel { manifest.place("\(here)/\(kernel)", at: "./boot/kernel/kernel", mode: "0555") }
        try manifest.text.write(toFile: "\(work)/manifest", atomically: true, encoding: .utf8)

        let tools = "\(oracle.hostToolDirectory)"
        try execute("sh", ["-c", """
            { cd '\(installed)' &&
            '\(tools)/makefs' -t msdos -o fat_type=16,sectors_per_cluster=1 -s 32m '\(work)/esp.img' '\(work)/esp' &&
            '\(tools)/makefs' -t ffs -B little -Z -o version=2,label=root -b \(freeSpace) -N '\(installed)/etc' \
            '\(work)/root.img' '\(work)/manifest' &&
            '\(tools)/mkimg' -s gpt -f raw -p efi/esp:='\(work)/esp.img' -p freebsd-ufs/root:='\(work)/root.img' \
            -o '\(work)/disk.img' && rm '\(work)/root.img' '\(work)/esp.img'; } > '\(work)/image.log' 2>&1
            """])
        return "\(directory)/disk.img"
    }

    private func placeLoader(_ loader: String, in esp: String) throws {
        try FileManager.default.createDirectory(atPath: "\(esp)/EFI/BOOT", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: loader, toPath: "\(esp)/EFI/BOOT/\(efiName)")
    }

    /// Empties the machine's directory, unless another `kb` is using it. The lock is
    /// held until this program ends. QEMU does not inherit it.
    private func makeEmptyDirectory() throws {
        try lock()
        try? FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    nonisolated(unsafe) private static var locked: Set<String> = []  // main thread only

    /// Takes the machine's directory, once. Several threads may boot machines whose
    /// directories were all locked before they started.
    func lock() throws {
        if Self.locked.contains(directory) { return }
        try FileManager.default.createDirectory(atPath: "build/\(isa)/qemu", withIntermediateDirectories: true)
        let lock = open("\(directory).lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard lock >= 0 else { throw Failure(message: "cannot open \(directory).lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure(message: "another kb is using \(directory). Wait for it to end")
        }
        Self.locked.insert(directory)
    }

    /// Starts the machine and reads its console until `look` finds what it wants there.
    private func run<R>(drive: String, waitingFor what: String, timeout: Duration,
                        extra: [String] = [], serialLine: SerialLine? = nil, look: (String) throws -> R?) throws -> R {
        let machine = qemu
        let files = FileManager.default
        for file in [machine.code, machine.variables] where !files.fileExists(atPath: "\(Self.firmware)/\(file)") {
            throw Failure(message: "\(Self.firmware)/\(file) is missing: install the EDK2 firmware for \(isa)")
        }
        let code = "\(directory)/code.fd"
        let variables = "\(directory)/variables.fd"
        let serial = "\(directory)/serial.log"
        try copyFlash("\(Self.firmware)/\(machine.code)", to: code)
        try copyFlash("\(Self.firmware)/\(machine.variables)", to: variables)

        let ram = "\(directory)/ram"
        var more = extra
        if let memory {
            more += ["-object", "memory-backend-file,id=ram,size=\(memory),mem-path=\(ram),share=on",
                     "-machine", "memory-backend=ram"]
        }
        defer { if memory != nil { try? files.removeItem(atPath: ram) } }
        // A socket is for what is typed. QEMU waits for it before it starts the machine, so
        // nothing is lost.
        let socket = "\(directory)/serial.sock"
        let console = serialLine == nil ? ["-serial", "file:\(serial)"]
            : ["-chardev", "socket,id=console,path=\(socket),server=on", "-serial", "chardev:console"]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [machine.program] + machine.arguments + [
            "-smp", "4", "-m", memory ?? "2G", "-display", "none", "-monitor", "none", "-no-reboot", "-net", "none",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(code)",
            "-drive", "if=pflash,format=raw,file=\(variables)",
            "-drive", "if=none,id=disk,format=raw,\(drive)",
            "-device", "virtio-blk-pci,drive=disk,bootindex=0",
            "-device", "virtio-rng-pci",
        ] + console + more
        let messages = "\(directory)/qemu.log"
        try Data().write(to: URL(fileURLWithPath: messages))
        process.standardError = FileHandle(forWritingAtPath: messages)
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        RunningMachines.add(process.processIdentifier)
        defer { RunningMachines.remove(process.processIdentifier) }

        var running = true
        defer {
            if running {
                // Not `terminate`: a program started from a thread of Dispatch's inherits its
                // blocked signals, SIGTERM among them. The machine has nothing left to do, and
                // what it wrote to its disks is in this machine's hands already.
                kill(process.processIdentifier, SIGKILL)
                ended.wait()
            }
        }
        let deadline = ContinuousClock.now + timeout
        var text = ""
        var isConnected = false
        defer {
            if let serialLine { _ = files.createFile(atPath: serial, contents: serialLine.received) }
        }
        while running, ContinuousClock.now < deadline {
            running = ended.wait(timeout: .now() + .milliseconds(100)) == .timedOut
            if let serialLine, !isConnected { isConnected = serialLine.connect(to: socket) }
            text = readableSerial(serialLine?.received ?? files.contents(atPath: serial) ?? Data())
            do {
                if let found = try look(text) { return found }
            } catch let failure as Failure {
                throw report("stopped before \(what): \(failure.message)", text, serial)
            }
        }
        throw report(running ? "did not get to \(what) in \(timeout)" : "ended before \(what), see \(messages)", text, serial)
    }

    private func report(_ problem: String, _ text: String, _ serial: String) -> Failure {
        Failure(message: "\(isa): the machine \(problem). Its last lines, from \(serial):\n"
            + text.split(separator: "\n").suffix(25).joined(separator: "\n"))
    }

    /// QEMU's virt machines take only flash images of exactly their flash's size, and the
    /// RISC-V firmware is packaged smaller.
    private func copyFlash(_ source: String, to destination: String) throws {
        try FileManager.default.copyItem(atPath: source, toPath: destination)
        // A packaged file can be read-only, and firmware writes to its variables.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination)
        guard isa == .riscv64 else { return }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: destination))
        defer { try? handle.close() }
        try handle.truncate(atOffset: 32 << 20)
    }
}

/// A Unix socket of the machine's: QEMU's monitor, or its serial line. The path is relative,
/// since a socket's path is short.
final class Connection: Sendable {
    private let descriptor: Int32
    private let pending = Mutex<[UInt8]>([])

    init(to path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(message: "the socket's path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        var limit = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard descriptor >= 0, result == 0 else {
            if descriptor >= 0 { close(descriptor) }
            throw Failure(message: "cannot connect to \(path)")
        }
    }

    deinit { close(descriptor) }

    func send(_ text: String) throws {
        let bytes = Array(text.utf8)
        guard Glibc.send(descriptor, bytes, bytes.count, Int32(MSG_NOSIGNAL)) == bytes.count else {
            throw Failure(message: "cannot write to the machine")
        }
    }

    /// What has arrived, or nil when the other side is gone. Empty after a while with nothing.
    func receive() -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return [] }
        return count > 0 ? Array(buffer[0..<count]) : nil
    }

    private func line() throws -> String {
        while true {
            let whole = pending.withLock { pending -> String? in
                guard let end = pending.firstIndex(of: 0x0a) else { return nil }
                let line = String(decoding: pending[..<end], as: UTF8.self)
                pending.removeSubrange(...end)
                return line
            }
            if let whole { return whole }
            guard let found = receive(), !found.isEmpty else { throw Failure(message: "the machine's monitor does not answer") }
            pending.withLock { $0 += found }
        }
    }

    /// One command of QEMU's machine protocol, with its arguments as JSON.
    @discardableResult
    func command(_ name: String, _ arguments: String = "{}") throws -> String {
        try send("{\"execute\": \"\(name)\", \"arguments\": \(arguments)}\n")
        // Events and the greeting come between.
        while true {
            let answer = try line()
            if answer.contains("\"error\"") { throw Failure(message: "\(name) failed: \(answer)") }
            if answer.contains("\"return\"") { return answer }
        }
    }
}

/// The machine's serial line as a socket. A thread of its own takes what arrives, since a
/// socket that is full stops the machine.
final class SerialLine: Sendable {
    private let bytes = Mutex<Data>(Data())
    private let connection = Mutex<Connection?>(nil)

    var received: Data { bytes.withLock { $0 } }

    /// False while QEMU has not made the socket.
    func connect(to path: String) -> Bool {
        guard let made = try? Connection(to: path) else { return false }
        connection.withLock { $0 = made }
        // It ends when the machine does.
        Thread.detachNewThread { [self] in
            while let found = made.receive() { bytes.withLock { $0.append(contentsOf: found) } }
        }
        return true
    }

    func send(_ text: String) throws {
        guard let found = connection.withLock({ $0 }) else { throw Failure(message: "the serial line is not connected") }
        try found.send(text)
    }
}
