// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Vfs

// The one list of what is published, from which every mount of `devfs` is rendered. It only
// grows: nothing is detached in M2.

/// What a published name is.
public enum DevfsKind: BitwiseCopyable {
    case directory
    /// A character device, and how it is opened.
    case device(DeviceOpener)
    /// A symbolic link, and its text: stock's alias of a device.
    case link(StaticString)
}

public struct DevfsEntry: BitwiseCopyable {
    /// The entry's directory: its place in the list. The root is 0.
    public let directory: Int
    public let name: StaticString
    public let kind: DevfsKind
    public let mode: UInt16
    public let owner: UInt32
    public let group: UInt32
}

/// More than M2 publishes.
var mostEntries: Int { 64 }

struct NodeList: ~Copyable {
    var entries: Table<DevfsEntry>
}

let nodeList = Late<SpinLock<NodeList>>()

func withList<R>(_ context: inout Sleepable, _ body: (inout NodeList) -> R) -> R {
    nodeList.value.withLock(&context) { list, _ in body(&list) }
}

/// Publishes a name in the directory `directory`, which `publishDevice` gave for it, or 0
/// for the root. Returns the entry's place. `ENOMEM` when the list is full, `EEXIST`.
@discardableResult
public func publishDevice(
    _ name: StaticString, _ kind: DevfsKind, mode: UInt16, owner: UInt32 = 0, group: UInt32 = 0, in directory: Int = 0,
    _ context: inout Sleepable
) throws(Errno) -> Int {
    let entry = DevfsEntry(directory: directory, name: name, kind: kind, mode: mode, owner: owner, group: group)
    var place = 0
    var error: Errno? = nil
    withList(&context) { list in
        for index in 1..<list.entries.count where list.entries[index].directory == directory {
            if isSame(list.entries[index].name.bytes, name.bytes) { error = .EEXIST }
        }
        if error != nil { return }
        place = list.entries.count
        do throws(Errno) { try list.entries.append(entry) } catch { place = -1 }
    }
    if let error { throw error }
    if place < 0 { throw .ENOMEM }
    return place
}

func isSame(_ first: RawSpan, _ second: RawSpan) -> Bool {
    if first.byteCount != second.byteCount { return false }
    for index in 0..<first.byteCount
    where first.load(fromByteOffset: index, as: UInt8.self) != second.load(fromByteOffset: index, as: UInt8.self) {
        return false
    }
    return true
}

/// The place of the entry with this name in `directory`.
func findEntry(_ directory: Int, _ name: RawSpan, _ context: inout Sleepable) -> Int? {
    withList(&context) { list in
        for index in 1..<list.entries.count where list.entries[index].directory == directory {
            if isSame(list.entries[index].name.bytes, name) { return index }
        }
        return nil
    }
}

func entry(_ place: Int, _ context: inout Sleepable) -> DevfsEntry? {
    withList(&context) { list in place >= 0 && place < list.entries.count ? list.entries[place] : nil }
}

/// The first entry of `directory` at `from` or after it.
func entryAfter(_ from: Int, in directory: Int, _ context: inout Sleepable) -> (place: Int, entry: DevfsEntry)? {
    withList(&context) { list in
        var index = max(from, 1)
        while index < list.entries.count {
            if list.entries[index].directory == directory { return (index, list.entries[index]) }
            index += 1
        }
        return nil
    }
}

/// How many directories `directory` has in it.
func subdirectories(of directory: Int, _ context: inout Sleepable) -> Int {
    withList(&context) { list in
        var count = 0
        for index in 1..<list.entries.count where list.entries[index].directory == directory {
            if case .directory = list.entries[index].kind { count += 1 }
        }
        return count
    }
}
