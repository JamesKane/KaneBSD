// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Boots a kernel in QEMU as a real machine does it: UEFI firmware, then FreeBSD's
/// loader.efi, then the kernel in /boot/kernel. Every kernel gets the same machine.
struct Machine {
    static let firmware = "/usr/share/edk2"
    let isa: ISA

    var directory: String { "build/\(isa)/machine" }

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
            ("qemu-system-aarch64", ["-machine", "virt,gic-version=3", "-cpu", "max"],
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

    /// Boots `kernel` from an EFI system partition that has only the loader and it, and
    /// returns what it wrote, from its own first line to `ending`.
    func boot(kernel: String, from beginning: String, to ending: String, timeout: Duration) throws -> String {
        let files = FileManager.default
        try makeEmptyDirectory()
        let esp = "\(directory)/esp"
        let loader = try FreeBSD(isa)
        try loader.buildLoaderIfNeeded()
        try placeLoader("\(loader.loaderDirectory)/loader.efi", in: esp)
        try files.copyItem(atPath: "\(loader.loaderDirectory)/boot", toPath: "\(esp)/boot")
        try files.createDirectory(atPath: "\(esp)/boot/kernel", withIntermediateDirectories: true)
        try files.copyItem(atPath: kernel, toPath: "\(esp)/boot/kernel/kernel")
        try Self.loaderSettings.write(toFile: "\(esp)/boot/loader.conf", atomically: true, encoding: .utf8)

        return try run(drive: "read-only=on,file=fat:\(esp)", waitingFor: "'\(ending)'", timeout: timeout) { text in
            guard let start = text.range(of: beginning),
                  let end = text.range(of: ending, range: start.lowerBound..<text.endIndex) else { return nil }
            return String(text[start.lowerBound..<end.upperBound])
        }
    }

    /// Boots the stock installation from a disk, with `kernel` in place of its own if one is
    /// given, and has `init` run `script` with /rescue/sh before it does anything else.
    func run(script: String, kernel: String?, timeout: Duration) throws -> Transcript {
        try makeEmptyDirectory()
        let disk = try makeDisk(script: script, kernel: kernel)
        return try run(drive: "snapshot=on,file=\(disk)", waitingFor: "the script's end", timeout: timeout) { text in
            if let transcript = Transcript(console: text) { return transcript }
            if let reason = reasonItStopped(console: text) { throw Failure(message: reason) }
            return nil
        }
    }

    /// A disk as an installation has it: an EFI system partition with the loader, and a
    /// UFS root.
    private func makeDisk(script: String, kernel: String?) throws -> String {
        let oracle = try FreeBSD(isa)
        try oracle.buildOracleIfNeeded()
        let here = FileManager.default.currentDirectoryPath
        let work = "\(here)/\(directory)"
        let installed = "\(here)/\(oracle.oracleDirectory)/root"

        try placeLoader("\(installed)/boot/loader.efi", in: "\(work)/esp")
        try (Self.loaderSettings + """
            vfs.root.mountfrom="ufs:/dev/gpt/root"
            init_shell="/rescue/sh"
            init_script="/kb/run"

            """).write(toFile: "\(work)/loader.conf", atomically: true, encoding: .utf8)
        // consmute keeps the kernel's own messages out of the script's lines.
        try """
            PATH=/rescue:/sbin:/bin:/usr/sbin:/usr/bin HOME=/root; export PATH HOME
            sysctl kern.consmute=1 >/dev/null 2>&1
            echo; echo "\(Transcript.begin)"
            sh /kb/script </dev/null 2>&1
            echo "\(Transcript.end)$?"
            while :; do sleep 60; done

            """.write(toFile: "\(work)/run", atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(atPath: script, toPath: "\(work)/script")

        var manifest = Manifest(metalog: try String(contentsOfFile: "\(oracle.oracleDirectory)/METALOG", encoding: .utf8))
        manifest.addDirectory("./kb")
        manifest.place("\(work)/run", at: "./kb/run", mode: "0555")
        manifest.place("\(work)/script", at: "./kb/script", mode: "0444")
        manifest.place("\(work)/loader.conf", at: "./boot/loader.conf", mode: "0644")
        if let kernel { manifest.place("\(here)/\(kernel)", at: "./boot/kernel/kernel", mode: "0555") }
        try manifest.text.write(toFile: "\(work)/manifest", atomically: true, encoding: .utf8)

        let tools = "\(oracle.hostToolDirectory)"
        try execute("sh", ["-c", """
            { cd '\(installed)' &&
            '\(tools)/makefs' -t msdos -o fat_type=16,sectors_per_cluster=1 -s 32m '\(work)/esp.img' '\(work)/esp' &&
            '\(tools)/makefs' -t ffs -B little -Z -o version=2,label=root -b 10% -N '\(installed)/etc' \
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

    private func makeEmptyDirectory() throws {
        try? FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    /// Starts the machine and reads its console until `look` finds what it wants there.
    private func run<R>(drive: String, waitingFor what: String, timeout: Duration,
                        look: (String) throws -> R?) throws -> R {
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
            "-smp", "4", "-m", "2G", "-display", "none", "-monitor", "none", "-no-reboot", "-net", "none",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(code)",
            "-drive", "if=pflash,format=raw,file=\(variables)",
            "-drive", "if=none,id=disk,format=raw,\(drive)",
            "-device", "virtio-blk-pci,drive=disk,bootindex=0",
            "-device", "virtio-rng-pci",
            "-serial", "file:\(serial)",
        ]
        let messages = "\(directory)/qemu.log"
        try Data().write(to: URL(fileURLWithPath: messages))
        process.standardError = FileHandle(forWritingAtPath: messages)
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()

        var running = true
        defer {
            if running {
                process.terminate()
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
