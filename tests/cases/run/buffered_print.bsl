// 带缓冲的写：out.print 直接写插值字符串，flush 以后才出去；math.hypot、math.lerp
// #output: [] [n=7]
// #output: 5 15
import std.io;
import std.core.math;
import std.core.collections.{RawList};
import std.core.mem;

const Sink = struct {
    got: RawList(u8) = .{},
    pub fn write(self: *Sink, bytes: []const u8) !void { self.got.append_slice(mem.c_allocator(), bytes); }
};

pub fn main() !void {
    var sink = Sink{};
    defer sink.got.deinit(mem.c_allocator());
    var buf: [64]u8 = undefined;
    var out = io.BufferedWriter.init(&sink as io.Writer, &buf);
    try out.print($"n={3 + 4}");
    io.print($"[{sink.got.items}] ");
    try out.flush();
    io.println($"[{sink.got.items}]");
    io.println($"{math.hypot(3.0 as f64, 4.0)} {math.lerp(10.0 as f64, 20.0, 0.5)}");
}
