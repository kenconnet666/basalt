//*
差异（移植自 C++ 引擎的 src/text/buffer/diff.cpp；2026-12-14 从 engine 挪进 std）：两串记号（一般是行）之间最少 / 好看的改动。
引擎的缓冲区在外部改了文件时用它生成一次编辑，git 的差异视图、行号栏的改动标记、测试运行器的快照不一样时（unified）也用它。
- Myers：O((N+M)·D)、线性空间（中间蛇分治，Myers 1986），结果最短；改动太多时按代价上限退成近似（同 git 的 xdl_split）。
- histogram：git 的 histogram diff，先用出现次数少的行作锚点递归，代码的差异更符合直觉也快；
  某行重复太多（> 63 次）找不到锚点时那一段退回 Myers。默认用它。
都先去掉公共的头尾，在“删了哪些、加了哪些”的标记数组上工作，最后并成段；按行比的再把每段挪到好看的位置（slide.bsl，同 git 的缩进启发式）。

    const hunks = try diff.lines(a, before, after, .histogram);   // 段是行号
    // 用完后调用 mem.free(a, hunks)，提前返回也要释放。
    const text = try diff.unified(a, before, after, 3);            // 同 diff -u 的段（不带文件头）
    var p = try diff.Patch.parse(a, text); defer p.deinit();       // 补丁读进来、打上去：patch.bsl
    var m = try diff.Merge.init(a, base, ours, theirs);            // 三方合并：merge.bsl
*//

pub import .patch.{Patch, Bad};
pub import .merge.{Merge};
pub import .slide.{Resting};

import std.core.mem;
import std.core.collections.{List, HashMap, RawList};
import std.core.fmt;
import std.core.testing;
import std.core.math.random.{Random};

// 改动的一段：旧的 [old_start, old_end) 换成新的 [new_start, new_end)（记号下标）
@derive(.eq)
pub const Hunk = struct { old_start: u32, old_end: u32, new_start: u32, new_end: u32 };

// 旧文字里 [old_start, old_end) 换成了新文字里的 [new_start, new_end)（字节偏移；引擎的补丁 engine.text.patch 也用它）
@derive(.eq)
pub const Edit = struct {
    old_start: usize = 0,
    old_end: usize = 0,
    new_start: usize = 0,
    new_end: usize = 0,

    pub fn old_len(self: Edit) usize {
        return self.old_end - self.old_start;
    }

    pub fn new_len(self: Edit) usize {
        return self.new_end - self.new_start;
    }
};

pub const Algorithm = enum { histogram, myers };

const Trim = struct { head: usize, tail: usize };

// 公共的头、尾有多长
fn trim(a: []const u32, b: []const u32) Trim {
    const n = #min(a.len, b.len);
    var head: usize = 0;
    while (head < n and a[head] == b[head]) head += 1;
    var tail: usize = 0;
    while (tail < n - head and a[a.len - 1 - tail] == b[b.len - 1 - tail]) tail += 1;
    return .{ .head, .tail };
}

// ---------------------------------------------------------------- Myers

const Snake = struct { x0: usize, y0: usize, x1: usize, y1: usize };

