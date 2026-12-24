// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Builds FreeBSD's own programs from the reference source, which is only ever read.
struct FreeBSD {
    static let source = "../freebsd-src"
    static let output = "build/freebsd"

    let isa: ISA
    let revision: String

    init(_ isa: ISA) throws {
        self.isa = isa
        revision = try String(contentsOfFile: ".freebsd-revision", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// FreeBSD's TARGET and TARGET_ARCH.
    var target: (machine: String, arch: String) {
        switch isa {
        case .amd64: ("amd64", "amd64")
        case .arm64: ("arm64", "aarch64")
        case .riscv64: ("riscv", "riscv64")
        }
    }

    /// Holds loader.efi, and the scripts it reads from /boot.
    var loaderDirectory: String { "\(Self.output)/loader/\(isa)" }

    func buildLoaderIfNeeded() throws {
        let stamp = "\(loaderDirectory)/revision"
        if (try? String(contentsOfFile: stamp, encoding: .utf8)) == revision { return }
        try checkSource()

        let root = FileManager.default.currentDirectoryPath
        let objects = "\(root)/\(Self.output)/obj"
        try FileManager.default.createDirectory(atPath: objects, withIntermediateDirectories: true)
        let hostTools = try makeHostTools(root: root)
        let log = "\(Self.output)/loader-\(isa).log"
        print("== \(isa): building FreeBSD's loader (minutes, the first time). Log: \(log)")

        // --default-signal: bmake tests itself, and fails where SIGINT is ignored, as it is
        // in a background job.
        let make = """
            env --default-signal=INT MAKEOBJDIRPREFIX='\(objects)' PYTHONDONTWRITEBYTECODE=1 \
            nice python3 tools/build/make.py --host-bindir='\(hostTools)' --host-compiler-type=clang \
            --cross-bindir=/usr/bin TARGET=\(target.machine) TARGET_ARCH=\(target.arch) \
            SRCCONF=/dev/null __MAKE_CONF=/dev/null WITHOUT_DEPEND_CLEANUP=yes
            """
        let jobs = ProcessInfo.processInfo.activeProcessorCount
        // userboot is a library for bhyve, and its test needs a libc that is not built.
        let script = """
            cd '\(Self.source)' &&
            \(make) -j\(jobs) kernel-toolchain &&
            \(make) buildenv BUILDENV_SHELL='make -C stand -j\(jobs) MK_LOADER_USERBOOT=no obj all'
            """
        do {
            try execute("sh", ["-c", "{ \(script); } > '\(root)/\(log)' 2>&1"])
        } catch {
            throw Failure(message: "FreeBSD's loader did not build. See \(log)")
        }

        let sourcePath = URL(fileURLWithPath: Self.source).standardizedFileURL.path
        let built = "\(objects)\(sourcePath)/\(target.machine).\(target.arch)/stand/efi/loader_lua/loader_lua.efi"
        try? FileManager.default.removeItem(atPath: loaderDirectory)
        try FileManager.default.createDirectory(atPath: "\(loaderDirectory)/boot/defaults", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(loaderDirectory)/boot/lua", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: built, toPath: "\(loaderDirectory)/loader.efi")
        try FileManager.default.copyItem(atPath: "\(Self.source)/stand/defaults/loader.conf",
                                         toPath: "\(loaderDirectory)/boot/defaults/loader.conf")
        for file in try FileManager.default.contentsOfDirectory(atPath: "\(Self.source)/stand/lua")
        where file.hasSuffix(".lua") {
            try FileManager.default.copyItem(atPath: "\(Self.source)/stand/lua/\(file)",
                                             toPath: "\(loaderDirectory)/boot/lua/\(file)")
        }
        try revision.write(toFile: stamp, atomically: true, encoding: .utf8)
    }

    /// The source has to be the reference revision, with no tracked file changed.
    private func checkSource() throws {
        let head = try capture("/usr/bin/git", ["-C", Self.source, "rev-parse", "HEAD"])
        guard head.succeeded, head.output.trimmingCharacters(in: .whitespacesAndNewlines) == revision else {
            throw Failure(message: "\(Self.source) is not at \(revision), which .freebsd-revision names")
        }
        let changes = try capture("/usr/bin/git", ["-C", Self.source, "status", "--porcelain", "--untracked-files=no"])
        guard changes.succeeded, changes.output.isEmpty else {
            throw Failure(message: "\(Self.source) has local changes:\n\(changes.output)")
        }
    }

    /// The compiler for programs that run on this machine during FreeBSD's build. It is a
    /// wrapper, because two things in that build do not suit a current Linux, and the
    /// source is not ours to change.
    private func makeHostTools(root: String) throws -> String {
        let directory = "\(root)/\(Self.output)/hostbin"
        try? FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for tool in ["clang++", "clang-cpp"] {
            try FileManager.default.createSymbolicLink(atPath: "\(directory)/\(tool)", withDestinationPath: "/usr/bin/\(tool)")
        }
        try """
            #!/bin/sh
            # -w: newer libraries add warnings, and FreeBSD's build makes them errors.
            # specspec.c, in mtree, has a field named st_mtimespec, and includes too late the
            # header that makes that name a macro.
            case " $* " in
            *specspec.c*) exec /usr/bin/clang -include sys/stat.h "$@" -w ;;
            *) exec /usr/bin/clang "$@" -w ;;
            esac

            """.write(toFile: "\(directory)/clang", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(directory)/clang")
        return directory
    }
}
