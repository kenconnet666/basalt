// 任务（syntax.md 第 19.1 节）：async fn 返回 co.Task(T)、体里 return；await 对称转移去跑子任务、做完转回来；
// try await 接错误；run() 在普通函数里跑完；await 链 20 万层不爆栈（对称转移）；没 await 的任务 deinit 掉不跑；结构体结果
// #output: add 7 | chain 12
// #output: err fail | ok 5
// #output: deep 200000
// #output: never 0 | void ran 1
// #output: point (3,4)
import std.io;
import std.core.co;

async fn leaf(x: u32) co.Task(u32) {
    return x * 2;
}

async fn add(a: u32, b: u32) co.Task(u32) {
    const x = await leaf(a);
    const y = await leaf(b);
    return (x + y) / 2;
}

async fn chain(n: u32) co.Task(u32) {
    var t = add(n, n);
    const v = await t;
    return v + await leaf(1);
}

const Error = error{fail};

async fn maybe(ok: bool) co.Task(Error!u32) {
    if (!ok) return error.fail;
    return 5;
}

// anyerror!u32：任何错误（类型实参里的 anyerror!T 解析成逻辑非，检查时当类型）
async fn checked(ok: bool) co.Task(anyerror!u32) {
    const v = await maybe(ok) catch |cause| return cause;
    return v;
}

// 递归 await：每层的帧在堆上，一个接一个恢复时栈不会越来越深
async fn depth(n: u32) co.Task(u32) {
    if (n == 0) return 0;
    return 1 + await depth(n - 1);
}

var runs: u32 = 0;

async fn side() co.Task(void) {
    runs += 1;
}

const Point = struct { x: i32, y: i32 };

async fn point() co.Task(Point) {
    return .{ .x = 3, .y = 4 };
}

pub fn main() void {
    var a = add(3, 4);
    var c = chain(5);
    io.println($"add {a.run()} | chain {c.run()}");

    var bad = checked(false);
    var good = checked(true);
    const e = bad.run();
    const g = good.run();
    io.print("err ");
    if (e) |_| io.print("none") else |err| io.print(#error_name(err));
    io.println($" | ok {g catch 0}");

    var d = depth(200000);
    io.println($"deep {d.run()}");

    var never = side();
    never.deinit();
    io.print($"never {runs}");
    var once = side();
    once.run();
    io.println($" | void ran {runs}");

    var p = point();
    const pt = p.run();
    io.println($"point ({pt.x},{pt.y})");
}
