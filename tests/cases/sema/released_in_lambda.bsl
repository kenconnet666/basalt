// 在 lambda 里放的、交出去的也算放了（2027-01-02：明明写着 l.close(fs)，还说“从来没关”）；什么时候跑说不准，出错的路上漏没漏不猜
import std.core.mem;
import std.heap;
import std.io;

const Box = struct {
    p: []u8,

    fn deinit(self: *Box, a: mem.Allocator) void { mem.free(a, self.p); }
};

fn later(f: Fn() void, n: u32 = 1) !void {
    if (n > 9) return error.too_many;
    f();
}

fn serve(l: io.TcpListener) void { l.close(io.blocking()); }

pub fn main() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    const l = try io.TcpListener.listen(fs, .localhost(0));
    try later(|| => l.close(fs));
    var b = Box{ .p = mem.alloc(a, u8, 4) };
    try later(|| => b.deinit(a));
    const given = try io.TcpListener.listen(fs, .localhost(0));
    try later(|| => serve(given));
    const kept = try io.TcpListener.listen(fs, .localhost(0)); // #error(S106): 'kept' is opened here and never closed
    try later(|| => { _ = kept.port() catch 0; });
    var c = Box{ .p = mem.alloc(a, u8, 4) }; // #error(S106): 'c' has a 'deinit' but is never released
    try later(|| => { c.p[0] = 1; });
}
