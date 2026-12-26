// 带类型后缀的数（Rust 的写法）：说写成 as，或者给名字写类型
pub fn main() void {
    const a = 10u32; // #error(L003): a number takes no type suffix: write '1 as u32', or give the name a type
    const b = 1_000_u64; // #error(L003): a number takes no type suffix: write '1 as u32'
    const c = 1.5f32; // #error(L003): a number takes no type suffix: write '1 as u32'
    const d = 16px; // #error(L003): invalid character in number literal
    _ = .{ a, b, c, d };
}
