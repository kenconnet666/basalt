//*
按内容的缓存（build.md 第 4.3 节）：目标文件的键、清理；整个程序没变时的清单（不生成 IR）、没变就不重链的戳。
*//

import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.io;
import std.io.process;
import std.core.collections.{List, RawList};
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.front.checker.{World};
import basalt.llvm.llvm;
import basalt.platform.toolchain;
import std.core.hash;
import std.core.time;

// 目标文件按内容缓存：键是没优化的 IR（bitcode）+ 档、目标、编译器自己；
// 生成 IR 很快，慢的是优化和出目标文件；按 IR 算不用管依赖关系（别的模块改了签名，这个模块的 IR 自然就变了）
pub const Cache = struct {
    dir: []const u8,
    salt: []const u8, // 档、目标、编译器（大小和修改时间）
};

// 工具链：clang 的路径（目录名带着版本；换了工具链，用它的运行时库、lld、LTO 出的东西缓存就不认）
pub fn toolchain_stamp(al: mem.Allocator) []const u8 {
    const cc = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? return "?";
    return cc.path;
}

// 编译器自己：可执行文件的大小和修改时间（换了编译器缓存就不认）
pub fn compiler_stamp(al: mem.Allocator) []const u8 {
    const exe = (process.exe_path(al) catch null) ?? return "?";
    const st = io.blocking().stat(exe) catch return "?";
    return fmt.alloc_print(al, $"{st.size}:{st.modified_ns}");
}

// 清理缓存：最多二十分钟清一次（目录里的 prune.stamp 记着上次），
// 删掉一个星期没用到的（用到时 touch 过）
// 缓存的目标文件至多留这么多（自己定的，同 ccache 的 max_size：编译器自己一改，所有模块的键都变，旧的一夜之间就是几万个；
// 一个文件夹里文件太多时 Windows 上建文件、找文件都慢下来——CI 的工作树一天跑十几遍，攒到五万多个，用例那一步从两分钟拖到四十多分钟）
const cache_max_files: usize = 20000;

const cache_max_bytes: u64 = 4 << 30;

const CacheFile = struct { path: []const u8, modified: i64, size: u64 };

// 至多二十分钟清一次：一周没用过的删掉；还超过上面的个数、大小时从最旧的删起
pub fn prune_cache(al: mem.Allocator, dir: []const u8) void {
    var fs = io.blocking();
    const stamp = fmt.alloc_print(al, $"{dir}/prune.stamp");
    const now = time.DateTime.now_utc().to_unix() * 1000000000; // 和文件的修改时间一样是 Unix 时间（纳秒）
    if (fs.stat(stamp)) |st| {
        if (now - st.modified_ns < 20 * 60 * 1000000000) return;
    } else |_| {}
    io.write_file(fs, stamp, "") catch return;
    const week: i64 = 7 * 24 * 3600 * 1000000000;
    const entries = fs.read_dir(al, dir) catch return;
    var live = List(CacheFile).init(al);
    defer live.deinit();
    var total: u64 = 0;
    for e in entries {
        if (e.is_dir or !(e.name.ends_with(".o") or e.name.ends_with(".cimport"))) continue;
        const path = fmt.alloc_print(al, $"{dir}/{e.name}");
        const st = fs.stat(path) catch continue;
        if (now - st.modified_ns > week) {
            fs.delete(path) catch {};
            continue;
        }
        live.push(.{ .path, .modified = st.modified_ns, .size = st.size });
        total += st.size;
    }
    if (live.items.len <= cache_max_files and total <= cache_max_bytes) return;
    live.items.sort_by(|x, y| => x.modified < y.modified); // 最旧的在前
    var count = live.items.len;
    for f in live.items {
        if (count <= cache_max_files and total <= cache_max_bytes) break;
        fs.delete(f.path) catch {};
        count -= 1;
        total -= f.size;
    }
}

