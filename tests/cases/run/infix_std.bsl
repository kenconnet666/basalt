// std 里的符号运算符（syntax.md 第 6.4 节）：math 的 ⋅ × ⊗ ≈（保留显式导入）、IntBig 的 **、BitSet 的 ⊆ ⊂ ⊇ ⊃；
// 泛型按 #Vector($N, $T)、#Matrix($R, $C, $T) 推断
// #output: dot 32 14
// #output: cross 0 0 1
// #output: outer 3 2 8 12
// #output: approx true true false true false true
// #output: big 1267650600228229401496703205376
// #output: subset true false true true false
// #output: generic 3 4 6
import std.io;
import std.core.mem;
import std.heap;
import std.core.math;
import std.core.math.{operator⋅, operator×, operator⊗, operator≈, IntBig};
import std.core.collections.{BitSet};

fn lanes(v: #Vector($N, $T)) usize {
    _ = v;
    return N;
}

fn cells(m: #Matrix($R, $C, $T)) usize {
    _ = m;
    return R * C;
}

pub fn main() void {
    const u = #Vector(3, f32){ 1, 2, 3 };
    const w = #Vector(3, f32){ 4, 5, 6 };
    const iv = #Vector(4, i32){ 1, 2, 3, 0 };
    io.println($"dot {u ⋅ w} {iv ⋅ iv}");
    const z = #Vector(3, f32){ 1, 0, 0 } × #Vector(3, f32){ 0, 1, 0 };
    io.println($"cross {z.x} {z.y} {z.z}");
    const o = #Vector(3, f32){ 1, 2, 3 } ⊗ #Vector(2, f32){ 3, 4 };
    io.println($"outer {o[0, 0]} {cells(o) / 3} {o[1, 1]} {o[2, 1]}");
    const x: f64 = 0.1;
    const y: f64 = 0.2;
    const s: f32 = 1.0;
    io.println($"approx {x + y ≈ 0.3} {s ≈ 1.0001} {s ≈ 1.01} {u ≈ u * #splat(#Vector(3, f32), 1.0000001)} {math.nan ≈ math.nan} {math.inf ≈ math.inf}");

    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const two = IntBig.init(&arena, 2 as i64);
    io.println($"big {two ** 100}");

    const a = heap.gpa();
    var small = BitSet.init(a, 10) catch unreachable;
    defer small.deinit(a);
    var big = BitSet.init(a, 100) catch unreachable;
    defer big.deinit(a);
    small.set(3);
    big.set(3);
    big.set(70);
    if (70 ∉ big or 70 ∈ small or 3 ∉ small or 100 ∈ big) #panic("membership");
    io.println($"subset {small ⊆ big} {big ⊆ small} {small ⊂ big} {big ⊇ small} {small ⊃ small}");
    io.println($"generic {lanes(u)} {lanes(iv)} {cells(o)}");
}
