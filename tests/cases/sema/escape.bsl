// 地址逃逸（S031，safety.md 第 2 节）：只报明显会悬空的——局部的地址返回出去、存进全局、存进调用方的内存；交给函数、存进局部的不报
const Pair = struct {
    a: u32,
    b: u32,
};

const Holder = struct {
    p: ?*const u32 = null,
    s: []const u8 = "",
};

const Shape = interface {
    fn area(self: *const Self) u32;
};

const Sq = struct {
    n: u32,

    pub fn area(self: *const Sq) u32 {
        return self.n * self.n;
    }
};

var global_ptr: ?*const u32 = null;

// 返回 !T、?T 的函数，switch 的一支（2027-01-01：包在错误联合里的以前一概没查到）
fn fallible(n: u32) !*const u32 { return &n; } // #error(S031): this points into 'n'
fn fallible_slice(n: u32) ![]const u32 {
    var xs = [_]u32{ 1, n };
    xs[0] = 2;
    return xs[0..]; // #error(S031): this points into 'xs'
}
fn fallible_lambda(n: u32) !Fn(u32) u32 { return |x| => x + n; } // #error(S031): this lambda uses variables of this function
fn by_switch(n: u32) Fn(u32) u32 {
    return switch (n) { // #error(S031): this lambda uses variables of this function
        0 => |x| => x,
        else => |x| => x + n
    };
}
fn keeps_nothing(n: u32) !Fn(u32) u32 { return if (n > 3) error.big else |x| => x + 1; }

// &T{ … } 是栈上的临时值：直接返回、经 if 的一支返回都报（2026-12-18：经 if 的以前漏了，x64 的 inline_asm 返回过悬空的寄存器表）
fn temp_literal(n: u32) []const u32 {
    return &[_]u32{ 1, n }; // #error(S031): points at a temporary
}

fn temp_literal_if(w: bool, n: u32) []const u32 {
    return if (w) &[_]u32{ 1, n } else &[_]u32{3}; // #error(S031): points at a temporary
}

// 都是常量、只读的：同 &.{ 常量 }，放只读数据，不报（2027-01-01）；要能改的那份照旧在栈上
fn const_literal_if(w: bool) []const u32 { return if (w) &[_]u32{ 1, 2 } else &[_]u32{3}; }
fn mutable_literal() []u32 {
    return &[_]u32{ 1, 2 }; // #error(S031): points at a temporary
}

// &.{ 常量 } 落在 []const T 上是常量数据：不报
fn const_slice_if(w: bool) []const u32 {
    return if (w) &.{ 1, 2 } else &.{3};
}

fn local_addr() *const u32 {
    const x: u32 = 1;
    return &x; // #error(S031): points into 'x', a local variable of this function, so it can't be returned
}

fn field_addr() *const u32 {
    const pr = Pair{ .a = 1, .b = 2 };
    return &pr.b; // #error(S031): points into 'pr'
}

fn param_addr(v: Pair) *const u32 {
    return &v.a; // #error(S031): points into 'v', a parameter of this function
}

fn array_slice(n: usize) []const u8 {
    var buf: [16]u8 = undefined;
    for *c in &buf { c.* = 'x'; }
    return buf[0..n]; // #error(S031): points into 'buf'
}

fn via_local() *const u32 {
    const x: u32 = 1;
    const p = &x;
    return p; // #error(S031): points into 'x'
}

fn in_struct() Holder {
    const x: u32 = 1;
    return .{ .p = &x }; // #error(S031): points into 'x'
}

// 先存进局部结构体的字段、再把它整个带出去：里面的地址一样悬空（局部变量的、&.{ … } 临时值的）
fn via_field(n: u32) Holder {
    const x: u32 = n;
    var h = Holder{};
    h.p = &x;
    return h; // #error(S031): points into 'x'
}

fn via_field_temp(n: u8) Holder {
    var h = Holder{};
    h.s = &.{ n, 2 };
    return h; // #error(S031): this points at a temporary
}

