// 编译期算向量和矩阵（syntax.md 第 6.2、6.3 节）：逐个分量的运算（标量广播）、比较和 #select、#shuffle、#reduce_*、#min、
// 矩阵乘（矩阵 × 矩阵 / 向量、向量 × 矩阵）、#transpose、和数组互转；结果是常量，和运行时算的一样
// #output: scale 3 5 7 9 sum 24
// #output: select 0 5 7 9 shuffle 9 7 5 3 min 3 4 4 4
// #output: mat 23 34 31 46 tr 34 col 4 6 row 3 7
// #output: array 7 same true
// #release
import std.core.io;

const F4 = #Vector(4, f32);
const M2 = #Matrix(2, 2, i32);
const V2 = #Vector(2, i32);

fn scale(v: F4, k: f32) F4 {
    return v * k + 1.0;
}

fn mats() M2 {
    const m: M2 = .{ 1, 2, 3, 4 }; // 按列主序：第一行 1 3，第二行 2 4
    const n: M2 = .{ 5, 6, 7, 8 };
    return m * n;
}

const a = comptime scale(F4{ 1, 2, 3, 4 }, 2.0);
const total = comptime #reduce_add(a);
const picked = comptime #select(a > 4.0, a, 0.0);
const shuffled = comptime #shuffle(a, .{ 3, 2, 1, 0 });
const low = comptime #min(a, 4.0);
const mm = comptime mats();
const tr = comptime #transpose(mm);
const col = comptime (M2{ 1, 2, 3, 4 } * V2{ 1, 1 });
const row = comptime (V2{ 1, 1 } * M2{ 1, 2, 3, 4 });
const arr = comptime a as [4]f32;

pub fn main() void {
    io.println($"scale {a[0]} {a[1]} {a[2]} {a[3]} sum {total}");
    io.println($"select {picked[0]} {picked[1]} {picked[2]} {picked[3]} shuffle {shuffled[0]} {shuffled[1]} {shuffled[2]} {shuffled[3]} min {low[0]} {low[1]} {low[2]} {low[3]}");
    io.println($"mat {mm[0, 0]} {mm[1, 0]} {mm[0, 1]} {mm[1, 1]} tr {tr[0, 1]} col {col[0]} {col[1]} row {row[0]} {row[1]}");
    var k: f32 = 2.0;
    _ = &k;
    const same = #reduce_and(scale(F4{ 1, 2, 3, 4 }, k) == a) and #reduce_and((mats() as #Vector(4, i32)) == (mm as #Vector(4, i32)));
    io.println($"array {arr[2]} same {same}");
}
