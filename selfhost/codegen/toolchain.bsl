//*
工具链（照 C++ 的 compiler/codegen/toolchain.cpp 的 find_toolchain_in）：编译器旁边或者装好的 llvm-mingw（Windows）/ LLVM 官方包（Linux）的 clang，
运行时（runtime/basalt_rt.c：BASALT_HOME 的，或者从编译器所在的目录往上找）。不从 PATH 找 clang：PATH 上可能先是系统装的别的版本。
版本和 tools/toolchain.ps1、tools/toolchain.sh 里的一样。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.heap;
import std.core.fmt;
import std.io;
import std.io.process;
import ..platform;
import .llvm;

pub const llvm_mingw = "llvm-mingw-20261202-ucrt-x86_64"; // tools/toolchain.ps1
pub const llvm_linux = "LLVM-23.1.7-Linux-X64"; // tools/toolchain.sh
pub const llvm_macos = "LLVM-23.1.5-macOS-ARM64"; // tools/toolchain.sh 在 macOS 上装的（23.1.7 没出 macOS 的包）

pub const Toolchain = struct {
    clang: []const u8,
    runtime: []const u8, // runtime/ 目录
    root: []const u8, // 工具链的目录（llvm-mingw / LLVM 官方包、libclang 在它下面）
    lld: ?[]const u8 = null, // 链接时换成这个 ld.lld（安卓：NDK 的 clang 当驱动，链接器用我们的——release 档的目标文件是新版 LLVM 的位码）
};

