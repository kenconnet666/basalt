//*
三方合并：两边都从 base 改出来，各改各的地方直接并上，两边改成一样的只算一次，改到一处又不一样的是冲突（同 git merge-file，照它的规矩：
挨着的也算一处；冲突里两边写得一样的行拿出来；隔着三行以内、或者隔着的没有字母数字的两处冲突并成一处）。

    var m = try diff.Merge.init(a, base, ours, theirs);
    defer m.deinit();
    const text = m.text(a, .{ .ours = "main", .theirs = "topic" });   // 冲突的地方夹上 <<<<<<< ======= >>>>>>>
    if (m.conflicts() > 0) …

要自己定的（合并窗口、“都用这边的”）：m.pieces 是一段段从哪来，把 .conflict 改成 .ours / .theirs 再要 text。
2026-12-29 从一个试写的合并工具搬来（自己定的）：拿仓库最近的改动一个个从现在的文件里撤掉，和 git merge-file 逐字节比过。
*//

import std.core.mem;
import std.core.math.num;
import std.core.testing;
import std.core.math.random.{Random};
import std.core.text.ascii;
import std.core.collections.{List, RawList};

pub const Merge = struct {
    a: mem.Allocator,
    base: Side,
    ours: Side,
    theirs: Side,
    pieces: List(Piece),

    /// 几行（从 0 数，不含 to）
    pub const Lines = struct {
        from: u32,
        to: u32,

        pub fn len(self: Lines) u32 { return self.to - self.from; }
    };

    /// 合出来的一段：用哪边的，三边各是哪几行
    pub const Piece = struct {
        kind: Kind,
        base: Lines,
        ours: Lines,
        theirs: Lines,

        /// same：都没改；ours、theirs：只有那边改了；both：两边改成一样的；conflict：要人挑
        pub const Kind = enum { same, ours, theirs, both, conflict };
    };

    /// 冲突的标记上写的名字；base 给了的话中间带上原来的样子（||||||| 那一段，同 git 的 diff3）
    pub const Labels = struct { ours: []const u8 = "ours", base: ?[]const u8 = null, theirs: []const u8 = "theirs" };

    pub fn init(a: mem.Allocator, base: []const u8, ours: []const u8, theirs: []const u8) !Merge {
        var self = Merge{
            .a,
            .base = .init(a, base),
            .ours = .init(a, ours),
            .theirs = .init(a, theirs),
            .pieces = .init(a)
        };
        errdefer self.deinit();
        const left = try lines_resting(a, base, ours, .histogram, .low);
        defer mem.free(a, left);
        const right = try lines_resting(a, base, theirs, .histogram, .low);
        defer mem.free(a, right);
        try self.join(left, right);
        self.close_up();
        return self;
    }

    pub fn deinit(self: *Merge) void {
        self.base.starts.deinit(self.a);
        self.ours.starts.deinit(self.a);
        self.theirs.starts.deinit(self.a);
        self.pieces.deinit();
    }

    /// 还有几处冲突
    pub fn conflicts(self: *const Merge) usize {
        return self.pieces.items.count_where(|p| => p.kind == .conflict);
    }

    /// 合好的文字，从 a 分配
    pub fn text(self: *const Merge, a: mem.Allocator, labels: Labels) []u8 {
        var out: List(u8) = .init(a);
        for p in self.pieces.items {
            switch (p.kind) {
                .same, .ours, .both => out.append_slice(self.ours.lines(p.ours)),
                .theirs => out.append_slice(self.theirs.lines(p.theirs)),
                .conflict => {
                    out.print($"<<<<<<< {labels.ours}\n");
                    whole_lines(&out, self.ours.lines(p.ours));
                    if (labels.base) |name| {
                        out.print($"||||||| {name}\n");
                        whole_lines(&out, self.base.lines(p.base));
                    }
                    out.append_slice("=======\n");
                    whole_lines(&out, self.theirs.lines(p.theirs));
                    out.print($">>>>>>> {labels.theirs}\n");
                },
            }
        }
        return out.to_owned_slice();
    }

    // 两串改动按 base 的行号一起往下走，碰到一起的并成一段
    fn join(self: *Merge, left: []const Hunk, right: []const Hunk) !void {
        var i: usize = 0;
        var j: usize = 0;
        var at = Spot{};
        while (i < left.len or j < right.len) {
            const from = #min(
                if (i < left.len) left[i].old_start else num.max_of(u32),
                if (j < right.len) right[j].old_start else num.max_of(u32)
            );
            self.keep(&at, from);
            // 挨着的也算碰到一起（同 git）：一边改了第 3 行、一边在第 3 行后面加，先后说不准
            var end = from;
            const i0 = i;
            const j0 = j;
            while (true) {
                if (i < left.len and left[i].old_start <= end) { end = #max(end, left[i].old_end); i += 1; }
                else if (j < right.len and right[j].old_start <= end) { end = #max(end, right[j].old_end); j += 1; }
                else break;
            }
            const base = Lines{ .from = at.base, .to = end };
            const ours = Lines{ .from = at.ours, .to = reach(left[i0..i], at.ours, at.base, end) };
            const theirs = Lines{ .from = at.theirs, .to = reach(right[j0..j], at.theirs, at.base, end) };
            if (j == j0) self.add(.ours, base, ours, theirs)
            else if (i == i0) self.add(.theirs, base, ours, theirs)
            else if (self.ours.lines(ours) == self.theirs.lines(theirs)) self.add(.both, base, ours, theirs)
            else try self.split(base, ours, theirs);
            at = .{ .base = end, .ours = ours.to, .theirs = theirs.to };
        }
        self.keep(&at, (self.base.starts.items.len - 1) as u32);
    }

    // 三边都没改的，一直到 base 的第 to 行
    fn keep(self: *Merge, at: *Spot, to: u32) void {
        const n = to - at.base;
        if (n == 0) return;
        self.add(
            .same, .{ .from = at.base, .to }, .{ .from = at.ours, .to = at.ours + n },
            .{ .from = at.theirs, .to = at.theirs + n }
        );
        at.* = .{ .base = to, .ours = at.ours + n, .theirs = at.theirs + n };
    }

    fn add(self: *Merge, kind: Piece.Kind, base: Lines, ours: Lines, theirs: Lines) void {
        self.pieces.push(.{ .kind, .base, .ours, .theirs });
    }

    // 两边写得一样的行从冲突里拿出来，剩下的才是要人挑的；原来的样子记在第一处
    fn split(self: *Merge, base: Lines, ours: Lines, theirs: Lines) !void {
        const hunks = try lines_resting(self.a, self.ours.lines(ours), self.theirs.lines(theirs), .histogram, .low);
        defer mem.free(self.a, hunks);
        var b = base;
        const none_left = Lines{ .from = base.to, .to = base.to };
        var o = ours.from;
        var t = theirs.from;
        for h in hunks {
            const o1 = ours.from + h.old_start;
            const t1 = theirs.from + h.new_start;
            if (o1 > o)
                self.add(.both, .{ .from = b.from, .to = b.from }, .{ .from = o, .to = o1 }, .{ .from = t, .to = t1 });
            o = ours.from + h.old_end;
            t = theirs.from + h.new_end;
            self.add(.conflict, b, .{ .from = o1, .to = o }, .{ .from = t1, .to = t });
            b = none_left;
        }
        if (o < ours.to) self.add(.both, none_left, .{ .from = o, .to = ours.to }, .{ .from = t, .to = theirs.to });
    }

    // 挨得近的两处冲突并成一处：中间只有三行以内，或者全是括号、空行
    fn close_up(self: *Merge) void {
        var n: usize = 0; // 前 n 段是理好的
        const all = self.pieces.items;
        for p in all {
            if (p.kind == .conflict and n >= 2 and all[n - 2].kind == .conflict and self.is_thin(all[n - 1])) {
                const last = &all[n - 2];
                last.base.to = p.base.to;
                last.ours.to = p.ours.to;
                last.theirs.to = p.theirs.to;
                n -= 1;
                continue;
            }
            all[n] = p;
            n += 1;
        }
        self.pieces.truncate(n);
    }

    fn is_thin(self: *const Merge, p: Piece) bool {
        return p.kind in .{ .both, .same } and (p.ours.len() <= 3 or !self.ours.lines(p.ours).any(ascii.is_alnum));
    }
};

const Spot = struct { base: u32 = 0, ours: u32 = 0, theirs: u32 = 0 };

const Side = struct {
    text: []const u8,
    starts: RawList(usize),

    fn init(a: mem.Allocator, text: []const u8) Side { return .{ .text, .starts = line_starts(a, text) }; }

    pub fn lines(self: *const Side, r: Merge.Lines) []const u8 {
        return self.text[self.starts.items[r.from]..self.starts.items[r.to]];
    }
};

// 改了的几段（都在这一处里）以后，base 的第 end 行对着这一边的第几行；at、base 是这一处开头的行
fn reach(hunks: []const Hunk, at: u32, base: u32, end: u32) u32 {
    if (hunks.len == 0) return at + (end - base);
    return hunks[^1].new_end + (end - hunks[^1].old_end);
}

// 最后一行没有换行的补上：后面还要写标记
fn whole_lines(out: *List(u8), text: []const u8) void {
    out.append_slice(text);
    if (text.len > 0 and text[^1] != '\n') out.push('\n');
}

fn check(base: []const u8, ours: []const u8, theirs: []const u8, want: []const u8, conflicts: usize) !void {
    const a = testing.allocator();
    var m = try Merge.init(a, base, ours, theirs);
    defer m.deinit();
    const got = m.text(a, .{});
    defer mem.free(a, got);
    try #expect(got == want);
    try #expect(m.conflicts() == conflicts);
}

test "三方合并：各改各的" {
    try check("a\nb\nc\nd\ne\n", "A\nb\nc\nd\ne\n", "a\nb\nc\nd\nE\n", "A\nb\nc\nd\nE\n", 0);
    try check("a\nb\nc\n", "a\nb\nc\n", "a\nc\n", "a\nc\n", 0);
    try check("", "", "x\n", "x\n", 0);
    try check("a\nb\nc\n", "a\nX\nc\n", "a\nX\nc\n", "a\nX\nc\n", 0); // 两边改成一样的
}

test "三方合并：改到一处" {
    try check("a\nb\nc\n", "a\nX\nc\n", "a\nY\nc\n", "a\n<<<<<<< ours\nX\n=======\nY\n>>>>>>> theirs\nc\n", 1);
    try check("a\n", "a\nX", "a\nY", "a\n<<<<<<< ours\nX\n=======\nY\n>>>>>>> theirs\n", 1);
    try check("a\nb\nc\n", "a\nB\nc\n", "a\nb\nx\nc\n", "a\n<<<<<<< ours\nB\n=======\nb\nx\n>>>>>>> theirs\nc\n", 1); // 挨着
}

test "三方合并：一边删了一项、一边紧跟着加了一项：滑得开的不算冲突（和 git merge-file 对过）" {
    try check( // 新加的和后面那一项头两行一样，往下滑得比删掉的远
        "[\n{\n a\n},\n{\n k\n b\n},\n]\n",
        "[\n{\n a\n},\n{\n k\n n\n},\n{\n k\n b\n},\n]\n",
        "[\n{\n k\n b\n},\n]\n",
        "[\n{\n k\n n\n},\n{\n k\n b\n},\n]\n", 0
    );
}

test "三方合并：自己定了一处再要文字；带上原来的样子" {
    const a = testing.allocator();
    var m = try Merge.init(a, "a\nb\n", "a\nX\n", "a\nY\n");
    defer m.deinit();
    const both = m.text(a, .{ .ours = "HEAD", .base = "base", .theirs = "topic" });
    defer mem.free(a, both);
    try #expect(both == "a\n<<<<<<< HEAD\nX\n||||||| base\nb\n=======\nY\n>>>>>>> topic\n");
    for *p in m.pieces.items { if (p.kind == .conflict) p.kind = .theirs; }
    const text = m.text(a, .{});
    defer mem.free(a, text);
    try #expect(text == "a\nY\n" and m.conflicts() == 0);
}

test "三方合并：一边没动，结果就是另一边（随机的）" {
    const a = testing.allocator();
    var rng = Random.init(11);
    const words = [_][]const u8{ "a", "b", "\n", "\n", "}\n" };
    for _ in [0..800) {
        var sides: [2]List(u8) = .{ .init(a), .init(a) };
        defer { for *s in sides[0..] { s.deinit(); } }
        for _ in [0..rng.index(20)) {
            const w = rng.pick(words[0..]).!;
            if (!rng.chance(0.2)) sides[0].append_slice(w);
            if (!rng.chance(0.2)) sides[1].append_slice(w);
        }
        const x = sides[0].items;
        const y = sides[1].items;
        try check(x, x, y, y, 0);
        try check(x, y, x, y, 0);
        try check(x, y, y, y, 0);
    }
}
