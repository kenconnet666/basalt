// #Int 写错的（syntax.md 第 16 节）
// #stage0: skip C++ 版的第 0 级没有 #Int

const A = #Int(.unsigned, 0); // #error(S007): '#Int' makes u1
const B = #Int(.wide, 8); // #error(S010): takes .signed or .unsigned
const C = #Int(.signed, 1); // #error(S007): '#Int' makes i2

fn f(n: u32) void {
    const bad = #Int(.unsigned, n); // #error(S019): must be a compile-time constant
    const x: A = 0;
    const y: B = 0;
    const z: C = 0;
    _ = .{ bad, x, y, z };
}
