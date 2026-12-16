// 编译器认的属性（syntax.md 第 4.1 节）：packed struct 按位排、@layout(.packed) 按字节紧排、@export 的名字、
// @inline / @cold / @section / @align / @float_mode 生成的 IR 属性；字段、结构体上的 @align（同 C 的 alignas）
// #output: 5 1 9 64 42
// #output: bits: 157 1 true
// #output: packed: 3 bytes 1 7 2
// #output: fast: 6
// #output: align: 128 64 64 | 32 32 | 64 32 | 192 | 3 true true 7 | 1 2 | buffer true
import builtin;
import std.io;

const Header = packed struct(u8) {
    kind: u3,
    dirty: bool,
    level: u4,
};

@layout(.packed)
const Wire = struct {
    tag: u8,
    len: u16,
};

@export("basalt_answer")
fn answer() u32 {
    return 42;
}

@cold
@inline(.never)
fn report(n: u32) void {
    io.print($"{n}");
}

@inline(.always)
fn sq(x: u32) u32 {
    return x * x;
}

@float_mode(.fast)
fn sum(xs: []const f32) f32 {
    var s: f32 = 0;
    for x in xs { s += x; }
    return s;
}

// = undefined 的全局变量上的属性也算（以前在看初值前就返回、@align / @section / GPU 的 @shared 都丢了）；
// 段名按目标写（Mach-O 是“段,节”）：属性的字符串参数能是编译期算得出的
@align(64)
@section(if (builtin.os == .macos) "__DATA,__bsdata" else ".bsdata")
var buffer: [16]u8 = undefined;

// 字段的 @align（写在类型后面）：b 独占一个缓存行；整个按 64 对齐、大小补到 64 的倍数
const Counters = struct {
    a: u32,
    b: u32 @align(64),
};

// 类型上的 @align：放进别的结构体、数组、可选里都照它对齐
@align(32)
const Block = struct { x: u8 };
const Outer = struct { c: u8, blk: Block };

const seed = Counters{ .a = 1, .b = 2 }; // 常量（全局的初值带着对齐用的元素）

pub fn main() void {
    var h = Header{ .kind = 5, .dirty = false, .level = 3 };
    h.dirty = true;
    h.level = 9;
    io.print($"{h.kind} {h.dirty as u8} {h.level} ");
    report(sq(8));
    io.print(" ");
    buffer[0] = 1;
    io.println($"{answer()}");

    const same = h == Header{ .kind = 5, .dirty = true, .level = 9 };
    io.println($"bits: {h as u8} {#size_of(Header)} {same}");

    var w = Wire{ .tag = 1, .len = 2 };
    w.len += 5;
    var ws = [_]Wire{ w, .{ .tag = 2, .len = 3 } };
    ws[1].tag = (ws[1].len - 1) as u8;
    io.println($"packed: {#size_of(Wire)} bytes {w.tag} {w.len} {ws[1].tag}");

    const xs = [_]f32{ 1, 2, 3 };
    io.println($"fast: {sum(xs[0..])}");

    var cs: [3]Counters = undefined;
    for *c, i in &cs, [0..) { c.* = .{ .a = i as u32, .b = (i * 2 + 3) as u32 }; }
    const on_line = #int_from_ptr(&cs[1].b) % 64 == 0 and #int_from_ptr(&cs[2]) % 64 == 0;
    var o = Outer{ .c = 1, .blk = .{ .x = 7 } };
    const opt: ?Counters = cs[0];
    io.print($"align: {#size_of(Counters)} {#align_of(Counters)} {#offset_of(Counters, "b")} | {#size_of(Block)} {#align_of(Block)} ");
    io.println($"| {#size_of(Outer)} {#offset_of(Outer, "blk")} | {#size_of(?Counters)} | {opt.?.b} {on_line} {#int_from_ptr(&o.blk) % 32 == 0} {o.blk.x} | {seed.a} {seed.b} | buffer {#int_from_ptr(&buffer) % 64 == 0}");
}
