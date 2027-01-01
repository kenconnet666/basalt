// 写一个小函数式语言（解析、推断类型、求值）时撞上的说法（2027-01-01）：数组乘一个数当重复、可空的照 Swift 的 is v?、
// 属性写成了模块的名字
import std.io;
import std.io.process.cli;

const Options = struct {
    @cli(.{ .short = 'e' }) text: ?[]const u8 = null, // #error(S018): 'cli' is a module: an attribute is a type in it, '@cli.Name(…)'
};

fn first(x: ?u32, ready: bool) u32 {
    if (ready and x is v?) return v; // #error(P001): among other conditions 'is' wants its type: 'if (ready and x is T v) …'
    return 0;
}

const Lit = packed struct(u32) { negative: bool, at: u31 };

fn others(x: Lit, now: ?Lit, pair: .{ u8, u8 }, last: ?.{ u8, u8 }) bool { // 左边是值、右边可能没有：packed 的、元组也行
    return x == now or now == x or pair == last or last != pair;
}

fn bits(p: *const u32) f32 {
    for i in [0..2)
        for j in [0..2) // #error(P001): the body of a 'for' is in braces
            io.println($"{i}{j}"); // #error(P001): the body of a 'for' is in braces
    return #ptr_cast(*const f32, p).*; // #error(S001): a pointer is converted with 'p as *T'
}

fn port_text(n: u16) []const u8 {
    return #str(n); // #error(S001): a value turns into text inside a $"…" string
}

pub fn main() void {
    _ = port_text(80);
    _ = others(.{ .negative = true, .at = 3 }, null, .{ 1, 2 }, null);
    const ids = [_]u32{0} * 26; // #error(S012): nothing repeats an array here: the same value everywhere is '#zero([26]u32)'
    const nines = [_]u8{9} ** 4; // #error(S012): the same value everywhere is
    io.println($"{ids[0]} {nines[0]} {first(3, true)} {Options{}:?}");
}
