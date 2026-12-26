// 语法糖的编译期检查（syntax.md 第 3、4、5.1、5.4、11 节）：解构、默认值放最后、是常量；同类型更新；声明字面量找不到；字符串 switch 要 else、不能重复
const Color = enum {
    red, // #error(S003): both a member and a declaration
    green,

    pub const red: Color = .green;
};

const Opts = struct {
    gap: u32 = 4,

    pub fn make(gap: u32) Opts {
        return .{ .gap };
    }

    pub fn count() u32 {
        return 1;
    }
};

var counter: u32 = 0;

fn bad_order(a: u32 = 1, b: u32) u32 { // #error(S024): must come last
    return a + b;
}

fn not_constant(a: u32 = counter) u32 { // #error(S024): compile-time constant
    return a;
}

fn two(a: u32, b: u32 = 2) u32 {
    return a + b;
}

fn f(cmd: []const u8) u32 {
    _ = two(); // #error(S010): takes 1 to 2 arguments, got 0
    const o: Opts = .make(3);
    const p: Opts = .count(); // #error(S012): no pub function 'count' returning Opts
    const q: Opts = .nothing; // #error(S012): no pub constant 'nothing'
    _ = o;
    _ = p;
    _ = q;
    switch (cmd) { // #error(S021): needs an 'else' prong
        "a" => {},
    }
    return switch (cmd) {
        "a", "b" => 1,
        "a" => 2, // #error(S003): already handled
        else => 3,
    };
}

const P = struct { x: i32, y: i32 };

fn takes(p: struct { x: i32 }) void { // #error(S005): only allowed as a function's return type
    _ = p;
}

// 报错里说的是写的那种类型，不都叫 struct
const Holder = struct {
    state: enum { idle, busy }, // #error(S005): an anonymous enum type
    payload: union { a: i32, b: f32 } // #error(S005): 'const Name = union
};

fn g(p: P, o: Opts, n: u32) void {
    const .{ .x, .z } = p; // #error(S012): has no field 'z'
    const .{ a, b } = p; // #error(S002): destructures a tuple or an array, found P
    const .{ .gap } = n; // #error(S002): only a struct can be destructured
    const q: P = .{ .x = 1, ..p }; // #error(S002): goes first
    const r: P = .{ ..o, .x = 1 }; // #error(S002): must be the same type
    _ = x;
    _ = q;
    _ = r;
}

const Meters = distinct f32;
const Feet = distinct f32;
const Bad = distinct P; // #error(S002): needs a number, bool or pointer type

fn walk(d: Meters) Meters {
    return d;
}

fn h(m: Meters, ft: Feet, x: f32) void {
    _ = walk(x); // #error(S002): doesn't mix with others
    _ = m + ft; // #error(S002): mixes Meters and Feet
    _ = m * x; // #error(S002): mixes Meters and f32
    const y: f32 = m; // #error(S002): doesn't mix with others
    _ = walk(ft as Meters);
    _ = walk(2.5);
    _ = y;
}

// 第十五批的写法：没定类型的 const 落地时装不下报在用到的地方；var 照旧要写类型；^n 只在下标里、不能在开头之前；
// 全局的 &.{ … } 要常量；简写的名字要有；.! 只接错误联合
const too_big = 300;
var runtime_n: u32 = 3;
const global_slice: []const u32 = &.{runtime_n}; // #error(S016): needs constant elements
const global_mutable: []u32 = &.{ 1, 2 }; // #error(S016): a global's '&.{ … }' can't land on a slice whose items can be changed ('[]T'): nothing holds them

fn sugar_15(xs: []const u32, k: u32) void {
    const small: u8 = too_big; // #error(S007): doesn't fit in u8
    var count = 1; // #error(S006): no type to land on
    count += 1;
    const v = ^k; // #error(S002): only goes in an index
    const arr = [_]u32{ 1, 2 };
    _ = arr[^3]; // #error(S007): before the start
    _ = xs[^1];
    const p: P = .{ .x, .y = 1 }; // #error(S001): unknown name
    _ = k.!; // #error(S002): '.!' needs an error union or an optional
    _ = .{ small, v, p };
}
