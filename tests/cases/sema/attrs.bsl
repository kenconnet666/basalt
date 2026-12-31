// 属性的编译期检查（syntax.md 第 4.1 节）：不认识的、用错地方的、参数不对的报 S025；用到 @deprecated 的警告 S105；
// #only: x86_64
// packed struct 的字段和位数、@layout(.packed) 的字段；位域、紧排结构体的字段不能取地址
@cold // #error(S025): doesn't apply to a global variable
const limit: u32 = 1;

@unknown // #error(S025): unknown attribute '@unknown'
fn f() void {}

@inline(.sometimes) // #error(S025): takes .always or .never
fn g() void {}

@section(7) // #error(S002): the argument of '@section' is a string
var placed: u32 = 0;

@align(3) // #error(S025): a power of two
var v: u32 = 0;

@allow(.nothing) // #error(S025): '@allow' takes kinds of warning
fn quiet() void {}

@allow // #error(S025): '@allow' takes kinds of warning
const quieter: u32 = 1;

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
    x: u8 @bits(3), // #error(S025): unknown attribute '@bits'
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

// @align 和按位 / 按字节紧排的布局不混；类型上的只用在结构体上
const AlignedBits = packed struct(u8) { // #error(S025): '@align' doesn't apply to it or its fields
    a: u4 @align(2),
    b: u4,
};

@layout(.packed)
const AlignedWire = struct { tag: u8, len: u16 @align(4) }; // #error(S025): packs bytes without padding

@align(8) // #error(S025): '@align' on a type applies to structs
const Mode = enum { a, b };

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

fn types(a: Bad, b: Short, c: Bits, d: BadWire, e: Loose, x: Placed, ab: AlignedBits, aw: AlignedWire, md: Mode) void {
    _ = ab;
    _ = aw;
    _ = md;
    _ = a;
    _ = b;
    _ = c;
    _ = d;
    _ = e;
    _ = x;
}

fn h(@cold x: u32) void { // #error(S025): the attributes for a parameter are '@like(T)', '@arena', '@keeps' and '@checked(f)'
    _ = x;
}

// 循环的属性：@unroll / @unroll(n) / @vectorize / @vectorize(false) / @vectorize(n)
fn loops(xs: []u32) void {
    @unroll(4) for *x in xs { x.* += 1; }
    @vectorize(false) @unroll(1) for *x in xs { x.* *= 2; }
    @vectorize(8) for *x in xs { x.* -= 1; }
    var i: usize = 0;
    @unroll while (i < 4) : (i += 1) xs[i] = 0;
    @unroll(0) for *x in xs { x.* = 1; } // #error(S025): '@unroll' takes nothing
    @cold for *x in xs { x.* = 2; } // #error(S025): '@cold' doesn't apply to a loop
}

// GPU 布局：字段在我们这边的样子要和 GPU 上的一样
@layout(.std430)
const BadGpu = struct {
    flag: bool, // #error(S002): a GPU's bool is 4 bytes
    m3: #Matrix(3, 3, f32), // #error(S002): pads each column
    p: *u32, // #error(S002): can't go into a GPU buffer
};

@layout(.std140)
const BadUbo = struct {
    xs: [4]f32, // #error(S002): std140 pads array elements to 16 bytes
};

@layout(.tight) // #error(S025): takes .packed
const Unknown = struct { x: f32 };

// .scalar 里 Vec3 只占 12 字节：数组的元素在我们这边是 16 字节，对不上
@layout(.scalar)
const ScalarArr = struct {
    vs: [2]#Vector(3, f32), // #error(S002): every 12 bytes
};

// @target(.{ … })：版本的特性是 #cpu_supports 认的名字；至少一个版本；fn 不做多版本
@target(.{"avx9000"}) // #error(S002): isn't a CPU feature the version's check
fn bad_feature() void {}

@target(.{}) // #error(S025): needs at least one version
fn no_versions() void {}

@target(.{"avx512f"})
@inline(.always)
fn pasted() void {} // #error(S025): makes versions of a plain function

fn use_versions() void {
    bad_feature();
    no_versions();
    pasted();
}

// noalias 只修饰指针、切片的参数
fn axpy(noalias dst: []f32, src: []const f32, noalias one: *f32, noalias many: [*]f32) void {
    _ = .{ dst, src, one, many };
}

fn scaled(noalias n: u32) u32 { // #error(S025): 'noalias' is for a pointer or slice parameter
    return n;
}
