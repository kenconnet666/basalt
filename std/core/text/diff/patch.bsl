//*
统一格式的补丁（diff -u、git diff、diff.unified 写出来的）：读进来、打上去、倒着打。行号对不上就在附近找，上下文对不上就少看一两行（同 GNU patch）。

    var bad: diff.Bad = .{};
    var p = diff.Patch.parse(a, text, &bad) catch { cli.fail($"fix.patch:{bad.line}: {bad.what}"); };
    defer p.deinit();
    for f in p.files.items {                        // f.old、f.new 是两边的名字，多半带着 a/、b/
        var done = p.apply(a, f, before, .{});      // .{ .reverse = true } 是撤掉
        defer done.deinit(a);
        … done.text … done.failed() …               // 打不上的那几段跳过，别的照打；每段打在哪见 done.places
    }

只管文字：git 的改名、权限、二进制补丁那些行跳过。2026-12-29 从一个试写的 patch 工具搬来（自己定的）：拿仓库最近 930 处改动和 git 互相打过。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.List;
import std.core.testing;

pub const Patch = struct {
    files: List(File),
    blocks: List(Block),
    lines: List(Line),
    names: mem.Arena, // 带引号的文件名（git 把不是 ASCII 的写成 \344 这样）解开了放这

    pub const File = struct {
        old: []const u8, // 没有文件头的补丁（diff.unified 直接给的）是空的
        new: []const u8,
        from: u32, // blocks 里的哪几段
        to: u32,

        pub fn is_new(self: File) bool { return self.old == "/dev/null"; }
        pub fn is_deleted(self: File) bool { return self.new == "/dev/null"; }
    };

    pub const Block = struct {
        old_at: u32, // 第几行起（从 1 数；一行都没有时是它前面那一行）
        old_count: u32,
        new_at: u32,
        new_count: u32,
        from: u32, // lines 里的哪几行
        to: u32,
    };

    pub const Line = struct {
        kind: Kind,
        text: []const u8, // 带着换行；文件末尾没有换行的那一行不带

        pub const Kind = enum { same, gone, added };
    };

    /// 读一份补丁，几个文件的都行；不是补丁的行（说明的文字、git 的 index …）跳过。字都指着 text，它要一直在。
    /// 读不懂时是 error.bad_patch，bad 里是第几行、为什么
    pub fn parse(a: mem.Allocator, text: []const u8, bad: *Bad) !Patch {
        var p = Patch{ .files = .init(a), .blocks = .init(a), .lines = .init(a), .names = .init(a) };
        errdefer p.deinit();
        var r = Reader{ .text };
        while (r.peek()) |line| {
            r.skip(line);
            if (line.starts_with("--- ")) {
                const next = r.peek() ?? break;
                if (!next.starts_with("+++ ")) continue;
                r.skip(next);
                p.add_file(p.name_in(line), p.name_in(next));
            } else if (line.starts_with("@@ -")) {
                if (p.files.len() == 0) p.add_file("", "");
                var b = block_head(line) ?? return bad.at(r.line, "this @@ line has no '-line,count +line,count'");
                b.from = p.lines.len() as u32;
                try p.block_lines(&r, b, bad);
                b.to = p.lines.len() as u32;
                p.blocks.push(b);
                p.files.items[^1].to += 1;
            }
        }
        return p;
    }

    pub fn deinit(self: *Patch) void {
        self.files.deinit();
        self.blocks.deinit();
        self.lines.deinit();
        self.names.deinit();
    }

    pub fn blocks_of(self: *const Patch, f: File) []const Block { return self.blocks.items[f.from..f.to]; }
    pub fn lines_of(self: *const Patch, b: Block) []const Line { return self.lines.items[b.from..b.to]; }

    fn add_file(self: *Patch, old: []const u8, new: []const u8) void {
        const n = self.blocks.len() as u32;
        self.files.push(.{ .old, .new, .from = n, .to = n });
    }

    // "--- a/src/x.c\t2026-01-01 00:00:00" 里的名字；git 把有特别字符的写成 "a/\344\270\255.txt"
    fn name_in(self: *Patch, line: []const u8) []const u8 {
        const rest = line[4..].trim_end("\r\n");
        if (!rest.starts_with("\"")) return if (rest.index_of("\t")) |i| rest[0..i] else rest;
        const out = mem.alloc(self.names.allocator(), u8, rest.len);
        var n: usize = 0;
        var i: usize = 1;
        while (i < rest.len and rest[i] != '"') : (n += 1) {
            var c = rest[i];
            i += 1;
            if (c == '\\' and i < rest.len) {
                c = rest[i];
                i += 1;
                if (c >= '0' and c <= '3' and i + 2 <= rest.len) {
                    c = (c - '0') << 6 | (rest[i] & 7) << 3 | (rest[i + 1] & 7);
                    i += 2;
                } else {
                    c = switch (c) { 'n' => '\n', 't' => '\t', 'r' => '\r', else => c };
                }
            }
            out[n] = c;
        }
        return out[0..n];
    }

    fn block_lines(self: *Patch, r: *Reader, b: Block, bad: *Bad) !void {
        var old = b.old_count;
        var new = b.new_count;
        while (old > 0 or new > 0) {
            const line = r.peek() ?? return bad.at(r.line, "the patch ends in the middle of a block");
            r.skip(line);
            const kind: Line.Kind = switch (line[0]) {
                ' ', '\n', '\r' => .same, // 有的编辑器把空行前面的空格去掉了
                '-' => .gone,
                '+' => .added,
                '\\' => { self.no_newline(); continue; },
                else => return bad.at(r.line, "a line in a block starts with ' ', '-' or '+'"),
            };
            if ((kind != .added and old == 0) or (kind != .gone and new == 0))
                return bad.at(r.line, "the block has more lines than its @@ line says");
            if (kind != .added) old -= 1;
            if (kind != .gone) new -= 1;
            self.lines.push(.{ .kind, .text = if (line[0] in .{ '\n', '\r' }) line else line[1..] });
        }
        if (r.peek()) |line| {
            if (line[0] == '\\') { r.skip(line); self.no_newline(); }
        }
    }

    // "\ No newline at end of file"：上一行其实没有换行
    fn no_newline(self: *Patch) void {
        if (self.lines.len() == 0) return;
        const last = &self.lines.items[^1];
        last.text = last.text.strip_suffix("\n") ?? last.text;
    }

    pub const Options = struct {
        fuzz: u32 = 2, // 上下文最多少看几行
        reverse: bool = false, // 倒着打：把改好的变回原来的
    };

    /// 一段打在第几行、和它说的差几行、少看了几行上下文
    pub const Place = struct { line: u32, offset: i32, fuzz: u32 };

    pub const Applied = struct {
        text: []u8,
        places: []?Place, // 和 blocks_of(f) 一一对应；打不上的是 null

        pub fn deinit(self: *Applied, a: mem.Allocator) void {
            mem.free(a, self.text);
            mem.free(a, self.places);
        }

        /// 几段没打上
        pub fn failed(self: *const Applied) usize { return self.places.count_where(|p| => p == null); }
    };

    /// 把 f 的几段打到 before 上；打不上的跳过，别的照打。结果从 a 分配
    pub fn apply(self: *const Patch, a: mem.Allocator, f: File, before: []const u8, o: Options) Applied {
        const blocks = self.blocks_of(f);
        var lines = split_lines(a, before);
        defer lines.deinit();
        var out: List(u8) = .init(a);
        const places = mem.alloc(a, ?Place, blocks.len);
        var done: usize = 0; // before 的前几行写出去了
        var drift: i64 = 0; // 上一段差了几行，下一段多半也差这些
        for b, *place in blocks, places {
            const all = self.lines_of(b);
            place.* = null;
            const .{ count, said } = if (o.reverse) .{ b.new_count, b.new_at } else .{ b.old_count, b.old_at };
            const at_least = if (count == 0) said else said -| 1;
            for fuzz in [0 .. o.fuzz + 1) {
                const .{ lead, tail } = less_context(all, fuzz);
                if (fuzz > 0 and lead < fuzz and tail < fuzz) break; // 没有更多的上下文可省了
                const kept = all[lead .. all.len - tail];
                const at = find_block(
                    lines.items, kept, done, at_least as i64 + lead as i64 + drift, o.reverse
                ) ?? continue;
                drift = at as i64 - lead as i64 - at_least as i64;
                place.* = .{ .line = (at + 1) as u32, .offset = drift as i32, .fuzz };
                for l in lines.items[done..at] { out.append_slice(l); }
                done = at;
                for l in kept {
                    switch (role(l.kind, o.reverse)) {
                        .same => { out.append_slice(lines.items[done]); done += 1; },
                        .gone => done += 1,
                        .added => out.append_slice(l.text),
                    }
                }
                break;
            }
        }
        for l in lines.items[done..] { out.append_slice(l); }
        return .{ .text = out.to_owned_slice(), .places };
    }
};

