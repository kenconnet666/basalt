// 打开的文件、连接没关（S106、S110）：给出它的调用会失败（try io.open(…)），类型的 close 标了 @releases
import std.core.collections.{List};
import std.core.mem;
import std.io;

fn size_of(fs: io.Io, path: []const u8) !u64 {
    const f = try fs.open(path, .{}); // #error(S106): 'f' is opened here and never closed: call 'f.close(…)' on every exit
    return f.len(fs);
}
fn first_byte(fs: io.Io, path: []const u8) !u8 {
    const f = try fs.open(path, .{});
    var b: [1]u8 = undefined;
    _ = try f.read(fs, &b); // #error(S110): when this fails, 'f' is left open: 'f.close(fs)' isn't reached; write 'defer f.close(fs);' right after
    f.close(fs);
    return b[0];
}
fn open_checked(fs: io.Io, path: []const u8) !io.File {
    const f = try fs.open(path, .{});
    if (try f.len(fs) == 0) return error.empty; // #error(S110): when this fails, 'f' is left open: it's opened above
    return f;
}
fn listen(fs: io.Io) !u16 {
    const l = try io.TcpListener.listen(fs, io.Address.localhost(0)); // #error(S106): 'l' is opened here and never closed
    return l.port();
}
fn or_give_up(fs: io.Io, path: []const u8) u64 {
    const f = fs.open(path, .{}) catch return 0; // #error(S106): 'f' is opened here and never closed
    return f.len(fs) catch 0;
}

// 下面的都没事
fn closed(fs: io.Io, path: []const u8) !u64 {
    const f = try fs.open(path, .{});
    defer f.close(fs);
    return f.len(fs);
}
fn standard() !void { // 借来看看的，不归这里关
    const in = io.stdin();
    var b: [1]u8 = undefined;
    _ = try in.read(&b);
}
const Log = struct { file: io.File, pub fn close(self: *Self, fs: io.Io) void { self.file.close(fs); } };
fn kept(fs: io.Io, path: []const u8) !Log {
    const f = try fs.open(path, .{});
    return .{ .file = f };
}
fn of_field(log: *const Log, fs: io.Io) !u64 {
    const f = log.file;
    return f.len(fs);
}
fn raw(fs: io.Io, path: []const u8) i64 { // 拿出系统的句柄交给别人管（C 的接口）
    const f = fs.open(path, .{}) catch return -1;
    return f.handle;
}
fn checked(fs: io.Io, path: []const u8) !io.File {
    const f = try fs.open(path, .{});
    errdefer f.close(fs);
    if (try f.len(fs) == 0) return error.empty;
    return f;
}
fn early(fs: io.Io, path: []const u8) !u64 { // 不出错的 return 也一样
    const f = try fs.open(path, .{});
    const n = f.len(fs) catch 0;
    if (n == 0) return 0; // #error(S110): on this way out, 'f' is left open: 'f.close(fs)' isn't reached
    f.close(fs);
    return n;
}
fn rows_out(a: mem.Allocator, n: u32) ![]u32 { // 里面那段交出去了，不说
    var xs = List(u32).init(a);
    xs.push(n);
    if (n == 9) { xs.deinit(); return error.nine; }
    const all = xs.items;
    if (n == 0) return error.zero;
    return all;
}
fn maybe(a: mem.Allocator, n: u32) ?List(u32) {
    var xs = List(u32).init(a);
    xs.push(n);
    if (n == 0) return null; // #error(S110): on this way out, 'xs' is left behind: call 'xs.deinit(…)' before this 'return'
    return xs;
}
pub fn main() void {
    if (maybe(mem.c_allocator(), 1)) |xs| { var own = xs; own.deinit(); }
    _ = rows_out(mem.c_allocator(), 1) catch &.{};
    _ = .{ early, raw };
    _ = .{ size_of, first_byte, open_checked, listen, or_give_up, closed, standard, kept, of_field, checked };
}
