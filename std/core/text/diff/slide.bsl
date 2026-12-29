//*
把改动挪到好看的位置。加一段、删一段常常能上下滑：最后一行和前面那一行一样时，往上挪一行还是同一处改动。加一个函数，算出来的可能是

      }                                    }
    + }                    挪一挪是
    +                                    + fn two() void {
    + fn two() void {                    +     …
    +     …                              + }
      }                                  +

照 git 的规矩（xdl_change_compact，照 imara-diff 的 slider_heuristic.rs 核对的）：滑的时候碰到别的改动就并成一段；对面同一处也有改动的，
挪到和它对齐（成一处“改了”，不是一处加、一处删）；都没有的按缩进和空行打分，挑断得最自然的那一处。
*//

import std.core.mem;
import std.core.testing;

// 一份字和它各行的起点（line_starts 给的，多一个末尾）
pub const Rows = struct {
    text: []const u8,
    starts: []const usize,

    fn count(self: *const Rows) usize { return self.starts.len - 1; }
    fn row(self: *const Rows, i: usize) []const u8 { return self.text[self.starts[i]..self.starts[i + 1]]; }

    // 缩进几列；空行是 -1
    fn indent(self: *const Rows, i: usize) i32 {
        var n: i32 = 0;
        for c in self.row(i) {
            switch (c) {
                ' ' => n += 1,
                '\t' => n += 8 - n % 8,
                '\n', '\r', 0x0c => {},
                else => return n,
            }
            if (n >= 200) return n;
        }
        return -1;
    }
};

/// 能上下滑的一段停在哪：nice 是断得最自然的地方（给人看的）；low 是最靠下（三方合并用的：挨着的两处改动多半能错开，
/// 一边删了一项、另一边紧跟着加了一项，两段都往下滑几行就不挨着了，不必报冲突。git merge 也是这样）
pub const Resting = enum { nice, low };

/// hunks 是整个文件的（行号），挪好的新一份从 a 分配
pub fn settle(a: mem.Allocator, hunks: []const Hunk, old: Rows, new: Rows, resting: Resting) []Hunk {
    const removed = mem.alloc(a, u8, old.count());
    defer mem.free(a, removed);
    const added = mem.alloc(a, u8, new.count());
    defer mem.free(a, added);
    mem.set(removed, 0);
    mem.set(added, 0);
    for h in hunks {
        mem.set(removed[h.old_start..h.old_end], 1);
        mem.set(added[h.new_start..h.new_end], 1);
    }
    var one = Slider{ .rows = &new, .here = added, .there = removed, .resting };
    one.run();
    var other = Slider{ .rows = &old, .here = removed, .there = added, .resting };
    other.run();
    return to_hunks(a, removed, added);
}

const Span = struct {
    from: usize = 0,
    to: usize = 0,

    fn len(self: Span) usize { return self.to - self.from; }
};

