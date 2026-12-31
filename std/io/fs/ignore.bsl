//*
.gitignore：走一个文件夹时哪些不看（同 git、ripgrep 的规矩；规则的读法照 ripgrep 的 ignore/gitignore.rs）。

    var ig = io.Ignore.of(fs, a, root);        // root 所在的仓库：上面几层的 .gitignore、.git/info/exclude 先收进来
    defer ig.deinit();
    ig.enter("");                              // 进一个文件夹：它里面有 .gitignore 就收进来（路径相对 root，用 /）
    if (ig.skips("build", true)) { … }         // 这一项要不要跳过；上面的文件夹已经跳过了的不用再问
    if (ig.covers("build/a.o", false)) { … }   // 随便一个路径：它自己或者上面哪一层被忽略了

自己走文件夹的照这个用；io.walk_unignored 是已经接好的。`.git` 总跳过。
规则：一行一条，# 开头的是注释；! 是“这个要”，后写的盖住先写的，里层的 .gitignore 盖住外层的；结尾的 / 只说文件夹；
开头或者中间有 / 的从那个 .gitignore 所在的文件夹算起，没有的哪一层都算。不读用户自己的全局忽略（core.excludesFile）。
*//

import std.core.mem;
import std.core.collections.{RawList, Set};
import std.core.text.{glob};
import ..path;
import .index.{Io, WalkEntry, exists, read_file, walk};

const Rule = struct {
    dir: []const u8, // 写它的 .gitignore 在哪个文件夹（相对仓库的根，"" 是根）
    pattern: []const u8,
    keep: bool, // !：这个要
    folders: bool, // 只说文件夹
    anywhere: bool, // 没写 /：哪一层的都算，只看名字
};

pub const Ignore = struct {
    a: mem.Allocator,
    arena: *mem.Arena, // 规则、路径都在这里
    fs: Io,
    root: []const u8, // 正在走的文件夹
    inside: []const u8 = "", // 它在仓库里的哪儿（"sub/dir"）；就是仓库的根、不在仓库里是 ""
    rules: RawList(Rule) = .{},
    entered: Set([]const u8) = .{},

    pub fn of(fs: Io, a: mem.Allocator, root: []const u8) Ignore {
        const arena = mem.create(a, mem.Arena);
        arena.* = mem.Arena.init(a);
        const al = arena.allocator();
        var self = Ignore{ .a, .arena, .fs, .root = mem.dupe(al, u8, root) };
        const full = path.absolute(al, root) catch return self;
        var top: []const u8 = full;
        while (!exists(fs, path.join(al, top, ".git"))) {
            const up = path.parent(top);
            if (up.len == 0 or up.len >= top.len) return self; // 不在仓库里：只看它里面的 .gitignore
            top = up;
        }
        const below = mem.dupe(al, u8, full[top.len..].trim("/\\"));
        for *ch in below { if (ch.* == '\\') ch.* = '/'; }
        self.inside = below;
        self.load("", path.join(al, top, ".git/info/exclude"));
        var at: usize = 0; // 上面几层的，由外到里；它自己的等 enter("")
        while (at < below.len) {
            const dir = below[0..if (at == 0) 0 else at - 1];
            self.load(dir, path.join(al, if (dir.len == 0) top else path.join(al, top, dir), ".gitignore"));
            at += (below[at..].index_of("/") ?? below.len - at) + 1;
        }
        return self;
    }

    @arena // 只放内存
    pub fn deinit(self: *Ignore) void {
        self.arena.deinit();
        mem.destroy(self.a, self.arena);
    }

    /// 要看 dir 里面的了（相对 root，"" 是它自己）：它有 .gitignore 就收进来。进过的不再读
    pub fn enter(self: *Ignore, dir: []const u8) void {
        if (self.entered.contains(dir)) return;
        const al = self.arena.allocator();
        const own = mem.dupe(al, u8, dir);
        self.entered.put(al, own);
        const at: []const u8 = if (self.inside.len == 0) own
            else if (own.len == 0) self.inside
            else path.join(al, self.inside, own);
        self.load(at, path.join(al, if (own.len == 0) self.root else path.join(al, self.root, own), ".gitignore"));
    }

    /// 这一项（相对 root）自己要不要跳过；它上面的文件夹不看（走到这里就是没跳过的）
    pub fn skips(self: *const Ignore, item: []const u8, is_dir: bool) bool {
        const name = path.file_name(item);
        if (name == ".git") return true; // 工作树里它是个文件
        var buf: [4096]u8 = undefined;
        var whole = item; // 在仓库里的路径
        if (self.inside.len != 0) {
            const n = self.inside.len + 1 + item.len;
            if (n > buf.len) return false;
            mem.copy(buf[0..self.inside.len], self.inside);
            buf[self.inside.len] = '/';
            mem.copy(buf[self.inside.len + 1 .. n], item);
            whole = buf[0..n];
        }
        var i = self.rules.items.len;
        while (i > 0) { // 后写的、里层的先说了算
            i -= 1;
            const r = &self.rules.items[i];
            if (r.folders and !is_dir) continue;
            if (r.dir.len != 0 and !(whole.len > r.dir.len and whole.starts_with(r.dir) and whole[r.dir.len] == '/'))
                continue;
            const rel = if (r.dir.len == 0) whole else whole[r.dir.len + 1 ..];
            if (glob(r.pattern, if (r.anywhere) name else rel)) return !r.keep;
        }
        return false;
    }

    /// 随便一个路径（相对 root）：它自己或者上面哪一层被忽略了。路上的 .gitignore 没读过的现读
    pub fn covers(self: *Ignore, item: []const u8, is_dir: bool) bool {
        self.enter("");
        for ch, i in item, [0..) {
            if (ch != '/') continue;
            if (self.skips(item[0..i], true)) return true;
            self.enter(item[0..i]);
        }
        return self.skips(item, is_dir);
    }

    fn load(self: *Ignore, dir: []const u8, file: []const u8) void {
        const al = self.arena.allocator();
        const text = read_file(self.fs, al, file) catch return;
        var lines = (if (text.starts_with("\xEF\xBB\xBF")) text[3..] else text).split("\n");
        while (lines.next()) |raw| {
            var line = if (raw.ends_with("\r")) raw[0 .. raw.len - 1] else raw;
            if (line.starts_with("#")) continue;
            while (line.ends_with(" ") and !line.ends_with("\\ ")) line = line[0 .. line.len - 1]; // \ 护着的空格留着
            var r = Rule{ .dir, .pattern = "", .keep = false, .folders = false, .anywhere = false };
            if (line.starts_with("!")) {
                r.keep = true;
                line = line[1..];
            }
            var rooted = false;
            if (line.starts_with("/")) {
                rooted = true;
                line = line[1..];
            }
            if (line.ends_with("/")) {
                r.folders = true;
                line = line[0 .. line.len - 1];
            }
            if (line.len == 0) continue; // 只有 ! 或者 / 的一行什么也不说
            r.pattern = line;
            r.anywhere = !rooted and !line.contains("/");
            self.rules.push(al, r);
        }
    }
};

