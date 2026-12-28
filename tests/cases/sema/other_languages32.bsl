// TypeScript、Rust 的写法：class 里的方法、不写类型的字段、几个词里的一个、模板串、属性、use、带数据的 enum、impl
use std::fmt::Display; // #error(P001): a module is brought in with 'import'
import std.io;

type Mode = "open" | "done"; // #error(P001): one of a few names is an enum, and is written with a dot: 'const Mode = enum { open, done };', then '.open'

#[derive(Debug)] // #error(L002): there's no '#[…]' here: values print, compare and copy without being told to
const Store = struct {
    count = 1; // #error(P001): a field is written with its type: 'count: i32 = 0,'
    add(x: i32): bool { return true; } // #error(P001): a method starts with 'fn' and takes the value it's called on first: 'fn add(self: *Self, x: i32) bool { … }'
};

const Leaf = enum { // #error(P001): members that carry data make it a tagged union
    none,
    one { byte: u8 },
    two(u8, u8)
};

const Point = struct { x: f32 };

impl Point { // #error(P001): there's no 'impl' here: a type's methods are written inside its braces
    fn len(self: *const Point) f32 { return self.x; }
}

pub fn main() void {
    const name = 'basalt'; // #error(L004): a character literal holds exactly one code point; use "..." for strings
    io.println(`hi ${name}`); // #error(L002): text with values in it is written with '$' and double quotes
    const zeros = [0; 4]; // #error(P001): an array with every element the same is '#splat(x)'
    const one = 1u8; // #error(L003): a number takes no type suffix
    _ = one;
    for &z in zeros { io.println($"{z}"); } // #error(P001): the loop's name holds the item itself
    for b in name.bytes() { _ = b; } // #error(S012): []const u8 has no method 'bytes': text is its bytes already
}
