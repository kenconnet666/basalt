// export 给 C（syntax.md 第 17.6 节）：C 调 basalt 的 export fn 走按 C 约定的转接函数；basalt 调 C 按 clang 算的传法；
// #not: wasm32（wasm 上没有 C 编译器、动态库、保证的尾调用）
// import 包里起名的 C 头文件模块（声明翻成 basalt，static inline 经 C 包装，宏成了常量）
// #not: musl（包里有 C++ 的源码，musl 的目标没有 C++ 的标准库）
// #output: twice 3.0 8.0
// #output: sum 257
// #output: geo 1.50 2.25 3 2.5 geo 5 42
// #output: world 7 11 4 6 15 10
// #output: fnptr 2.0 4.0 -1.0 -2.0 box 20.0
// #output: fields 7 1 9 719 12 2 1.5
// #output: cxx 7012 -1 5
// #output: vectors 2.0 32.0 36 5.0
// #output: static const 4294967296 5 0.5 geometry g1
import std.io;
import geo; // package.jsonc 里起名的 C 头文件模块：strip_prefix 去掉了 geo_ / GEO_

fn triple(x: i32) i32 {
    return x * 3;
}

// 交给 C 的回调：结构体按值进出，*fn 拿到的是按 C 约定的转接函数
fn double_it(v: geo.vec) geo.vec {
    return .{ .x = v.x * 2, .y = v.y * 2 };
}

// 大的结构体按值进来（SysV 压栈、Win64 传地址；basalt 之间传地址）：一定要经转接函数，后面的指针参数才在对的地方
fn box_sum(b: geo.box, data: ?*anyopaque) f64 {
    const k = (data.! as *f64).*;
    return (b.a + b.b + b.c + b.d) * k;
}

const Vec2 = struct { x: f64, y: f64 };

pub export fn cpkg_scale(v: Vec2, k: f32) Vec2 {
    return .{ .x = v.x * (k as f64), .y = v.y * (k as f64) };
}

pub export fn cpkg_sum3(a: i32, b: i32, c: i32) i32 {
    return a + b + c;
}

pub export fn cpkg_small(a: u8) u8 {
    return a +% 1;
}

pub export fn cpkg_vscale(v: #Vector(4, f32), k: f32) #Vector(4, f32) {
    return v * k;
}

extern fn shim_twice(v: Vec2) Vec2;
extern fn shim_sum() i32;
extern fn shim_vmix(a: #Vector(4, f32), b: #Vector(4, f32), t: f32) #Vector(4, f32);
extern fn shim_vdot8(a: #Vector(8, i32), b: #Vector(8, i32)) i32;
extern fn shim_vcall() f32;
extern fn cxx_words(n: i32) i32; // cxx.cpp：C++ 的源文件，经 extern "C" 的接口

const both = geo.RED | geo.GREEN;
const big = geo.BIG; // 头文件里 static const 的（代替宏的写法）；全大写的是常量，不提醒改成类型的名字

pub fn main() void {
    const r = shim_twice(.{ .x = 1.5, .y = 4 });
    io.println($"twice {r.x:.1} {r.y:.1}");
    io.println($"sum {shim_sum()}");
    const v = geo.add(.{ .x = 1, .y = 2 }, .{ .x = 0.5, .y = 0.25 });
    io.println($"geo {v.x:.2} {v.y:.2} {geo.VERSION} {geo.SCALE:.1} {geo.NAME} {geo.GREEN} {geo.twice(21)}");
    const w = geo.world_new();
    if (w == null) return;
    defer geo.world_free(w);
    geo.counter += 1;
    io.println($"world {geo.world_count(w)} {geo.counter} {geo.len("abcd")} {geo.sum(3, 1, 2, 3)} {geo.apply(triple, 5)} {geo.calls_of().sum.!(4, 1, 2, 3, 4)}");
    const m = geo.map(double_it, .{ .x = 1, .y = 2 });
    const neg = geo.negator();
    if (neg == null) return; // C 给的函数指针：按 C 的约定调
    const n = neg(.{ .x = 1, .y = 2 });
    var k: f64 = 2;
    io.println($"fnptr {m.x:.1} {m.y:.1} {n.x:.1} {n.y:.1} box {geo.box_call(box_sum, &k):.1}");
    // 布局不自然的（位域、packed、联合）：字段经 C 包装读写
    var fl: geo.flags = undefined;
    fl.set_kind(13); // 3 位：剩 5（C 的位域截断）
    fl.set_kind(7);
    fl.set_level(1);
    fl.set_rest(9);
    var t: geo.tight = undefined;
    t.set_c(2);
    t.set_i(7);
    var num: geo.num = undefined;
    num.set_f(1.5);
    io.println($"fields {fl.kind()} {fl.level()} {fl.rest()} {geo.flags_sum(&fl)} {geo.tight_size(t)} {t.c()} {num.f():.1}");
    io.println($"cxx {cxx_words(4)} {cxx_words(-1)} {geo.extra()}");
    const mix = shim_vmix(#Vector(4, f32){ 0, 10, 20, 30 }, #Vector(4, f32){ 4, 14, 24, 34 }, 0.5);
    const ones = #splat(#Vector(8, i32), 1);
    const iota = #Vector(8, i32){ 1, 2, 3, 4, 5, 6, 7, 8 };
    io.println($"vectors {mix.x:.1} {mix.w:.1} {shim_vdot8(ones, iota)} {shim_vcall():.1}");
    io.println($"static const {big} {both} {geo.HALF} {geo.TITLE} {geo.CODE}");
}
