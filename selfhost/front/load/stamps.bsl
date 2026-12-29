//*
一个 Program 读过的东西后来变没变：每个模块的文件、列过的文件夹（多了少了文件）、包的配置。
一直留着的分析和构建（MCP 的、LSP 的、driver/build/live.bsl）按它跟上磁盘上的改动，不用整个重读：

    var s = Stamps.take(a, &prog, read_at);                       // read_at：开始读以前的时刻（Unix 纳秒）
    if (!s.follow(tmp, &prog, |unit, text| => edit(unit, text))) …  // false：得从头再来

C 头文件翻出来的模块不看；根包自己带 C 头文件的不能跟（头文件之间的 include 没记）。

还能写成文字存起来，以后不装程序也能比（一次一个进程的构建：整个构建没变就不装模块、不检查，driver/build/fresh.bsl）：

    if (s.record(a, &prog, &out)) |recent| …   // 有文件是刚改的（给它的路径），这次不该留记录
    while (lines.next()) |line| { if (!line_same(tmp, line)) … }
*//

import std.core.mem;
import std.core.fmt;
import std.core.hash;
import std.core.collections.{List, RawList};
import std.io;

// 文件（夹）的大小和修改时间；没有的是 0
@derive(.eq)
const Stamp = struct {
    size: u64 = 0,
    modified: i64 = 0,

    // 空的路径是当前文件夹（入口写成 main.bsl 时它所在的文件夹就是 ""）：直接查 "" 查不到，2026-12-24 以前这个文件夹
    // 一直是“没有”，里面多了少了源文件看不出来
    // sure：知道刚改过，不经缓存（变化的通知可能还没到）
    fn of(path: []const u8, sure: bool = false) Stamp {
        const at: []const u8 = if (path.len == 0) "." else path;
        const st = (if (sure) io.blocking().stat(at) catch null else stat(at)) ?? return .{};
        return .{ .size = if (st.is_dir) 0 else st.size, .modified = st.modified_ns };
    }
};

// 列过的文件夹、包的配置。文件夹的修改时间变了不等于多了少了文件：编辑器存盘多是先写临时文件再改名（JetBrains 默认就是），
// 时间每次都变——再比一遍里面的名字（2026-12-22 以前只看时间，CLion 里存盘以后增量编译一直走不通）
const Place = struct { path: []const u8, stamp: Stamp, names: ?u64 = null };

// 文件夹里会影响装模块的名字：子文件夹、.bsl、包的配置、C 的头文件和源码；别的（编辑器的临时文件）不算。次序不影响结果
fn names_in(tmp: mem.Allocator, dir: []const u8) ?u64 {
    const entries = io.blocking().read_dir(tmp, dir) catch return null;
    var sum: u64 = 0;
    for e in entries {
        const ext = io.path.extension(e.name);
        if (!e.is_dir
                and ext != ".bsl"
                and ext != ".jsonc"
                and ext != ".h"
                and ext != ".hpp"
                and ext != ".c"
                and ext != ".cpp")
            continue;
        sum +%= hash.rapidhash(e.name, if (e.is_dir) 1 else 0);
    }
    return sum;
}

