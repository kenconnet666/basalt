//*
工具链（照 C++ 的 compiler/codegen/toolchain.cpp 的 find_toolchain_in）：编译器旁边或者装好的 llvm-mingw（Windows）/ LLVM 官方包（Linux）的 clang，
运行时（runtime/basalt_rt.c：BASALT_HOME 的，或者从编译器所在的目录往上找）。不从 PATH 找 clang：PATH 上可能先是系统装的别的版本。
版本和 tools/toolchain.ps1、tools/toolchain.sh 里的一样。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.collections.{List};
import ..load;

pub const llvm_mingw = "llvm-mingw-20261202-ucrt-x86_64"; // tools/toolchain.ps1
pub const llvm_linux = "LLVM-23.1.7-Linux-X64"; // tools/toolchain.sh

pub const Toolchain = struct {
    clang: []const u8,
    runtime: []const u8, // runtime/ 目录
    root: []const u8, // 工具链的目录（llvm-mingw / LLVM 官方包、libclang 在它下面）
};

// dir：编译器（或者它的库）所在的目录。都从 a 分配（用 arena）
pub fn find(a: mem.Allocator, dir0: []const u8) ?Toolchain {
    const dir = normalize(a, dir0);
    const runtime = runtime_dir(a, dir) orelse return null;
    const name = if (builtin.os == .windows) llvm_mingw else llvm_linux;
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
        if (exists(clang)) return .{ .clang, .runtime, .root = base };
    }
    return null;
}

// 编译器所在的目录：测试、selfhost 的外壳里按 BASALT_LIB（编译器的库，basalt 跑程序前设好）
pub fn compiler_dir(a: mem.Allocator) ?[]const u8 {
    const lib = (process.env_var(a, "BASALT_LIB") catch null) orelse return null;
    return load.dir_of(lib);
}

fn runtime_dir(a: mem.Allocator, start: []const u8) ?[]const u8 {
    if (process.env_var(a, "BASALT_HOME") catch null) |home| {
        const d = fmt.alloc_print(a, $"{home}/runtime").!;
        if (exists(fmt.alloc_print(a, $"{d}/basalt_rt.c").!)) return d;
    }
    var dir = start;
    var hops: u32 = 0;
    while (hops < 16) : (hops += 1) {
        const d = fmt.alloc_print(a, $"{dir}/runtime").!;
        if (exists(fmt.alloc_print(a, $"{d}/basalt_rt.c").!)) return d;
        dir = normalize(a, fmt.alloc_print(a, $"{dir}/..").!);
    }
    return null;
}

// 路径里的 . 和 .. 去掉、分隔符换成 /、去掉重复的 /（拼出来的路径打进 panic 的位置、调试信息，要和照它写的期望对得上）
pub fn normalize(a: mem.Allocator, path: []const u8) []const u8 {
    var parts: List([]const u8) = .{};
    defer parts.deinit(a);
    var start: usize = 0;
    const abs = path.len > 0 and (path[0] == '/' or path[0] == '\\');
    for (0 .. path.len + 1) |i| {
        if (i < path.len and path[i] != '/' and path[i] != '\\') continue;
        const seg = path[start..i];
        start = i + 1;
        if (seg.len == 0 or seg == ".") continue;
        if (seg == ".." and parts.items.len != 0 and parts.items[parts.items.len - 1] != ".." and !(parts.items.len == 1 and parts.items[0].ends_with(":"))) {
            _ = parts.pop();
            continue;
        }
        parts.push(a, seg).!;
    }
    var out: List(u8) = .{};
    if (abs) out.push(a, '/').!;
    for (parts.items, 0..) |seg, i| {
        if (i != 0) out.push(a, '/').!;
        out.append_slice(a, seg).!;
    }
    if (out.items.len == 0) out.push(a, '.').!;
    return out.to_owned_slice(a).!;
}

pub fn exists(path: []const u8) bool {
    var blk = io.blocking();
    if (blk.stat(path)) |_| return true else |_| return false;
}

// 建目录，连上面缺的几层（已经有的不算错）
pub fn make_dirs(dir: []const u8) void {
    var blk = io.blocking();
    for (0 .. dir.len + 1) |i| {
        if ((i == dir.len or dir[i] == '/' or dir[i] == '\\') and i > 0) blk.make_dir(dir[0..i]) catch {};
    }
}

// 删掉整个目录（不在就算了）
pub fn remove_tree(al: mem.Allocator, dir: []const u8) void {
    var blk = io.blocking();
    for (blk.read_dir(al, dir) catch return) |e| {
        const p = fmt.alloc_print(al, $"{dir}/{e.name}").!;
        if (e.is_dir) remove_tree(al, p) else blk.delete(p) catch {};
    }
    blk.delete(dir) catch {};
}

import std.core.testing;

test "工具链：找得到 clang 和运行时" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    const dir = compiler_dir(al) orelse return; // 不经 basalt 跑时没有
    const tc = find(al, dir).?;
    try #expect(exists(tc.clang));
    try #expect(tc.runtime.ends_with("runtime"));
}
