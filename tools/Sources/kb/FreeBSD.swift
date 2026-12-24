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

    /// The stock system, installed: `root` holds the files, and `METALOG` their owners.
    var oracleDirectory: String { "\(Self.output)/oracle/\(isa)" }

    /// Where FreeBSD's build puts programs that run on this machine, `makefs` among them.
    var hostToolDirectory: String { "\(objects)/tmp/legacy/bin" }

    private var root: String { FileManager.default.currentDirectoryPath }

    private var objects: String {
        let source = URL(fileURLWithPath: Self.source).standardizedFileURL.path
        return "\(root)/\(Self.output)/obj\(source)/\(target.machine).\(target.arch)"
    }

    /// What both builds leave out, so that one can use the other's objects. The compiler
    /// alone would take longer than everything else together.
    private static let options = """
        WITHOUT_TOOLCHAIN=yes WITHOUT_LIB32=yes WITHOUT_MAN=yes WITHOUT_TESTS=yes \
        WITHOUT_DEBUG_FILES=yes WITHOUT_WERROR=yes WITHOUT_DEPEND_CLEANUP=yes \
        WITH_DISK_IMAGE_TOOLS_BOOTSTRAP=yes
        """

    func buildLoaderIfNeeded() throws {
        // userboot is a library for bhyve, and its test needs a libc that is not built.
        try buildIfNeeded("loader", into: loaderDirectory) { make, jobs in
            """
            \(make) -j\(jobs) kernel-toolchain &&
            \(make) buildenv BUILDENV_SHELL='make -C stand -j\(jobs) MK_LOADER_USERBOOT=no obj all'
            """
        } finish: {
            let files = FileManager.default
            try files.createDirectory(atPath: "\(loaderDirectory)/boot/defaults", withIntermediateDirectories: true)
            try files.createDirectory(atPath: "\(loaderDirectory)/boot/lua", withIntermediateDirectories: true)
            try files.copyItem(atPath: "\(objects)/stand/efi/loader_lua/loader_lua.efi", toPath: "\(loaderDirectory)/loader.efi")
            try files.copyItem(atPath: "\(Self.source)/stand/defaults/loader.conf",
                               toPath: "\(loaderDirectory)/boot/defaults/loader.conf")
            for file in try files.contentsOfDirectory(atPath: "\(Self.source)/stand/lua") where file.hasSuffix(".lua") {
                try files.copyItem(atPath: "\(Self.source)/stand/lua/\(file)", toPath: "\(loaderDirectory)/boot/lua/\(file)")
            }
        }
    }

    /// FreeBSD's userland, and its kernel in the configuration it ships, GENERIC.
    func buildOracleIfNeeded() throws {
        let destination = "\(root)/\(oracleDirectory)"
        try buildIfNeeded("oracle", into: oracleDirectory) { make, jobs in
            """
            \(make) -j\(jobs) buildworld &&
            \(make) -j\(jobs) buildkernel KERNCONF=GENERIC &&
            mkdir -p '\(destination)/root' &&
            \(make) -j\(jobs) installworld distribution installkernel KERNCONF=GENERIC \
            DESTDIR='\(destination)/root' METALOG='\(destination)/METALOG'
            """
        } finish: {}
    }

    /// Runs `script` in the source directory, unless `directory` has the result already.
    private func buildIfNeeded(_ name: String, into directory: String,
                               script: (_ make: String, _ jobs: Int) -> String, finish: () throws -> Void) throws {
        let stamp = "\(directory)/made-from"
        let wanted = "\(revision)\n\(Self.options)\n\(Self.hostCompiler)\(Self.crossCompiler)"
        if (try? String(contentsOfFile: stamp, encoding: .utf8)) == wanted { return }
        try checkSource()

        try? FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(Self.output)/obj", withIntermediateDirectories: true)
        try makeCompilers()
        let log = "\(Self.output)/\(name)-\(isa).log"
        print("== \(isa): building FreeBSD's \(name) (minutes, the first time). Log: \(log)")

        // --default-signal: bmake tests itself, and fails where SIGINT is ignored, as it is
        // in a background job.
        let make = """
            env --default-signal=INT MAKEOBJDIRPREFIX='\(root)/\(Self.output)/obj' PYTHONDONTWRITEBYTECODE=1 \
            nice python3 tools/build/make.py --host-bindir='\(root)/\(Self.output)/hostbin' \
            --host-compiler-type=clang --cross-bindir='\(root)/\(Self.output)/crossbin' \
            TARGET=\(target.machine) TARGET_ARCH=\(target.arch) SRCCONF=/dev/null __MAKE_CONF=/dev/null \(Self.options)
            """
        let commands = script(make, ProcessInfo.processInfo.activeProcessorCount)
        do {
            try execute("sh", ["-c", "cd '\(Self.source)' && { \(commands); } > '\(root)/\(log)' 2>&1"])
        } catch {
            throw Failure(message: "FreeBSD's \(name) did not build. See \(log)")
        }
        try finish()
        try wanted.write(toFile: stamp, atomically: true, encoding: .utf8)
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

    /// Compiles programs that run on this machine during FreeBSD's build.
    private static let hostCompiler = """
        #!/bin/sh
        # -w: newer libraries add warnings, and FreeBSD's build makes them errors.
        # specspec.c, in mtree, has a field named st_mtimespec, and includes too late the
        # header that makes that name a macro.
        case " $* " in
        *specspec.c*) exec /usr/bin/clang -include sys/stat.h "$@" -w ;;
        *) exec /usr/bin/clang "$@" -w ;;
        esac

        """

    /// Compiles FreeBSD's own C++. Clang prefers the libc++ beside itself, which is this
    /// machine's, to the one in the sysroot, which is FreeBSD's and another version.
    private static let crossCompiler = """
        #!/bin/sh
        for argument; do
            case "$argument" in
            --sysroot=*) exec /usr/bin/clang++ -stdlib++-isystem "${argument#--sysroot=}/usr/include/c++/v1" "$@" ;;
            esac
        done
        exec /usr/bin/clang++ "$@"

        """

    /// The two compilers are wrappers because the source is not ours to change.
    private func makeCompilers() throws {
        try makeTools("hostbin", links: ["clang++", "clang-cpp"], wrapper: "clang", script: Self.hostCompiler)
        try makeTools("crossbin", links: ["clang", "clang-cpp", "ld.lld"], wrapper: "clang++", script: Self.crossCompiler)
    }

    private func makeTools(_ name: String, links: [String], wrapper: String, script: String) throws {
        let directory = "\(Self.output)/\(name)"
        try? FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for tool in links {
            try FileManager.default.createSymbolicLink(atPath: "\(directory)/\(tool)", withDestinationPath: "/usr/bin/\(tool)")
        }
        try script.write(toFile: "\(directory)/\(wrapper)", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(directory)/\(wrapper)")
    }
}
