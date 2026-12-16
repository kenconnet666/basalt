// #release
// #output: diagnostics ok
// 用同一条调用指令的返回地址验证 panic 保留各帧、崩溃报告合并重复帧。
// 回调内再次查符号，写出帧时若仍持有符号锁，这里会死锁。
import builtin;
import std.core.mem;
import std.io;

extern fn bs_panic_header(msg: [*:0]const u8, file: [*:0]const u8, line: i32) void;
extern fn bs_crash_header(what: [*:0]const u8, test_name: ?[*:0]const u8) void;
extern fn bs_print_frames(pcs: [*]const usize, count: u32, expand_inline: bool) void;
extern fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32;
const FrameInfo = struct { func: [256]u8, file: [512]u8, line: i32 };
extern fn bs_symbolize(pc: *const anyopaque, out: *FrameInfo) void;
extern fn bs_symbolize_frames(pc: *const anyopaque, out: [*]FrameInfo, max: u32) u32;

var bytes: [8192]u8 = undefined;
var used: usize = 0;
var address: usize = 0;
var queried = false;

fn sink(context: ?*anyopaque, fd: i32, p: [*]const u8, n: usize) void {
    _ = context;
    if (fd != 2 or n > bytes.len - used) unreachable;
    if (n >= 3 and p[0..3] == "  #" and !queried) {
        queried = true;
        var info: FrameInfo = undefined;
        bs_symbolize(#ptr_from_int(*const anyopaque, address), &info);
        if (info.func[0] == 0) unreachable;
    }
    mem.copy(bytes[used .. used + n], p[0..n]);
    used += n;
}

@inline(.always)
fn inner() usize {
    var pc: [1]usize = undefined;
    if (bs_capture_stack(&pc, 1, 0) == 0) return 0;
    return pc[0];
}

@inline(.always)
fn middle() usize {
    return inner();
}

@inline(.never)
fn verify_inline() anyerror!void {
    const addr = middle();
    if (addr == 0) return error.no_frame;
    const pc = #ptr_from_int(*const anyopaque, addr);
    var frames = #zero([4]FrameInfo);
    for (0..4) |cap| {
        frames[cap].line = -1;
        const n = bs_symbolize_frames(pc, &frames, cap as u32);
        if (n > cap or frames[cap].line != -1 or (cap > 0 and n == 0)) return error.frame_limit;
        // Linux x64 的自研 DWARF 读取器能区分三层。平台后备只保证返回一层。
        if (builtin.os == .linux and builtin.arch == "x86_64" and builtin.libc == "glibc") {
            if (n != cap) return error.inline_count;
            const names = [_][]const u8{ ".inner", ".middle", ".verify_inline" };
            for (0..n) |i| {
                if (frames[i].line <= 0 or !frames[i].func[0..].contains(names[i])) return error.inline_order;
            }
        }
    }
}

@inline(.never)
fn verify() anyerror!void {
    var pcs: [3]usize = undefined;
    if (bs_capture_stack(&pcs, 1, 0) != 1) return error.no_frame;
    address = pcs[0];
    pcs[1] = address;
    pcs[2] = address;
    io.redirect_output(sink, null);
    const failed_with: ?anyerror = finish: {
        var path: [3073]u8 = undefined;
        mem.set(path[0..3072], 'x');
        path[3072] = 0;
        bs_panic_header("bad", &path as [*]u8 as [*:0]u8, -2147483648);
        const prefix = "panic: bad\n    at ";
        if (!bytes[0..used].starts_with(prefix) or bytes[prefix.len .. prefix.len + 3072] != path[0..3072] or bytes[prefix.len + 3072 .. used] != ":-2147483648\n") break :finish error.long_path;
        used = 0;
        bs_crash_header("failure", "示例");
        bs_crash_header("again", null);
        bs_print_frames(&pcs, 0, false);
        const expected = "crash: failure\n    in test \"示例\"\ncrash: again\nstack trace:\n";
        if (used != expected.len or !bytes[0..used].starts_with(expected)) break :finish error.header;
        used = 0;
        bs_print_frames(&pcs, 3, false);
        if (!queried or !bytes[0..used].starts_with("stack trace:\n  #0 ") or !bytes[0..used].ends_with("  … the same frame 2 more times\n")) break :finish error.repeated;
        used = 0;
        bs_print_frames(&pcs, 3, true);
        if (!bytes[0..used].contains("  #2 ") or bytes[0..used].contains("the same frame")) break :finish error.panic_frames;
        break :finish null;
    };
    io.redirect_output(null, null);
    if (failed_with) |failure_value| return failure_value;
}

pub fn main() anyerror!void {
    verify_inline() catch |err| return err;
    verify() catch |err| return err;
    io.println("diagnostics ok");
}
