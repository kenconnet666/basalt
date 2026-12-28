//*
S119：循环里起的线程、任务，lambda 捕获了这个循环里的变量（捕获的是地址，跑起来时已经是后面几轮的值）。
*//
import std.core.collections.{List};
import std.heap;
import std.io;
import std.thread;
import std.thread.tasks;

fn look(n: *u32) void { io.println($"{n.*}"); }
fn work(n: u32) void { io.println($"{n}"); }

pub fn main() !void {
    const a = heap.gpa();
    var all = List(thread.Thread(void)).init(a);
    defer all.deinit();
    const base: u32 = 7;
    for i in [0 as u32..4) {
        all.push(try thread.spawn(a, .{}, || => work(i))); // #error(S119): this lambda runs after 'spawn' returns and looks at 'i' itself, which the next turn of the loop has changed by then: hand it over as an argument, '|i: u32| => …, .{i}'
        all.push(try thread.spawn(a, .{}, |n: u32| => work(n), .{i})); // 当参数交过去：各有各的一份
        all.push(try thread.spawn(a, .{}, || => work(base))); // 循环外面的：循环完了它还在
    }
    var kept: [4]u32 = .{ 0, 1, 2, 3 };
    for i in [0 as u32..4) {
        var own = i * 2;
        own += 1;
        all.push(try thread.spawn(a, .{}, look, .{&own})); // #error(S119): '&own' points at a variable of this turn of the loop
        all.push(try thread.spawn(a, .{}, look, .{&kept[i]})); // 循环外面的
    }
    for *t in all.items { t.join(); }
    for i in [0 as u32..2) { // 这一轮里自己等完
        var t = try thread.spawn(a, .{}, || => work(i));
        t.join();
    }
    for i in [0 as u32..2) { // 放进变量也没等：放手了、交到外面去了
        var own = i;
        own += 1;
        var t = try thread.spawn(a, .{}, look, .{&own}); // #error(S119): '&own' points at a variable of this turn of the loop
        t.detach();
        const u = try thread.spawn(a, .{}, || => work(own)); // #error(S119): this lambda runs after 'spawn' returns and looks at 'own' itself
        all.push(u);
    }
    const pool = try tasks.Pool.init(a, .{});
    defer pool.deinit();
    try tasks.group(pool, |g| => {
        for k in [0 as u32..3) {
            const twice = k * 2;
            _ = try g.spawn(|| => work(twice)); // #error(S119): this lambda runs after 'spawn' returns and looks at 'twice' itself
            try tasks.group(pool, |own| => { // 组是这一轮的：出去以前等完
                _ = try own.spawn(|| => work(twice));
            });
        }
    });
    for k in [0 as u32..2) {
        try tasks.group(pool, |own| => {
            for q in [0 as u32..2) { _ = try own.spawn(|n: u32| => work(n + k), .{q}); } // k 是外面那层的：组等完了才下一轮
        });
    }
}
