// 两个实例交错恢复，地址各自独立。回调暂停时还要能从调用者帧读到它们。
import std.core.co;

@inline(.never)
fn bump(value: u32) u32 {
    return value + 10;
}

async fn pairs(seed: u32) co.Gen(u32) {
    var current = seed + 1;
    yield current;
    current = bump(current);
    yield current;
}

async fn child(x: u32) co.Task(u32) {
    return x + 1;
}

async fn parent(start: u32) co.Task(u32) {
    const before = start + 2;
    const received = await child(before);
    return before + received;
}

pub fn main() anyerror!void {
    var a = pairs(41);
    var b = pairs(100);
    const one = a.next() orelse { b.deinit(); a.deinit(); return error.empty; };
    const two = b.next() orelse { b.deinit(); a.deinit(); return error.empty; };
    const three = a.next() orelse { b.deinit(); a.deinit(); return error.empty; };
    const four = b.next() orelse { b.deinit(); a.deinit(); return error.empty; };
    if (one != 42 or two != 101 or three != 52 or four != 111) { b.deinit(); a.deinit(); return error.bad; };
    var task = parent(18);
    if (task.run() != 41) { b.deinit(); a.deinit(); return error.bad; };
    var g = records(.{ .count = 7, .values = .{ 10, 20, 30, 40 } });
    if ((g.next() orelse 0) != 20) { g.deinit(); b.deinit(); a.deinit(); return error.bad; };
    if ((g.next() orelse 0) != 27) { g.deinit(); b.deinit(); a.deinit(); return error.bad; };
    if (g.next() != null) { g.deinit(); b.deinit(); a.deinit(); return error.bad; };
    if (a.next() != null) { g.deinit(); b.deinit(); a.deinit(); return error.bad; };
    var pending = blocked(7);
    const failed_with: ?anyerror = finish: {
    #coro_resume(pending.handle);
    if (#coro_done(pending.handle)) break :finish error.early;
    #coro_resume(pending.handle);
    if (!#coro_done(pending.handle)) break :finish error.late;
    if (#coro_promise(pending.handle, co.TaskPromise(u32)).result != 32) break :finish error.bad;
        break :finish null;
    };
    pending.deinit();
    g.deinit();
    b.deinit();
    a.deinit();
    if (failed_with) |failure| return failure;
}

const Record = struct { count: u32, values: [4]u64 };

async fn records(base: Record) co.Gen(u64) {
    var current = base;
    yield current.values[1];
    current.values[1] += current.count;
    yield current.values[1];
}

const Pause = struct {
    value: u32,

    pub fn await_suspend(self: *Pause, h: *anyopaque) bool {
        _ = self;
        _ = h;
        return true;
    }

    pub fn await_resume(self: *Pause) u32 {
        return self.value;
    }
};

async fn blocked(seed: u32) co.Task(u32) {
    const before = seed + 5;
    const received = await Pause{ .value = 20 };
    return before + received;
}
