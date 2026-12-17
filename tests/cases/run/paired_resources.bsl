// 配对的资源：任务池、临时缓冲、arena、打开的文件用完都放掉（分配失败直接停，不在这里测；用户 2026-12-17 定）。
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
        const p = mem.c_allocator().alloc(size, align);
        if (p == null) return null;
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

fn allocations() !void {
    var budget = Budget{ .available = 64 };
    var pool = try tasks.Pool.init(&budget as mem.Allocator, .{ .threads = 2 });
    pool.deinit();
    if (budget.outstanding != 0) {
        return error.leak;
    }
    var state = Budget{ .available = 2 };
    const a = &state as mem.Allocator;
    var count: u32 = 0;
    mem.with_buffer(a, u8, 8, |bytes| => {
        bytes[0] = 5;
        count += bytes[0];
        return;
    });
    mem.with_arena(a, |tmp| => {
        const items = mem.alloc(tmp, u32, 2);
        items[0] = 3;
        count += items[0];
    });
    if (state.outstanding != 0 or count != 8) {
        return error.buffer;
    }
}

fn files(sim: *io.SimIo) !void {
    const fs = sim.io();
    var visits: u32 = 0;
    io.with_open(fs, "missing", .{}, |_| => { visits += 1; }) catch {};
    if (visits != 0) {
        return error.missing;
    }
    try io.write_file(fs, "item", "abc");
    const failed = io.with_open(fs, "item", .{}, |_| => {
        visits += 1;
        return error.read_failed;
    });
    if (failed) |_| return error.expected else |err| {
        if (err != error.read_failed) {
            return err;
        }
    }
    try io.with_open(fs, "item", .{}, |_| => {
        visits += 1;
        return;
    });
    if (visits != 2 or sim.handles.count != 0) {
        return error.handle;
    }
}

pub fn main() !void {
    try allocations();
    var sim = io.SimIo.init(mem.c_allocator(), .{});
    const result = sim.run(files, .{&sim});
    sim.deinit();
    try result;
    io.println("resources ok");
}