pub const Stamps = struct {
    units: []Stamp = &.{},
    places: []Place = &.{},
    read_at: i64 = 0,
    /// 调用方知道只有这几个文件可能变了（一直监视着的：热重载的会话）：follow 只看它们。null 是不知道、全查
    only: ?[]const []const u8 = null,
    why: []const u8 = "", // follow 给了 false：因为什么（BASALT_LIVE=why 打出来）

    pub fn take(a: mem.Allocator, prog: *const Program, read_at: i64) Stamps {
        const units = mem.alloc(a, Stamp, prog.units.items.len);
        for *s, i in units, [0..) { s.* = Stamp.of(prog.disk.items[i]); }
        var out: RawList(Place) = .{};
        defer out.deinit(a);
        var it = prog.dirs.iter();
        var tmp = mem.Arena.init(a);
        defer tmp.deinit();
        while (it.next()) |e|
            out.push(a, .{ .path = e.key, .stamp = Stamp.of(e.key), .names = names_in(tmp.allocator(), e.key) });
        for p in prog.packages.items {
            const config = io.path.join(a, p.dir, "package.jsonc");
            out.push(a, .{ .path = config, .stamp = Stamp.of(config) });
        }
        return .{ .units, .places = out.to_owned_slice(a), .read_at };
    }

    // 文字变了的模块一个个交给 edit（第几个模块、新的文字，从 tmp 分配）；它给 false 就停。给 false 是跟不上了
    pub fn follow(self: *Stamps, tmp: mem.Allocator, prog: *const Program, edit: Fn(u32, []const u8) bool) bool {
        if (prog.packages.items[0].c_modules.items.len != 0) return self.lost("this package has C header modules", "");
        // 只看 only 里的：要它们都是模块的文件（里面有包的配置、嵌进来的文件这些别的，就照常全查）。
        // 查一个文件在 Windows 上要几十微秒，几百个模块加文件夹全查一遍是几十毫秒
        const sure = self.only != null;
        var hinted = self.only;
        if (hinted) |paths| {
            var found: usize = 0;
            for path in paths {
                for u, i in prog.units.items, [0..) {
                    if (u.path != path and prog.disk.items[i] != path) continue;
                    found += 1;
                    break;
                }
            }
            if (found != paths.len) hinted = null;
        }
        if (hinted == null) {
            for *d in self.places {
                const now = Stamp.of(d.path, sure);
                if (now == d.stamp) continue;
                const names = d.names ?? return self.lost("changed: ", d.path);
                if ((names_in(tmp, d.path) ?? return self.lost("can't list ", d.path)) != names)
                    return self.lost("files came or went in ", d.path);
                d.stamp = now;
            }
        }
        for *s, i in self.units, [0..) {
            if (prog.units.items[i].is_c) continue;
            if (hinted) |paths| {
                if (!paths.contains(prog.units.items[i].path) and !paths.contains(prog.disk.items[i])) continue;
            }
            const now = Stamp.of(prog.disk.items[i], sure);
            // 刚读完又改的，修改时间可能分不出来：读一遍比
            if (now == s.* and now.modified < self.read_at - 2_000_000_000) continue;
            const text = io.read_file(io.blocking(), tmp, prog.disk.items[i])
                catch return self.lost("can't read ", prog.disk.items[i]);
            if (text != prog.units.items[i].text and !edit(i as u32, text))
                return self.lost("more than function bodies changed in ", prog.disk.items[i]);
            s.* = now;
        }
        return true;
    }

    pub fn lost(self: *Stamps, what: []const u8, path: []const u8) bool {
        self.why = if (path.len == 0) what else fmt.alloc_print(mem.c_allocator(), $"{what}{path}");
        return false;
    }

    /// 读过的每个模块的文件、列过的文件夹、包的配置各写一行（line_same 比）。有一个是刚改的（too_recent）就给它的路径：这次不该留记录
    pub fn record(self: *const Stamps, a: mem.Allocator, prog: *const Program, out: *List(u8)) ?[]const u8 {
        for s, i in self.units, [0..) {
            if (prog.units.items[i].is_c) continue;
            if (too_recent(s, self.read_at)) return prog.disk.items[i];
            put_line(a, out, 'F', s, 0, prog.disk.items[i]);
        }
        for d in self.places {
            if (too_recent(d.stamp, self.read_at)) return if (d.path.len == 0) "." else d.path;
            put_line(a, out, if (d.names != null) 'D' else 'F', d.stamp, d.names ?? 0, d.path);
        }
        return null;
    }
};

// ---------------------------------------------------------------- 写成文字、以后再比

// 修改时间离开始读的时刻这么近（或者更晚）的，分不出是读之前还是读之后改的：记下来的可能是读完以后的样子，那就一直当没变了。
// read_at 只到秒（往前取整），再留 50 ms 盖住文件系统时钟的粒度（Linux 上是一个时钟中断，几毫秒）；时间是整秒的多半是粒度粗的
// 文件系统（FAT 两秒、有的网络盘一秒），留两秒。网络盘的时钟和本机差得多时盖不住（同 git 的索引）
fn too_recent(st: Stamp, read_at: i64) bool {
    const margin: i64 = if (st.modified % 1_000_000_000 == 0) 2_000_000_000 else 50_000_000;
    return st.modified >= read_at - margin;
}

