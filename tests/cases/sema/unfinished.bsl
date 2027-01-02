// 写进去的没推出去就离开了（S133）：带缓冲的写过以后没 flush，最后那截就丢了
import std.core.fmt;
import std.core.mem;
import std.io;

fn forgot(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    for i in [0 as u32 .. 100) { try out.print($"{i}\n"); }
} // #error(S133): 'out' isn't flushed when this returns: the last part of what's written into it is still in its buffer, and is lost
fn one_way(f: io.File, fs: io.Io, n: u32) !u32 {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    try out.print($"{n}\n");
    if (n == 0) return 0; // #error(S133): 'out' isn't flushed when this returns
    try out.write("more");
    try out.flush();
    return n;
}
fn again(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    try out.write("head");
    try out.flush();
    try out.write("tail");
} // #error(S133): 'out' isn't flushed when this returns
fn fill(w: io.Writer, n: u32) !void { for i in [0..n) { try w.print($"{i} "); } }
fn through(f: io.File, fs: io.Io) !void { // 交给别的函数写的、另起名字写的，一样算
    var room: [64]u8 = undefined;
    var out = io.BufferedWriter.init(io.stdout(), &room);
    try fill(out.writer(), 9);
    _ = .{ f, fs };
} // #error(S133): 'out' isn't flushed when this returns
fn renamed(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var other = f.writer(fs, &room);
    const w = other.writer();
    try w.write("x");
} // #error(S133): 'other' isn't flushed when this returns
fn careless(f: io.File, fs: io.Io) void { // 写不成也不管的
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room); // #error(S133): 'out' isn't flushed at the end of its block
    out.print($"{room.len}") catch {};
}
const Lines = struct { // 自己写的类型，标上收尾的那个方法
    to: io.Writer,
    held: [64]u8 = undefined,
    len: usize = 0,
    pub fn add(self: *Self, s: []const u8) void { mem.copy(self.held[self.len..], s); self.len += s.len; }
    @finishes
    pub fn finish(self: *Self) !void { try self.to.write(self.held[0..self.len]); self.len = 0; }
};
fn own_type() void {
    var held = Lines{ .to = io.stdout() }; // #error(S133): 'held' isn't finished at the end of its block: what it has written isn't complete
    held.add("x");
}

// 下面的都没事
fn tell(w: *io.BufferedWriter, what: fmt.Interp) !void {
    try w.print(what);
    try w.write("\r\n");
    try w.flush();
}
fn said(n: u32) bool { // 收插值的函数贴在这里：没写成的那条路和写成、推完的后面汇到一起
    var room: [64]u8 = undefined;
    var w = io.BufferedWriter.init(io.stdout(), &room);
    tell(&w, $"{n}") catch |e| { io.println($"{e}"); return false; };
    return true;
}
fn flushed(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    for i in [0 as u32 .. 100) { try out.print($"{i}\n"); }
    try out.flush();
}
fn no_buffer(f: io.File, fs: io.Io) !void { // 没给缓冲：写一段出去一段
    var out = f.writer(fs);
    try out.print($"x");
}
fn by_defer(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    defer out.flush() catch {};
    try out.write("x");
}
fn nothing_yet(f: io.File, fs: io.Io, n: u32) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    const w = out.writer();
    if (n == 0) return;
    try fill(w, n);
    try w.flush();
}
fn fill_and_push(w: io.Writer) !void { try fill(w, 3); try w.flush(); }
fn pushed_there(f: io.File, fs: io.Io) !void {
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    try fill_and_push(out.writer());
}
const Both = struct { a: io.Writer, pub fn close(self: *Self) !void { try self.a.flush(); } };
fn stored(f: io.File, fs: io.Io) !void { // 存到别处去了：谁推的看不出来
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    var b = Both{ .a = out.writer() };
    try out.write("x");
    try b.close();
}
fn on_error(f: io.File, fs: io.Io, n: u32) !void { // 出错走掉的本来就没写成
    var room: [64]u8 = undefined;
    var out = f.writer(fs, &room);
    try out.write("x");
    if (n == 0) return error.zero;
    try out.flush();
}

pub fn main() !void {
    const fs = io.blocking();
    const f = try fs.open("x", .{});
    defer f.close(fs);
    try forgot(f, fs); _ = try one_way(f, fs, 1); try again(f, fs); try through(f, fs); try renamed(f, fs); careless(f, fs); own_type(); _ = said(1);
    try flushed(f, fs); try by_defer(f, fs); try no_buffer(f, fs); try nothing_yet(f, fs, 1); try pushed_there(f, fs); try stored(f, fs); try on_error(f, fs, 1);
}
