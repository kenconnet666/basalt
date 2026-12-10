// inline fn 的贴入和尾随块（syntax.md 第 13.1 节）：块贴进调用处；块里的 return / break / try 作用在外层函数，离开时先跑贴进来的 defer；
// inline fn 自己的 return 跳出贴进来的代码；能出错的 inline fn 在 try 后面：出错时从外层返回（先跑 errdefer）
// #output: window: begin 设置 slider end
// #output: closed: begin skip end
// #output: each: 1 2 3 sum=6
// #output: break: 1 2 found
// #output: return: begin first end
// #output: -> 2
// #output: early: 5 -> 0
// #output: tx: begin exec commit ok
// #output: tx: begin exec rollback error.full
// #output: nested: [a[ b]] [c]
// #output: catch: work 7 work undo 0
// #output: lambda: 3 6
// #output: pasted: 1 5 7 2 9 | 3
// #output: generic: 3 -1 10 | 12
// #batch: 4
import std.io;

var log_open = true;

fn begin(title: []const u8) bool {
    io.print($"begin {title} ");
    return log_open;
}

fn end() void {
    io.println("end");
}

pub inline fn window(title: []const u8, body: Fn() void) void {
    const open = begin(title);
    defer end();
    if (open) body();
}

inline fn each(xs: []const i32, body: Fn(i32) void) void {
    for (xs) |x| body(x);
}

// 第一个大于 limit 的；没有是 -1（inline fn 自己的 return：跳出贴进来的代码）
inline fn scan(xs: []const i32, limit: i32, body: Fn(i32) void) i32 {
    for (xs) |x| {
        if (x > limit) return x;
        body(x);
    }
    return -1;
}

const TxError = error{full};

const Tx = struct {
    fail: bool,

    fn commit(self: *Tx) TxError!void {
        if (self.fail) return error.full;
        io.print("commit ");
    }

    fn rollback(self: *Tx) void {
        _ = self;
        io.print("rollback ");
    }
};

inline fn transaction(fail: bool, body: Fn(*Tx) void) TxError!void {
    var tx = Tx{ .fail = fail };
    io.print("begin ");
    errdefer tx.rollback();
    body(&tx);
    try tx.commit();
}

fn transfer(fail: bool) TxError!void {
    try transaction(fail) |tx| {
        _ = tx;
        io.print("exec ");
    };
}

// 不在 try 后面：结果是整个错误联合，出错时跑着 errdefer 跳出
inline fn guarded(fail: bool, body: Fn() void) TxError!u32 {
    errdefer io.print("undo ");
    body();
    if (fail) return error.full;
    return 7;
}

// |x| 表达式交给 inline fn 的 Fn 参数：也贴进来（不造 Fn 值），有值的存临时变量
inline fn count_if(xs: []const u32, pred: Fn(u32) bool) usize {
    var n: usize = 0;
    for (xs) |x| {
        if (pred(x)) n += 1;
    }
    return n;
}

inline fn each_u32(xs: []const u32, f: Fn(u32) void) void {
    for (xs) |x| f(x);
}

// 泛型的 inline fn：实例带着推出来的 T 贴进来
inline fn each_of(xs: []const $T, f: Fn(T) void) void {
    for (xs) |x| f(x);
}

inline fn sum_by(xs: []const $T, f: Fn(T) i64) i64 {
    var s: i64 = 0;
    for (xs) |x| s += f(x);
    return s;
}

const Num = struct { v: i32 };

// 参数直接指着调用处不变的局部变量（不另存）；函数体里的 lambda 抓它，抓到的是调用处的变量
inline fn twice(n: u32, body: Fn(u32) void) void {
    body(n);
    const more: Fn(u32) u32 = |x| x + n;
    body(more(n));
}

inline fn group(name: []const u8, body: Fn() void) void {
    io.print($"[{name}");
    body();
    io.print("]");
}

fn first_big(xs: []const i32) i32 {
    window("first") {
        for (xs) |x| {
            if (x > 1) return x; // 外层函数的 return：先跑 end()
        }
    }
    return 0;
}

pub fn main() void {
    io.print("window: ");
    window("设置") {
        io.print("slider ");
    }
    log_open = false;
    io.print("closed: ");
    window("skip") {
        io.print("never ");
    }
    log_open = true;

    const xs = [_]i32{ 1, 2, 3 };
    var sum: i32 = 0;
    io.print("each:");
    each(&xs) |x| {
        io.print($" {x}");
        sum += x;
    }
    io.println($" sum={sum}");

    io.print("break:");
    while (true) {
        each(&xs) |x| {
            if (x == 3) break;
            io.print($" {x}");
        }
        io.print(" not reached");
    }
    io.println(" found");

    io.print("return: ");
    const got = first_big(&xs);
    io.println($"-> {got}");

    io.print("early: ");
    var seen: i32 = 0;
    const big = scan(&xs, 0) |x| {
        seen += x;
    };
    io.println($"{big + 4} -> {seen}");

    io.print("tx: ");
    if (transfer(false)) |_| io.println("ok") else |e| io.println(#error_name(e));
    io.print("tx: ");
    if (transfer(true)) |_| io.println("ok") else |e| {
        io.print("error.");
        io.println(#error_name(e));
    }

    io.print("nested: ");
    group("a") {
        group(" b") {}
    }
    io.print(" ");
    group("c") {}
    io.println("");

    io.print("catch: ");
    const v = guarded(false) {
        io.print("work ");
    } catch 0;
    io.print($"{v} ");
    const w = guarded(true) {
        io.print("work ");
    } catch 0;
    io.println($"{w}");

    io.print("lambda:");
    const k: u32 = 3;
    twice(k) |x| {
        io.print($" {x}");
    }
    io.println("");

    io.print("pasted:");
    const nums = [_]u32{ 1, 5, 7, 2, 9 };
    const limit: u32 = 4;
    const above = count_if(&nums, |x| x > limit);
    each_u32(&nums, |x| io.print($" {x}"));
    io.println($" | {above}");

    io.print("generic:");
    const ns = [_]Num{ .{ .v = 3 }, .{ .v = -1 }, .{ .v = 10 } };
    each_of(&ns, |n| io.print($" {n.v}"));
    io.println($" | {sum_by(&ns, |n| n.v as i64)}");
}
