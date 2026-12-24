// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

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

    var directory: String { "build/\(isa)/\(name)" }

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
            ("qemu-system-riscv64", ["-machine", "virt,acpi=off", "-cpu", "max"],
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
        /// Its report of a panic. `symbolise` names the addresses in it.
        case panicked(PanicReport)
    }

    /// Boots `kernel` from an EFI system partition that has only the loader and it, until
    /// it writes `ending` or panics. `settings` are more lines for loader.conf.
    func boot(kernel: String, settings: String = "", from beginning: String, to ending: String,
              timeout: Duration) throws -> Ending {
        let files = FileManager.default
        try makeEmptyDirectory()
        let esp = "\(directory)/esp"
        let loader = try FreeBSD(isa)
        try loader.buildLoaderIfNeeded()
        try placeLoader("\(loader.loaderDirectory)/loader.efi", in: esp)
        try files.copyItem(atPath: "\(loader.loaderDirectory)/boot", toPath: "\(esp)/boot")
        try files.createDirectory(atPath: "\(esp)/boot/kernel", withIntermediateDirectories: true)
        try files.copyItem(atPath: kernel, toPath: "\(esp)/boot/kernel/kernel")
        try (Self.loaderSettings + settings).write(toFile: "\(esp)/boot/loader.conf", atomically: true, encoding: .utf8)

        var extra: [String] = []
        let ram = "\(directory)/ram"
        defer { if memory != nil { try? files.removeItem(atPath: ram) } }
        if let memory {
            extra = ["-object", "memory-backend-file,id=ram,size=\(memory),mem-path=\(ram),share=on",
                     "-machine", "memory-backend=ram"]
        }
        var panickedAt: ContinuousClock.Instant?
        return try run(drive: "read-only=on,file=fat:\(esp)", waitingFor: "'\(ending)'", timeout: timeout, extra: extra) { text -> Ending? in
            if let report = PanicReport(console: text) {
                // A report that stops in its middle is given a moment, and then taken as it is.
                let first = panickedAt ?? .now
                panickedAt = first
                guard report.isComplete || .now - first > .seconds(2) else { return nil }
                return .panicked(report)
            }
            guard let start = text.range(of: beginning),
                  let end = text.range(of: ending, range: start.lowerBound..<text.endIndex) else { return nil }
            return .reached(String(text[start.lowerBound..<end.upperBound]))
        }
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
        try FileManager.default.createDirectory(atPath: "build/\(isa)", withIntermediateDirectories: true)
        let lock = open("\(directory).lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard lock >= 0 else { throw Failure(message: "cannot open \(directory).lock") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure(message: "another kb is using \(directory). Wait for it to end")
        }
        Self.locked.insert(directory)
    }

    /// Starts the machine and reads its console until `look` finds what it wants there.
    private func run<R>(drive: String, waitingFor what: String, timeout: Duration,
                        extra: [String] = [], look: (String) throws -> R?) throws -> R {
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

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [machine.program] + machine.arguments + [
            "-smp", "4", "-m", memory ?? "2G", "-display", "none", "-monitor", "none", "-no-reboot", "-net", "none",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(code)",
            "-drive", "if=pflash,format=raw,file=\(variables)",
            "-drive", "if=none,id=disk,format=raw,\(drive)",
            "-device", "virtio-blk-pci,drive=disk,bootindex=0",
            "-device", "virtio-rng-pci",
            "-serial", "file:\(serial)",
        ] + extra
        let messages = "\(directory)/qemu.log"
        try Data().write(to: URL(fileURLWithPath: messages))
        process.standardError = FileHandle(forWritingAtPath: messages)
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()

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
        while running, ContinuousClock.now < deadline {
            running = ended.wait(timeout: .now() + .milliseconds(100)) == .timedOut
            text = readableSerial(files.contents(atPath: serial) ?? Data())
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
