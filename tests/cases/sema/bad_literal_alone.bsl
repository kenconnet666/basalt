// 写坏的数、文字各说一次，后面的照常解析、照常查（原来数字带个后缀，整个文件跟着全错）
const P = struct { a: f64, b: i32 };

pub fn main() void {
    const p = [_]P{ .{ .a = 2.5d, .b = 3 }, .{ .a = 30, .b = 5 } }; // #error(L003): a number takes no type suffix
    const q = .{ 1.5f }; // #error(L003): a number takes no type suffix
    const w = 16px; // #error(L003): no unit suffixes like 16px
    const s = "abc\q"; // #error(L005): unknown escape sequence
    _ = .{ p, q, w, s };
    nope(); // #error(S001): unknown function 'nope'
}
