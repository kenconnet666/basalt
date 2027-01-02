// lambda 抓的是变量的地址，装这些地址的那一小块跟着整个函数：它抓的都还在，它就能用——在里面的块里存、
// 出了块再叫，循环里起线程、起任务、循环外面等。2027-01-02 以前那一块只活到写它的花括号结束，
// 循环外面等的线程读到的是别人的栈槽（debug、release 都会，看后面的代码碰巧用没用那个槽）
// #not: wasm32
// #release
// #output: stored: abc 7
// #output: pushed: abc abc abc
// #output: threads: 60 right, 0 wrong
// #output: tasks: 60 right, 0 wrong
// #output: nested: 30
import std.core.collections.{List};
import std.core.fmt;
import std.heap.{gpa};
import std.io;
import std.thread;

const Named = struct { n: u64 = 7, path: []const u8 };

// 后面的块：开一些和上下文一样大的变量，占住空出来的栈槽
fn reuse(seed: u64) u64 {
    var sum = seed;
    for i in [0 as u64..8) {
        var one = i * 3 + seed;
        var two: [2]u64 = .{ one, ~one };
        var three: [3]u64 = .{ two[0], two[1], 5 };
        _ = #black_box(&one);
        _ = #black_box(&two);
        _ = #black_box(&three);
        sum +%= one ^ two[0] ^ three[2];
    }
    return sum;
}

fn right(dir: *const Named) bool {
    return dir.path == "abc" and dir.n == 7;
}

fn in_threads(round: u64) !u32 {
    var dir = Named{ .path = "abc" };
    _ = #black_box(&dir);
    var good: u32 = 0;
    var ts: [3]thread.Thread(void) = undefined;
    for *t in &ts {
        t.* = try thread.spawn(gpa(), .{}, |ms: u64| => {
            thread.sleep(.from_us(ms));
            if (right(&dir)) _ = #atomic_rmw(&good, .add, 1, .acq_rel);
        }, .{round * 40});
    }
    for i in [0 as u64..4) {
        var mine: [2]u64 = .{ i, ~i };
        var more = i * 17;
        _ = #black_box(&mine);
        _ = #black_box(&more);
    }
    for *t in &ts { t.join(); }
    return good;
}

fn in_tasks(fs: io.Io) !u32 {
    var dir = Named{ .path = "abc" };
    _ = #black_box(&dir);
    var good: u32 = 0;
    var g = io.Group.init(fs, gpa());
    defer g.deinit();
    if (dir.n == 7) {
        for _ in [0..3) { try g.spawn(|| => { fs.sleep(.from_us(50)) catch {}; if (right(&dir)) good += 1; }); }
    }
    for i in [0 as u64..4) {
        var mine: [2]u64 = .{ i, ~i };
        _ = #black_box(&mine);
    }
    g.wait();
    return good;
}

// lambda 里的 lambda：中间那层的上下文也一样
fn nested(base: u64) u64 {
    var add = base;
    _ = #black_box(&add);
    const outer = || => {
        var f: Fn(u64) u64 = |x| => x;
        if (add != 0) { f = |x| => x + add; }
        _ = #black_box(reuse(add));
        return f(10) + f(0);
    };
    return outer();
}

pub fn main() !void {
    var dir = Named{ .path = "abc" };
    _ = #black_box(&dir);
    var f: Fn(*[32]u8) []const u8 = |_| => "";
    if (dir.n == 7) { f = |room| => fmt.buf_print(room, $"{dir.path} {dir.n}") catch "too long"; }
    _ = #black_box(reuse(3));
    for i in [0 as u64..4) {
        var mine: [2]u64 = .{ i, ~i };
        _ = #black_box(&mine);
    }
    var room: [32]u8 = undefined;
    io.println($"stored: {f(&room)}");

    var fs = List(Fn() []const u8).init(gpa());
    defer fs.deinit();
    for _ in [0..3) { fs.push(|| => dir.path); }
    for i in [0 as u64..4) {
        var mine: [2]u64 = .{ i, ~i };
        _ = #black_box(&mine);
    }
    io.println($"pushed: {fs.items[0]()} {fs.items[1]()} {fs.items[2]()}");

    var good: u32 = 0;
    for i in [0 as u64..20) { good += try in_threads(i); }
    io.println($"threads: {good} right, {60 - good} wrong");
    good = 0;
    for _ in [0..20) { io.run(|fs| => { good += try in_tasks(fs); }) catch |e| { io.println($"{e}"); }; }
    io.println($"tasks: {good} right, {60 - good} wrong");
    io.println($"nested: {nested(10)}");
}
