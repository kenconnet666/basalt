//*
双向文字（UAX #9，Unicode 的双向算法）：阿拉伯文、希伯来文从右往左排，和从左往右的混在一段里时，每个字按哪个方向、一行里谁在左边。

    const b = bidi.resolve(a, s, null);              // 每个字节的嵌套层级（偶数从左往右、奇数从右往左）；null：段落的方向看第一个强方向的字
    defer b.deinit(a);
    for p in b.paragraphs {                          // 按段落分隔符切开的
        const runs = b.visual_runs(a, p, line);      // 折好的一行：从左到右一段一段画，奇数层级的那段里面从右往左
        defer mem.free(a, runs);
    }

照 unicode-bidi（servo，MIT / Apache-2.0，Copyright 2015 The Servo Project Developers）转过来的，规则的编号（X1、W4、N0……）是 UAX #9 的。
位置都是字节偏移，一个字的几个字节类别、层级一样。官方的 BidiTest、BidiCharacterTest 全过（tools/check/bidi.bsl）。
没做：换掉成镜像的字形（L4）——排字形的库（HarfBuzz）按方向自己换。
*//

import std.core.mem;
import std.core.collections.{RawList};
import std.core.collections.seq;
import std.core.collections.sort;
import std.core.text;

// 双向类别；顺序就是 ucd/bidi.bin 里的值
pub const Class = enum(u8) {
    l, r, al, en, es, et, an, cs, nsm, bn, b, s, ws, on, lre, lro, rle, rlo, pdf, lri, rli, fsi, pdi
};

const max_depth = 125; // BD2：写明的嵌套最多到这一层

// [start, end) 这一段字节
pub const Run = struct {
    start: usize,
    end: usize,

    pub fn len(self: Run) usize {
        return self.end - self.start;
    }
};

pub const Paragraph = struct {
    range: Run, // 连着后面的段落分隔符
    level: u8, // 0 是从左往右，1 是从右往左
    pure_ltr: bool, // 没有从右往左的字和控制符：不用往下算
    has_isolates: bool
};

// 一行里方向一样的一段
pub const VisualRun = struct {
    range: Run,
    level: u8,

    pub fn is_rtl(self: VisualRun) bool {
        return self.level & 1 == 1;
    }
};

pub const Bidi = struct {
    text: []const u8,
    classes: []Class, // 每个字节的：所在的字的双向类别
    levels: []u8, // 每个字节的：所在的字的层级（折行以前的；行尾的空白见 line_levels）
    paragraphs: []Paragraph,

    pub fn deinit(self: *const Bidi, a: mem.Allocator) void {
        mem.free(a, self.classes);
        mem.free(a, self.levels);
        mem.free(a, self.paragraphs);
    }

    // 整段都从左往右：按原来的先后画就行
    pub fn is_ltr(self: *const Bidi) bool {
        return seq.items(self.levels).all(|l| => l == 0);
    }

    // 折好的一行（line 在 p 里面）里每个字节的层级：行尾、分隔符前面的空白回到段落的层级（L1）
    pub fn line_levels(self: *const Bidi, a: mem.Allocator, p: Paragraph, line: Run) []u8 {
        const levels = mem.dupe(a, u8, self.levels[line.start..line.end]);
        const classes = self.classes[line.start..line.end];
        var reset_from: ?usize = 0; // 从这里起都是空白
        var prev = p.level;
        for c, i in classes, [0..) {
            switch (c) {
                .b, .s => {
                    levels[reset_from ?? i .. i + 1].fill(p.level);
                    reset_from = i + 1; // 分隔符是多字节的：剩下的字节下一轮照样落在这里
                },
                .ws, .fsi, .lri, .rli, .pdi => reset_from = reset_from ?? i,
                .rle, .lre, .rlo, .lro, .pdf, .bn => { // X9 去掉的：层级跟着前面的
                    reset_from = reset_from ?? i;
                    levels[i] = prev;
                },
                else => reset_from = null,
            }
            prev = levels[i];
        }
        if (reset_from) |from| levels[from..].fill(p.level);
        return levels;
    }

    // 折好的一行从左到右分成哪几段（L2）
    pub fn visual_runs(self: *const Bidi, a: mem.Allocator, p: Paragraph, line: Run) []VisualRun {
        const levels = self.line_levels(a, p, line);
        defer mem.free(a, levels);
        var runs: RawList(VisualRun) = .{};
        var start: usize = 0;
        for i in [1 .. levels.len + 1) {
            if (i < levels.len and levels[i] == levels[start]) continue;
            if (levels.len == 0) break;
            runs.push(a, .{ .range = .{ .start = line.start + start, .end = line.start + i }, .level = levels[start] });
            start = i;
        }
        reorder(runs.items, |r| => r.level);
        return runs.to_owned_slice(a);
    }
};

