// 只提供符合 CoroHeader 协议的存储，恢复和销毁均由标准库调用动态库里的自研函数。
import std.core.co;
import std.core.mem;
import std.sys;
import std.io;

const Resume = *fn (*anyopaque, u32) void;
const Storage = struct {
    resume: ?Resume,
    destroy: ?Resume,
    state: u32 = 0,
    waiter_at: u32 = 0,
    result: u64 = 0,
    seed: u64,
    current: u64 = 0,
    twice: u64 = 0,
    guard: u64 = 123456789,
};

fn init(slot: *Storage, entry: Resume, seed: u64) co.Gen(u64) {
    slot.* = .{ .resume = entry, .destroy = entry, .seed };
    return .{ .handle = slot };
}

@inline(.never)
fn run(entry: Resume) anyerror!void {
    @align(16) var slot: Storage = undefined;
    {
        var g = init(&slot, entry, 41);
        // 逐次观察初始帧、三个挂起点和完成后的帧。
        const a = g.next() orelse { g.deinit(); return error.empty; };
        const b = g.next() orelse { g.deinit(); return error.empty; };
        const c = g.next() orelse { g.deinit(); return error.empty; };
        if (g.next() != null) { g.deinit(); return error.extra; };
        io.println($"series {a} {b} {c}");
        g.deinit();
    }
    if (slot.destroy != null or slot.guard != 123456789) return error.corrupt;
    for (0..4) |limit| {
        {
            var early = init(&slot, entry, 0xffffffffffffffff);
            const expected = [_]u64{ 0, 10, 20 };
            for (0..limit) |i| {
                const value = early.next() orelse { early.deinit(); return error.empty; };
                if (value != expected[i]) { early.deinit(); return error.value; };
            }
            early.deinit();
        }
        if (slot.destroy != null or slot.resume != null or slot.guard != 123456789) return error.corrupt;
    }
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    var lib = sys.Library.open(args.list[1]) catch |err| { args.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
    const entry = lib.symbol(Resume, "sequence.series") orelse break :finish error.no_symbol;
    run(entry) catch |err| break :finish err;
        break :finish null;
    };
    lib.deinit();
    args.deinit(a);
    if (failed_with) |failure| return failure;
}
