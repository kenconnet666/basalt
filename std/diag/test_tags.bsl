//*
按标签选测试（docs/build.md 第 3 节；用户 2026-12-12 定：测试打一个或几个标签，跑的时候按标签选，可以多选、可以去掉一些）。
测试的标签：`@tag(.ci, .net)`（用户同一天定统一成这一种写法：原来的 @slow / @serial 是 slow / serial 标签）；用例语料里写 `// #tags: ci, net`。
运行器认的两个：slow（默认不跑）、serial（等并行的都跑完再一个个跑）。
选法：`--tags=ci,net,!slow,!blocking`（可以写几个 `--tags=`，合在一起）——不带 `!` 的取并集（有其中一个标签的才跑；
一个都没写就是全部），带 `!` 的去掉（有其中一个就不跑）。没写 `--tags=` 时默认去掉 slow（`--slow` 连它们一起跑）。
测试的运行器（std.core.diag.runner）、基准的运行器（bench）、basalt test-cases 都照这个选。
*//

import std.core.mem;
import std.core.collections.{RawList};

pub const TagFilter = struct {
    include: RawList([]const u8) = .{},
    exclude: RawList([]const u8) = .{},
    explicit: bool = false, // 写过 --tags=
    all: bool = false, // --slow：不默认去掉 slow

    pub fn deinit(self: *TagFilter, a: mem.Allocator) void {
        self.include.deinit(a);
        self.exclude.deinit(a);
    }

    // 认一个命令行参数：--tags=…、--slow 是 true（参数切片要活得比它久）
    pub fn arg(self: *TagFilter, a: mem.Allocator, x: []const u8) bool {
        if (x == "--slow") {
            self.all = true;
            return true;
        }
        if (!x.starts_with("--tags=")) return false;
        self.explicit = true;
        var it = x["--tags=".len..].split(",");
        while (it.next()) |raw| {
            const t = raw.trim();
            if (t.starts_with("!")) {
                if (t.len > 1) self.exclude.push(a, t[1..].trim());
            } else if (t.len > 0) {
                self.include.push(a, t);
            }
        }
        return true;
    }

    // tags 是逗号分开的标签（生成的测试表里的那样）
    pub fn selects(self: *const TagFilter, tags: []const u8) bool {
        if (self.include.items.len > 0) {
            var hit = false;
            for t in self.include.items { hit = hit or has(tags, t); }
            if (!hit) return false;
        }
        for t in self.exclude.items {
            if (has(tags, t)) return false;
        }
        if (!self.explicit and !self.all and has(tags, "slow")) return false;
        return true;
    }

    // 跳过的说明：默认去掉 slow 时提示怎么跑它们
    pub fn hint(self: *const TagFilter) []const u8 {
        return if (self.explicit or self.all) "not selected by --tags" else "slow; --slow or --tags=… runs them";
    }
};

// 逗号分开的标签里有没有 tag
pub fn has(tags: []const u8, tag: []const u8) bool {
    var it = tags.split(",");
    while (it.next()) |t| {
        if (t.trim() == tag) return true;
    }
    return false;
}