const Myers = struct {
    max: i64,
    limit: i64,
    fwd: []i64, // 正向、反向各条对角线上走到的 x，下标 k + max + 1
    bwd: []i64,

    fn init(a: mem.Allocator, n: usize, m: usize) Myers {
        const max = (n + m + 1) as i64;
        const fwd = mem.alloc(a, i64, (2 * max + 3) as usize);
        const bwd = mem.alloc(a, i64, (2 * max + 3) as usize);
        // 代价上限（git 的 xdl 用 sqrt(N)，最少 256）：超过就按走得最远的点切开，结果仍正确、只是不一定最短
        const limit = #max(256, (#sqrt((n + m) as f64) as i64) * 4);
        return .{ .max, .limit, .fwd, .bwd };
    }

    fn deinit(self: *Myers, a: mem.Allocator) void {
        mem.free(a, self.fwd);
        mem.free(a, self.bwd);
    }

    fn f(self: *Myers, k: i64) *i64 {
        return &self.fwd[(k + self.max + 1) as usize];
    }

    fn r(self: *Myers, k: i64) *i64 {
        return &self.bwd[(k + self.max + 1) as usize];
    }

    fn run(self: *Myers, a_in: []const u32, b_in: []const u32, removed_in: []u8, added_in: []u8) void {
        const t = trim(a_in, b_in);
        const a = a_in[t.head .. a_in.len - t.tail];
        const b = b_in[t.head .. b_in.len - t.tail];
        const removed = removed_in[t.head .. removed_in.len - t.tail];
        const added = added_in[t.head .. added_in.len - t.tail];
        if (a.len == 0) {
            mem.set(added, 1);
            return;
        }
        if (b.len == 0) {
            mem.set(removed, 1);
            return;
        }
        const s = self.middle_snake(a, b);
        if ((s.x0 == 0 and s.y0 == 0 and s.x1 == 0 and s.y1 == 0) or (s.x0 == a.len and s.y0 == b.len)) { // 切不开（近似时可能）：整段换掉
            mem.set(removed, 1);
            mem.set(added, 1);
            return;
        }
        self.run(a[0..s.x0], b[0..s.y0], removed[0..s.x0], added[0..s.y0]);
        self.run(a[s.x1..], b[s.y1..], removed[s.x1..], added[s.y1..]);
    }

    // 正向从 (0,0)、反向从 (n,m) 同时走（反向在倒过来的序列上按同样的规则走），对角线上相遇处的那条蛇
    fn middle_snake(self: *Myers, a: []const u32, b: []const u32) Snake {
        const n = a.len as i64;
        const m = b.len as i64;
        const delta = n - m;
        const odd = delta & 1 != 0;
        self.f(1).* = 0;
        self.r(1).* = 0;
        var d: i64 = 0;
        while (d <= (n + m + 1) / 2) : (d += 1) {
            var k = -d;
            while (k <= d) : (k += 2) {
                var x = if (k == -d or (k != d and self.f(k - 1).* < self.f(k + 1).*)) self.f(k + 1).*
                    else self.f(k - 1).* + 1;
                var y = x - k;
                const sx = x;
                const sy = y;
                while (x < n and y < m and a[x as usize] == b[y as usize]) {
                    x += 1;
                    y += 1;
                }
                self.f(k).* = x;
                const kb = delta - k;
                if (odd and kb >= -(d - 1) and kb <= d - 1 and x + self.r(kb).* >= n)
                    return .{ .x0 = sx as usize, .y0 = sy as usize, .x1 = x as usize, .y1 = y as usize };
            }
            k = -d;
            while (k <= d) : (k += 2) {
                var x = if (k == -d or (k != d and self.r(k - 1).* < self.r(k + 1).*)) self.r(k + 1).*
                    else self.r(k - 1).* + 1;
                var y = x - k;
                const sx = x;
                const sy = y;
                while (x < n and y < m and a[(n - 1 - x) as usize] == b[(m - 1 - y) as usize]) {
                    x += 1;
                    y += 1;
                }
                self.r(k).* = x;
                const kf = delta - k;
                if (!odd and kf >= -d and kf <= d and self.f(kf).* + x >= n)
                    return .{
                        .x0 = (n - x) as usize,
                        .y0 = (m - y) as usize,
                        .x1 = (n - sx) as usize,
                        .y1 = (m - sy) as usize
                    };
            }
            if (d >= self.limit) { // 太贵：在正向走得最远（x + y 最大）的那条对角线上切
                var best = -d;
                var best_sum: i64 = -1;
                k = -d;
                while (k <= d) : (k += 2) {
                    const x = #min(self.f(k).*, n);
                    const y = x - k;
                    if (y < 0 or y > m) continue;
                    if (x + y > best_sum) {
                        best_sum = x + y;
                        best = k;
                    }
                }
                const x = #min(self.f(best).*, n);
                const y = x - best;
                return .{ .x0 = x as usize, .y0 = y as usize, .x1 = x as usize, .y1 = y as usize };
            }
        }
        return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }; // 走不到：调用方整段换掉
    }
};

fn myers(a: mem.Allocator, x: []const u32, y: []const u32, removed: []u8, added: []u8) void {
    var my = Myers.init(a, x.len, y.len);
    my.run(x, y, removed, added);
    my.deinit(a);
}

// ---------------------------------------------------------------- histogram

const max_chain: u32 = 63;
const none: u32 = 0xFFFFFFFF;

const Lcs = struct { a: u32 = 0, b: u32 = 0, len: u32 = 0 };

