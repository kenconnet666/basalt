//*
插桩和剖析：覆盖率、PGO、消毒器的名字和参数、Tracy 的客户端、--time-trace。
*//

import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.collections.{List, RawList};
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.llvm.emit;
import basalt.platform.toolchain;

// --coverage 的设置：哪些模块插计数、文件表（下标是模块的，绝对路径、斜杠统一成 /：写映射和出报告用同一个）、profraw 的路径
pub const Coverage = struct {
    units: []const bool = &.{},
    files: [][*:0]const u8 = &.{},
    profraw: [*:0]const u8 = "",
};

pub fn coverage_setup(al: mem.Allocator, p: *const load.Program, out_dir: []const u8, suffix: []const u8) Coverage {
    const units = mem.alloc(al, bool, p.units.items.len);
    const files = mem.alloc(al, [*:0]const u8, p.units.items.len);
    for u, i in p.units.items, [0..) {
        units[i] = !u.is_c and !p.packages.items[u.package].external; // std 不是根包时也算 external
        files[i] = c.dupe_z(al, cov_path(al, u.path)).ptr;
    }
    const raw = cov_path(al, fmt.alloc_print(al, $"{out_dir}/coverage/{p.units.items[0].prefix}{suffix}.profraw"));
    io.blocking().make_path(io.path.parent(raw)) catch {};
    return .{ .units, .files, .profraw = c.dupe_z(al, raw).ptr };
}

pub fn cov_path(al: mem.Allocator, path: []const u8) []const u8 {
    if (is_absolute(path)) return io.path.normalize(al, path).!;
    return io.path.normalize(al, fmt.alloc_print(al, $"{process.cwd(al) catch "."}/{path}")).!;
}

// PGO 的两头：插计数的 profraw 写到哪、用的 .profdata（都是以 0 结尾的绝对路径；空的是没开）
pub const Pgo = struct { raw: [*:0]const u8 = "", data: [*:0]const u8 = "" };

// --pgo-use 给的路径 → 用的 .profdata：.profdata 直接用；.profraw、放 .profraw 的文件夹（--pgo-gen 的 <out>/pgo）先合并成
// 旁边的 .profdata / 文件夹里的 merged.profdata（同 llvm-profdata merge，在进程里做）。报错时返回 null
pub fn pgo_profile(a: mem.Allocator, al: mem.Allocator, path: []const u8) ?[*:0]const u8 {
    var blk = io.blocking();
    const abs = cov_path(al, path);
    var inputs = List([*:0]const u8).init(al);
    defer inputs.deinit();
    var out = abs;
    if (io.is_dir(blk, abs)) {
        const entries = blk.read_dir(al, abs) catch &.{};
        for e in entries {
            if (!e.is_dir and e.name.ends_with(".profraw"))
                inputs.push(c.dupe_z(al, fmt.alloc_print(al, $"{abs}/{e.name}")).ptr);
        }
        out = fmt.alloc_print(al, $"{abs}/merged.profdata");
        if (inputs.items.len == 0) {
            if (io.exists(blk, out)) return c.dupe_z(al, out).ptr;
            io.eprintln($"error: --pgo-use: no .profraw in {abs} (run the program built with --pgo-gen first)");
            return null;
        }
    } else if (abs.ends_with(".profraw")) {
        inputs.push(c.dupe_z(al, abs).ptr);
        out = fmt.alloc_print(al, $"{abs[0 .. abs.len - ".profraw".len]}.profdata");
    } else {
        if (!io.exists(blk, abs)) {
            io.eprintln($"error: --pgo-use: no {abs}");
            return null;
        }
        return c.dupe_z(al, abs).ptr;
    }
    var l = emit.Llvm.open(a) catch |err| {
        io.eprintln($"error: --pgo-use: can't load LLVM: {emit.failure_text(a, err)}");
        return null;
    };
    defer l.deinit();
    const out_z = c.dupe_z(al, out);
    var why: ?[*:0]u8 = null;
    if (l.ext.pgo_merge(inputs.items.ptr, inputs.items.len, out_z.ptr, &why) != 0) {
        io.eprintln($"error: --pgo-use: {if (why) |w| c.span(w) else "merging the counts failed"}");
        l.ext.free(why);
        return null;
    }
    return out_z.ptr;
}

