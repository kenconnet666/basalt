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
fn run(entry: Resume) !void {
    @align(16) var slot: Storage = undefined;
    // 初始化后先读帧，再让生成器第一次恢复。
    var g = init(&slot, entry, 41);
    // 逐次观察初始帧、三个挂起点和完成后的帧。
    const a = g.next();
    if (a == null) { g.deinit(); return error.empty; }
    const b = g.next();
    if (b == null) { g.deinit(); return error.empty; }
    const c = g.next();
    if (c == null) { g.deinit(); return error.empty; }
    if (g.next() != null) { g.deinit(); return error.extra; };
    io.println($"series {a} {b} {c}");
    g.deinit();
    if (slot.destroy != null or slot.guard != 123456789) return error.corrupt;
    for limit in [0..4) {
        var early = init(&slot, entry, 0xffffffffffffffff);
        const expected = [_]u64{ 0, 10, 20 };
        for i in [0..limit) {
            const value = early.next();
            if (value == null) { early.deinit(); return error.empty; }
            if (value != expected[i]) { early.deinit(); return error.value; };
        }
        early.deinit();
        if (slot.destroy != null or slot.resume != null or slot.guard != 123456789) return error.corrupt;
    }
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try io.process.args(a);
    var lib = sys.Library.open(args.list[1]) catch |err| { args.deinit(a); return err; };
    const result: !void = if (lib.symbol(Resume, "sequence.series")) |entry| run(entry) else error.no_symbol;
    lib.deinit();
    args.deinit(a);
    return result;
}
