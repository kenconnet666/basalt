//*
工具链：编译器旁边或者装好的 llvm-mingw（Windows）/ LLVM 官方包（Linux）的 clang，
运行时的头文件和 Tracy（runtime/basalt_rt.h：BASALT_HOME 的，或者从编译器所在的目录往上找）。不从 PATH 找 clang：PATH 上可能先是系统装的别的版本。
版本和 tools/toolchain/toolchain.ps1、tools/toolchain/toolchain.sh 里的一样。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.io.process;
import std.thread.sync;
import .target as platform;

pub const llvm_windows = if (builtin.arch == "aarch64") "basalt-llvm-23.1.7-2-aarch64" else "basalt-llvm-23.1.7-2"; // tools/toolchain/toolchain.ps1 装的自己的包（llvm-mingw 的脚本编的）
pub const llvm_linux = "basalt-llvm-23.1.7-2"; // tools/toolchain/toolchain.sh
pub const llvm_macos = "basalt-llvm-23.1.7-2"; // tools/toolchain/toolchain.sh 在 macOS 上装的

pub const Toolchain = struct {
    clang: []const u8,
    runtime: []const u8, // runtime/ 目录
    root: []const u8, // 工具链的目录（llvm-mingw / LLVM 官方包、libclang 在它下面）
    musl: ?Musl = null, // 跟随本次构建的目标和 clang，不能跨目标共用
    sysroot_flags: []const []const u8 = &.{}, // 编 C、链接时加的（安卓：NDK 的 --sysroot= 和 -resource-dir=：Bionic 的头文件、crt、安卓版的 compiler-rt；驱动是我们自己的 clang）
    lld: ?[]const u8 = null, // 链接时换成这个 ld.lld（安卓：NDK 的 clang 当驱动，链接器用我们的——release 档的目标文件是新版 LLVM 的位码）
};

// 只发现调用方实际需要的程序。缺少 C 运行时源码不能挡住读头、检查和调试已有程序。
pub const Tool = struct { path: []const u8, root: []const u8 };

pub fn install_dir(a: mem.Allocator) []const u8 {
    if (compiler_dir(a)) |d| return d;
    const exe = (process.exe_path(a) catch null) ?? return "";
    return io.path.parent(exe);
}

pub fn binary(a: mem.Allocator, dir0: []const u8, tool: []const u8) ?Tool {
    const dir = io.path.normalize(a, dir0).!;
    const name = if (builtin.os == .windows) llvm_windows else if (builtin.os == .macos) llvm_macos else llvm_linux;
    // 编译器旁边的、BASALT_TOOLCHAIN_DIR、用户的数据目录里的（tools/toolchain/toolchain.ps1 / .sh 装的地方）
    var bases: [3]?[]const u8 = .{
        fmt.alloc_print(a, $"{io.path.parent(dir)}/toolchain"), process.env_var(a, "BASALT_TOOLCHAIN_DIR") catch null,
        null
    };
    if (io.path.app_dir(a, .data, "basalt")) |d| bases[2] = fmt.alloc_print(a, $"{d}/toolchain");
    for b in bases {
        const base = b ?? continue;
        if (base.len == 0) continue;
        const path = fmt.alloc_print(a, $"{base}/{name}/bin/{tool}{io.path.exe_suffix}");
        if (io.exists(io.blocking(), path)) return .{ .path, .root = base };
    }
    return null;
}

// JIT 运行时和完整工具链测试需要两部分。
pub fn find(a: mem.Allocator, dir: []const u8) ?Toolchain {
    const cc = binary(a, dir, "clang") ?? return null;
    const runtime = runtime_dir(a, dir, "basalt_rt.h") ?? return null;
    return .{ .clang = cc.path, .root = cc.root, .runtime };
}

// 全局的缓存目录（所有项目共用的东西：Tracy 的客户端编出来的目标文件、算好的链接命令）：BASALT_CACHE 指定的，不然是用户的缓存目录（io.path.app_dir）；
// 都没有时是 null（调用方退回项目自己的缓存）
pub fn cache_home(a: mem.Allocator) ?[]const u8 {
    if (process.env_var(a, "BASALT_CACHE") catch null) |d| {
        if (d.len != 0) return d;
    }
    return io.path.app_dir(a, .cache, "basalt") ?? return null;
}

// 编译器所在的目录：测试、selfhost 的外壳里按 BASALT_LIB（编译器的库，basalt 跑程序前设好）
pub fn compiler_dir(a: mem.Allocator) ?[]const u8 {
    const lib = (process.env_var(a, "BASALT_LIB") catch null) ?? return null;
    return io.path.parent(lib);
}

