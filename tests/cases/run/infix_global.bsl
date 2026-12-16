// 没有任何 import 也能使用默认数学运算。类型自己的定义仍然优先。
// #release
@flags
const Mask = enum { read, write, execute };

pub fn main() void {
    const x = #Vector(3, f32){ 1, 0, 0 };
    const y = #Vector(3, f32){ 0, 1, 0 };
    const z = x × y;
    if (z.z != 1 or x ⋅ y != 0 or (x ⊗ y)[0, 1] != 1) #panic("vectors");
    const a: f64 = 1.0;
    const inf = #bit_cast(f64, 0x7ff0000000000000 as u64);
    if (!(a ≈ 1.000000001) or a ≈ inf or inf ≈ -inf or !(inf ≈ inf)) #panic("approximation");
    const high = #Vector(2, f64){ 1e250, 1e250 };
    const low = #Vector(2, f64){ 1e-250, 1e-250 };
    if (high ≈ -high or low ≈ -low or !(high ≈ high)) #panic("scaled norm");
    const xs = [_]u32{ 1, 2 };
    if (1 ∉ xs or 2 not in xs or "a" ∉ "ab") #panic("contains");
    const i: u32 = 4;
    if (i ∉ [3..4] or i ∈ [0..4)) #panic("range");
    const both: Mask = .{ .read, .write };
    const more: Mask = .{ .write, .execute };
    if ((both ∩ more) != .write or (both ∪ more) != .{ .read, .write, .execute }) #panic("set");
    if ((both ⊕ more) != .{ .read, .execute } or (both ∩ .read) != .read) #panic("symmetric difference");
}
