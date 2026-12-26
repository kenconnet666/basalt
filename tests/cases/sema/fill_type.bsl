// #splat(x)、#zero：类型从要它的地方来；没有就说要写
pub fn main() void {
    const a = #zero; // #error(S002): '#zero' takes the type of the place it goes to, and there is none here: write '#zero(T)'
    const b = #splat(1); // #error(S002): '#splat(x)' takes the type of the place it goes to, and there is none here: write '#splat(T, x)'
    const c: u32 = #splat(1); // #error(S002): '#splat' takes a #Vector, #Matrix or array type, found u32
    const d: [4]u8 = #splat("x"); // #error(S002): expected u8
    const e: [4]u8 = #splat(1, 2, 3); // #error(S010): 1 or 2
    _ = .{ a, b, c, d, e };
}