pub fn runtime_dir(a: mem.Allocator, start: []const u8, marker: []const u8) ?[]const u8 {
    if (process.env_var(a, "BASALT_HOME") catch null) |home| {
        const d = fmt.alloc_print(a, $"{home}/runtime");
        if (io.exists(io.blocking(), fmt.alloc_print(a, $"{d}/{marker}"))) return d;
    }
    var dir: []const u8 = io.path.normalize(a, start).!;
    var hops: u32 = 0;
    while (hops < 16) : (hops += 1) {
        const d = fmt.alloc_print(a, $"{dir}/runtime");
        if (io.exists(io.blocking(), fmt.alloc_print(a, $"{d}/{marker}"))) return d;
        const up = io.path.parent(dir);
        if (up.len == 0 or up == dir) break;
        dir = up;
    }
    return null;
}

// 调试器（dap：lldb-dap）：macOS 上用 Xcode 命令行工具里苹果的（xcrun -f）——LLVM 官方包的 lldb 没带 Python，
// basalt 的格式化器（runtime/basalt_lldb.py）载不进去；它的 debugserver 也没签名（2026-12-13 的 CI）。别的系统、找不到时用工具链里的。从 a 分配
pub fn lldb(@arena a: mem.Allocator, dir: []const u8, dap: bool) ?[]const u8 {
    const name = if (dap) "lldb-dap" else "lldb";
    if (builtin.os == .macos) {
        if (process.run(io.blocking(), a, .{
            .argv = &.{ "xcrun", "-f", name },
            .stdout = .pipe,
            .stderr = .pipe
        })) |res| {
            if (res.code == 0 and res.stdout.trim().len != 0) return res.stdout.trim();
        } else |_| {}
    }
    const found = binary(a, dir, name) ?? return null;
    return found.path;
}

// macOS 的 SDK（系统的头文件、libSystem 的 .tbd）：苹果不许随我们的工具链分发，用 Xcode 命令行工具装的（SDKROOT，不然问 xcrun）。
// 编 C 的地方都要带上（构建、链接、测试的 JIT 编运行时）；问一次记下（几个构建同时跑，拿着锁问）
var sdk_path: ?[]const u8 = null;
var sdk_lock: sync.Mutex = .{};

// musl 的目标（…-linux-musl，静态链接）：C 库的头文件、库的目录，clang 自己的头文件（只用 musl 的，不混进 glibc 的 /usr/include），
// 编译器内建的函数和展开器（musl 不带 libgcc：我们的 LLVM 的 compiler-rt、libunwind，官方包只有 x86_64 的；别的架构用 sysroot 里 gcc 的 libgcc.a、libgcc_eh.a）。
// BASALT_MUSL_SYSROOT（Alpine 的根目录那样：usr/include、usr/lib）优先；没有时用 Debian / Ubuntu 的 musl-dev（/usr/include/<架构>-linux-musl、
// /usr/lib/<架构>-linux-musl，只有本机的架构）。找不到 libc.a 时是 null（驱动报错）
pub const Musl = struct {
    include: []const u8,
    lib: []const u8,
    clang_include: []const u8,
    builtins: ?[]const u8,
    unwind: ?[]const u8
};