// 一边的记号走一遍：at 是这边现在这一段，across 是对面同一处的（可能是空的）。没改的行两边一一对着
const Slider = struct {
    rows: *const Rows,
    here: []u8,
    there: []u8,
    resting: Resting,
    at: Span = .{},
    across: Span = .{},

    fn run(self: *Slider) void {
        while (self.next()) {
            if (self.at.len() == 0) continue; // 只有对面改了
            var top = self.at.to; // 最靠上能停在哪
            var paired = false; // 滑到过对面也有改动的地方
            while (true) {
                const n = self.at.len();
                while (self.up()) paired = paired or self.across.len() > 0;
                top = self.at.to;
                paired = paired or self.across.len() > 0;
                while (self.down()) paired = paired or self.across.len() > 0;
                if (self.at.len() == n) break; // 往下滑时并了一段的，再往上试
            }
            if (self.at.to == top) continue;
            if (paired) {
                while (self.across.len() == 0 and self.up()) {}
            } else if (self.resting == .nice) {
                const best = self.best_end(top);
                while (self.at.to > best and self.up()) {}
            }
        }
    }

    // 下一处改动：两边一起往下走
    fn next(self: *Slider) bool {
        var i = self.at.to;
        var j = self.across.to;
        while (!marked(self.here, i) and !marked(self.there, j)) {
            if (i >= self.here.len and j >= self.there.len) return false;
            i += 1;
            j += 1;
        }
        self.at = run_from(self.here, i);
        self.across = run_from(self.there, j);
        return true;
    }

    fn up(self: *Slider) bool {
        const g = self.at;
        if (g.from == 0 or self.rows.row(g.from - 1) != self.rows.row(g.to - 1)) return false;
        self.here[g.from - 1] = 1;
        self.here[g.to - 1] = 0;
        self.at = .{ .from = run_back(self.here, g.from - 1), .to = g.to - 1 };
        const j = self.across.from - 1; // 上面那一行没改的对着它
        self.across = .{ .from = run_back(self.there, j), .to = j };
        return true;
    }

    fn down(self: *Slider) bool {
        const g = self.at;
        if (g.to == self.here.len or self.rows.row(g.from) != self.rows.row(g.to)) return false;
        self.here[g.from] = 0;
        self.here[g.to] = 1;
        self.at = .{ .from = g.from + 1, .to = run_from(self.here, g.to).to };
        self.across = run_from(self.there, self.across.to + 1);
        return true;
    }

    // 从 top 到现在的位置里，头尾两处断开的地方加起来最好的；一样好的取靠下的
    fn best_end(self: *const Slider, top: usize) usize {
        const n = self.at.len();
        const last = self.at.to;
        var best = #max(top, #max(last -| (n + 1), last -| 100)); // 太远的不看，免得很长的一片一行行打分
        var best_score = self.split_score(best).plus(self.split_score(best - n));
        for end in [best + 1 .. last + 1) {
            const s = self.split_score(end).plus(self.split_score(end - n));
            if (!s.worse_than(best_score)) { best = end; best_score = s; }
        }
        return best;
    }

    // 在第 i 行前面断开有多自然（越小越好）
    fn split_score(self: *const Slider, i: usize) Score {
        const rows = self.rows;
        const n = rows.count();
        const own: i32 = if (i < n) rows.indent(i) else -1;
        const before = self.nearest(i, false);
        const after = if (i < n) self.nearest(i + 1, true) else .{ .indent = -1, .blanks = 0 };
        var s = Score{};
        if (before.indent == -1 and before.blanks == 0) s.penalty += 1; // 文件开头
        if (i >= n) s.penalty += 21; // 文件末尾
        const under = if (own == -1) after.blanks + 1 else 0;
        const blanks = before.blanks + under;
        s.penalty += -30 * blanks + 6 * under;
        s.indent = if (own != -1) own else after.indent;
        if (s.indent == -1 or before.indent == -1 or s.indent == before.indent) return s;
        s.penalty += if (s.indent > before.indent) (if (blanks > 0) 10 else -4)
            else if (after.indent > s.indent) (if (blanks > 0) 17 else 24) // } else { 这样的：后面又缩进去
            else if (blanks > 0) 17 else 23;
        return s;
    }

    // 第 i 行起往下（不含 i 往上）第一个不空的行的缩进、隔了几个空行；没有是 -1
    fn nearest(self: *const Slider, i: usize, below: bool) Around {
        var blanks: i32 = 0;
        var k = i;
        while (if (below) k < self.rows.count() else k > 0) {
            if (!below) k -= 1;
            const ind = self.rows.indent(k);
            if (ind != -1) return .{ .indent = ind, .blanks };
            blanks += 1;
            if (blanks == 20) return .{ .indent = 0, .blanks };
            if (below) k += 1;
        }
        return .{ .indent = -1, .blanks };
    }
};

const Around = struct { indent: i32, blanks: i32 };

const Score = struct {
    indent: i32 = 0,
    penalty: i32 = 0,

    fn plus(self: Score, o: Score) Score {
        return .{ .indent = self.indent + o.indent, .penalty = self.penalty + o.penalty };
    }

    // 断在缩进浅的地方最要紧
    fn worse_than(self: Score, o: Score) bool {
        const deeper: i32 = if (self.indent > o.indent) 1 else if (self.indent < o.indent) -1 else 0;
        return 60 * deeper + (self.penalty - o.penalty) > 0;
    }
};

fn marked(marks: []const u8, i: usize) bool { return i < marks.len and marks[i] != 0; }

fn run_from(marks: []const u8, i: usize) Span {
    var to = i;
    while (marked(marks, to)) to += 1;
    return .{ .from = i, .to };
}

fn run_back(marks: []const u8, i: usize) usize {
    var from = i;
    while (from > 0 and marks[from - 1] != 0) from -= 1;
    return from;
}

fn check(old: []const u8, new: []const u8, want: []const u8) !void {
    const a = testing.allocator();
    const d = try unified(a, old, new, 0);
    defer mem.free(a, d);
    try #expect(d == want);
}

test "加的函数从它自己的开头算起，不从上一个 } 算起" {
    try check(
        "fn a() {\n    x;\n}\n\nfn c() {\n    x;\n}\n",
        "fn a() {\n    x;\n}\n\nfn b() {\n    y;\n}\n\nfn c() {\n    x;\n}\n",
        "@@ -4,0 +5,4 @@\n+fn b() {\n+    y;\n+}\n+\n"
    );
    try check(
        "a {\n  1\n}\n",
        "a {\n  1\n}\nb {\n  1\n}\n",
        "@@ -3,0 +4,3 @@\n+b {\n+  1\n+}\n"
    );
}

test "一边改了、又能滑到那里的，并成一处改" {
    try check("a\nx\nb\n", "a\na\ny\nb\n", "@@ -2,1 +2,2 @@\n-x\n+a\n+y\n");
}
