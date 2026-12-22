//*
一个 Program 读过的东西后来变没变：每个模块的文件、列过的文件夹（多了少了文件）、包的配置。
一直留着的分析和构建（MCP 的、LSP 的、driver/build/live.bsl）按它跟上磁盘上的改动，不用整个重读：

    var s = Stamps.take(a, &prog, read_at);                       // read_at：开始读以前的时刻（Unix 纳秒）
    if (!s.follow(tmp, &prog, |unit, text| => edit(unit, text))) …  // false：得从头再来

C 头文件翻出来的模块不看；根包自己带 C 头文件的不能跟（头文件之间的 include 没记）。
*//

import std.core.mem;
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

const Place = struct { path: []const u8, stamp: Stamp };

pub const Stamps = struct {
    units: []Stamp = &.{},
    places: []Place = &.{},
    read_at: i64 = 0,

    pub fn take(a: mem.Allocator, prog: *const Program, read_at: i64) Stamps {
        const units = mem.alloc(a, Stamp, prog.units.items.len);
        for *s, i in units, [0..) { s.* = Stamp.of(prog.disk.items[i]); }
        var out: RawList(Place) = .{};
        defer out.deinit(a);
        var it = prog.dirs.iter();
        while (it.next()) |e| out.push(a, .{ .path = e.key, .stamp = Stamp.of(e.key) });
        for p in prog.packages.items {
            const config = io.path.join(a, p.dir, "package.jsonc");
            out.push(a, .{ .path = config, .stamp = Stamp.of(config) });
        }
        return .{ .units, .places = out.to_owned_slice(a), .read_at };
    }

    // 文字变了的模块一个个交给 edit（第几个模块、新的文字，从 tmp 分配）；它给 false 就停。给 false 是跟不上了
    pub fn follow(self: *Stamps, tmp: mem.Allocator, prog: *const Program, edit: Fn(u32, []const u8) bool) bool {
        if (prog.packages.items[0].c_modules.items.len != 0) return false;
        for d in self.places {
            if (!(Stamp.of(d.path) == d.stamp)) return false;
        }
        for *s, i in self.units, [0..) {
            if (prog.units.items[i].is_c) continue;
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