// 按层级把一行里的东西（一段段的、一个个字形）从左到右排好（L2）：从最高的层级到最低的奇数层级，连着的、不低于它的倒过来
pub fn reorder(xs: []$T, level: Fn(T) u8) void {
    const m = seq.items(xs).map(level).min_max() ?? return;
    var at = m.max;
    const lowest_odd = m.min | 1;
    while (at >= lowest_odd) : (at -= 1) {
        var i: usize = 0;
        while (i < xs.len) {
            var end = i;
            while (end < xs.len and level(xs[end]) >= at) end += 1;
            xs[i..end].reverse();
            i = end + 1;
        }
    }
}

// 算每个字的层级；base 是段落的方向（0 / 1），null 是看每段第一个强方向的字（P2、P3）
pub fn resolve(a: mem.Allocator, s: []const u8, base: ?u8) Bidi {
    var arena = mem.Arena.init(a); // 中间的
    defer arena.deinit();
    var paragraphs: RawList(Paragraph) = .{};
    const classes = classify(a, &arena, s, base, &paragraphs);
    const levels = mem.alloc(a, u8, s.len);
    const working = mem.dupe(arena.allocator(), Class, classes); // 规则一条条改的那份
    for p in paragraphs.items {
        const lo = p.range.start;
        const hi = p.range.end;
        levels[lo..hi].fill(p.level);
        if (p.level == 0 and p.pure_ltr) continue;
        var r = Resolver{
            .arena = &arena, .text = s[lo..hi], .level = p.level, .original = classes[lo..hi],
            .classes = working[lo..hi],
            .levels = levels[lo..hi]
        };
        r.run(p.has_isolates);
    }
    return .{ .text = s, .classes, .levels, .paragraphs = paragraphs.to_owned_slice(a) };
}

// 每个字节的类别，顺带切段落、定段落的层级（P1～P3）、FSI 按里面第一个强方向的字换成 LRI / RLI（X5c）
fn classify(
    a: mem.Allocator, arena: *mem.Arena, s: []const u8, base: ?u8, paragraphs: *RawList(Paragraph)
) []Class {
    const classes = mem.alloc(a, Class, s.len);
    var isolates = arena.list(usize); // 还没配上 PDI 的隔离符在哪
    var p = Paragraph{ .range = .{ .start = 0, .end = 0 }, .level = 0, .pure_ltr = true, .has_isolates = false };
    var level = base;
    var i: usize = 0;
    while (i < s.len) {
        const d = text.decode(s[i..]);
        const class = text.bidi_class(d.cp);
        const end = i + d.len;
        classes[i..end].fill(class);
        switch (class) {
            .b => {
                p.range.end = end;
                p.level = level ?? 0;
                paragraphs.push(a, p);
                p = .{ .range = .{ .start = end, .end }, .level = 0, .pure_ltr = true, .has_isolates = false };
                level = base;
                isolates.clear();
            },
            .l, .r, .al => {
                if (class != .l) p.pure_ltr = false;
                if (isolates.last()) |start| {
                    const fsi_len = 3; // U+2068
                    if (classes[start] == .fsi) classes[start .. start + fsi_len].fill(if (class == .l) .lri else .rli);
                } else if (level == null) {
                    level = if (class == .l) 0 else 1;
                }
            },
            .an, .lre, .rle, .lro, .rlo => p.pure_ltr = false,
            .rli, .lri, .fsi => {
                p.pure_ltr = false;
                p.has_isolates = true;
                isolates.push(i);
            },
            .pdi => _ = isolates.pop(),
            else => {},
        }
        i = end;
    }
    if (p.range.start < s.len) {
        p.range.end = s.len;
        p.level = level ?? 0;
        paragraphs.push(a, p);
    }
    return classes;
}

