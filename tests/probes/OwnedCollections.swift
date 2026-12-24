// SPDX-License-Identifier: BSD-2-Clause
// claim: UniqueArray, UniqueBox, InlineArray and Span need no reference counting.
// no-asm: probe swift_allocObject
// no-asm: probe swift_retain
@c func probe(_ n: Int) -> Int {
    var array = UniqueArray<Int>(capacity: 8)
    array.append(n)
    let box = UniqueBox(n)
    let inline: InlineArray<4, Int> = [1, 2, 3, n]
    var total = box.value
    let span = array.span
    for index in span.indices { total &+= span[index] }
    for index in inline.indices { total &+= inline[index] }
    return total
}