// 一行：种类（F 文件、D 文件夹）、大小、修改时间、文件夹里名字的校验、路径（在最后：里面可以有空格）
fn put_line(a: mem.Allocator, out: *List(u8), kind: u8, st: Stamp, names: u64, path: []const u8) void {
    out.push(kind);
    const rest = fmt.alloc_print(a, $" {st.size} {st.modified} {names} {path}\n");
    out.append_slice(rest);
    mem.free(a, rest);
}

/// 一个文件现在的样子写成一行；没有的也写（大小、时间都是 0：以后多出来就算变了）。false：是刚改的，这次不该留记录。
/// read_at 是开始读以前的时刻（Unix 纳秒）；给 null 是不管新旧（产物：刚写出来的）
pub fn record_file(a: mem.Allocator, out: *List(u8), path: []const u8, read_at: ?i64) bool {
    const st = Stamp.of(path);
    if (read_at) |at| { if (too_recent(st, at)) return false; }
    put_line(a, out, 'F', st, 0, path);
    return true;
}

/// record / record_file 写的一行：现在还一样吗。文件夹的时间变了再比里面的名字（存盘时先写临时文件再改名的不算变）
pub fn line_same(tmp: mem.Allocator, line: []const u8) bool {
    if (line.len < 2) return false;
    var rest = line[2..];
    var nums: [3]u64 = .{ 0, 0, 0 };
    for *n in nums {
        const k = rest.index_of_byte(' ') ?? return false;
        n.* = fmt.parse_int(u64, rest[0..k], 10) catch return false;
        rest = rest[k + 1 ..];
    }
    const now = Stamp.of(rest);
    if (now.size == nums[0] and now.modified == nums[1] as i64) return true;
    if (line[0] != 'D') return false;
    return (names_in(tmp, rest) ?? return false) == nums[2];
}

import std.core.testing;

test "文件夹变没变看里面有哪些源码：先写临时文件再改名的存盘不算，多了少了 .bsl 才算" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var dir = try io.TempDir.create(a, "basalt-stamps-test");
    defer dir.deinit();
    const main = dir.file(al, "main.bsl");
    try io.write_file(io.blocking(), main, "one");
    const was = names_in(al, dir.path).!;
    try io.write_file(io.blocking(), dir.file(al, "main.bsl~"), "two");
    try #expect(names_in(al, dir.path).! == was); // 临时文件
    try io.blocking().rename(dir.file(al, "main.bsl~"), main);
    try #expect(names_in(al, dir.path).! == was);
    try io.write_file(io.blocking(), dir.file(al, "more.bsl"), "");
    try #expect(names_in(al, dir.path).! != was);
}

test fn all_same(tmp: mem.Allocator, text: []const u8) bool {
    var it = text.lines();
    while (it.next()) |line| {
        if (line.len != 0 and !line_same(tmp, line)) return false;
    }
    return true;
}

test "写下来的记录：文件改了、多出来了算变；文件夹只看里面的源码多了少了；刚改的文件不留记录" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var dir = try io.TempDir.create(a, "basalt-stamps-record");
    defer dir.deinit();
    const fs = io.blocking();
    const main = dir.file(al, "main.bsl");
    const none = dir.file(al, "none.bsl");
    try io.write_file(fs, main, "one");
    const written = Stamp.of(main).modified;
    var out = List(u8).init(al);
    defer out.deinit();
    // 开始读的时刻和文件的修改时间挨着（或者更早）：分不出读完以后又改没改，不留；十秒以后才读的留
    try #expect(!record_file(al, &out, main, written) and !record_file(al, &out, main, written - 1_000_000_000));
    try #expect(out.items.len == 0);
    const later = written + 10_000_000_000;
    try #expect(record_file(al, &out, main, later) and record_file(al, &out, none, later));
    put_line(al, &out, 'D', Stamp.of(dir.path), names_in(al, dir.path).!, dir.path);
    try #expect(all_same(al, out.items));
    try io.write_file(fs, dir.file(al, "main.bsl~"), "x"); // 编辑器的临时文件：文件夹的时间变了，里面的源码没变
    try #expect(all_same(al, out.items));
    try io.write_file(fs, none, ""); // 原来没有的文件多出来了
    try #expect(!all_same(al, out.items));
    try fs.delete(none);
    try #expect(all_same(al, out.items));
    try io.write_file(fs, main, "three");
    try #expect(!all_same(al, out.items));
    try #expect(Stamp.of("").modified != 0 and Stamp.of("") == Stamp.of(".")); // 空的路径是当前文件夹
}
