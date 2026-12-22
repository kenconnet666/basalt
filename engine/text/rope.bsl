//*
rope：持久化的文本（移植自 C++ 引擎的 src/text/buffer/rope.h / rope.cpp；结构同 Zed 的 rope）。
- 一棵 SumTree，叶子里的项是不超过 128 字节的块；块带四张位图（字符起点、UTF-16 码元、换行、制表符），块内的换算都是位运算
  （#pop_count、#deposit_bits），块之间按结点里存的摘要二分。字节偏移 ↔ 行列 ↔ UTF-16 都是 O(log n)。
- clone = 快照（O(1)）：界面线程改，后台线程（解析、LSP、搜索、保存）拿快照读，不加锁。
- 只存 UTF-8；行以 '\n' 分（'\r\n' 读入时由缓冲区换掉）。位置一律是字节偏移，改的时候区间端点要落在字符边界上（clip_offset 夹过去）。
- 块的大小：56～128 字节（只有一个块时可以更小），块的边界落在字符边界上。

    var r = Rope.from_text(a, null, "第一行\n第二行");
    // 用完后调用 r.deinit(a)，提前返回也要释放。
    r.replace(a, 0, 3, "头");
    const p = r.offset_to_point(4);       // .{ .row = 0, .column = 4 }

同 sum_tree：分配失败 panic（C++ 版直接中止），改的方法都收分配器（要线程安全的：快照可能在别的线程放掉）。
*//

import std.core.mem;
import std.thread.tasks;
import std.core.{RawList};
import engine.text.sum_tree.{SumTree, Bias};

pub const chunk_capacity: usize = 128;
// 块不小于这么多（只有一个块时除外）：编辑后新分出的文字不到这么多就并上一个邻居，拼接时接缝两边有一边不到就重新分。
// 重新分的块在 59～128 之间（见 piece_count），这个下限不会让刚分好的块又被合并
const min_chunk: usize = 56;

const B32 = #Vector(32, u8);

// 行列：行从 0 起，列是这一行里的字节数
@derive(.eq)
pub const Point = struct {
    row: u32 = 0,
    column: u32 = 0,

    // 接在后面：b 有换行时取 b 的列，否则列相加
    pub fn plus(a: Point, b: Point) Point {
        if (b.row > 0) return .{ .row = a.row + b.row, .column = b.column };
        return .{ .row = a.row, .column = a.column + b.column };
    }
};

// 行列，列是 UTF-16 码元（LSP 的 Position）
@derive(.eq)
pub const PointUtf16 = struct { row: u32 = 0, column: u32 = 0 };

// 一段文字的摘要（结合但不交换：最长行跨段时要拼接）
@derive(.eq)
pub const TextSummary = struct {
    bytes: usize = 0,
    utf16: usize = 0, // UTF-16 码元数
    chars: usize = 0, // 码点数
    lines: Point = .{}, // 换行数、最后一行的字节数
    last_line_utf16: u32 = 0, // 最后一行的 UTF-16 码元数
    first_line_chars: u32 = 0, // 第一行的码点数（不含换行）
    last_line_chars: u32 = 0, // 最后一行的码点数
    longest_row: u32 = 0, // 最长的一行（按码点数，并列取前面的）
    longest_row_chars: u32 = 0,

    pub fn add(self: *TextSummary, o: *const TextSummary) void {
        const joined = self.last_line_chars + o.first_line_chars; // 接缝处的那一行
        if (joined > self.longest_row_chars) {
            self.longest_row = self.lines.row;
            self.longest_row_chars = joined;
        }
        if (o.longest_row_chars > self.longest_row_chars) {
            self.longest_row = self.lines.row + o.longest_row;
            self.longest_row_chars = o.longest_row_chars;
        }
        if (self.lines.row == 0) self.first_line_chars += o.first_line_chars;
        if (o.lines.row == 0) {
            self.last_line_chars += o.first_line_chars;
            self.last_line_utf16 += o.last_line_utf16;
        } else {
            self.last_line_chars = o.last_line_chars;
            self.last_line_utf16 = o.last_line_utf16;
        }
        self.bytes += o.bytes;
        self.utf16 += o.utf16;
        self.chars += o.chars;
        self.lines = self.lines.plus(o.lines);
    }

    // 直接扫一段文字算（测试和小段文字用）
    pub fn of(text: []const u8) TextSummary {
        var s = TextSummary{};
        var row_chars: u32 = 0;
        for b in text {
            s.bytes += 1;
            if (b == '\n') {
                if (s.lines.row == 0) s.first_line_chars = row_chars;
                if (row_chars > s.longest_row_chars) {
                    s.longest_row = s.lines.row;
                    s.longest_row_chars = row_chars;
                }
                s.chars += 1;
                s.utf16 += 1;
                s.lines.row += 1;
                s.lines.column = 0;
                s.last_line_utf16 = 0;
                row_chars = 0;
                continue;
            }
            s.lines.column += 1;
            if (b & 0xC0 != 0x80) {
                s.chars += 1;
                row_chars += 1;
                const units: u32 = if (b >= 0xF0) 2 else 1;
                s.utf16 += units;
                s.last_line_utf16 += units;
            }
        }
        if (s.lines.row == 0) s.first_line_chars = row_chars;
        s.last_line_chars = row_chars;
        if (row_chars > s.longest_row_chars) {
            s.longest_row = s.lines.row;
            s.longest_row_chars = row_chars;
        }
        return s;
    }
};