/// 补丁读不懂：第几行、为什么
pub const Bad = struct {
    line: u32 = 0,
    what: []const u8 = "",

    fn at(self: *Bad, line: u32, what: []const u8) anyerror {
        self.* = .{ .line, .what };
        return error.bad_patch;
    }
};

const Reader = struct {
    text: []const u8,
    at: usize = 0,
    line: u32 = 0,

    fn peek(self: *const Reader) ?[]const u8 {
        if (self.at >= self.text.len) return null;
        const rest = self.text[self.at..];
        return rest[0..if (rest.index_of("\n")) |i| i + 1 else rest.len];
    }

    fn skip(self: *Reader, line: []const u8) void {
        self.at += line.len;
        self.line += 1;
    }
};

fn split_lines(a: mem.Allocator, text: []const u8) List([]const u8) {
    var out: List([]const u8) = .init(a);
    var r = Reader{ .text };
    while (r.peek()) |line| { r.skip(line); out.push(line); }
    return out;
}

// "@@ -12,3 +14 @@ fn main() void {"
fn block_head(line: []const u8) ?Patch.Block {
    var words = line[3..].split(" ");
    const .{ old_at, old_count } = spot(words.next() ?? return null, '-') ?? return null;
    const .{ new_at, new_count } = spot(words.next() ?? return null, '+') ?? return null;
    return .{ .old_at, .old_count, .new_at, .new_count, .from = 0, .to = 0 };
}

