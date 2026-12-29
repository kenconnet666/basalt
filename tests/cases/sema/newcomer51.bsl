// 2026-12-29 写模拟的网络、Raft 时撞到的
import std.core.mem;
import std.core.time.{Duration, Instant};
import std.io;

const Job = struct {
    path: []u8 = "", // #error(S002): an empty slice that can be written is '&.{}'
    until: Instant = .{ .ns = 0 },
};

fn load(fs: io.Io, n: u32) !u32 {
    try fs.sleep(.from_ms(1));
    return if (n == 0) error.empty else n;
}

pub fn main() !void {
    const fs = io.blocking();
    var j = Job{};
    j.until = Instant.now() + .from_us(500);
    if (!j.until.is_past() and j.until.left() > .from_secs(1)) return;
    const n: u32 = try io.with_timeout(fs, mem.c_allocator(), .from_secs(5), load, .{ fs, 3 }); // 函数的结果照给
    io.println($"{n}");
}