// 模块的键：没优化的 IR 的 bitcode 和 salt 的 BLAKE3，取前 16 个字节写成十六进制
pub fn cache_key(al: mem.Allocator, api: *const llvm.Api, m: *llvm.Module, salt: []const u8) []const u8 {
    const buf = api.write_bitcode_to_memory_buffer(m);
    defer api.dispose_memory_buffer(buf);
    var h = hash.Blake3.init();
    if (api.get_buffer_start(buf)) |p| h.update(p[0..api.get_buffer_size(buf)]);
    h.update(salt);
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 目标文件旁边写一份 IR（x.o → x.ll）
// 缓存里的目标文件能不能用：在、不是空的、开头不全是 0。写缓存是先写临时文件再改名（io.write_atomic），但改名前没刷盘：
// 断电时改名先落了盘、数据没落，留下一个长度对、内容全是 0 的文件，命中缓存就一直链接失败（2026-12-21 重启以后 4000 多个）。
// 每个都刷盘太慢（每个几毫秒），改成用的时候读开头 16 个字节核对，坏的删掉当没命中、重新编
pub fn cache_entry_ok(path: []const u8) bool {
    const fs = io.blocking();
    const f = fs.open(path, .{ .read = true }) catch return false;
    var head: [16]u8 = undefined;
    const n = f.read(fs, &head) catch 0;
    f.close(fs);
    for b in head[0..n] {
        if (b != 0) return true;
    }
    fs.delete(path) catch {};
    return false;
}

// 整个程序的指纹：缓存的盐（档、目标、编译器）、CPU 档、模糊测试块，每个模块的路径和文字，#embed_file 读进来的文件，每个包的 package.jsonc（大小、修改时间）
pub fn program_fingerprint(
    al: mem.Allocator, p: *const load.Program, w: *const World, salt: []const u8, cpu: []const u8, fuzz_part: []const u8
) []const u8 {
    var h = hash.Blake3.init();
    for x in ([_][]const u8{ salt, cpu, fuzz_part }) {
        h.update(x);
        h.update("\x00");
    }
    for u in p.units.items {
        h.update(u.key);
        h.update("\x00");
        h.update(u.text);
        h.update("\x00");
    }
    for x in w.embedded.items { // 内嵌的二进制数据可以包含零字节，按长度区分相邻输入。
        h.update(fmt.alloc_print(al, $"{x.len}:"));
        h.update(x);
    }
    var blk = io.blocking();
    for pk in p.packages.items {
        if (pk.implicit) continue;
        if (blk.stat(io.path.join(al, pk.dir, "package.jsonc"))) |st|
            h.update(fmt.alloc_print(al, $"{st.size}:{st.modified_ns}"))
        else |_| h.update("?");
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 上次同一个指纹的目标文件（第一行是指纹，下面一行一个）都还在：放进 objs
pub fn reuse_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: *RawList([]const u8)) bool {
    const text = io.read_file(io.blocking(), al, fp_path) catch return false;
    var it = text.lines();
    if ((it.next() ?? return false) != fp) return false;
    // 不在这里一个个查在不在（Windows 上 stat 一次 0.3 ms，几十个就是一二十毫秒）：没变的程序多半不用重链，
    // 要重链时 build 再查（缓存清理时删掉了就照常生成一遍）
    var list = List([]const u8).init(al);
    defer list.deinit();
    while (it.next()) |o| list.push(o);
    if (list.items.len == 0) return false;
    objs.append_slice(al, list.items);
    return true;
}

pub fn save_objects(al: mem.Allocator, fp_path: []const u8, fp: []const u8, objs: []const []const u8) void {
    var text = List(u8).init(al);
    defer text.deinit();
    text.append_slice(fp);
    for o in objs {
        text.push('\n');
        text.append_slice(o);
    }
    io.write_file(io.blocking(), fp_path, text.items) catch {};
    text.deinit();
}

// 链接的指纹：没变就不再链接（2026-12-13 用 VTune 量过：Windows 上缓存都命中的小程序，1.4 s 里链接占 1.2 s，是 clang 驱动和 lld 开关文件、起进程）。
// 缓存目录里按内容起名的目标文件只看路径（用到时会 touch，修改时间不算数）；别的（运行时、包里的 C）看路径、大小、修改时间；
// 加上链接参数、输出的路径、目标、工具链和编译器自己
pub fn link_stamp(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, content_dir: []const u8, objs: []const []const u8,
    extra: []const []const u8, exe: []const u8
) []const u8 {
    var h = hash.Blake3.init();
    var blk = io.blocking();
    for o in objs {
        h.update(o);
        h.update("\x00");
        if (o.starts_with(content_dir)) continue;
        const st = blk.stat(o) catch {
            h.update("?");
            continue;
        };
        h.update(fmt.alloc_print(al, $"{st.size}:{st.modified_ns}"));
    }
    for x in extra {
        h.update(x);
        h.update("\x00");
    }
    for x in ([_][]const u8{ exe, tc.clang, c.span(t.triple()), compiler_stamp(al) }) {
        h.update(x);
        h.update("\x00");
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var out = List(u8).init(al);
    for byte in d { out.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    return out.to_owned_slice();
}

// 上次链出的 exe 还在、没被动过（大小、修改时间和记下的一样），指纹也一样：不用再链
pub fn same_link(al: mem.Allocator, exe: []const u8, stamp: []const u8) bool {
    const st = io.blocking().stat(exe) catch return false;
    const saved = io.read_file(io.blocking(), al, fmt.alloc_print(al, $"{exe}.link")) catch return false;
    return saved == fmt.alloc_print(al, $"{stamp} {st.size}:{st.modified_ns}");
}

pub fn remember_link(al: mem.Allocator, exe: []const u8, stamp: []const u8) void {
    const st = io.blocking().stat(exe) catch return;
    io.write_file(
        io.blocking(), fmt.alloc_print(al, $"{exe}.link"), fmt.alloc_print(al, $"{stamp} {st.size}:{st.modified_ns}")
    ) catch {};
}
