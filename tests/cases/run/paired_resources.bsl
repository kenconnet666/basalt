// 逐次阻止下一次分配。检查任务池初始化中途失败和正常退出都释放全部分配。
// #output: resources ok
import std.io;
import std.core.mem;
import std.thread.tasks;

const Budget = struct {
    available: u32,
    outstanding: u32 = 0,

    pub fn alloc(self: *Budget, size: usize, align: usize) ?[*]u8 {
        if (self.available == 0) {
            return null;
        }
        self.available -= 1;
        const p = mem.c_allocator().alloc(size, align) orelse return null;
        self.outstanding += 1;
        return p;
    }

    pub fn resize(self: *Budget, p: [*]u8, old: usize, new: usize, align: usize) bool {
        _ = self;
        return mem.c_allocator().resize(p, old, new, align);
    }

    pub fn free(self: *Budget, p: [*]u8, size: usize, align: usize) void {
        self.outstanding -= 1;
        mem.c_allocator().free(p, size, align);
    }
};

fn allocations() anyerror!void {
    var reached_success = false;
    for n in [0..16) {
        var budget = Budget{ .available = n as u32 };
        if (tasks.Pool.init(&budget as mem.Allocator, .{ .threads = 2 })) |pool| {
            pool.deinit();
            reached_success = true;
        } else |err| {
            if (err != error.out_of_memory) {
                return err;
            }
        }
        if (budget.outstanding != 0) {
            return error.leak;
        }
        if (reached_success) {
            break;
        }
    }
    if (!reached_success) {
        return error.init;
    }
    var state = Budget{ .available = 0 };
    const a = &state as mem.Allocator;
    var count: u32 = 0;
    mem.with_buffer(a, u8, 8, |_| => { count += 1; }) catch {};
    if (count != 0) {
        return error.callback_on_failure;
    }
    state.available = 2;
    mem.with_buffer(a, u8, 8, |bytes| => {
        bytes[0] = 5;
        count += bytes[0];
        return;
    }) catch |err| return err;
    mem.with_arena(a, |tmp| => {
        const items = mem.alloc(tmp, u32, 2) catch return;
        items[0] = 3;
        count += items[0];
    });
    if (state.outstanding != 0 or count != 8) {
        return error.buffer;
    }
}

fn files(sim: *io.SimIo) anyerror!void {
    const fs = sim.io();
    var visits: u32 = 0;
    io.with_open(fs, "missing", .{}, |_| => { visits += 1; }) catch {};
    if (visits != 0) {
        return error.missing;
    }
    io.write_file(fs, "item", "abc") catch |err| return err;
    const failed = io.with_open(fs, "item", .{}, |_| => {
        visits += 1;
        return error.read_failed;
    });
    if (failed) |_| return error.expected else |err| {
        if (err != error.read_failed) {
            return err;
        }
    }
    io.with_open(fs, "item", .{}, |_| => {
        visits += 1;
        return;
    }) catch |err| return err;
    if (visits != 2 or sim.handles.count != 0) {
        return error.handle;
    }
}

pub fn main() anyerror!void {
    allocations() catch |err| return err;
    var sim = io.SimIo.init(mem.c_allocator(), .{});
    const result = sim.run(files, .{&sim});
    sim.deinit();
    result catch |err| return err;
    io.println("resources ok");
}