// X9 去掉的：后面的规则当它们不在（留着原来的位置，层级最后跟着前面的）
fn removed(c: Class) bool {
    return c in .{ .rle, .lre, .rlo, .lro, .pdf, .bn };
}

fn kept(c: Class) bool {
    return !removed(c);
}

// 中性的和隔离符（NI）
fn neutral(c: Class) bool {
    return c in .{ .b, .s, .ws, .on, .fsi, .lri, .rli, .pdi };
}

fn direction(level: u8) Class {
    return if (level & 1 == 1) .r else .l;
}

const Override = enum { neutral, rtl, ltr, isolate };

// 方向的栈里的一层
const Status = struct { level: u8, status: Override };

// 隔离段序列（BD13）：层级一样、中间隔着隔离出去的内容的几段，弱类型和中性字的规则在它里面当成连着的
const Sequence = struct {
    runs: []const Run,
    sos: Class = .l, // 序列开头前面、结尾后面当成什么方向
    eos: Class = .l,

    // 从第 run 段的 pos 起往后（带它自己）的字节
    fn forwards(self: *const Sequence, pos: usize, run: usize) Forwards {
        return .{ .runs = self.runs[run..], .at = pos };
    }

    // 从第 run 段的 pos 往前（不带它自己）
    fn backwards(self: *const Sequence, pos: usize, run: usize) Backwards {
        return .{ .runs = self.runs[0 .. run + 1], .at = pos };
    }

    fn all(self: *const Sequence) Forwards {
        return self.forwards(self.runs[0].start, 0);
    }
};

const Forwards = struct {
    runs: []const Run,
    at: usize,

    pub fn next(self: *Forwards) ?usize {
        while (self.at >= self.runs[0].end) {
            if (self.runs.len == 1) return null;
            self.runs = self.runs[1..];
            self.at = self.runs[0].start;
        }
        self.at += 1;
        return self.at - 1;
    }
};

const Backwards = struct {
    runs: []const Run,
    at: usize,

    pub fn next(self: *Backwards) ?usize {
        while (self.at <= self.runs[^1].start) {
            if (self.runs.len == 1) return null;
            self.runs = self.runs[0..^1];
            self.at = self.runs[^1].end;
        }
        self.at -= 1;
        return self.at;
    }
};

// 一对括号：开的、关的在哪，在序列的第几段
const Pair = struct { open: usize, close: usize, open_run: usize, close_run: usize };

