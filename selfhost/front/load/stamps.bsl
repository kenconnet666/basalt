//*
一个 Program 读过的东西后来变没变：每个模块的文件、列过的文件夹（多了少了文件）、包的配置。
一直留着的分析和构建（MCP 的、LSP 的、driver/build/live.bsl）按它跟上磁盘上的改动，不用整个重读：

    var s = Stamps.take(a, &prog, read_at);                       // read_at：开始读以前的时刻（Unix 纳秒）
    if (!s.follow(tmp, &prog, |unit, text| => edit(unit, text))) …  // false：得从头再来

C 头文件翻出来的模块不看；根包自己带 C 头文件的不能跟（头文件之间的 include 没记）。
*//

import std.core.mem;
import std.core.hash;
import std.core.collections.{RawList};
import std.io;

// 文件（夹）的大小和修改时间；没有的是 0
@derive(.eq)
const Stamp = struct {
    size: u64 = 0,
    modified: i64 = 0,

    fn of(path: []const u8) Stamp {
        const st = io.blocking().stat(path) catch return .{};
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
        if (prog.packages.items[0].c_modules.items.len != 0) return false;
        // 只看 only 里的：要它们都是模块的文件（里面有包的配置、嵌进来的文件这些别的，就照常全查）。
        // 查一个文件在 Windows 上要几十微秒，几百个模块加文件夹全查一遍是几十毫秒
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
                const now = Stamp.of(d.path);
                if (now == d.stamp) continue;
                const names = d.names ?? return false;
                if ((names_in(tmp, d.path) ?? return false) != names) return false;
                d.stamp = now;
            }
        }
        for *s, i in self.units, [0..) {
            if (prog.units.items[i].is_c) continue;
            if (hinted) |paths| {
                if (!paths.contains(prog.units.items[i].path) and !paths.contains(prog.disk.items[i])) continue;
            }
            const now = Stamp.of(prog.disk.items[i]);
            // 刚读完又改的，修改时间可能分不出来：读一遍比
            if (now == s.* and now.modified < self.read_at - 2_000_000_000) continue;
            const text = io.read_file(io.blocking(), tmp, prog.disk.items[i]) catch return false;
            if (text != prog.units.items[i].text and !edit(i as u32, text)) return false;
            s.* = now;
        }
        return true;
    }
};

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