// 跑完插了计数的程序：合并计数、读回 exe 里的映射，按行报告（中间层）；出错时报告里写一行
pub fn coverage_report(a: mem.Allocator, r: Result) []u8 {
    var l = emit.Llvm.open(a) catch return mem.dupe(
        a, u8, "coverage report failed: can't load the compiler's library\n"
    );
    defer l.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const files = mem.alloc(al, [*:0]const u8, r.cov_files.len);
    for f, i in r.cov_files, [0..) { files[i] = c.dupe_z(al, f).ptr; }
    var why: ?[*:0]u8 = null;
    const text = l.ext.coverage_report(
        c.dupe_z(al, r.exe).ptr, c.dupe_z(al, r.profraw).ptr, files.ptr, files.len, &why
    );
    defer {
        l.ext.free(why);
        l.ext.free(text);
    }
    if (text != null) return mem.dupe(a, u8, c.span(text));
    return fmt.alloc_print(a, $"coverage report failed: {if (why) |w| c.span(w) else "?"}\n");
}

// --time-trace 的一段（ext 是空的时候什么都不做）
pub const Trace = struct {
    ext: ?*const emit.Ext = null,

    pub fn begin(self: Trace, al: mem.Allocator, name: [:0]const u8, detail: []const u8) void {
        const x = self.ext ?? return;
        x.time_trace_scope_begin(name.ptr, (c.dupe_z(al, detail)).ptr);
    }

    pub fn end(self: Trace) void {
        if (self.ext) |x| x.time_trace_scope_end();
    }
};

// 所有线程记的写成 <out_dir>/time-trace.json
pub fn write_trace(al: mem.Allocator, x: *const emit.Ext, out_dir: []const u8) void {
    io.blocking().make_path(out_dir) catch {};
    const file = fmt.alloc_print(al, $"{out_dir}/time-trace.json");
    if (x.time_trace_write((c.dupe_z(al, file)).ptr) == 0) {
        io.eprintln($"time trace: {file} (open it in https://ui.perfetto.dev or chrome://tracing)");
    } else {
        io.eprintln($"error: writing {file} failed");
    }
}

// --profile：Tracy 的客户端（runtime/third_party/tracy，C++），比目标文件新才重编。
// TRACY_TIMER_FALLBACK：CPU 没有 invariant TSC（WSL 这类虚拟机）时换慢一点的计时器；TRACY_FIBERS：有栈协程切换时报纤程
pub fn profiler_objects(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, dir: []const u8,
    out: *RawList([]const u8), link_args: *RawList([]const u8)
) bool {
    const src = fmt.alloc_print(al, $"{tc.runtime}/third_party/tracy/TracyClient.cpp");
    const obj = fmt.alloc_print(al, $"{dir}/TracyClient.o");
    var blk = io.blocking();
    blk.make_path(dir) catch {};
    const src_t = (blk.stat(src) catch {
        io.eprintln($"error: can't read {src}");
        return false;
    }).modified_ns;
    const fresh = if (blk.stat(obj)) |st| st.modified_ns >= src_t else |_| false;
    if (!fresh) {
        var argv: RawList([]const u8) = .{};
        defer argv.deinit(al);
        argv.append_slice(al, &.{
            tc.clang, "-std=gnu++20", "-O2", "-g", "-w", "-DTRACY_ENABLE", "-DTRACY_TIMER_FALLBACK", "-DTRACY_FIBERS"
        });
        target_args(al, tc, t, cpu, &argv);
        argv.push(al, fmt.alloc_print(al, $"-I{tc.runtime}/third_party/tracy"));
        if (!compile_into(al, &argv, src, obj, "compiling Tracy's client")) return false;
    }
    out.push(al, obj);
    // Tracy 是 C++：按 C++ 链、运行时静态链进去；它要的系统库
    link_args.append_slice(al, cxx_link_args(t));
    if (t.is_windows()) {
        link_args.append_slice(al, &.{ "-lws2_32", "-ldbghelp", "-ladvapi32", "-luser32", "-lsecur32" }); // DbgHelp：Tracy 的调用栈
    } else {
        link_args.append_slice(al, &.{ "-lpthread", "-ldl" });
    }
    return true;
}

// 消毒器的目录后缀、clang 的参数
pub fn san_suffix(s: u8) []const u8 {
    return if (s == 1) "_asan" else if (s == 2) "_tsan" else "";
}

pub fn san_flag(s: u8) ?[]const u8 {
    return if (s == 1) "-fsanitize=address" else if (s == 2) "-fsanitize=thread" else null;
}
