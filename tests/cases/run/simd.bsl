// #Vector / #Matrix（syntax.md 第 6.2、6.3 节）：运算符逐个分量（标量广播）、比较得到掩码、#select / #reduce_*、#shuffle、
// 切片上的 #load / #store、as 转换、下标读写（常量和运行时的）；矩阵乘（矩阵 × 矩阵 / 向量、向量 × 矩阵）、#transpose、#identity、m[r, c]
// #output: saxpy 1.0 3.0 5.0 7.0 9.0 11.0 13.0 15.0 17.0 19.0
// #output: mask 2 any true all false sum 10.0 max 6.0 min -1.0
// #output: shuffle 4 3 2 1 | 1 5 2 6
// #output: ints 125 1 127 3 | wrap 4 sat 255 | shl 8 16 24 32 | neg -1 -4
// #output: conv 1.0 4.0 | 1 2 -1 9 | arr 8 11
// #output: index 1.0 9.0 1.0 3.0 | bool true false true false
// #output: mat 30 24 18 84 69 54 138 114 90 | mv 14 32 50 | vm 30 36 42
// #output: t 4 2 77 | id 1 0 0 1 | m[1,2] 6 -> 60 | at 8
// #output: zero 0 0 0 0 | min 1.0 2.0 2.0 0.5 | sqrt 2.0 5.0 | fma 3.0
// #output: size 16 16 36 4 | ones 4.0
import std.io;

const F4 = #Vector(4, f32);
const F8 = #Vector(8, f32);
const I4 = #Vector(4, i32);
const U8x4 = #Vector(4, u8);
const V3 = #Vector(3, i32);
const M3 = #Matrix(3, 3, i32);
const ones: F4 = .{ 1, 1, 1, 1 };
const id3 = #identity(M3);

fn saxpy(a: f32, xs: []const f32, ys: []f32) void {
    var i: usize = 0;
    while (i + 8 <= xs.len) : (i += 8) {
        const x = #load(F8, xs[i..]);
        const y = #load(F8, ys[i..]);
        #store(ys[i..], x * a + y); // 标量广播到每个分量
    }
    while (i < xs.len) : (i += 1) ys[i] += a * xs[i];
}

// 运行时的下标（debug 档查范围）
fn pick(v: F4, i: usize) f32 {
    return v[i];
}

fn at(m: M3, r: usize, c: usize) i32 {
    return m[r, c];
}