const Histogram = struct {
    head: []u32, // 每个记号在 a 里第一次出现的位置（链表头）和次数
    count: []u32,
    next: RawList(u32) = .{}, // 同一个记号的下一个出现的位置
    a: mem.Allocator,

    fn init(a: mem.Allocator, n_tokens: usize) Histogram {
        const head = mem.alloc(a, u32, n_tokens);
        const count = mem.alloc(a, u32, n_tokens);
        for *h in head { h.* = none; }
        for *c in count { c.* = 0; }
        return .{ .head, .count, .a };
    }

    fn deinit(self: *Histogram) void {
        mem.free(self.a, self.head);
        mem.free(self.a, self.count);
        self.next.deinit(self.a);
    }

    fn run(self: *Histogram, a_in: []const u32, b_in: []const u32, removed_in: []u8, added_in: []u8) void {
        var a = a_in;
        var b = b_in;
        var removed = removed_in;
        var added = added_in;
        while (true) {
            const t = trim(a, b);
            a = a[t.head .. a.len - t.tail];
            b = b[t.head .. b.len - t.tail];
            removed = removed[t.head .. removed.len - t.tail];
            added = added[t.head .. added.len - t.tail];
            if (a.len == 0) {
                mem.set(added, 1);
                return;
            }
            if (b.len == 0) {
                mem.set(removed, 1);
                return;
            }
            self.populate(a);
            var lcs = Lcs{};
            const ok = self.find_lcs(a, b, &lcs);
            self.clear(a);
            if (!ok) { myers(self.a, a, b, removed, added); return; } // 重复太多：这一段用 Myers
            if (lcs.len == 0) { // 没有公共的行
                mem.set(removed, 1);
                mem.set(added, 1);
                return;
            }
            self.run(a[0..lcs.a], b[0..lcs.b], removed[0..lcs.a], added[0..lcs.b]);
            const ea = (lcs.a + lcs.len) as usize; // 后半段接着循环（等于尾递归）
            const eb = (lcs.b + lcs.len) as usize;
            a = a[ea..];
            b = b[eb..];
            removed = removed[ea..];
            added = added[eb..];
        }
    }

    // 每个记号在 a 里出现的位置（链表，从小到大）和次数
    fn populate(self: *Histogram, a: []const u32) void {
        self.next.items = self.next.items[0..0];
        self.next.ensure_capacity(self.a, a.len);
        self.next.items = self.next.items.ptr[0..a.len];
        var i = a.len;
        while (i > 0) {
            i -= 1;
            self.next.items[i] = self.head[a[i]];
            self.head[a[i]] = i as u32;
            self.count[a[i]] += 1;
        }
    }

    fn clear(self: *Histogram, a: []const u32) void {
        for t in a {
            self.head[t] = none;
            self.count[t] = 0;
        }
    }

    // 在 b 里找以出现次数最少的记号为种子、向两边扩展得到的最长公共段（git 的 xhistogram）
    fn find_lcs(self: *Histogram, a: []const u32, b: []const u32, best: *Lcs) bool {
        var min_occ: u32 = max_chain + 1;
        var found = false;
        var pos: usize = 0;
        while (pos < b.len) {
            const t = b[pos];
            if (self.count[t] == 0) {
                pos += 1;
                continue;
            }
            found = true;
            if (self.count[t] > min_occ) {
                pos += 1;
                continue;
            }
            var next_pos = pos + 1;
            var i = self.head[t];
            while (i != none) {
                var occ = self.count[t];
                var s1 = i as usize;
                var s2 = pos;
                while (s1 > 0 and s2 > 0 and a[s1 - 1] == b[s2 - 1]) {
                    s1 -= 1;
                    s2 -= 1;
                    occ = #min(occ, self.count[a[s1]]);
                }
                var e1 = (i as usize) + 1;
                var e2 = pos + 1;
                while (e1 < a.len and e2 < b.len and a[e1] == b[e2]) {
                    occ = #min(occ, self.count[a[e1]]);
                    e1 += 1;
                    e2 += 1;
                }
                next_pos = #max(next_pos, e2);
                const len = (e2 - s2) as u32;
                if (best.len < len or min_occ > occ) {
                    min_occ = occ;
                    best.* = .{ .a = s1 as u32, .b = s2 as u32, .len };
                }
                i = self.next.items[i];
                while (i != none and (i as usize) < e1) i = self.next.items[i]; // 跳过落在刚匹配的这段里的出现
            }
            pos = next_pos;
        }
        return !found or min_occ <= max_chain;
    }
};

