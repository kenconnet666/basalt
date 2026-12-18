// 泛型（syntax.md 第 12 节）：$T 从实参推、comptime 参数、类型构造器、泛型结构体的方法；同样的参数只有一个实例；
// 泛型类型里的常量、变量（每个实例一份）、泛型函数的默认参数（where 约束的接口的附带方法在 run/interfaces.bsl）
// #output: max: 7 2.5 9 -4
// #output: sum: 10 7.5
// #output: fill: 4 4 4 sum=12
// #output: pair: three 3
// #output: stack: 3 2 1 empty
// #output: members: 2 1 4 9 4
// #output: defaults: 5 12
// #output: comptime defaults: 2 4 4 10
// #output: generic methods: 12 2.5 3 [u8] kinds=int,bool short=ok
import std.io;

pub fn max(a: $T, b: T) T {
    return if (a > b) a else b;
}

fn sum(xs: []const $T) T {
    var s: T = 0;
    for x in xs { s += x; }
    return s;
}

fn fill(comptime n: usize, v: i32) [n]i32 {
    var out: [n]i32 = undefined;
    for i in [0..n) { out[i] = v; }
    return out;
}

const Pair(A: type, B: type) = struct {
    first: A,
    second: B,

    pub fn swap(self: Self) Pair(B, A) {
        return .{ .first = self.second, .second = self.first };
    }
};

const Stack(T: type) = struct {
    items: [8]T,
    len: usize = 0,

    pub fn push(self: *Self, x: T) void {
        self.items[self.len] = x;
        self.len += 1;
    }

    pub fn pop(self: *Self) ?T {
        if (self.len == 0) return null;
        self.len -= 1;
        return self.items[self.len];
    }
};

// 每个实例一份：Pool(u8).made 和 Pool(f32).made 是两个变量
const Pool(T: type) = struct {
    items: [4]T = undefined,
    len: usize = 0,

    pub const capacity: usize = 4;
    pub const Item = T;
    pub var made: u32 = 0;
    pub const empty: Self = .{};

    pub fn init() Self {
        made += 1;
        return empty;
    }

    pub fn add(self: *Self, x: Item) bool {
        if (self.len == capacity) return false;
        self.items[self.len] = x;
        self.len += 1;
        return true;
    }
};

// 默认值按实例的类型查
fn bump(x: $T, by: T = 1) T {
    return x + by;
}

// 编译期参数的默认值：在调用处按实例的绑定算（能用前面推出来的 T）
fn width(x: $T, comptime n: usize = #size_of(T) * 2) usize {
    _ = x;
    return n;
}

fn twice(comptime n: u32 = 2) u32 {
    return n * 2;
}

pub fn main() void {
    io.print($"max: {max(3 as i32, 7)} {max(2.5 as f64, 1.0)} {max(9 as u8, 4)} ");
    io.print($"{max(-4 as i32, -9)}"); // 同一个实例（max_i32）
    io.println("");

    const ints = [_]i32{ 1, 2, 3, 4 };
    const floats = [_]f32{ 2.5, 5 };
    io.println($"sum: {sum(ints[0..])} {sum(floats[0..])}");

    const three = fill(3, 4);
    io.print("fill:");
    for v in three {
        io.print($" {v}");
    }
    io.println($" sum={sum(three[0..])}");

    const p: Pair(i32, []const u8) = .{ .first = 3, .second = "three" };
    const q = p.swap();
    io.println($"pair: {q.first} {q.second}");

    var s: Stack(u32) = .{ .items = undefined };
    s.push(1);
    s.push(2);
    s.push(3);
    io.print("stack:");
    while (s.pop()) |x| {
        io.print($" {x}");
    }
    io.println(" empty");

    var pa = Pool(u8).init();
    _ = Pool(u8).init();
    var pb = Pool(f32).init();
    _ = pa.add(3);
    _ = pb.add(1.5);
    const item: Pool(u8).Item = 9;
    io.println($"members: {Pool(u8).made} {Pool(f32).made} {Pool(u8).capacity} {item} {#size_of(Pool(f32).Item)}");

    io.println($"defaults: {bump(4 as i32)} {bump(10 as u8, 2)}");
    io.println($"comptime defaults: {width(1 as u8)} {width(1 as u16)} {twice()} {twice(5)}");

    // 泛型的方法：参数里有 $T / comptime / T: type 的方法调用时造实例（普通类型和泛型类型的都行）
    var sc = Scale{ .k = 3 };
    const wb = Wrap(u8){ .v = 4 };
    io.println($"generic methods: {sc.apply(4 as u32)} {sc.apply_f(5.0 as f32)} {Scale.zero(u16) + 3} {wb.tag()} kinds={kind_name(u8)},{kind_name(bool)} short={short(u8)}");
}

const Scale = struct {
    k: u32,

    pub fn apply(self: *const Scale, x: $T) T {
        return x * (self.k as T);
    }
    pub fn apply_f(self: Scale, x: $F) F {
        return x / 2.0 + (self.k as F) * 0.0;
    }
    pub fn zero(T: type) T {
        return 0;
    }
};

const Wrap(T: type) = struct {
    v: T,

    pub fn tag(self: Self) []const u8 {
        return self.with_name("[");
    }
    fn with_name(self: Self, comptime open: []const u8) []const u8 {
        _ = self;
        return $"{open}{#type_name(T)}]";
    }
};

// 编译期就知道的 and / or：左边定了结果时右边不查（u8 没有 #elem）
fn short(T: type) []const u8 {
    if (#type_kind(T) == .slice and #elem(T) == u8) return "string";
    if (#type_kind(T) == .int or #elem(T) == u8) return "ok";
    return "bad";
}

fn kind_name(T: type) []const u8 {
    return #tag_name(#type_kind(T));
}