pub fn main() anyerror!void {
    var xs: [10]f32 = undefined;
    var ys: [10]f32 = undefined;
    for *x, *y, i in &xs, &ys, [0..) {
        x.* = i as f32;
        y.* = 1;
    }
    saxpy(2, xs[0..], ys[0..]);
    io.println($"saxpy {ys[0]:.1} {ys[1]:.1} {ys[2]:.1} {ys[3]:.1} {ys[4]:.1} {ys[5]:.1} {ys[6]:.1} {ys[7]:.1} {ys[8]:.1} {ys[9]:.1}");

    // 比较得到 bool 向量；#select 照掩码挑，#reduce_* 合成一个
    const v: F4 = .{ 1, -1, 4, 6 };
    const big = v > 2.0;
    const n = #reduce_add(#select(big, 1 as u32, 0));
    io.println($"mask {n} any {#reduce_or(big)} all {#reduce_and(big)} sum {#reduce_add(v):.1} max {#reduce_max(v):.1} min {#reduce_min(v):.1}");

    const iv: I4 = .{ 1, 2, 3, 4 };
    const jv: I4 = .{ 5, 6, 7, 8 };
    const r = #shuffle(iv, .{ 3, 2, 1, 0 });
    const z = #shuffle(iv, jv, .{ 0, 4, 1, 5 }); // b 的分量接在 a 后面编号
    io.println($"shuffle {r.x} {r.y} {r.z} {r.w} | {z.x} {z.y} {z.z} {z.w}");

    // 整数向量：除法、回绕、饱和、移位、取负
    const u: U8x4 = .{ 250, 3, 254, 6 };
    const d = u / 2;
    const w = u +% 10;
    const s = u +| 10;
    const sh: U8x4 = .{ 1, 2, 3, 4 };
    const l = sh << 3;
    const ng = -iv;
    io.println($"ints {d.x} {d.y} {d.z} {d.w} | wrap {w.x} sat {s.x} | shl {l.x} {l.y} {l.z} {l.w} | neg {ng.x} {ng.w}");

    // as：逐个分量转；数组和向量互转
    const f = iv as F4;
    const fl: F4 = .{ 1.5, 2.5, -1.7, 9.9 };
    const ti = fl as I4;
    const arr: [4]i32 = .{ 7, 8, 9, 10 };
    const back = (arr as I4 + 1) as [4]i32;
    io.println($"conv {f.x:.1} {f.w:.1} | {ti.x} {ti.y} {ti.z} {ti.w} | arr {back[0]} {back[3]}");

    // 下标：改一个分量、复合赋值、运行时的下标；bool 向量的 & | !
    var m = ones;
    m.y = 9;
    m.w += 2;
    const p = iv > 1;
    const q = iv < 4;
    const both = p & q;
    const notb = !both;
    io.println($"index {m.x:.1} {m.y:.1} {pick(m, 2):.1} {m.w:.1} | bool {notb.x} {notb.y} {(p | q).x} {both.w}");

    // 矩阵（.{ … } 按列主序写）：a 的三行是 1 2 3 / 4 5 6 / 7 8 9，b 的是 9 8 7 / 6 5 4 / 3 2 1
    const a: M3 = .{ 1, 4, 7, 2, 5, 8, 3, 6, 9 };
    const b: M3 = .{ 9, 6, 3, 8, 5, 2, 7, 4, 1 };
    const c = a * b;
    const x3: V3 = .{ 1, 2, 3 };
    const mv = a * x3;
    const vm = x3 * a;
    io.println($"mat {c[0, 0]} {c[0, 1]} {c[0, 2]} {c[1, 0]} {c[1, 1]} {c[1, 2]} {c[2, 0]} {c[2, 1]} {c[2, 2]} | mv {mv.x} {mv.y} {mv.z} | vm {vm.x} {vm.y} {vm.z}");

    const n23: #Matrix(2, 3, i32) = .{ 1, 4, 2, 5, 3, 6 }; // 两行：1 2 3 / 4 5 6
    const t = #transpose(n23);
    const nt = n23 * t;
    const id = #identity(#Matrix(2, 2, i32));
    var mm = a;
    mm[1, 2] = 60;
    io.println($"t {t[0, 1]} {t[1, 0]} {nt[1, 1]} | id {id[0, 0]} {id[0, 1]} {id[1, 0]} {id[1, 1]} | m[1,2] {a[1, 2]} -> {mm[1, 2]} | at {at(a * id3, 2, 1)}");

    // 内建对向量逐个分量：#zero、#min（标量广播）、#sqrt、#fma
    const zv = #zero(I4);
    const mn = #min(F4{ 1, 3, 2, 0.5 }, 2.0);
    const sq = #sqrt(F4{ 4, 9, 16, 25 });
    const fm = #fma(ones, 2.0, ones);
    io.println($"zero {zv.x} {zv.y} {zv.z} {zv.w} | min {mn.x:.1} {mn.y:.1} {mn.z:.1} {mn.w:.1} | sqrt {sq.x:.1} {sq.w:.1} | fma {fm.z:.1}");

    // 布局：<3 x float> 占 16、按 16 对齐；矩阵是按列主序的数组（按分量对齐）
    io.println($"size {#size_of(#Vector(3, f32))} {#align_of(#Vector(3, f32))} {#size_of(M3)} {#align_of(M3)} | ones {#reduce_add(ones):.1}");
}
