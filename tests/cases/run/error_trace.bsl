// 核对运行时 ABI 和编译器插入的追踪，确保跨线程、环回和长路径不丢字节。
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// #release
// #output: trace ok
import std.core.mem;
import std.io;
import std.thread;

extern fn bs_err_trace(begin: bool, file: [*:0]const u8, line: i32, func: [*:0]const u8) void;
extern fn bs_report_error(e: u16, names: ?[*]const [*:0]const u8) i32;

var buf: [8192]u8 = undefined;
var used: usize = 0;
var reenter = false;

fn sink(ctx: ?*anyopaque, fd: i32, data: [*]const u8, len: usize) void {
    _ = ctx;
    if (reenter) {
        reenter = false;
        bs_err_trace(true, "nested.bsl", 7, "sink");
        _ = bs_report_error(13, null);
    }
    if (fd != 2 or len > buf.len - used) unreachable;
    mem.copy(buf[used .. used + len], data[0..len]);
    used += len;
}

fn worker() void {
    bs_err_trace(false, "worker.bsl", 17, "worker");
    _ = bs_report_error(42, null);
}

@inline(.never)
fn read_item(mode: u32) !?bool {
    if (mode == 0) return null;
    if (mode == 1) return true;
    return error.missing;
}

@inline(.never)
fn forward_item(mode: u32) !?bool {
    const result = try read_item(mode);
    return result;
}

pub fn main() !void {
    const names = [_][*:0]const u8{ "", "missing" };
    io.redirect_output(sink, null);
    bs_err_trace(true, "outer.bsl", 3, "outer");
    var t = try thread.spawn(mem.c_allocator(), .{}, worker);
    t.join();
    const code = bs_report_error(1, &names);
    io.redirect_output(null, null);
    if (code != 1 or buf[0..used] != "error #42\n  worker.bsl:17  worker\nerror.missing\n  outer.bsl:3  outer\n") #panic("trace isolation");

    used = 0;
    io.redirect_output(sink, null);
    for i in [0..37) { bs_err_trace(i == 0, "x", i as i32, "f"); }
    _ = bs_report_error(65535, null);
    io.redirect_output(null, null);
    if (!buf[0..used].starts_with("error #65535\n  … (5 earlier)\n  x:5  f\n  x:6  f\n") or !buf[0..used].ends_with("  x:36  f\n")) #panic("trace ring");

    var path: [3073]u8 = undefined;
    mem.set(path[0..3072], 'x');
    path[3072] = 0;
    used = 0;
    io.redirect_output(sink, null);
    bs_err_trace(true, &path as [*]u8 as [*:0]u8, 2147483647, "end");
    _ = bs_report_error(1, &names);
    io.redirect_output(null, null);
    const prefix = "error.missing\n  ";
    if (buf[prefix.len .. prefix.len + 3072] != path[0..3072] or !buf[0..used].ends_with(":2147483647  end\n")) #panic("trace path");
    used = 0;
    reenter = true;
    io.redirect_output(sink, null);
    bs_err_trace(true, "one.bsl", 1, "first");
    bs_err_trace(false, "two.bsl", 2, "second");
    _ = bs_report_error(1, &names);
    io.redirect_output(null, null);
    if (reenter or buf[0..used] != "error.missing\n  one.bsl:1  first\n  two.bsl:2  second\n") #panic("recursive error sink");
    used = 0;
    io.redirect_output(sink, null);
    bs_err_trace(true, "previous.bsl", 1, "previous");
    if (forward_item(2)) |_| #panic("missing error") else |_| { _ = bs_report_error(1, &names); }
    const none = forward_item(0) catch #panic("unexpected error");
    const one = forward_item(1) catch #panic("unexpected error");
    if (none != null or one == null) #panic("unexpected value");
    io.redirect_output(null, null);
    const log = buf[0..used];
    // debug 和 release 档一样都有来路
    const origin = log.index_of("  read_item\n");
    if (origin == null) #panic("missing origin");
    const caller = log.index_of("  forward_item\n");
    if (caller == null) #panic("missing caller");
    if (caller <= origin or log.index_of("previous.bsl") != null) #panic("wrong trace");
    used = 0;
    io.redirect_output(sink, null);
    _ = bs_report_error(1, &names); // 处理完了：来路不留着
    io.redirect_output(null, null);
    if (buf[0..used] != "error.missing\n") #panic("trace kept after it was handled");
    io.println("trace ok");
}
