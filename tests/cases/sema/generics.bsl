// 泛型的编译期检查（syntax.md 第 12 节）：推不出类型、没给参数就当值用、编译期参数要常量、实例里出错报在出错的地方（带 note）
const Box(T: type) = struct {
    value: T,

    pub fn half(self: Self) T {
        return self.value / 2; // #error(S002): '/' needs numbers, found bool
    }
};

pub fn max(a: $T, b: T) T {
    return if (a > b) a else b;
}

fn fill(comptime n: usize) [n]u8 {
    var out: [n]u8 = undefined;
    for i in [0..n) { out[i] = 0; }
    return out;
}

fn use(k: usize) void {
    _ = max(3, 7); // #error(S026): can't infer the type of 'a'
    const f = max; // #error(S026): can't be used as a value
    const x: i32 = 5;
    _ = max(3, x); // T 从第二个实参推出来
    _ = f;
    _ = fill(k); // #error(S019): must be a compile-time integer
    var b: Box = .{ .value = 1 }; // #error(S026): 'Box' is generic
    _ = b;
    const bb: Box(bool) = .{ .value = true };
    _ = bb.half();
    _ = max(1 as u8, 2 as i64); // #error(S002): expected u8, found i64
    // 泛型的方法：调用时造实例；没有 self 的要经类型调
    const g = Gen{ .n = 2 };
    _ = g.times(3 as u8);
    _ = g.make(u8); // #error(S012): 'Gen.make' has no self parameter
    _ = Gen.make(u8);
    _ = g.times(true); // 实例里的错报在方法体里（note 指到这里）
}

const Gen = struct {
    n: u8,

    pub fn times(self: Gen, x: $T) T {
        return x * (self.n as T); // #error(S002): '*' needs numbers, found bool
    }
    pub fn make(T: type) T {
        return 0;
    }
};

// 有默认值的参数排在最后（编译期参数也算；模板用到才查）；没给、又没有默认值的编译期参数报缺参数
fn late(comptime n: usize = 1, x: u8) usize { // #error(S024): parameters with default values must come last; 'x' comes after one
    return n + x;
}

fn needs_n(x: $T, comptime n: usize) usize {
    _ = x;
    return n;
}

fn use_needs_n() usize {
    _ = late(2, 3);
    return needs_n(1 as u8); // #error(S010): 'needs_n' takes 2 arguments, got 1: its parameters are (x, n)
}

// 类型函数返回自己体里的 struct 时按参数推（run/infer_type_fn）；返回的是别处声明的类型，推不出来
const Plain = struct { value: u8 = 0 };

fn Made(E: type) type {
    _ = E;
    return Plain;
}

fn first_of(m: Made($E), _: E) u8 {
    return m.value;
}

fn use_made() u8 {
    const m = Made(u8){ .value = 1 };
    return first_of(m, .{}); // #error(S026): Plain isn't an instance of 'Made'
}