fn spot(word: []const u8, sign: u8) ?.{ u32, u32 } {
    if (word.len < 2 or word[0] != sign) return null;
    const .{ .head = at, .tail = count } = word[1..].split_once(",") ?? .{ .head = word[1..], .tail = "1" };
    return .{ fmt.parse_int(u32, at, 10) catch return null, fmt.parse_int(u32, count, 10) catch return null };
}

fn role(k: Patch.Line.Kind, reverse: bool) Patch.Line.Kind {
    if (!reverse) return k;
    return switch (k) { .same => .same, .gone => .added, .added => .gone };
}

// 少看 fuzz 行上下文：头、尾各去掉几行（只去没改的）
fn less_context(lines: []const Patch.Line, fuzz: u32) .{ usize, usize } {
    var lead: usize = 0;
    while (lead < fuzz as usize and lead < lines.len and lines[lead].kind == .same) lead += 1;
    var tail: usize = 0;
    while (tail < fuzz as usize and tail + lead < lines.len and lines[lines.len - 1 - tail].kind == .same) tail += 1;
    return .{ lead, tail };
}

// 从 want 起往两头找，不早于 done
fn find_block(have: []const []const u8, block: []const Patch.Line, done: usize, want: i64, reverse: bool) ?usize {
    const top = have.len as i64;
    for d in [0 .. top + 1) {
        for at in [_]i64{ want - d, want + d } {
            if (at >= done as i64 and at <= top and fits(have[at as usize ..], block, reverse)) return at as usize;
        }
    }
    return null;
}

fn fits(have: []const []const u8, block: []const Patch.Line, reverse: bool) bool {
    var i: usize = 0;
    for l in block {
        if (role(l.kind, reverse) == .added) continue;
        if (i >= have.len or have[i] != l.text) return false;
        i += 1;
    }
    return true;
}

fn check(before: []const u8, text: []const u8, want: []const u8, o: Patch.Options) !void {
    const a = testing.allocator();
    var bad: Bad = .{};
    var p = try Patch.parse(a, text, &bad);
    defer p.deinit();
    var got = p.apply(a, p.files.items[0], before, o);
    defer got.deinit(a);
    try #expect(got.text == want);
}

const small = "--- a/x\n+++ b/x\n@@ -1,3 +1,4 @@\n a\n-b\n+B\n+BB\n c\n";

test "补丁：打上、倒着打、挪了地方、上下文变了" {
    try check("a\nb\nc\n", small, "a\nB\nBB\nc\n", .{});
    try check("a\nB\nBB\nc\n", small, "a\nb\nc\n", .{ .reverse = true });
    try check("0\n0\na\nb\nc\n", small, "0\n0\na\nB\nBB\nc\n", .{});
    try check("a\nb\nX\n", small, "a\nB\nBB\nX\n", .{}); // 少看一行上下文
    try check("a\nx\nc\n", small, "a\nx\nc\n", .{}); // 打不上：不动
}

test "补丁：末尾没有换行；新文件；没有文件头" {
    const p = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n\\ No newline at end of file\n+a\n";
    try check("a", p, "a\n", .{});
    try check("a\n", p, "a", .{ .reverse = true });
    try check("", "--- /dev/null\n+++ b/x\n@@ -0,0 +1,2 @@\n+a\n+b\n", "a\nb\n", .{});
    try check("a\nb\n", "@@ -1,0 +2 @@\n+x\n", "a\nx\nb\n", .{});
}

test "补丁：不对的说哪一行；几个文件、带引号的名字" {
    const a = testing.allocator();
    var bad: Bad = .{};
    try #expect_error(error.bad_patch, Patch.parse(a, "--- a\n+++ b\n@@ -1,2 +1 @@\n a\n?\n", &bad));
    try #expect(bad.line == 5);
    var p = try Patch.parse(a, "diff --git a/x b/x\nindex 1..2 100644\n" ++ small
        ++ "--- \"a/\\344\\270\\255 \\\"1\\\".txt\"\n+++ /dev/null\n@@ -1 +0,0 @@\n-z\n", &bad);
    defer p.deinit();
    try #expect(p.files.len() == 2 and p.files.items[1].old == "a/中 \"1\".txt" and p.files.items[1].is_deleted());
    try #expect(p.blocks_of(p.files.items[1]).len == 1);
}

test "补丁：diff.unified 写的都打得上、倒得回来" {
    const a = testing.allocator();
    const texts = [_][]const u8{
        "", "a\n", "a", "a\nb\nc\nd\ne\nf\ng\nh\ni\n", "a\nc\nd\nE\nf\ng\nh\ni\nj", "foo\n", "barfoo\n"
    };
    for old in texts {
        for new in texts {
            for context in [0 .. 4 as usize) {
                const text = try unified(a, old, new, context);
                defer mem.free(a, text);
                if (text.len == 0) continue;
                try check(old, text, new, .{});
                try check(new, text, old, .{ .reverse = true });
            }
        }
    }
}
