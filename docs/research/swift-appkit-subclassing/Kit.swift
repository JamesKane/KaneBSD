// SPDX-License-Identifier: BSD-2-Clause
// A small framework in Swift, whose classes programs subclass as if they were Objective-C's.
// Each flag breaks or keeps one rule; see README.md.
import Foundation

@objc(TKView) @objcMembers open class TKView: NSObject {
    private var engine: [Int] = [1, 2, 3]
#if INLINE_FIELD
    private var place: URL = URL(string: "file:///kit")!  // Foundation decides its size, at run time.
#else
    private final class Box { let url = URL(string: "file:///kit")! }
    private let box = Box()
    private var place: URL { box.url }
#endif

#if NOT_DYNAMIC
    public var width: Double
    open func draw() -> String { "base" }
    open var isFlipped: Bool { false }
#else
    public dynamic var width: Double
    open dynamic func draw() -> String { "base" }
    open dynamic var isFlipped: Bool { false }
#endif

    @objc(initWithWidth:) public init(width: Double) { self.width = width; super.init() }
    public final func state() -> String { "\(engine) \(place.path) \(width)" }
}

@objc(TKControl) @objcMembers open class TKControl: TKView {
    private var clicks = 7
#if NOT_DYNAMIC
    open override func draw() -> String { "control+" + super.draw() }
#else
    open override dynamic func draw() -> String { "control+" + super.draw() }
#endif
    public final func count() -> Int { clicks }
}

@objc(TKWindow) @objcMembers public final class TKWindow: NSObject {
    /// The framework's own call, which must reach the program's override.
    @objc(display:) public func display(_ view: TKView) -> String { "\(view.draw()) flipped=\(view.isFlipped)" }
}
