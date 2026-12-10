// 属性的编译期检查（syntax.md 第 4.1 节）：不认识的、用错地方的、参数不对的报 S025；用到 @deprecated 的警告 S105；
// packed struct 的字段和位数、@layout(.packed) 的字段；位域、紧排结构体的字段不能取地址
@cold // #error(S025): doesn't apply to a global variable
const limit: u32 = 1;

@unknown // #error(S025): unknown attribute '@unknown'
fn f() void {}

@inline(.sometimes) // #error(S025): takes .always or .never
fn g() void {}

@align(3) // #error(S025): a power of two
var v: u32 = 0;

const S = packed struct(u8) {
    a: u4,
    k: u2,
    rest: u2,
};

const Bad = packed struct(u8) {
    a: u4,
    b: f32, // #error(S002): a packed struct's field is an integer, bool, enum or another packed struct
};

const Short = packed struct(u16) { // #error(S002): take 8 bits, but its backing u16 has 16
    a: u8,
};

const Old = struct {
    @deprecated
    legacy: u32 = 0,
};

const Bits = struct {
    x: u8 @bits(3), // #error(S025): '@bits' was removed
};

@layout(.packed)
const Wire = struct { tag: u8, len: u16 };

@layout(.packed)
const BadWire = struct {
    name: []const u8, // #error(S002): a '@layout(.packed)' struct's field is a number
};

@layout(.loose) // #error(S025): takes .packed
const Loose = struct { x: u8 };

@section(".x") // #error(S025): doesn't apply to a type
const Placed = struct { x: u8 };

@derive(.eq, .hash)
const P = struct { x: i32 };

@deprecated("use new_fn")
fn old_fn() void {}

fn user(s: *S, o: Old, p: P, w: *Wire) void {
    old_fn(); // #error(S105): 'old_fn' is deprecated: use new_fn
    _ = o.legacy; // #error(S105): 'legacy' is deprecated
    _ = &s.k; // #error(S016): bit field
    _ = &w.len; // #error(S016): may be unaligned
    _ = p;
    _ = limit;
    _ = v;
}

fn types(a: Bad, b: Short, c: Bits, d: BadWire, e: Loose, x: Placed) void {
    _ = a;
    _ = b;
    _ = c;
    _ = d;
    _ = e;
    _ = x;
}

fn h(@cold x: u32) void { // #error(S025): don't go on parameters
    _ = x;
}

// 循环的属性：@unroll / @unroll(n) / @vectorize / @vectorize(false) / @vectorize(n)
fn loops(xs: []u32) void {
    @unroll(4) for (xs) |*x| x.* += 1;
    @vectorize(false) @unroll(1) for (xs) |*x| x.* *= 2;
    @vectorize(8) for (xs) |*x| x.* -= 1;
    var i: usize = 0;
    @unroll while (i < 4) : (i += 1) xs[i] = 0;
    @unroll(0) for (xs) |*x| x.* = 1; // #error(S025): '@unroll' takes nothing
    @cold for (xs) |*x| x.* = 2; // #error(S025): '@cold' doesn't apply to a loop
}