// ---------------------------------------------------------------- 并成段

pub fn to_hunks(a: mem.Allocator, removed: []const u8, added: []const u8) []Hunk {
    var out = List(Hunk).init(a);
    var i: usize = 0;
    var j: usize = 0;
    const n = removed.len;
    const m = added.len;
    while (i < n or j < m) {
        if (i < n and j < m and removed[i] == 0 and added[j] == 0) {
            i += 1;
            j += 1;
            continue;
        }
        const si = i;
        const sj = j;
        while (i < n and removed[i] != 0) i += 1;
        while (j < m and added[j] != 0) j += 1;
        if (i == si and j == sj) { // 不该发生（标记不配对）：防止死循环
            i += 1;
            j += 1;
            continue;
        }
        out.push(.{ .old_start = si as u32, .old_end = i as u32, .new_start = sj as u32, .new_end = j as u32 });
    }
    return out.to_owned_slice();
}

// 记号是整数（相同的内容同一个数）；结果用完 mem.free
pub fn tokens(a: mem.Allocator, before: []const u32, after: []const u32, algorithm: Algorithm) []Hunk {
    const removed = mem.alloc(a, u8, before.len);
    defer mem.free(a, removed);
    const added = mem.alloc(a, u8, after.len);
    defer mem.free(a, added);
    mem.set(removed, 0);
    mem.set(added, 0);
    if (algorithm == .myers) {
        myers(a, before, after, removed, added);
    } else {
        var n: u32 = 0;
        for t in before { n = #max(n, t + 1); }
        for t in after { n = #max(n, t + 1); }
        var h = Histogram.init(a, n as usize);
        h.run(before, after, removed, added);
        h.deinit();
    }
    return to_hunks(a, removed, added);
}

// ---------------------------------------------------------------- 按行

// 按行切（每行含 '\n'；最后一行可能没有），行的起点（多一个末尾）
pub fn line_starts(a: mem.Allocator, s: []const u8) RawList(usize) {
    var out: RawList(usize) = .{};
    out.push(a, 0);
    for c, i in s, [0..) { if (c == '\n') (out.push(a, i + 1)); }
    if (out.last().! != s.len) (out.push(a, s.len));
    return out;
}

const Interned = struct { a: RawList(u32), b: RawList(u32) };

// 两边的行换成记号（同样的行同一个数）
fn intern(a: mem.Allocator, x: []const u8, y: []const u8, lx: []const usize, ly: []const usize) !Interned {
    var ids: HashMap([]const u8, u32) = .{};
    defer ids.deinit(a);
    var out = Interned{ .a = .{}, .b = .{} };
    errdefer {
        out.a.deinit(a);
        out.b.deinit(a);
    }
    add_lines(a, &ids, x, lx, &out.a);
    add_lines(a, &ids, y, ly, &out.b);
    return out;
}

fn add_lines(
    a: mem.Allocator, ids: *HashMap([]const u8, u32), s: []const u8, starts: []const usize, dst: *RawList(u32)
) void {
    dst.ensure_capacity(a, starts.len - 1);
    var i: usize = 0;
    while (i + 1 < starts.len) : (i += 1) {
        const line = s[starts[i]..starts[i + 1]];
        var id: u32 = 0;
        if (ids.get(line)) |v| {
            id = v;
        } else {
            id = ids.len() as u32;
            ids.put(a, line, id);
        }
        dst.push(a, id);
    }
}

// 按字节去掉公共的头尾（退到整行）：外部修改多半只改了几处，中间那段才需要切行、入表、比较
const LineTrim = struct { prefix: usize, suffix: usize, prefix_lines: u32 };

fn trim_lines(a: []const u8, b: []const u8) LineTrim {
    const n = #min(a.len, b.len);
    var p: usize = 0;
    while (p < n and a[p] == b[p]) p += 1;
    if (p < a.len or p < b.len) { // 不完全相同：退到这一行的开头
        while (p > 0 and a[p - 1] != '\n') p -= 1;
    }
    var s: usize = 0;
    while (s < n - p and a[a.len - 1 - s] == b[b.len - 1 - s]) s += 1;
    // 公共尾巴在 a 里的起点。两边都要是一行的开头（旧的 foo、新的 barfoo：在新的里是半行），不是就进到下一行的开头
    var q = a.len - s;
    if (!starts_line(a, q, p) or !starts_line(b, b.len - s, p)) {
        q = a.line_end(q);
        if (q < a.len) q += 1;
    }
    var nl: u32 = 0;
    for c in a[0..p] { if (c == '\n') nl += 1; }
    return .{ .prefix = p, .suffix = a.len - q, .prefix_lines = nl };
}

// p 是公共头的末尾：已经退到行首了
fn starts_line(s: []const u8, at: usize, p: usize) bool {
    return at == p or s[at - 1] == '\n';
}

// 按行比（每行含它的 '\n'），段是行号；结果用完 mem.free
pub fn lines(a: mem.Allocator, before: []const u8, after: []const u8, algorithm: Algorithm) ![]Hunk {
    return lines_resting(a, before, after, algorithm, .nice);
}

/// 同 lines，能滑的改动停在哪自己说（三方合并要最靠下的）
pub fn lines_resting(
    a: mem.Allocator, before: []const u8, after: []const u8, algorithm: Algorithm, resting: Resting
) ![]Hunk {
    const t = trim_lines(before, after);
    const x = before[t.prefix .. before.len - t.suffix];
    const y = after[t.prefix .. after.len - t.suffix];
    var lx = line_starts(a, x);
    defer lx.deinit(a);
    var ly = line_starts(a, y);
    defer ly.deinit(a);
    var ids = try intern(a, x, y, lx.items, ly.items);
    defer ids.a.deinit(a);
    defer ids.b.deinit(a);
    const hunks = tokens(a, ids.a.items, ids.b.items, algorithm);
    if (hunks.len == 0) return hunks;
    defer mem.free(a, hunks);
    for *h in hunks {
        h.old_start += t.prefix_lines;
        h.old_end += t.prefix_lines;
        h.new_start += t.prefix_lines;
        h.new_end += t.prefix_lines;
    }
    // 滑的时候会滑进公共的头尾里，要整个文件的行
    var old_rows = line_starts(a, before);
    defer old_rows.deinit(a);
    var new_rows = line_starts(a, after);
    defer new_rows.deinit(a);
    return settle(
        a, hunks, .{ .text = before, .starts = old_rows.items }, .{ .text = after, .starts = new_rows.items }, resting
    );
}

// 按行比，结果换成字节偏移的编辑（旧文字 → 新文字，按旧坐标排好、不重叠）；结果用完 mem.free
pub fn edits(a: mem.Allocator, before: []const u8, after: []const u8, algorithm: Algorithm) ![]Edit {
    const hunks = try lines(a, before, after, algorithm);
    defer mem.free(a, hunks);
    var lx = line_starts(a, before); // 去掉的公共的头停在行首：两边的行号对得上整个文字的行
    defer lx.deinit(a);
    var ly = line_starts(a, after);
    defer ly.deinit(a);
    const out = mem.alloc(a, Edit, hunks.len);
    for h, i in hunks, [0..) {
        out[i] = .{
            .old_start = lx.items[h.old_start],
            .old_end = lx.items[h.old_end],
            .new_start = ly.items[h.new_start],
            .new_end = ly.items[h.new_end]
        };
    }
    return out;
}

// 按行比，写成统一格式（同 diff -u / git diff 的段，不带文件头）：每段先是 "@@ -旧的起始行,行数 +新的起始行,行数 @@"，
// 改动前后各带 context 行没改的（行首是空格），删的行首是 -、加的是 +；隔得近（中间没改的不超过 2·context 行）的并成一段。
// 一样时是空的；没有换行结尾的最后一行后面写上 "\ No newline at end of file"（同 GNU：git apply、patch、text.patch 都认）。结果从 a 分配
pub fn unified(a: mem.Allocator, before: []const u8, after: []const u8, context: usize) ![]u8 {
    var out: RawList(u8) = .{};
    errdefer out.deinit(a);
    const hunks = try lines(a, before, after, .histogram);
    defer mem.free(a, hunks);
    if (hunks.len == 0) return out.to_owned_slice(a);
    var lx = line_starts(a, before);
    var ly = line_starts(a, after);
    defer lx.deinit(a);
    defer ly.deinit(a);
    const old_lines = lx.items.len - 1;
    var i: usize = 0;
    while (i < hunks.len) {
        var j = i;
        while (j + 1 < hunks.len and (hunks[j + 1].old_start - hunks[j].old_end) as usize <= 2 * context) j += 1;
        const lead = #min(hunks[i].old_start as usize, context);
        const old_lo = hunks[i].old_start as usize - lead;
        const new_lo = hunks[i].new_start as usize - lead;
        const old_hi = #min(hunks[j].old_end as usize + context, old_lines);
        const new_hi = hunks[j].new_end as usize + (old_hi - hunks[j].old_end as usize);
        const head = fmt_range(a, old_lo, old_hi, new_lo, new_hi);
        out.append_slice(a, head);
        var at = old_lo;
        for h in hunks[i .. j + 1] {
            put_lines(a, &out, ' ', before, lx.items, at, h.old_start as usize);
            put_lines(a, &out, '-', before, lx.items, h.old_start as usize, h.old_end as usize);
            put_lines(a, &out, '+', after, ly.items, h.new_start as usize, h.new_end as usize);
            at = h.old_end as usize;
        }
        put_lines(a, &out, ' ', before, lx.items, at, old_hi);
        i = j + 1;
        mem.free(a, head);
    }
    return out.to_owned_slice(a);
}

fn fmt_range(a: mem.Allocator, old_lo: usize, old_hi: usize, new_lo: usize, new_hi: usize) []u8 {
    // 一行都没有的那边写它前面那一行（空文件是 0），同 GNU、git：补丁工具照它找地方
    const old_at = if (old_hi > old_lo) old_lo + 1 else old_lo;
    const new_at = if (new_hi > new_lo) new_lo + 1 else new_lo;
    return fmt.alloc_print(a, $"@@ -{old_at},{old_hi - old_lo} +{new_at},{new_hi - new_lo} @@\n");
}

// s 的第 from..to 行（starts 是 line_starts 给的），每行前面加 mark
fn put_lines(
    a: mem.Allocator, out: *RawList(u8), mark: u8, s: []const u8, starts: []const usize, from: usize, to: usize
) void {
    for k in [from..to) {
        const l = s[starts[k]..starts[k + 1]];
        out.push(a, mark);
        out.append_slice(a, l);
        if (l.len == 0 or l[^1] != '\n') out.append_slice(a, "\n\\ No newline at end of file\n");
    }
}

test "统一格式：隔得近的并成一段，前后带上下文" {
    const a = testing.allocator();
    const before = "a\nb\nc\nd\ne\nf\ng\nh\n";
    const after = "a\nB\nc\nd\ne\nf\ng\nH\nz";
    const d = try unified(a, before, after, 1);
    defer mem.free(a, d);
    try #expect(d == "@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n@@ -7,2 +7,3 @@\n g\n-h\n+H\n+z\n\\ No newline at end of file\n");
    const same = try unified(a, before, before, 3);
    defer mem.free(a, same);
    try #expect(same.len == 0);
    const one = try unified(a, before, after, 3); // 中间没改的 4 行不超过 2·3：并成一段
    defer mem.free(a, one);
    try #expect(one.starts_with("@@ -1,8 +1,9 @@\n a\n-b\n+B\n"));
}

test "随机的文字：没改的行两边一样多、内容一样，按编辑能拼回新的" {
    const a = testing.allocator();
    var rng = Random.init(7);
    const words = [_][]const u8{ "a", "b", "ab", "\n", "\n", "}\n", "" };
    for round in [0..4000) {
        var old: List(u8) = .init(a);
        defer old.deinit();
        var new: List(u8) = .init(a);
        defer new.deinit();
        for _ in [0..rng.index(24)) {
            const w = rng.pick(words[0..]).!;
            const kind = rng.index(6); // 多半两边都有，少数只在一边
            if (kind != 0) old.append_slice(w);
            if (kind != 1) new.append_slice(w);
        }
        const how: Algorithm = if (round % 2 == 0) .histogram else .myers;
        const es = try edits(a, old.items, new.items, how);
        defer mem.free(a, es);
        var back: List(u8) = .init(a);
        defer back.deinit();
        var at: usize = 0;
        for e in es {
            back.append_slice(old.items[at..e.old_start]);
            back.append_slice(new.items[e.new_start..e.new_end]);
            at = e.old_end;
        }
        back.append_slice(old.items[at..]);
        try #expect(back.items == new.items);
    }
}