// 算一段
const Resolver = struct {
    arena: *mem.Arena,
    text: []const u8,
    level: u8, // 段落的
    original: []const Class,
    classes: []Class, // 规则一条条改
    levels: []u8,

    fn run(self: *Resolver, has_isolates: bool) void {
        const runs = self.explicit_levels();
        for s in self.sequences(runs, has_isolates) {
            self.resolve_weak(&s);
            self.resolve_neutral(&s);
        }
        // I1、I2：层级按最后的类别再抬一两层
        for *l, i in self.levels, [0..) {
            switch (self.classes[i]) {
                .an, .en => l.* += if (l.* & 1 == 0) 2 else 1,
                .r => if (l.* & 1 == 0) l.* += 1,
                .l => if (l.* & 1 == 1) l.* += 1,
                else => {},
            }
            if (removed(self.original[i])) l.* = if (i > 0) self.levels[i - 1] else self.level;
        }
    }

    // 写明的嵌套、覆盖、隔离（X1～X8）；给出层级一样的一段段（BD7）
    fn explicit_levels(self: *Resolver) []const Run {
        var stack = self.arena.list(Status);
        stack.push(.{ .level = self.level, .status = .neutral });
        var overflow_isolates: u32 = 0; // 太深了、没进栈的
        var overflow_embeddings: u32 = 0;
        var valid_isolates: u32 = 0;
        var runs = self.arena.list(Run);
        var run_start: usize = 0;
        var i: usize = 0;
        while (i < self.text.len) {
            const len = text.decode(self.text[i..]).len;
            const class = self.original[i];
            const last = stack.last().!;
            var level = last.level;
            var now = class;
            switch (class) {
                .rle, .lre, .rlo, .lro, .rli, .lri, .fsi => { // X2～X5c
                    const isolate = class in .{ .rli, .lri, .fsi };
                    now = if (isolate) overridden(class, last.status) else .bn;
                    const deeper = if (class in .{ .rle, .rlo, .rli }) (last.level + 1) | 1
                        else (last.level + 2) & ~(1 as u8);
                    if (deeper <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                        stack.push(.{
                            .level = deeper,
                            .status = switch (class) {
                                .rlo => .rtl,
                                .lro => .ltr,
                                .rli, .lri, .fsi => .isolate,
                                else => .neutral,
                            }
                        });
                        if (isolate) valid_isolates += 1 else level = deeper;
                    } else if (isolate) {
                        overflow_isolates += 1;
                    } else if (overflow_isolates == 0) {
                        overflow_embeddings += 1;
                    }
                },
                .pdi => { // X6a
                    if (overflow_isolates > 0) {
                        overflow_isolates -= 1;
                    } else if (valid_isolates > 0) {
                        overflow_embeddings = 0;
                        while (stack.pop()) |x| {
                            if (x.status == .isolate) break;
                        }
                        valid_isolates -= 1;
                    }
                    const outer = stack.last().!;
                    level = outer.level;
                    now = overridden(class, outer.status);
                },
                .pdf => { // X7
                    if (overflow_isolates > 0) {
                        // 在没进栈的隔离里面：不管
                    } else if (overflow_embeddings > 0) {
                        overflow_embeddings -= 1;
                    } else if (last.status != .isolate and stack.len() >= 2) {
                        _ = stack.pop();
                    }
                    level = stack.last().!.level;
                    now = .bn;
                },
                .b => level = self.level,
                .bn => {},
                else => now = overridden(class, last.status), // X6
            }
            self.levels[i .. i + len].fill(level);
            self.classes[i .. i + len].fill(now);
            // 开头的几个被去掉的不算，段的层级看第一个留着的（BD7）；去掉的不断开段
            if (i > 0 and !removed(class) and level != self.levels[run_start]) {
                runs.push(.{ .start = run_start, .end = i });
                run_start = i;
            }
            i += len;
        }
        if (self.text.len > run_start) runs.push(.{ .start = run_start, .end = self.text.len });
        return runs.items();
    }

    // 分成隔离段序列（X10、BD13）
    fn sequences(self: *Resolver, runs: []const Run, has_isolates: bool) []Sequence {
        var out = self.arena.list(Sequence);
        if (!has_isolates) { // 没有隔离符：一段就是一个序列
            for _, i in runs, [0..) { out.push(.{ .runs = runs[i .. i + 1] }); }
        } else {
            const Runs = #TypeOf(self.arena.list(Run));
            var open = self.arena.list(Runs); // 末尾是隔离符、等着配上的 PDI 那一段来接的
            for r in runs {
                var s = if (self.original[r.start] == .pdi) open.pop() ?? self.arena.list(Run)
                    else self.arena.list(Run);
                s.push(r);
                const last = seq.rev(self.original[r.start..r.end]).find(kept) ?? self.original[r.start];
                if (last in .{ .rli, .lri, .fsi }) open.push(s) else out.push(.{ .runs = s.items() });
            }
            while (open.pop()) |s| out.push(.{ .runs = s.items() });
        }
        for *s in out.items() { self.find_boundaries(s); }
        return out.items();
    }

    // 序列的头尾当成什么方向：和前后留着的字的层级比，按高的那个
    fn find_boundaries(self: *const Resolver, s: *Sequence) void {
        const start = s.runs[0].start;
        const end = s.runs[^1].end;
        const first = self.levels[seq.of(s.all()).find(|i| => kept(self.original[i])) ?? start];
        const last_at = seq.of(s.backwards(end, s.runs.len - 1)).find(|i| => kept(self.original[i]));
        const last = self.levels[last_at ?? end - 1];
        var before = self.level;
        for i in [0..start) {
            const at = start - 1 - i;
            if (removed(self.original[at])) continue;
            before = self.levels[at];
            break;
        }
        var after = self.level;
        // 末尾的隔离符没配上 PDI：后面当成段落的层级
        if (self.original[last_at ?? end - 1] not in .{ .rli, .lri, .fsi }) {
            if (seq.items(self.original[end..]).position(kept)) |i| after = self.levels[end + i];
        }
        s.sos = direction(#max(first, before));
        s.eos = direction(#max(last, after));
    }

    // 弱类型：数字、分隔符、组合符号（W1～W7），合成一遍做；被后面的规则改掉的、规则还要看的旧类别另外记着
    fn resolve_weak(self: *Resolver, s: *const Sequence) void {
        const classes = self.classes;
        var prev_w1 = s.sos; // 前一个字的类别：W1 看的
        var prev_w4 = s.sos; // W4 改以前的
        var prev_w5 = s.sos;
        var after_al = false; // 前一个强方向的字是阿拉伯字母（W2）
        var ets = self.arena.list(usize); // 连着的 ET，等着看后面是不是数字（W5）
        var bns = self.arena.list(usize); // 它们前面的 BN：跟着一起改
        for r, run in s.runs, [0..) {
            for i in [r.start..r.end) {
                if (classes[i] == .bn) {
                    bns.push(i);
                    continue;
                }
                if (classes[i] == .nsm) classes[i] = if (prev_w1 in .{ .rli, .lri, .fsi, .pdi }) .on else prev_w1; // W1
                const strong = classes[i];
                prev_w1 = strong;
                if (strong == .en and after_al) classes[i] = .an; // W2
                if (strong == .al) classes[i] = .r; // W3
                if (strong in .{ .l, .r, .al }) after_al = strong == .al;
                const before_w4 = classes[i];
                switch (before_w4) {
                    .en => { // W5：挨着数字的 ET 跟着数字
                        for j in ets.items() { classes[j] = .en; }
                        ets.clear();
                    },
                    .es, .cs => {
                        const first = self.text[i] & 0xC0 != 0x80; // 这个字的第一个字节；后面的几个照抄它
                        if (first) self.separator(s, run, i, prev_w4, after_al) else classes[i] = classes[i - 1];
                    },
                    .et => if (prev_w5 == .en) {
                        classes[i] = .en;
                    } else {
                        for j in bns.items() { ets.push(j); }
                        ets.push(i);
                    },
                    else => {},
                }
                bns.clear();
                prev_w5 = classes[i];
                if (prev_w5 != .et) self.drop_terminators(&ets);
                prev_w4 = before_w4;
            }
        }
        self.drop_terminators(&ets);
        var after_l = s.sos == .l; // W7：前一个强方向的字是 L 时数字当 L
        for i in s.all() {
            switch (classes[i]) {
                .en => if (after_l) classes[i] = .l,
                .l => after_l = true,
                .r, .al => after_l = false,
                else => {},
            }
        }
    }

    // W6：没挨着数字的 ET 是中性的
    fn drop_terminators(self: *Resolver, ets: *$L) void {
        for j in ets.items() { self.classes[j] = .on; }
        ets.clear();
    }

    // 数字中间的一个分隔符跟着数字（W4），别处的是中性的（W6，连着旁边的 BN）
    fn separator(self: *Resolver, s: *const Sequence, run: usize, i: usize, prev: Class, after_al: bool) void {
        const classes = self.classes;
        const end = i + text.decode(self.text[i..]).len;
        var next = seq.of(s.forwards(end, run)).map(|j| => classes[j]).find(kept) ?? s.eos;
        if (next == .en and after_al) next = .an; // 后面那个还没轮到 W2
        classes[i] = switch (.{ prev, classes[i], next }) {
            .{ .en, .es, .en }, .{ .en, .cs, .en } => .en,
            .{ .an, .cs, .an } => .an,
            else => .on,
        };
        if (classes[i] != .on) return;
        self.spread(s.backwards(i, run), .on);
        self.spread(s.forwards(end, run), .on);
    }

    // 挨着的 BN 都改成 c
    fn spread(self: *Resolver, it: $I, c: Class) void {
        var at = it;
        while (at.next()) |j| {
            if (self.classes[j] != .bn) return;
            self.classes[j] = c;
        }
    }

    // 中性的：括号按里面、前面的方向（N0），别的按两边的（N1、N2）
    fn resolve_neutral(self: *Resolver, s: *const Sequence) void {
        const classes = self.classes;
        const e = direction(self.levels[s.runs[0].start]); // 嵌套的方向
        for p in self.bracket_pairs(s) {
            if (self.pair_class(s, p, e)) |c| self.set_pair(s, p, c);
        }
        var prev = s.sos;
        var run = self.arena.list(usize); // 连着的中性字
        for i in s.all() {
            const c = classes[i];
            if (neutral(c) or c == .bn) {
                run.push(i);
                continue;
            }
            self.set_neutrals(&run, prev, c, e);
            prev = c;
        }
        self.set_neutrals(&run, prev, s.eos, e);
    }

    fn set_neutrals(self: *Resolver, run: *$L, prev: Class, next: Class, e: Class) void {
        const a = if (prev in .{ .an, .en }) .r else prev; // 数字当 R
        const b = if (next in .{ .an, .en }) .r else next;
        for j in run.items() { self.classes[j] = if (a == b) a else e; }
        run.clear();
    }

    // 括号改成哪个方向；里面没有强方向的字是 null（当普通的中性字）
    fn pair_class(self: *Resolver, s: *const Sequence, p: Pair, e: Class) ?Class {
        var found = false; // 里面有相反方向的
        for i in s.forwards(p.open, p.open_run) {
            if (i >= p.close) break;
            const c = strong_of(self.classes[i]) ?? continue;
            if (c == e) return e;
            found = true;
        }
        if (!found) return null;
        for i in s.backwards(p.open, p.open_run) { // 相反方向的：前面也是相反的才跟着
            if (strong_of(self.classes[i])) |c| return c;
        }
        return s.sos;
    }

    fn set_pair(self: *Resolver, s: *const Sequence, p: Pair, c: Class) void {
        self.spread(s.backwards(p.open, p.open_run), c);
        self.set_bracket(s, p.open, p.open_run, c);
        self.set_bracket(s, p.close, p.close_run, c);
    }

    // 一个括号，连着它后面原来是 NSM 的
    fn set_bracket(self: *Resolver, s: *const Sequence, at: usize, run: usize, c: Class) void {
        const end = at + text.decode(self.text[at..]).len;
        self.classes[at..end].fill(c);
        for i in s.forwards(end, run) {
            if (self.original[i] != .nsm and self.classes[i] != .bn) return;
            self.classes[i] = c;
        }
    }

    // 配上的括号（BD16），按开的那个的先后
    fn bracket_pairs(self: *Resolver, s: *const Sequence) []const Pair {
        const Open = struct { bracket: u32, at: usize, run: usize };
        var stack = self.arena.list(Open);
        var pairs = self.arena.list(Pair);
        for r, run in s.runs, [0..) {
            var i = r.start;
            while (i < r.end) {
                const d = text.decode(self.text[i..]);
                const at = i;
                i += d.len;
                if (self.classes[at] != .on) continue; // 括号都是 ON；覆盖成别的方向的不算
                const b = text.paired_bracket(d.cp) ?? continue;
                if (b.is_open) {
                    if (stack.len() >= 63) return &.{}; // 规范定的上限：整个序列都不配
                    stack.push(.{ .bracket = b.opening, .at, .run });
                    continue;
                }
                const k = last_index(stack.items(), b.opening) ?? continue;
                const o = stack.items()[k];
                pairs.push(.{ .open = o.at, .close = at, .open_run = o.run, .close_run = run });
                while (stack.len() > k) _ = stack.pop();
            }
        }
        sort.sort_by(self.arena.allocator(), pairs.items(), |x, y| => x.open < y.open);
        return pairs.items();
    }
};

fn last_index(opens: []const $T, bracket: u32) ?usize {
    var i = opens.len;
    while (i > 0) {
        i -= 1;
        if (opens[i].bracket == bracket) return i;
    }
    return null;
}

// 覆盖的里面都当强方向的字
fn overridden(c: Class, by: Override) Class {
    return switch (by) { .rtl => .r, .ltr => .l, .neutral, .isolate => c };
}

// 括号、中性字的规则看的强方向：数字当 R；别的没有
fn strong_of(c: Class) ?Class {
    return switch (c) { .l => .l, .r, .en, .an => .r, else => null };
}