// dir：编译器（或者它的库）所在的目录。都从 a 分配（用 arena）
pub fn find(a: mem.Allocator, dir0: []const u8) ?Toolchain {
    const dir = io.path.normalize(a, dir0).!;
    const runtime = runtime_dir(a, dir) orelse return null;
    // 系统按名字比：种子的 builtin.Os 还没有 macos（同 std/core/posix.bsl 的临时写法）
    const name = if (builtin.os == .windows) llvm_mingw else if (#tag_name(builtin.os) == "macos") llvm_macos else llvm_linux;
    const exe = if (builtin.os == .windows) "clang.exe" else "clang";
    var bases: [3]?[]const u8 = .{ fmt.alloc_print(a, $"{dir}/../toolchain").!, null, null };
    if (builtin.os == .windows) {
        if (process.env_var(a, "LOCALAPPDATA") catch null) |local| bases[1] = fmt.alloc_print(a, $"{local}/basalt/toolchain").!;
    } else {
        bases[1] = process.env_var(a, "BASALT_TOOLCHAIN_DIR") catch null;
        if (process.env_var(a, "HOME") catch null) |home| bases[2] = fmt.alloc_print(a, $"{home}/.local/share/basalt/toolchain").!;
    }
    for (bases) |b| {
        const base = b orelse continue;
        const clang = fmt.alloc_print(a, $"{base}/{name}/bin/{exe}").!;
        if (io.exists(io.blocking(), clang)) return .{ .clang, .runtime, .root = base };
    }
    return null;
}

// 全局的缓存目录（所有项目共用的东西：运行时的 C 编出来的目标文件）：BASALT_CACHE 指定的，不然 Windows 是 %LOCALAPPDATA%\basalt\cache、
// 别的系统是 $XDG_CACHE_HOME/basalt 或者 ~/.cache/basalt；都没有时是 null（调用方退回项目自己的缓存）
pub fn cache_home(a: mem.Allocator) ?[]const u8 {
    if (process.env_var(a, "BASALT_CACHE") catch null) |d| {
        if (d.len != 0) return d;
    }
    if (builtin.os == .windows) {
        const local = (process.env_var(a, "LOCALAPPDATA") catch null) orelse return null;
        return fmt.alloc_print(a, $"{local}/basalt/cache").!;
    }
    if (process.env_var(a, "XDG_CACHE_HOME") catch null) |x| {
        if (x.len != 0) return fmt.alloc_print(a, $"{x}/basalt").!;
    }
    const home = (process.env_var(a, "HOME") catch null) orelse return null;
    return fmt.alloc_print(a, $"{home}/.cache/basalt").!;
}

// 编译器所在的目录：测试、selfhost 的外壳里按 BASALT_LIB（编译器的库，basalt 跑程序前设好）
pub fn compiler_dir(a: mem.Allocator) ?[]const u8 {
    const lib = (process.env_var(a, "BASALT_LIB") catch null) orelse return null;
    return io.path.parent(lib);
}

fn runtime_dir(a: mem.Allocator, start: []const u8) ?[]const u8 {
    if (process.env_var(a, "BASALT_HOME") catch null) |home| {
        const d = fmt.alloc_print(a, $"{home}/runtime").!;
        if (io.exists(io.blocking(), fmt.alloc_print(a, $"{d}/basalt_rt.c").!)) return d;
    }
    var dir = start;
    var hops: u32 = 0;
    while (hops < 16) : (hops += 1) {
        const d = fmt.alloc_print(a, $"{dir}/runtime").!;
        if (io.exists(io.blocking(), fmt.alloc_print(a, $"{d}/basalt_rt.c").!)) return d;
        dir = io.path.normalize(a, fmt.alloc_print(a, $"{dir}/..").!).!;
    }
    return null;
}

// 调试器（dap：lldb-dap）：macOS 上用 Xcode 命令行工具里苹果的（xcrun -f）——LLVM 官方包的 lldb 没带 Python，
// basalt 的格式化器（runtime/basalt_lldb.py）载不进去；它的 debugserver 也没签名（2026-12-13 的 CI）。别的系统、找不到时用工具链里的。从 a 分配
pub fn lldb(a: mem.Allocator, tc: Toolchain, dap: bool) []const u8 {
    const name = if (dap) "lldb-dap" else "lldb";
    if (#tag_name(builtin.os) == "macos") { // 系统按名字比：种子的 builtin.Os 还没有 macos
        if (process.run(io.blocking(), a, .{ .argv = &.{ "xcrun", "-f", name }, .stdout = .pipe, .stderr = .pipe })) |res| {
            if (res.code == 0 and res.stdout.trim().len != 0) return res.stdout.trim();
        } else |_| {}
    }
    return fmt.alloc_print(a, $"{io.path.parent(tc.clang)}/{name}{if (builtin.os == .windows) ".exe" else ""}").!;
}

// macOS 的 SDK（系统的头文件、libSystem 的 .tbd）：苹果不许随我们的工具链分发，用 Xcode 命令行工具装的（SDKROOT，不然问 xcrun）。
// 编 C 的地方都要带上（构建、链接、测试的 JIT 编运行时）；问一次记下（几个构建同时跑：问两次也一样）
var sdk_path: ?[]const u8 = null;

// musl 的目标（…-linux-musl，静态链接）：C 库的头文件、库的目录，clang 自己的头文件（只用 musl 的，不混进 glibc 的 /usr/include），
// 编译器内建的函数和展开器（musl 不带 libgcc：我们的 LLVM 的 compiler-rt、libunwind，官方包只有 x86_64 的；别的架构用 sysroot 里 gcc 的 libgcc.a、libgcc_eh.a）。
// BASALT_MUSL_SYSROOT（Alpine 的根目录那样：usr/include、usr/lib）优先；没有时用 Debian / Ubuntu 的 musl-dev（/usr/include/<架构>-linux-musl、
// /usr/lib/<架构>-linux-musl，只有本机的架构）。找不到 libc.a 时是 null（驱动报错）
pub const Musl = struct { include: []const u8, lib: []const u8, clang_include: []const u8, builtins: ?[]const u8, unwind: ?[]const u8 };
var musl_found: ?Musl = null;

pub fn musl(t: platform.Target) ?Musl {
    if (!t.is_musl()) return null;
    if (musl_found) |m| return m;
    const g = heap.gpa();
    var blk = io.blocking();
    const arch = c.span(t.triple());
    const arch_name = arch[0 .. arch.index_of("-") orelse arch.len];
    var inc = fmt.alloc_print(g, $"/usr/include/{arch_name}-linux-musl").!;
    var lib = fmt.alloc_print(g, $"/usr/lib/{arch_name}-linux-musl").!;
    var sysroot: ?[]const u8 = null;
    if (process.env_var(g, "BASALT_MUSL_SYSROOT") catch null) |r| {
        if (r.len != 0) {
            sysroot = r;
            inc = fmt.alloc_print(g, $"{r}/usr/include").!;
            lib = fmt.alloc_print(g, $"{r}/usr/lib").!;
        }
    }
    _ = blk.stat(fmt.alloc_print(g, $"{lib}/libc.a").!) catch return null;
    const tc = find(g, compiler_dir(g) orelse return null) orelse return null;
    const bin = io.path.parent(tc.clang); // clang 的资源目录：bin/../lib/clang/<主版本>
    const res = fmt.alloc_print(g, $"{bin}/../lib/clang/{llvm.version_major}").!;
    var builtins: ?[]const u8 = fmt.alloc_print(g, $"{res}/lib/{arch_name}-unknown-linux-gnu/libclang_rt.builtins.a").!;
    var unwind: ?[]const u8 = fmt.alloc_print(g, $"{bin}/../lib/{arch_name}-unknown-linux-gnu/libunwind.a").!;
    if (blk.stat(unwind.?)) |_| {} else |_| unwind = null;
    if (blk.stat(builtins.?)) |_| {} else |_| {
        builtins = null;
        if (sysroot) |r| { // Alpine：usr/lib/gcc/<三元组>/<版本>/libgcc.a
            const gcc = fmt.alloc_print(g, $"{r}/usr/lib/gcc").!;
            const triples = blk.read_dir(g, gcc) catch &.{};
            for (triples) |td| {
                const vers = blk.read_dir(g, fmt.alloc_print(g, $"{gcc}/{td.name}").!) catch continue;
                for (vers) |vd| {
                    const p = fmt.alloc_print(g, $"{gcc}/{td.name}/{vd.name}/libgcc.a").!;
                    if (blk.stat(p)) |_| builtins = p else |_| {}
                    const eh = fmt.alloc_print(g, $"{gcc}/{td.name}/{vd.name}/libgcc_eh.a").!;
                    if (unwind == null) {
                        if (blk.stat(eh)) |_| unwind = eh else |_| {}
                    }
                }
            }
        }
    }
    musl_found = .{ .include = inc, .lib, .clang_include = fmt.alloc_print(g, $"{res}/include").!, .builtins, .unwind };
    return musl_found;
}

pub fn darwin_sdk(t: platform.Target) ?[]const u8 {
    if (t.os != .macos) return null;
    if (sdk_path) |p| return p;
    const g = heap.gpa();
    if (process.env_var(g, "SDKROOT") catch null) |v| {
        if (v.len != 0) {
            sdk_path = v;
            return v;
        }
    }
    var res = process.run(io.blocking(), g, .{ .argv = &.{ "xcrun", "--show-sdk-path" }, .stdout = .pipe, .stderr = .pipe }) catch return null;
    defer res.deinit(g);
    if (res.code != 0) return null;
    const p = mem.dupe(g, u8, res.stdout.trim()).!;
    sdk_path = p;
    return p;
}

import std.core.testing;

test "工具链：找得到 clang 和运行时" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const dir = compiler_dir(al) orelse return; // 不经 basalt 跑时没有
    const tc = find(al, dir).?;
    try #expect(io.exists(io.blocking(), tc.clang));
    try #expect(tc.runtime.ends_with("runtime"));
}
