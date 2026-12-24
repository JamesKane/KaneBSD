// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Boots a kernel in QEMU as a real machine does it: UEFI firmware, then FreeBSD's
/// loader.efi from an EFI system partition, then the kernel in /boot/kernel.
struct Machine {
    static let firmware = "/usr/share/edk2"
    let isa: ISA

    private var directory: String { "build/\(isa)/machine" }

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
            ("qemu-system-x86_64", ["-machine", "q35", "-cpu", "max"],
             "ovmf/OVMF_CODE.fd", "ovmf/OVMF_VARS.fd")
        case .arm64:
            ("qemu-system-aarch64", ["-machine", "virt,gic-version=3", "-cpu", "max"],
             "aarch64/QEMU_EFI-pflash.raw", "aarch64/vars-template-pflash.raw")
        case .riscv64:
            ("qemu-system-riscv64", ["-machine", "virt,acpi=off", "-cpu", "max"],
             "riscv/RISCV_VIRT_CODE.fd", "riscv/RISCV_VIRT_VARS.fd")
        }
    }

    /// Boots `kernel` and returns what it wrote, from its own first line to `ending`.
    func boot(kernel: String, from beginning: String, to ending: String, timeout: Duration) throws -> String {
        let files = FileManager.default
        try? files.removeItem(atPath: directory)
        let esp = "\(directory)/esp"
        try files.createDirectory(atPath: "\(esp)/EFI/BOOT", withIntermediateDirectories: true)
        let loader = try FreeBSD(isa)
        try loader.buildLoaderIfNeeded()
        try files.copyItem(atPath: "\(loader.loaderDirectory)/loader.efi", toPath: "\(esp)/EFI/BOOT/\(efiName)")
        try files.copyItem(atPath: "\(loader.loaderDirectory)/boot", toPath: "\(esp)/boot")
        try files.createDirectory(atPath: "\(esp)/boot/kernel", withIntermediateDirectories: true)
        try files.copyItem(atPath: kernel, toPath: "\(esp)/boot/kernel/kernel")
        try """
            autoboot_delay="-1"
            beastie_disable="YES"
            loader_color="NO"

            """.write(toFile: "\(esp)/boot/loader.conf", atomically: true, encoding: .utf8)

        let machine = qemu
        let code = "\(directory)/code.fd"
        let variables = "\(directory)/variables.fd"
        let serial = "\(directory)/serial.log"
        for file in [machine.code, machine.variables] where !files.fileExists(atPath: "\(Self.firmware)/\(file)") {
            throw Failure(message: "\(Self.firmware)/\(file) is missing: install the EDK2 firmware for \(isa)")
        }
        try copyFlash("\(Self.firmware)/\(machine.code)", to: code)
        try copyFlash("\(Self.firmware)/\(machine.variables)", to: variables)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [machine.program] + machine.arguments + [
            "-m", "1G", "-display", "none", "-monitor", "none", "-no-reboot", "-net", "none",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(code)",
            "-drive", "if=pflash,format=raw,file=\(variables)",
            "-drive", "if=none,id=esp,format=raw,read-only=on,file=fat:\(esp)",
            "-device", "virtio-blk-pci,drive=esp,bootindex=0",
            "-serial", "file:\(serial)",
        ]
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()

        let deadline = ContinuousClock.now + timeout
        var text = ""
        var running = true
        while running, ContinuousClock.now < deadline {
            running = ended.wait(timeout: .now() + .milliseconds(100)) == .timedOut
            text = readableSerial(files.contents(atPath: serial) ?? Data())
            if let start = text.range(of: beginning),
               let end = text.range(of: ending, range: start.lowerBound..<text.endIndex) {
                if running { stop(process, ended) }
                return String(text[start.lowerBound..<end.upperBound])
            }
        }
        if running { stop(process, ended) }
        let reason = running ? "did not get to '\(ending)' in \(timeout)" : "ended before '\(ending)'"
        throw Failure(message: "\(isa): the machine \(reason). Its last lines, from \(serial):\n"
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

    private func stop(_ process: Process, _ ended: DispatchSemaphore) {
        process.terminate()
        ended.wait()
    }
}
