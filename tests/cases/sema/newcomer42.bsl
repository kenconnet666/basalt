// 写一个静态网站生成器时自己撞上的（2026-12-28）：都给得出能直接换上的写法
import std.core.collections.{HashMap};
import std.core.mem;
import std.core.text.{String};
import std.heap;
import std.io;

const Conn = struct {
    stream: u32 = 0,
    fn respond_stream(self: *Conn, code: u16) u32 { return self.stream + code as u32; }
};

fn tables(rows: []const []const u8) void {
    for (i, row) in rows.iter().enumerate() { // #error(P001): the index comes from a second sequence, side by side with the items
        io.println($"{i} {row}");
    }
}

fn pairs(a: mem.Allocator, m: *HashMap([]const u8, []const u8)) void {
    for k, v in .{ .{ "title", "Home" }, .{ "date", "" } } { m.put(a, k, v); } // #error(S010): an item is taken apart with '.{ … }'
}

fn load(n: u32) !u32 { return if (n == 0) error.empty else n; }

fn said(e: anyerror) void { io.println($"{e}"); }

pub fn main() void {
    const a = heap.gpa();
    var m = HashMap([]const u8, []const u8){};
    defer m.deinit(a);
    pairs(a, &m);
    tables(&.{ "x", "y" });
    var out = String.init(a);
    defer out.deinit();
    if (!out.ends_with("-")) out.push('-'); // #error(S012): its text is 'out.str()', write 'out.str().ends_with(…)'
    var hits: u32 = 0;
    _ = #atomic_add(&hits, 1, .relaxed); // #error(S001): write '#atomic_rmw(&hits, .add, 1, .relaxed)'
    _ = #atomic_fetch_or(&hits, 2, .relaxed); // #error(S001): write '#atomic_rmw(&hits, .or_, 2, .relaxed)'
    var c = Conn{};
    _ = c.stream(200); // #error(S011): so it can't be called; the method is 'respond_stream'
    _ = load(0) catch |e| said(e); // 值不要：右边做一件事就行
    _ = c.respond_stream(200);
}
