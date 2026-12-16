// 通用分配器的页（std.md 第 5 节）：全放回以后页还给区（只留最近分配用的那页），留着提交的不超过 4 MB；
// 线程退出时还有块在外面的页放弃，别的线程放回这些块（挂在 thread_free 上），再有线程要这一档时收养
// #output: pages back true
// #output: cached at most 64 true
// #output: abandoned 4
// #output: adopted 4
// #output: empty pages released true
// #output: a full abandoned page is passed over true
import std.io;
import std.core.mem;
import std.heap;
import std.thread;

var shared: [100][]u8 = undefined;

fn fill(a: mem.Allocator) anyerror!void {
    for (&shared) |*p| p.* = mem.alloc(a, u8, 2000) catch |err| return err; // 2048 那档：一页 31 块，100 块占 4 页
}

fn use_class(a: mem.Allocator) anyerror!void {
    var mine: [124][]u8 = undefined;
    for (&mine) |*p| p.* = mem.alloc(a, u8, 2000) catch |err| return err; // 4 页 × 31 块：先把没主的 4 页都收养了
    io.println($"adopted {before_adopt - heap.gpa_stats().pages_abandoned}");
    for (mine) |p| mem.free(a, p);
}

var before_adopt: usize = 0;

// 放弃的页是满的（块都还在外面）：别的线程要这一档时收养了也拿不到块，要接着要新页（以前当成了没内存）
var full: [31][]u8 = undefined;

fn fill_page(a: mem.Allocator) anyerror!void {
    for (&full) |*p| p.* = mem.alloc(a, u8, 2000) catch |err| return err; // 2048 那档一页正好 31 块
}

fn alloc_one(a: mem.Allocator) anyerror!void {
    const p = mem.alloc(a, u8, 2000) catch |err| return err;
    io.println("a full abandoned page is passed over true");
    mem.free(a, p);
}

pub fn main() anyerror!void {
    const a = heap.gpa();
    const base = heap.gpa_stats().pages_used;
    const big = mem.alloc(a, []u8, 4000) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        for (big) |*p| p.* = mem.alloc(a, u8, 1000) catch |err| break :finish err; // 1024 那档：一页 63 块，约 64 页
        const peak = heap.gpa_stats().pages_used;
        for (big) |p| mem.free(a, p);
        const after = heap.gpa_stats();
        io.println($"pages back {peak - base >= 60 and after.pages_used <= base + 2}");
        io.println($"cached at most 64 {after.pages_cached <= 64}");

        const ab0 = heap.gpa_stats().pages_abandoned;
        var t1 = thread.spawn(a, .{}, fill, .{a}) catch |err| break :finish err;
        t1.join() catch |err| break :finish err;
        before_adopt = heap.gpa_stats().pages_abandoned;
        io.println($"abandoned {before_adopt - ab0}");
        for (shared) |p| mem.free(a, p); // 放回没主的页：挂在它们的 thread_free 上
        var t2 = thread.spawn(a, .{}, use_class, .{a}) catch |err| break :finish err;
        t2.join() catch |err| break :finish err;
        const end = heap.gpa_stats();
        io.println($"empty pages released {end.pages_abandoned == ab0}");

        var t3 = thread.spawn(a, .{}, fill_page, .{a}) catch |err| break :finish err;
        t3.join() catch |err| break :finish err;
        var t4 = thread.spawn(a, .{}, alloc_one, .{a}) catch |err| break :finish err;
        t4.join() catch |err| break :finish err;
        for (full) |p| mem.free(a, p);
        break :finish null;
    };
    mem.free(a, big);
    if (failed_with) |failure| return failure;
}
