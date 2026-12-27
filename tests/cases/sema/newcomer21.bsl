// 最短路、目录大小、命令行、多线程数词、泛型的树：第一次写时撞到的——优先队列的比较函数、少写了分配器和选项、要类型的地方写了值、
// 可空的指针直接 .*、切片当成迭代器、数没有 compare
import std.core.collections.{PriorityQueue};
import std.core.mem;
import std.heap;
import std.http;
import std.io;
import std.thread;

const Item = struct {
    node: usize,
    dist: u32,

    fn less(a: Item, b: Item) bool {
        return a.dist < b.dist;
    }
};

const Node = struct { value: i32, next: ?*Node = null };

fn work(n: u32) void {
    _ = n;
}

fn Least(T: type) type {
    return struct {
        less: *fn (*const T, *const T) bool,

        pub fn init(less: *fn (*const T, *const T) bool = |a, b| => a.* < b.*) Self { // #error(S012): 'operator<'
            return .{ .less };
        }
    };
}

pub fn main() !void {
    const a = heap.gpa();
    _ = PriorityQueue(Item, Item.less).init(); // #error(S010): 'PriorityQueue' takes 1 parameter (T), got 2
    var q = PriorityQueue(Item).init(Item.less); // #error(S002): its parameters are to be (*const Item, *const Item)
    defer q.deinit(a);
    var t = try thread.spawn(work, .{3}); // #error(S010): 'opts' can be '.{}': '(a, .{}, work, …)'
    t.join();
    const n = mem.create(a, Node{ .value = 1 }); // #error(S018): 'create' takes just the type and leaves it unfilled; one that holds this value is 'mem.new(a, Node{ … })'
    var head: ?*Node = null;
    head.* = .{ .value = 2 }; // #error(S002): which may be null: write 'head.!.*'
    var files = try io.walk(io.blocking(), a, ".");
    while (files.next()) |f| _ = f; // #error(S012): it's a slice, all of it is already there
    files.deinit(); // #error(S012): 'mem.free(a, xs)'
    const x: u32 = 1;
    _ = x.compare(2); // #error(S012): numbers are compared with '<' and '=='
    _ = Least(u32).init();
    _ = Least(Item).init(|p, r| => p.dist < r.dist);
    _ = Least(Item).init();
    _ = n;
    _ = http.Server.listen(a, 80); // #error(S012): it's a function of its module, 'http.serve(…)'
    _ = try thread.spawn_many(a, 4, work); // #error(S012): 'const pool = try tasks.Pool.init(a, .{});'
    _ = given(work, .{ 3, 4 }); // #error(S010): work takes 1 argument, this tuple has 2
    var ready = thread.Event{}; // #error(S012): 'import std.thread.sync;', then 'sync.Event'
    seen(|| => { ready.set(); }); // 类型已经错了的变量：闭包里用到不再报，也不能崩
}

fn seen(f: Fn() void) void {
    f();
}

fn given(f: $F, @like(F) args: $A) void {
    #call(f, args);
}
