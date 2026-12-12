// 别的语言里有、basalt 里没有的写法：报 S005，说改成怎么写；不认识的内建报 S001
pub fn main() void {
    var i: u32 = 0;
    while (i < 3) : (i += 1) {} else {} // #error(S005): 'while … else' isn't part of basalt
    for (0..3) | k | { _ = k; } else {} // #error(S005): 'for … else' isn't part of basalt
    inline while (i < 3) {} // #error(S005): 'inline while' isn't part of basalt
    _ = #nosuch(1); // #error(S001): unknown builtin '#nosuch'
}

const handle = opaque {}; // #error(S005): 'opaque' types aren't part of basalt
const Raw = union { a: u32, b: f32 }; // #error(S005): basalt's unions carry their tag