pub fn musl(g: mem.Allocator, t: platform.Target, clang: []const u8) ?Musl {
    var blk = io.blocking();
    const arch = c.span(t.triple());
    const arch_name = arch[0 .. arch.index_of("-") ?? arch.len];
    var inc = fmt.alloc_print(g, $"/usr/include/{arch_name}-linux-musl");
    var lib = fmt.alloc_print(g, $"/usr/lib/{arch_name}-linux-musl");
    var sysroot: ?[]const u8 = null;
    if (process.env_var(g, "BASALT_MUSL_SYSROOT") catch null) |r| {
        if (r.len != 0) {
            sysroot = r;
            inc = fmt.alloc_print(g, $"{r}/usr/include");
            lib = fmt.alloc_print(g, $"{r}/usr/lib");
        }
    }
    _ = blk.stat(fmt.alloc_print(g, $"{lib}/libc.a")) catch return null;
    const bin = io.path.parent(clang); // clang 的资源目录：bin/../lib/clang/<主版本>
    const res = fmt.alloc_print(g, $"{bin}/../lib/clang/{llvm_major}");
    var builtins: ?[]const u8 = fmt.alloc_print(g, $"{res}/lib/{arch_name}-unknown-linux-gnu/libclang_rt.builtins.a");
    var unwind: ?[]const u8 = fmt.alloc_print(g, $"{bin}/../lib/{arch_name}-unknown-linux-gnu/libunwind.a");
    if (!io.exists(blk, unwind.!)) unwind = null;
    if (!io.exists(blk, builtins.!)) {
        builtins = null;
        if (sysroot) |r| { // Alpine：usr/lib/gcc/<三元组>/<版本>/libgcc.a
            const gcc = fmt.alloc_print(g, $"{r}/usr/lib/gcc");
            const triples = blk.read_dir(g, gcc) catch &.{};
            for td in triples {
                const vers = blk.read_dir(g, fmt.alloc_print(g, $"{gcc}/{td.name}")) catch continue;
                for vd in vers {
                    const p = fmt.alloc_print(g, $"{gcc}/{td.name}/{vd.name}/libgcc.a");
                    if (blk.stat(p)) |_| builtins = p else |_| {}
                    const eh = fmt.alloc_print(g, $"{gcc}/{td.name}/{vd.name}/libgcc_eh.a");
                    if (unwind == null) {
                        if (blk.stat(eh)) |_| unwind = eh else |_| {}
                    }
                }
            }
        }
    }
    return .{ .include = inc, .lib, .clang_include = fmt.alloc_print(g, $"{res}/include"), .builtins, .unwind };
}

pub fn darwin_sdk(t: platform.Target) ?[]const u8 {
    if (t.os != .macos) return null;
    var held = sdk_lock.lock();
    defer held.deinit();
    if (sdk_path) |p| return p;
    const g = heap.gpa();
    if (process.env_var(g, "SDKROOT") catch null) |v| {
        if (v.len != 0) {
            sdk_path = v;
            return v;
        }
    }
    var res = process.run(io.blocking(), g, .{
        .argv = &.{ "xcrun", "--show-sdk-path" },
        .stdout = .pipe,
        .stderr = .pipe
    }) catch return null;
    defer res.deinit(g);
    if (res.code != 0) return null;
    const p = mem.dupe(g, u8, res.stdout.trim());
    sdk_path = p;
    return p;
}

// basalt 这个工具链的版本（和 std/core/package.jsonc 的 "version" 一样，用户 2026-12-11 定 std.core 和工具链同一个版本号）：
// basalt version 打它；包的 package.jsonc 写 "basalt": "0.1" 要的最低版本，比它新的报 B007
pub const version = "0.1.0";

// 版本号比大小：按点分开的数字一段段比（"0.10" 比 "0.9" 新），少的段当 0；写得不是数字的那段当 0
pub fn version_less(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len or j < y.len) {
        const a = next_part(x, &i);
        const b = next_part(y, &j);
        if (a != b) return a < b;
    }
    return false;
}

fn next_part(s: []const u8, at: *usize) u64 {
    var v: u64 = 0;
    while (at.* < s.len and s[at.*] != '.') : (at.* += 1) {
        const ch = s[at.*];
        if (ch >= '0' and ch <= '9') v = v * 10 + (ch - '0');
    }
    if (at.* < s.len) at.* += 1;
    return v;
}

// 工具链里的 LLVM 的主版本号（clang 的资源目录 lib/clang/<主版本>）：和 llvm.bsl 的 version_major 一样（llvm 包里有测试核对）
pub const llvm_major = 23;
import std.core.testing;

test "工具链：找得到 clang 和运行时" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const dir = compiler_dir(al);
    if (dir == null) return; // 不经 basalt 跑时没有
    const tc = find(al, dir).!;
    try #expect(io.exists(io.blocking(), tc.clang));
    try #expect(tc.runtime.ends_with("runtime"));
}

test "工具链的版本：和 std/core/package.jsonc 的一样；比大小按数字一段段比" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const core = io.path.join(
        al, io.path.parent(io.path.parent(io.path.parent(#src().file))), "std/core/package.jsonc"
    ); // selfhost/platform/ 往上两层
    const text = try io.read_file(io.blocking(), al, core);
    try #expect(text.index_of(fmt.alloc_print(al, $"\"version\": \"{version}\"")) != null);
    try #expect(version_less("0.9", "0.10") and !version_less("0.10", "0.9"));
    try #expect(version_less("0.1", "0.1.1") and !version_less("0.1.0", "0.1") and !version_less("1.2", "1.2"));
}