// 同一个字段后来换成了别的（调用方的）：不报；换的是别的字段：照报
fn field_replaced(keep: *const u32) Holder {
    const x: u32 = 1;
    var h = Holder{};
    h.p = &x;
    h.p = keep;
    return h;
}

fn other_field_replaced(n: u32) Holder {
    const x: u32 = n;
    var h = Holder{};
    h.p = &x;
    h.s = "ok";
    return h; // #error(S031): points into 'x'
}

fn iface() Shape {
    const sq = Sq{ .n = 3 };
    return &sq as Shape; // #error(S031): points into 'sq'
}

fn to_global() void {
    const x: u32 = 1;
    global_ptr = &x; // #error(S031): so it can't be stored outside this function's frame
}

fn to_caller(out: *Holder) void {
    var buf: [8]u8 = undefined;
    for *c in &buf { c.* = 'y'; }
    out.s = buf[0..]; // #error(S031): points into 'buf'
    const x: u32 = 1;
    out.p = &x; // #error(S031): points into 'x'
}

// 不报的
fn sum(p: *const u32) u32 {
    return p.*;
}

fn fine(h: *Holder, keep: *const u32) *const u32 {
    const x: u32 = 1;
    _ = sum(&x); // 交给函数：不知道会不会存下来，不报
    var local = Holder{};
    local.p = &x; // 存进局部的：不报
    _ = local;
    h.p = keep; // 指着调用方的东西：没问题
    return keep;
}

fn cleared() void {
    const x: u32 = 1;
    global_ptr = &x; // 后面清掉了：不报
    global_ptr = null;
}

fn restored_by_defer() void {
    const saved = global_ptr;
    defer global_ptr = saved; // 离开时恢复
    const x: u32 = 1;
    global_ptr = &x; // 暂存：不报
}

fn defer_already_done(c: bool) void {
    const x: u32 = 1;
    if (c) {
        defer global_ptr = null;
    }
    global_ptr = &x; // #error(S031): so it can't be stored outside this function's frame
}

// 只在编译期跑（comptime 调）：局部数组的切片在编译期求值时是常量，不报
fn letters(n: usize) []const u8 {
    var buf: [8]u8 = undefined;
    for *c, i in &buf, [0..) { c.* = 'a' + i as u8; }
    return buf[0..n];
}

fn reassigned(keep: *const u32) *const u32 {
    const x: u32 = 1;
    var p = &x;
    p = keep; // 最后一次赋值不是局部的地址
    return p;
}

fn biggest(a: i32, b: i32) *i32 { // 经捕获拿到的指针一样指着局部的
    var both = [2]i32{ a, b };
    for *x in both { if (x.* > 3) return x; } // #error(S031): this points into 'both', a local variable of this function
    for *x in both[0..] { if (x.* < 3) return x; } // #error(S031): this points into 'both', a local variable of this function
    const all = both[0..];
    if (a > b) return &all[1]; // #error(S031): this points into 'both', a local variable of this function
    var some: ?i32 = a;
    if (some) |*p| return p; // #error(S031): this points into 'some', a local variable of this function
    unreachable;
}

fn from_outside(xs: []i32, one: *?i32) *i32 { // 指着的是调用的人的：没事
    for *x in xs { if (x.* > 3) return x; }
    if (one.*) |*p| return p;
    const own = xs[1..];
    for *x in own { return x; }
    unreachable;
}

pub fn main() void {
    const k: u32 = 7;
    var h = Holder{};
    _ = local_addr();
    _ = field_addr();
    _ = param_addr(.{ .a = 1, .b = 2 });
    _ = array_slice(3);
    _ = via_local();
    _ = in_struct();
    _ = via_field(1);
    _ = via_field_temp(1);
    _ = field_replaced(&k);
    _ = other_field_replaced(1);
    _ = iface();
    to_global();
    to_caller(&h);
    _ = fine(&h, &k);
    _ = reassigned(&k);
    cleared();
    restored_by_defer();
    defer_already_done(true);
    const abc = comptime letters(3);
    _ = abc;
    _ = biggest(1, 5);
    var xs = [2]i32{ 1, 5 };
    var one: ?i32 = 2;
    _ = from_outside(&xs, &one);
}
