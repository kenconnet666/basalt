//*
裸的 wasm 上代替 C 运行时的：目标是 wasm64-none 时编译器总把这个文件读进来（selfhost/front/load/runtime.bsl 的 bare_runtime），不用 import。
入口 _start（链接时 --entry=_start）调编译器生成的 bs_main、带它的退出码经宿主退出；生成的代码要调的 panic 和错误报告经宿主打到标准错误
（消息的写法同宿主的 std.diag.runtime、std.cortex_m 的 rt.bsl）。
*//

import std.core.c;
import .host;

extern fn bs_main() i32; // 编译器生成：调用户的 main，返回退出码（main 返回错误时先经 bs_report_error 打出来）

@export("_start")
fn start() void {
    host.exit(bs_main());
}

// ---------------------------------------------------------------- 生成的代码要调的

fn eprint_dec(n0: usize) void {
    var buf: [20]u8 = undefined;
    var at: usize = buf.len;
    var n = n0;
    while (true) {
        at -= 1;
        buf[at] = '0' + #trunc(u8, n % 10);
        n /= 10;
        if (n == 0) break;
    }
    host.eprint(buf[at..]);
}

// panic 的后半：位置、退出（同宿主上 panic 的退出码 101）
fn panic_at(file: [*:0]const u8, line: i32) noreturn {
    host.eprint("\n    at ");
    host.eprint(c.span(file));
    host.eprint(":");
    eprint_dec(#bit_cast(u32, line));
    host.eprint("\n");
    host.exit(101);
}

export fn bs_panic(msg: [*:0]const u8, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: ");
    host.eprint(c.span(msg));
    panic_at(file, line);
}

export fn bs_panic_bytes(ptr: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: ");
    host.eprint(ptr[0..len]);
    panic_at(file, line);
}

export fn bs_panic_unwrap(name: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: '.!' got error.");
    host.eprint(name[0..len]);
    panic_at(file, line);
}

export fn bs_panic_index(i: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: index ");
    eprint_dec(i);
    host.eprint(" is out of bounds for length ");
    eprint_dec(len);
    panic_at(file, line);
}

export fn bs_panic_from_end(n: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: index ^");
    eprint_dec(n);
    host.eprint(" is out of bounds for length ");
    eprint_dec(len);
    panic_at(file, line);
}

export fn bs_panic_slice(lo: usize, hi: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: slice [");
    eprint_dec(lo);
    host.eprint("..");
    eprint_dec(hi);
    host.eprint("] is out of bounds for length ");
    eprint_dec(len);
    panic_at(file, line);
}

export fn bs_panic_same_len(a: usize, b: usize, file: [*:0]const u8, line: i32) noreturn {
    host.eprint("panic: the sequences of the loop have different lengths (");
    eprint_dec(a);
    host.eprint(" and ");
    eprint_dec(b);
    host.eprint(")");
    panic_at(file, line);
}

// main 返回了错误：打出错误名，退出码 1（错误返回追踪在裸的 wasm 上先不记，见 bs_err_trace）
export fn bs_report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    host.eprint("error.");
    if (names != null) host.eprint(c.span(names[e])) else eprint_dec(e);
    host.eprint("\n");
    return 1;
}

// debug 档每次交出错误时记一笔（宿主上是错误返回追踪的环形缓冲）；裸的 wasm 上先不记
export fn bs_err_trace(begin: bool, file: [*:0]const u8, line: i32, func: [*:0]const u8) void {
    _ = begin;
    _ = file;
    _ = line;
    _ = func;
}

export fn bs_error_about(text: [*]const u8, n: usize) void {
    _ = text;
    _ = n;
}

export fn bs_error_said(out: [*]u8, room: usize) usize {
    _ = out;
    _ = room;
    return 0;
}

// 错误跨线程时的来路（std/thread/trail.bsl）：没有记，就没有要带的
export fn bs_trail_size() usize { return 0; }

export fn bs_trail_pack(out: *anyopaque) void { _ = out; }

export fn bs_trail_adopt(from: *const anyopaque) void { _ = from; }

// 跑清理前后叫的（见 std.diag.runtime.trace）：没有记，就没有要留的
export fn bs_trace_hold() u64 { return 0; }

export fn bs_trace_release(was: u64) void { _ = was; }

// 哈希的种子：宿主上是每个进程随机的（std.sys.startup）；网页里一次载入一份、没有别人塞键，固定的就行，遍历的先后每次一样
@export("bs_hash_seed")
var hash_seed: u64 = 0x2d358dccaa6c78a5;

// ---------------------------------------------------------------- std.io 的标准输出、标准错误

const Sink = *fn (?*anyopaque, i32, [*]const u8, usize) void;
var sink: ?Sink = null;
var sink_ctx: ?*anyopaque = null;

fn put(fd: i32, ptr: [*]const u8, len: usize) void {
    if (sink) |f| f(sink_ctx, fd, ptr, len)
    else if (fd == 2) host.eprint(ptr[0..len])
    else host.print(ptr[0..len]);
}

export fn bs_write_stdout(ptr: [*]const u8, len: usize) void { put(1, ptr, len); }

export fn bs_write_stderr(ptr: [*]const u8, len: usize) void { put(2, ptr, len); }

export fn bs_flush_stdout() void {}

// 一行攒成一次写：这里只有一个线程，不会有别人插进来
export fn bs_line_begin() void {}

export fn bs_line_end() void {}

export fn bs_set_output_sink(to: ?Sink, ctx: ?*anyopaque) void {
    sink = to;
    sink_ctx = ctx;
}

// panic 之前先叫一声（还原终端用的）：没有终端
export fn bs_before_report(f: ?*fn () void) void { _ = f; }
