// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import TK
class MyView: TKControl {
    var a = 1, s = "own", b = 2
    override func draw() -> String { "mine+" + super.draw() }
    override var isFlipped: Bool { true }
    override class var kind: String { "mine" }
}
let v = MyView(width: 42)
print(v.draw(), "|", v.a, v.s, v.b, "|", v.state(), v.count(), "|", TKWindow().display(v), "|", v.describe())