// ---------------------------------------------------------------- 位图

// 低 n 位
fn below(n: usize) u128 {
    if (n >= 128) return ~(0 as u128);
    return ((1 as u128) << n) - 1;
}

// 最高置位的位置；调用方保证 m 不是 0
fn highest(m: u128) usize {
    return 127 - (#clz(m) as usize);
}

// 最低置位的位置；0 时 128
fn lowest(m: u128) usize {
    return #ctz(m) as usize;
}

fn count(m: u128) usize {
    return #pop_count(m) as usize;
}

// 第 n 个（从 0 数）置位的位置（pdep）；不够时 128
fn nth_set(m: u128, n_in: usize) usize {
    const lo = #trunc(u64, m);
    const hi = #trunc(u64, m >> 64);
    var n = n_in;
    const c = #pop_count(lo) as usize;
    if (n < c) return #ctz(#deposit_bits((1 as u64) << n, lo)) as usize;
    n -= c;
    if (n >= (#pop_count(hi) as usize)) return 128;
    return 64 + (#ctz(#deposit_bits((1 as u64) << n, hi)) as usize);
}

fn is_char_start(c: u8) bool {
    return c & 0xC0 != 0x80;
}

// i 或它前面最近的字符边界（最多退 3 字节；不合法的 UTF-8 找不到时不退）
fn floor_boundary(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    var k: usize = 0;
    while (k < 4 and k <= i) : (k += 1) {
        if (i - k == 0 or is_char_start(s[i - k])) return i - k;
    }
    return i;
}

// 一段文字分成几块：不超过 128 字节是一块；否则按 125 字节一份均分（退到字符边界最多 3 字节，块不超过 128、不小于 59）
fn piece_count(len: usize) usize {
    if (len == 0) return 0;
    if (len <= chunk_capacity) return 1;
    return (len + 124) / 125;
}

// 第 k 块的起点（k == n 时是末尾）；每块的起点只看 k，可以并行
fn piece_cut(s: []const u8, n: usize, k: usize) usize {
    if (k == 0) return 0;
    if (k >= n) return s.len;
    return floor_boundary(s, s.len / n * k + #min(k, s.len % n));
}

// ---------------------------------------------------------------- 块

// 一块文字和它的位图（第 i 位对应 text[i]）
pub const Chunk = struct {
    chars: u128 = 0, // UTF-8 字符的首字节
    utf16: u128 = 0, // 置位数 = UTF-16 码元数：首字节置位，四字节字符（代理对）再置下一位
    newlines: u128 = 0, // '\n'
    tabs: u128 = 0, // '\t'
    len: u8 = 0,
    text: [chunk_capacity]u8 = #zero([chunk_capacity]u8),

    // s 不超过 128 字节。一次比 32 个字节（AVX2），比出来的 bool 向量 #bitmask 成位图
    pub fn make(s: []const u8) Chunk {
        if (s.len > chunk_capacity) #panic("rope: chunk too long");
        var c = Chunk{ .len = s.len as u8 };
        for b, i in s, [0..) { c.text[i] = b; }
        var four: u128 = 0;
        for i in [0..4) {
            const v = #load(B32, c.text[32 * i ..]);
            const at = 32 * i;
            c.newlines |= (#bitmask(v == #splat(B32, '\n')) as u128) << at;
            c.tabs |= (#bitmask(v == #splat(B32, '\t')) as u128) << at;
            c.chars |= (#bitmask(v & #splat(B32, 0xC0) != #splat(B32, 0x80)) as u128) << at; // 不是续字节 0x80..0xBF
            four |= (#bitmask(v >= #splat(B32, 0xF0)) as u128) << at;
        }
        const valid = below(s.len);
        c.chars &= valid;
        c.utf16 = c.chars | ((four & valid) << 1);
        return c;
    }

    pub fn view(self: *const Chunk) []const u8 {
        return self.text[0..self.len];
    }

    pub fn summary(self: *const Chunk) TextSummary {
        var s = TextSummary{ .bytes = self.len, .utf16 = count(self.utf16), .chars = count(self.chars) };
        if (self.newlines == 0) {
            s.lines = .{ .row = 0, .column = self.len };
            s.last_line_utf16 = s.utf16 as u32;
            s.first_line_chars = s.chars as u32;
            s.last_line_chars = s.chars as u32;
            s.longest_row_chars = s.chars as u32;
            return s;
        }
        const last = highest(self.newlines);
        const after = ~below(last + 1);
        s.lines = .{ .row = count(self.newlines) as u32, .column = (self.len as usize - last - 1) as u32 };
        s.last_line_utf16 = count(self.utf16 & after) as u32;
        s.last_line_chars = count(self.chars & after) as u32;
        s.first_line_chars = count(self.chars & below(lowest(self.newlines))) as u32;
        // 最长行：逐个换行数码点（同 Zed 的 longest_row）
        var nl = self.newlines;
        var start: usize = 0;
        var row: u32 = 0;
        while (nl != 0) : (row += 1) {
            const p = lowest(nl);
            const n = count(self.chars & below(p) & ~below(start)) as u32;
            if (n > s.longest_row_chars) {
                s.longest_row = row;
                s.longest_row_chars = n;
            }
            start = p + 1;
            nl &= nl - 1;
        }
        if (s.last_line_chars > s.longest_row_chars) {
            s.longest_row = row;
            s.longest_row_chars = s.last_line_chars;
        }
        return s;
    }
};

pub const ChunkTraits = struct {
    pub const Item = Chunk;
    pub const Summary = TextSummary;
    // 叶子 7 块：落在通用分配器的一档里（C++ 版量过：8 块要多占一档，内存从文字的 2.65 倍降到 2.4 倍）
    pub const leaf_capacity: usize = 7;
    pub const fanout: usize = 16; // 内部结点约 1 KB

    pub fn summarize(c: *const Chunk) TextSummary {
        return c.summary();
    }
};

pub const Tree = SumTree(ChunkTraits);

fn build(a: mem.Allocator, pool: ?*tasks.Pool, s: []const u8) Tree {
    const n = piece_count(s.len);
    return Tree.from_fn(a, pool, n, |k, out| => {
        out.* = Chunk.make(s[piece_cut(s, n, k)..piece_cut(s, n, k + 1)]);
    });
}

// 块里 offset 之前的行列
fn chunk_point(c: *const Chunk, offset: usize) Point {
    const nl = c.newlines & below(offset);
    if (nl == 0) return .{ .row = 0, .column = offset as u32 };
    return .{ .row = count(nl) as u32, .column = (offset - highest(nl) - 1) as u32 };
}

fn chunk_point_utf16(c: *const Chunk, offset: usize) PointUtf16 {
    const before = below(offset);
    const nl = c.newlines & before;
    if (nl == 0) return .{ .row = 0, .column = count(c.utf16 & before) as u32 };
    return .{ .row = count(nl) as u32, .column = count(c.utf16 & before & ~below(highest(nl) + 1)) as u32 };
}

// 小段文字的缓冲：放得下就在栈上（打字时不分配）
const Scratch = struct {
    small: [512]u8 = undefined,
    len: usize = 0,
    big: RawList(u8) = .{},
    a: mem.Allocator,

    fn append(self: *Scratch, s: []const u8) void {
        if (self.big.len() == 0 and self.len + s.len <= self.small.len) {
            for b, i in s, [0..) { self.small[self.len + i] = b; }
        } else {
            if (self.big.len() == 0) self.big.append_slice(self.a, self.small[0..self.len]);
            self.big.append_slice(self.a, s);
        }
        self.len += s.len;
    }

    fn prepend(self: *Scratch, s: []const u8) void {
        var joined: RawList(u8) = .{};
        joined.append_slice(self.a, s);
        joined.append_slice(self.a, self.view());
        self.big.deinit(self.a);
        self.big = joined;
        self.len = joined.len();
    }

    fn view(self: *const Scratch) []const u8 {
        if (self.big.len() == 0) return self.small[0..self.len];
        return self.big.items;
    }

    fn deinit(self: *Scratch) void {
        self.big.deinit(self.a);
    }
};

// ---------------------------------------------------------------- Rope

// 含某个偏移的块和它之前的摘要
const Located = struct { chunk: ?*const Chunk = null, before: TextSummary = .{} };

pub const Rope = struct {
    tree: Tree = .{},

    // 从一段文字建（块按格点均分，给了任务池又够大时并行）
    pub fn from_text(a: mem.Allocator, pool: ?*tasks.Pool, text: []const u8) Rope {
        return .{ .tree = build(a, pool, text) };
    }

    pub fn deinit(self: *Rope, a: mem.Allocator) void {
        self.tree.deinit(a);
    }

    // 快照：O(1)，以后哪边改都先复制共享的结点
    pub fn clone(self: *const Rope) Rope {
        return .{ .tree = self.tree.clone() };
    }

    pub fn size(self: *const Rope) usize {
        return self.tree.summary().bytes;
    }

    pub fn is_empty(self: *const Rope) bool {
        return self.tree.is_empty();
    }

    pub fn summary(self: *const Rope) *const TextSummary {
        return self.tree.summary();
    }

    // 行数（换行数 + 1；空文本 1 行）
    pub fn line_count(self: *const Rope) u32 {
        return self.summary().lines.row + 1;
    }

    pub fn max_point(self: *const Rope) Point {
        return self.summary().lines;
    }

    // ------------------------------------------------------------ 位置换算（越界的夹到末尾）

    // 含 offset 的块（offset == size() 时最后一块）
    fn locate(self: *const Rope, offset_in: usize) Located {
        var r = Located{};
        const n = self.size();
        const offset = #min(offset_in, n);
        const c = self.tree.seek(|s| => s.bytes > offset or s.bytes == n, &r.before);
        if (c.valid()) r.chunk = c.item();
        return r;
    }

    pub fn offset_to_point(self: *const Rope, offset_in: usize) Point {
        const offset = #min(offset_in, self.size());
        const l = self.locate(offset);
        const ch = l.chunk ?? return .{};
        return l.before.lines.plus(chunk_point(ch, offset - l.before.bytes));
    }

    // 第 row 行的开头
    pub fn line_start(self: *const Rope, row: u32) usize {
        if (row == 0) return 0;
        if (row > self.summary().lines.row) return self.size();
        var before = TextSummary{};
        const c = self.tree.seek(|s| => s.lines.row >= row, &before);
        return before.bytes + nth_set(c.item().newlines, (row - before.lines.row - 1) as usize) + 1;
    }

    // 第 row 行的结尾（'\n' 的位置；末行是 size()）
    pub fn line_end(self: *const Rope, row: u32) usize {
        if (row >= self.summary().lines.row) return self.size();
        return self.line_start(row + 1) - 1;
    }

    pub fn line_len(self: *const Rope, row: u32) u32 {
        return (self.line_end(row) - self.line_start(row)) as u32;
    }

    // 列超过行长时夹到行尾，行超过末行时到末尾
    pub fn point_to_offset(self: *const Rope, p: Point) usize {
        if (p.row > self.summary().lines.row) return self.size();
        const s = self.line_start(p.row);
        const e = self.line_end(p.row);
        return s + #min(p.column as usize, e - s);
    }

    pub fn offset_to_utf16(self: *const Rope, offset_in: usize) usize {
        const offset = #min(offset_in, self.size());
        const l = self.locate(offset);
        const ch = l.chunk ?? return 0;
        return l.before.utf16 + count(ch.utf16 & below(offset - l.before.bytes));
    }

    // 落在代理对中间时取这个字符之后
    pub fn utf16_to_offset(self: *const Rope, utf16: usize) usize {
        if (utf16 == 0) return 0;
        if (utf16 >= self.summary().utf16) return self.size();
        var before = TextSummary{};
        const c = self.tree.seek(|s| => s.utf16 >= utf16, &before);
        const ch = c.item();
        const p = nth_set(ch.utf16, utf16 - before.utf16 - 1); // 第 utf16 个码元落在的字节
        const next = ch.chars & ~below(p + 1); // 它之后的第一个字符起点
        return before.bytes + (if (next != 0) lowest(next) else ch.len as usize);
    }

    pub fn offset_to_point_utf16(self: *const Rope, offset_in: usize) PointUtf16 {
        const offset = #min(offset_in, self.size());
        const l = self.locate(offset);
        const ch = l.chunk ?? return .{};
        const inside = chunk_point_utf16(ch, offset - l.before.bytes);
        if (inside.row > 0) return .{ .row = l.before.lines.row + inside.row, .column = inside.column };
        return .{ .row = l.before.lines.row, .column = l.before.last_line_utf16 + inside.column };
    }

    pub fn point_utf16_to_offset(self: *const Rope, p: PointUtf16) usize {
        if (p.row > self.summary().lines.row) return self.size();
        const s = self.line_start(p.row);
        const e = self.line_end(p.row);
        return #min(self.utf16_to_offset(self.offset_to_utf16(s) + p.column), e);
    }

    pub fn point_to_point_utf16(self: *const Rope, p: Point) PointUtf16 {
        return self.offset_to_point_utf16(self.point_to_offset(p));
    }

    pub fn point_utf16_to_point(self: *const Rope, p: PointUtf16) Point {
        return self.offset_to_point(self.point_utf16_to_offset(p));
    }

    // 夹到字符边界（落在一个字符的中间时，left 取它的开头、right 取它之后）
    pub fn clip_offset(self: *const Rope, offset: usize, bias: Bias) usize {
        if (offset >= self.size()) return self.size();
        const l = self.locate(offset);
        const ch = l.chunk.!;
        const local = offset - l.before.bytes;
        if ((ch.chars >> local) & 1 != 0) return offset;
        if (bias == .left) {
            const m = ch.chars & below(local);
            return l.before.bytes + (if (m != 0) highest(m) else 0);
        }
        const m = ch.chars & ~below(local + 1);
        return l.before.bytes + (if (m != 0) lowest(m) else ch.len as usize);
    }

    // offset 处的字节（越界给 0）
    pub fn byte_at(self: *const Rope, offset: usize) u8 {
        if (offset >= self.size()) return 0;
        const l = self.locate(offset);
        return l.chunk.!.text[offset - l.before.bytes];
    }

    // ------------------------------------------------------------ 取内容

    // [start, end) 接到 out 后面
    pub fn append_to(self: *const Rope, a: mem.Allocator, out: *RawList(u8), start: usize, end_in: usize) void {
        const end = #min(end_in, self.size());
        if (start >= end) return;
        out.ensure_capacity(a, out.len() + (end - start));
        var before = TextSummary{};
        var c = self.tree.seek(|s| => s.bytes > start, &before);
        var pos = before.bytes;
        while (c.valid() and pos < end) : (c.next()) {
            const v = c.item().view();
            const lo = if (start > pos) start - pos else 0;
            const hi = #min(v.len, end - pos);
            out.append_slice(a, v[lo..hi]);
            pos += v.len;
        }
    }

    // [start, end) 的文字（调用方 mem.free）
    pub fn text(self: *const Rope, a: mem.Allocator, start: usize, end: usize) []u8 {
        var out: RawList(u8) = .{};
        self.append_to(a, &out, start, end);
        return out.to_owned_slice(a);
    }

    pub fn to_string(self: *const Rope, a: mem.Allocator) []u8 {
        return self.text(a, 0, self.size());
    }

    pub fn line(self: *const Rope, a: mem.Allocator, row: u32) []u8 {
        return self.text(a, self.line_start(row), self.line_end(row));
    }

    // 和 s 一样吗（逐块比，不拼起来）
    pub fn equals(self: *const Rope, s: []const u8) bool {
        if (s.len != self.size()) return false;
        var pos: usize = 0;
        var c = self.tree.first();
        while (c.valid()) : (c.next()) {
            const v = c.item().view();
            if (s[pos .. pos + v.len] != v) return false;
            pos += v.len;
        }
        return true;
    }

    // 两个 rope 的内容一样吗（分块可以不同；同一份快照直接是）
    pub fn same_text(self: *const Rope, o: *const Rope) bool {
        if (self.size() != o.size()) return false;
        if (self.tree.same_root(&o.tree)) return true;
        var ca = self.tree.first();
        var cb = o.tree.first();
        var ia: usize = 0; // 各自块里比到哪了
        var ib: usize = 0;
        while (ca.valid() and cb.valid()) {
            const va = ca.item().view()[ia..];
            const vb = cb.item().view()[ib..];
            const n = #min(va.len, vb.len);
            if (va[0..n] != vb[0..n]) return false;
            ia += n;
            ib += n;
            if (ia == ca.item().len) {
                ca.next();
                ia = 0;
            }
            if (ib == cb.item().len) {
                cb.next();
                ib = 0;
            }
        }
        return true;
    }

    // 一段做成新的 rope（中间的块和原来的共享）
    pub fn slice(self: *const Rope, a: mem.Allocator, start: usize, end_in: usize) Rope {
        const end = #min(end_in, self.size());
        if (start >= end) return .{};
        const la = self.locate(start);
        const ca = la.chunk.!;
        const a0 = la.before.bytes;
        const a_end = a0 + ca.len;
        if (end <= a_end) return Rope.from_text(a, null, ca.text[start - a0 .. end - a0]);
        const lb = self.locate(end - 1);
        const cb = lb.chunk.!;
        const b0 = lb.before.bytes;
        var out = Rope.from_text(a, null, ca.text[start - a0 .. ca.len]);
        var tail = Rope.from_text(a, null, cb.text[0 .. end - b0]);
        if (b0 > a_end) { // 中间的整块直接共享
            var t = self.tree.clone();
            var h1 = t.split(a, |s| => s.bytes <= a_end);
            h1.left.deinit(a);
            var h2 = h1.right.split(a, |s| => s.bytes <= b0 - a_end);
            h2.right.deinit(a);
            var mid = Rope{ .tree = h2.left };
            out.append(a, &mid);
            mid.deinit(a);
        }
        out.append(a, &tail);
        tail.deinit(a);
        return out;
    }

    // ------------------------------------------------------------ 遍历

    pub fn chunks(self: *const Rope, offset: usize) Chunks {
        var c = Chunks{ .tree = self.tree.clone() };
        c.seek(offset);
        return c;
    }

    pub fn lines(self: *const Rope, first_row: u32) Lines {
        const at = self.line_start(first_row);
        return .{
            .chunks = self.chunks(at),
            .offset = at,
            .end = self.size(),
            .row = first_row,
            .done = first_row > self.summary().lines.row
        };
    }

    // ------------------------------------------------------------ 编辑

    // 把 [start, end) 换成 text。打字这种小改动只复制一个叶子和路径（没有快照时就地改、不分配）
    pub fn replace(self: *Rope, a: mem.Allocator, start_in: usize, end_in: usize, text_in: []const u8) void {
        const n = self.size();
        if (start_in > end_in or end_in > n) #panic("rope: replace range out of bounds");
        const end = end_in;
        const start = start_in;
        if (start == end and text_in.len == 0) return;
        if (self.tree.is_empty()) {
            self.tree = build(a, null, text_in);
            return;
        }
        // 起点所在的块 a、终点所在的块 b（终点就在 a 里时 b = a），新文字 = a 里起点之前 + text + b 里终点之后
        const la = self.locate(start);
        const ca = la.chunk.!;
        var first = la.before.bytes;
        const a_end = first + ca.len;
        const lb = if (end <= a_end) la else self.locate(end - 1);
        const cb = lb.chunk.!;
        var last = lb.before.bytes + cb.len;
        var buf = Scratch{ .a };
        buf.append(ca.text[0 .. start - first]);
        buf.append(text_in);
        buf.append(cb.text[end - lb.before.bytes .. cb.len]);
        if (buf.len < min_chunk) { // 太小：并上一个邻居
            if (first > 0) {
                const lp = self.locate(first - 1);
                buf.prepend(lp.chunk.!.view());
                first = lp.before.bytes;
            } else if (last < n) {
                const lq = self.locate(last);
                buf.append(lq.chunk.!.view());
                last += lq.chunk.!.len;
            }
        }
        self.replace_chunks(a, first, last, buf.view());
        buf.deinit();
    }

    pub fn insert(self: *Rope, a: mem.Allocator, at: usize, text_in: []const u8) void {
        self.replace(a, at, at, text_in);
    }

    pub fn erase(self: *Rope, a: mem.Allocator, start: usize, end: usize) void {
        self.replace(a, start, end, "");
    }

    // 把从 first 起（块的起点）到 last（块的终点）的这些块换成 s 重新分的块
    fn replace_chunks(self: *Rope, a: mem.Allocator, first: usize, last: usize, s: []const u8) void {
        if (first == 0 and last == self.size() and s.len == 0) {
            self.tree.deinit(a);
            return;
        }
        // 快路径：新文字不超过一个叶子能放的块数，且要换的块都在同一个叶子里
        const n = piece_count(s.len);
        if (n <= ChunkTraits.leaf_capacity) {
            var pieces: [ChunkTraits.leaf_capacity]Chunk = undefined;
            for k in [0..n) { pieces[k] = Chunk.make(s[piece_cut(s, n, k)..piece_cut(s, n, k + 1)]); }
            const done = self.tree.replace_in_leaf(a, |e| => e.bytes > first, |before, items| => {
                var pos = before.bytes;
                var i: usize = 0;
                while (i < items.len and pos < first) : (i += 1) pos += items[i].len;
                if (pos != first or i == items.len) return null;
                var j = i;
                while (j < items.len and pos < last) : (j += 1) pos += items[j].len;
                if (pos != last) return null; // 跨叶子
                return Tree.LeafEdit{ .begin = i, .end = j, .with = pieces[0..n] };
            });
            if (done) return;
        }
        // 一般情况：切成三段，换掉中间
        var h1 = self.tree.split(a, |e| => e.bytes <= first);
        var h2 = h1.right.split(a, |e| => e.bytes <= last - first);
        h2.left.deinit(a);
        self.tree = Tree.join(a, Tree.join(a, h1.left, build(a, null, s)), h2.right);
    }

    // 接上另一段（共享它的结点；接缝两边有一边不到 min_chunk 就重新分那两块）
    pub fn append(self: *Rope, a: mem.Allocator, other: *const Rope) void {
        if (other.is_empty()) return;
        if (self.is_empty()) {
            self.tree = other.tree.clone();
            return;
        }
        const seam = self.size();
        self.tree = Tree.join(a, self.tree, other.tree.clone());
        const la = self.locate(seam - 1);
        const lb = self.locate(seam);
        const ca = la.chunk.!;
        const cb = lb.chunk.!;
        if (ca.len >= min_chunk and cb.len >= min_chunk) return;
        var buf = Scratch{ .a };
        buf.append(ca.view());
        buf.append(cb.view());
        self.replace_chunks(a, la.before.bytes, lb.before.bytes + cb.len, buf.view());
        buf.deinit();
    }

    // 结构和块都合规（测试用）：位图和照文字重算的一样、块不空、不止一块时都不小于 min_chunk
    pub fn check(self: *const Rope) bool {
        if (!self.tree.check(|x, y| => x.* == y.*)) return false;
        var n: usize = 0;
        var small: usize = 0;
        var c = self.tree.first();
        while (c.valid()) : (c.next()) {
            const ch = c.item();
            const fresh = Chunk.make(ch.view());
            if (ch.len == 0
                    or ch.chars != fresh.chars
                    or ch.utf16 != fresh.utf16
                    or ch.newlines != fresh.newlines
                    or ch.tabs != fresh.tabs)
                return false;
            n += 1;
            if (ch.len < min_chunk) small += 1;
        }
        return n <= 1 or small == 0;
    }
};

// 块游标（双向）：持有一份快照，原 rope 之后怎么改都不影响它（用完 deinit）。给 tree-sitter 的读回调、搜索、写盘用
pub const Chunks = struct {
    tree: Tree,
    cursor: Tree.Cursor = .{},
    start: usize = 0,

    pub fn deinit(self: *Chunks, a: mem.Allocator) void {
        self.tree.deinit(a);
    }

    pub fn valid(self: *const Chunks) bool {
        return self.cursor.valid();
    }

    // 当前块的文字、它在全文里的起点和终点
    pub fn text(self: *const Chunks) []const u8 {
        return self.cursor.item().view();
    }

    pub fn chunk(self: *const Chunks) *const Chunk {
        return self.cursor.item();
    }

    pub fn end(self: *const Chunks) usize {
        return self.start + self.cursor.item().len;
    }

    pub fn next(self: *Chunks) void {
        if (!self.valid()) return;
        self.start += self.cursor.item().len;
        self.cursor.next();
    }

    pub fn prev(self: *Chunks) void {
        if (!self.valid()) return;
        self.cursor.prev();
        if (self.valid()) self.start -= self.cursor.item().len;
    }

    // 移到含 offset 的块（offset == size() 时是最后一块）；就在当前块或下一块时不重新下降
    pub fn seek(self: *Chunks, offset_in: usize) void {
        if (self.valid()) {
            if (offset_in >= self.start and offset_in < self.end()) return;
            if (offset_in >= self.end()) {
                self.next();
                if (self.valid() and offset_in < self.end()) return;
            }
        }
        const n = self.tree.summary().bytes;
        const offset = #min(offset_in, n);
        var before = TextSummary{};
        self.cursor = self.tree.seek(|s| => s.bytes > offset or s.bytes == n, &before);
        self.start = before.bytes;
    }

    // 从 offset 起到块尾的文字（tree-sitter 的读回调）；offset 越界时给空
    pub fn read(self: *Chunks, offset: usize) []const u8 {
        self.seek(offset);
        if (!self.valid() or offset < self.start or offset >= self.end()) return "";
        return self.text()[offset - self.start ..];
    }
};

// 按行遍历：给出每行的内容（不含 '\n'）。一行跨块时拷进内部的缓冲，否则直接指着块（活到下一次 next；用完 deinit）
pub const Lines = struct {
    chunks: Chunks,
    offset: usize,
    end: usize,
    row: u32, // 下一行的行号
    done: bool,
    buf: RawList(u8) = .{},

    pub fn deinit(self: *Lines, a: mem.Allocator) void {
        self.chunks.deinit(a);
        self.buf.deinit(a);
    }

    // 刚给出的那一行的行号
    pub fn last_row(self: *const Lines) u32 {
        return self.row - 1;
    }

    // 下一行；没有了是 null
    pub fn next(self: *Lines, a: mem.Allocator) ?[]const u8 {
        if (self.done) return null;
        self.buf.clear();
        var spanning = false;
        while (self.chunks.valid() and self.offset < self.end) {
            const c = self.chunks.chunk();
            const local = self.offset - self.chunks.start;
            const nl = c.newlines & ~below(local);
            if (nl != 0) {
                const p = lowest(nl);
                const piece = c.text[local..p];
                var out = piece;
                if (spanning) {
                    self.buf.append_slice(a, piece);
                    out = self.buf.items;
                }
                self.offset = self.chunks.start + p + 1;
                if (self.offset >= self.chunks.end()) self.chunks.next();
                self.row += 1;
                return out;
            }
            self.buf.append_slice(a, c.text[local..c.len]);
            spanning = true;
            self.offset = self.chunks.end();
            self.chunks.next();
        }
        self.row += 1; // 最后一行（没有换行结尾；文本以换行结尾时是空行）
        self.done = true;
        return self.buf.items;
    }
};
