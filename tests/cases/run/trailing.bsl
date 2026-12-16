// 调用者显式控制外层跳转，普通回调在自己的作用域中返回。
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
// #output: callback: 1 5 7 2 9 | 3
// #output: generic: 3 -1 10 | 12
import std.io;

var log_open = true;

fn begin(title: []const u8) bool {
    io.print($"begin {title} ");
    return log_open;
}

fn end() void {
    io.println("end");
}

pub fn window(title: []const u8, body: Fn() void) void {
    const open = begin(title);
    if (open) body();
    end();
}

fn each(xs: []const i32, body: Fn(i32) void) void {
    for (xs) |x| body(x);
}

// 第一个大于 limit 的；没有是 -1（fn 自己的 return：跳出贴进来的代码）
fn scan(xs: []const i32, limit: i32, body: Fn(i32) void) i32 {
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

fn transaction(fail: bool, body: Fn(*Tx) void) TxError!void {
    var tx = Tx{ .fail };
    io.print("begin ");
    body(&tx);
    tx.commit() catch |err| { tx.rollback(); return err; };
}

fn transfer(fail: bool) TxError!void {
    transaction(fail, |tx| => {
        _ = tx;
        io.print("exec ");
    }) catch |err| return err;
}

// 结果是整个错误联合，出错时先清理再跳出
fn guarded(fail: bool, body: Fn() void) TxError!u32 {
    body();
    if (fail) { io.print("undo "); return error.full; };
    return 7;
}

// 表达式 lambda 也有自己的返回边界。
fn count_if(xs: []const u32, pred: Fn(u32) bool) usize {
    var n: usize = 0;
    for (xs) |x| {
        if (pred(x)) n += 1;
    }
    return n;
}

fn each_u32(xs: []const u32, f: Fn(u32) void) void {
    for (xs) |x| f(x);
}

// 泛型的 fn：实例带着推出来的 T 贴进来
fn each_of(xs: []const $T, f: Fn(T) void) void {
    for (xs) |x| f(x);
}

fn sum_by(xs: []const $T, f: Fn(T) i64) i64 {
    var s: i64 = 0;
    for (xs) |x| s += f(x);
    return s;
}

const Num = struct { v: i32 };

// 回调外的 lambda 可以捕获参数。
fn twice(n: u32, body: Fn(u32) void) void {
    body(n);
    const more: Fn(u32) u32 = |x| => x + n;
    body(more(n));
}

fn group(name: []const u8, body: Fn() void) void {
    io.print($"[{name}");
    body();
    io.print("]");
}

fn first_big(xs: []const i32) i32 {
    const open = begin("first");
    const outcome: i32 = finish: {
        if open {
            for x in xs {
                if x > 1 {
                    break :finish x;
                }
            }
        }
        break :finish 0;
    };
    end();
    return outcome;
}

pub fn main() void {
    io.print("window: ");
    window("设置", || => {
        io.print("slider ");
    });
    log_open = false;
    io.print("closed: ");
    window("skip", || => {
        io.print("never ");
    });
    log_open = true;

    const xs = [_]i32{ 1, 2, 3 };
    var sum: i32 = 0;
    io.print("each:");
    each(&xs, |x| => {
        io.print($" {x}");
        sum += x;
    });
    io.println($" sum={sum}");

    io.print("break:");
    for x in xs {
        if x == 3 {
            break;
        }
        io.print($" {x}");
    }
    io.println(" found");

    io.print("return: ");
    const got = first_big(&xs);
    io.println($"-> {got}");

    io.print("early: ");
    var seen: i32 = 0;
    const big = scan(&xs, 0, |x| => {
        seen += x;
    });
    io.println($"{big + 4} -> {seen}");

    io.print("tx: ");
    if (transfer(false)) |_| io.println("ok") else |e| io.println(#error_name(e));
    io.print("tx: ");
    if (transfer(true)) |_| io.println("ok") else |e| {
        io.print("error.");
        io.println(#error_name(e));
    }

    io.print("nested: ");
    group("a", || => {
        group(" b", || => {});
    });
    io.print(" ");
    group("c", || => {});
    io.println("");

    io.print("catch: ");
    const v = guarded(false, || => {
        io.print("work ");
    }) catch 0;
    io.print($"{v} ");
    const w = guarded(true, || => {
        io.print("work ");
    }) catch 0;
    io.println($"{w}");

    io.print("lambda:");
    const k: u32 = 3;
    twice(k, |x| => {
        io.print($" {x}");
    });
    io.println("");

    io.print("callback:");
    const nums = [_]u32{ 1, 5, 7, 2, 9 };
    const limit: u32 = 4;
    const above = count_if(&nums, |x| => x > limit);
    each_u32(&nums, |x| => io.print($" {x}"));
    io.println($" | {above}");

    io.print("generic:");
    const ns = [_]Num{ .{ .v = 3 }, .{ .v = -1 }, .{ .v = 10 } };
    each_of(&ns, |n| => io.print($" {n.v}"));
    io.println($" | {sum_by(&ns, |n| => n.v as i64)}");
}