/// 同 walk，被 .gitignore 忽略的不要（文件夹就不进去）
pub fn walk_unignored(fs: Io, a: mem.Allocator, root: []const u8, skip: ?Fn(WalkEntry) bool = null) ![][]u8 {
    var ig = Ignore.of(fs, a, root);
    defer ig.deinit();
    ig.enter("");
    return walk(fs, a, root, |e| => {
        if (ig.skips(e.path, e.is_dir)) return true;
        if (skip) |f| { if (f(e)) return true; }
        if (e.is_dir) ig.enter(e.path);
        return false;
    });
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .index.{TempDir, blocking, write_file, free_walk};

// 一份 .gitignore 对一个路径（照 ripgrep 的 gitignore.rs 里的用例）
test fn ignored(rules: []const u8, item: []const u8, is_dir: bool) !bool {
    const a = testing.allocator();
    var tmp = try TempDir.create(a, "basalt-ignore");
    defer tmp.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    try write_file(blocking(), tmp.file(arena.allocator(), ".gitignore"), rules);
    var ig = Ignore.of(blocking(), a, tmp.path);
    defer ig.deinit();
    ig.enter("");
    return ig.skips(item, is_dir);
}

test ".gitignore 的规则：哪些忽略" {
    const Case = struct { rules: []const u8, item: []const u8, dir: bool = false };
    for x in [_]Case{
        .{ .rules = "months", .item = "months" }, .{ .rules = "*.lock", .item = "Cargo.lock" },
        .{ .rules = "*.rs", .item = "src/main.rs" }, .{ .rules = "src/*.rs", .item = "src/main.rs" },
        .{ .rules = "/*.c", .item = "cat-file.c" }, .{ .rules = "!src/main.rs\n*.rs", .item = "src/main.rs" },
        .{ .rules = "foo/", .item = "foo", .dir = true }, .{ .rules = "**/foo", .item = "src/foo" },
        .{ .rules = "**/foo/**", .item = "src/foo/bar" }, .{ .rules = "abc/**", .item = "abc/x/y/z" },
        .{ .rules = "a/**/b", .item = "a/x/y/b" },
        .{ .rules = "\\!xy", .item = "!xy" },
        .{ .rules = "\\#foo", .item = "#foo" },
        .{ .rules = "target", .item = "grep/target" }, .{ .rules = "foo/", .item = "xyz/foo", .dir = true },
        .{ .rules = "node_modules/ ", .item = "node_modules", .dir = true },
        .{ .rules = "**/", .item = "foo/bar", .dir = true },
        .{ .rules = "path1/*", .item = "path1/foo" },
        .{ .rules = ".a/b", .item = ".a/b" },
        .{ .rules = "\\[", .item = "[" },
        .{ .rules = ".venv\n!", .item = "a/.venv" }, .{ .rules = "*.tmp\r\n", .item = "a/x.tmp" },
        .{ .rules = "\xEF\xBB\xBFfoo", .item = "foo" }, .{ .rules = "", .item = ".git", .dir = true }
    } {
        try #expect(try ignored(x.rules, x.item, x.dir));
    }
}

test ".gitignore 的规则：哪些不忽略" {
    const Case = struct { rules: []const u8, item: []const u8, dir: bool = false };
    for x in [_]Case{
        .{ .rules = "amonths", .item = "months" }, .{ .rules = "/src/*.rs", .item = "src/grep/src/main.rs" },
        .{ .rules = "/*.c", .item = "mozilla-sha1/sha1.c" }, .{ .rules = "*.rs\n!src/main.rs", .item = "src/main.rs" },
        .{ .rules = "foo/", .item = "foo" }, .{ .rules = "**/foo/**", .item = "wat/src/afoo/bar/baz" },
        .{ .rules = "#foo", .item = "#foo" },
        .{ .rules = "\n\n\n", .item = "foo" },
        .{ .rules = "foo/**", .item = "foo", .dir = true },
        .{ .rules = "!/bar", .item = "foo/bar" }, .{ .rules = "*\n!**/", .item = "foo", .dir = true },
        .{ .rules = "path1/*", .item = "path2/path1/foo" },
        .{ .rules = "s*.rs", .item = "src/foo.rs" },
        .{ .rules = "!", .item = "a/x.tmp" }
    } {
        try #expect(!(try ignored(x.rules, x.item, x.dir)));
    }
}

test "从仓库里的一个文件夹走：上面几层的规则算数，里层的 ! 能要回来；covers 看上面哪一层被忽略了" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try TempDir.create(a, "basalt-ignore-walk");
    defer tmp.deinit();
    const fs = blocking();
    for dir in [_][]const u8{ ".git/info", "app/src/gen", "app/out/deep", "app/keep" } {
        try fs.make_path(tmp.file(al, dir));
    }
    const files = [_][2][]const u8{
        .{ ".gitignore", "out/\n*.log\n/app/top.txt\n" },
        .{ ".git/info/exclude", "secret\n" },
        .{ "app/keep/.gitignore", "!*.log\n" },
        .{ "app/src/.gitignore", "gen\n" },
        .{ "app/src/a.bsl", "" },
        .{ "app/src/gen/g.bsl", "" },
        .{ "app/out/deep/x", "" },
        .{ "app/keep/k.log", "" }, .{ "app/b.log", "" }, .{ "app/top.txt", "" }, .{ "app/secret", "" }
    };
    for f in files { try write_file(fs, tmp.file(al, f[0]), f[1]); }
    const got = try walk_unignored(fs, a, tmp.file(al, "app"), null);
    defer free_walk(a, got);
    try #expect(got.len == 4 and got[0] == "keep/.gitignore" and got[1] == "keep/k.log");
    try #expect(got[2] == "src/.gitignore" and got[3] == "src/a.bsl");
    var ig = Ignore.of(fs, a, tmp.file(al, "app"));
    defer ig.deinit();
    try #expect(ig.covers("out/deep/x", false) and ig.covers("src/gen/g.bsl", false) and ig.covers("b.log", false));
    try #expect(!ig.covers("keep/k.log", false) and !ig.covers("src/a.bsl", false));
}
