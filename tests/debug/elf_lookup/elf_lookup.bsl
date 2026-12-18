// 直接测自研入口。只有压缩调试段用运行时接口核对源码行。
import std.io;
import std.sys;
import std.core.mem;

const Frame = struct { func: [256]u8, file: [512]u8, line: i32 };
extern fn bs_sym_lookup_frames(pc: usize, out: [*]Frame, max: u32) u32;
extern fn bs_symbolize_frames(pc: *const anyopaque, out: [*]Frame, max: u32) u32;

@inline(.never)
fn marker() u64 {
    return 47;
}

fn check(pc: usize, name: []const u8, source: []const u8) void {
    var buf: [2]Frame = undefined;
    buf[1].line = -1;
    if (bs_sym_lookup_frames(pc, &buf, 1) != 1 or buf[1].line != -1) #panic("missing frame");
    const frame = &buf[0];
    if (!frame.func[0..].starts_with(name) or frame.func[name.len] != 0) #panic("wrong function");
    if (source.len == 0) {
        if (frame.line != 0 or frame.file[0] != 0) #panic("unexpected source");
    } else if (frame.line <= 0 or !frame.file[0..].contains(source)) #panic("missing source");
}

fn library(symbol: [:0]const u8, source: []const u8) void {
    var lib = sys.Library.open("./probe.so") catch unreachable;
    const f = lib.symbol(*fn () u64, symbol) ?? unreachable;
    if (f() != 47) unreachable;
    const pc = #int_from_ptr(f) + 1;
    check(pc, symbol, source);
    check(pc, symbol, source);
    lib.deinit();
    // 加载器已经卸下映像，查旧地址不能复用缓存。
    var buf: [1]Frame = undefined;
    if (bs_sym_lookup_frames(pc, &buf, 1) != 0) #panic("stale mapping");
}

pub fn main() void {
    var args = io.process.args(mem.c_allocator()) catch unreachable;
    const fp: *fn () u64 = marker;
    const pc = #int_from_ptr(fp) + 1;
    const mode: []const u8 = if (args.list.len > 1) args.list[1] else "full";
    if (mode == "compressed") {
        var frame: [1]Frame = undefined;
        if (bs_symbolize_frames(#ptr_from_int(*const anyopaque, pc), &frame, 1) != 1 or
            frame[0].line <= 0 or !frame[0].file[0..].contains("elf_lookup.bsl")) #panic("missing compressed source");
    } else {
        check(pc, "elf_lookup.elf_lookup.marker", if (mode == "full") "elf_lookup.bsl" else "");
    }
    const no_library_lines = mode == "bad-crc";
    args.deinit(mem.c_allocator());
    var buf: [1]Frame = undefined;
    if (bs_sym_lookup_frames(0, &buf, 1) != 0 or bs_sym_lookup_frames(#int_from_ptr(&buf), &buf, 1) != 0) unreachable;
    library("first_probe", if (no_library_lines) "" else "first.c");
    io.blocking().rename("replacement.so", "probe.so") catch unreachable;
    library("second_probe", "");
    io.println("ELF symbols ok");
}
