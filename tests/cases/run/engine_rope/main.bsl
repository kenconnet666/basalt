// L7：engine.rope（移植自 C++ 引擎的 src/text/buffer/rope.cpp），测试照那边的六个搬：块的位图和摘要；各种换算和照字面算的一致；
// 随机编辑和数组对照、结构和块都合规；快照和原文互不影响；slice、append、按行和按块遍历；大文本并行建块，块都在 56～128 字节
// #test
// #output: ok   块的位图和摘要
// #output: ok   各种换算和照字面算的一致（ASCII、中文、表情、制表符、空行）
// #output: ok   随机编辑（插入、删除、替换）和数组对照，结构和块都合规
// #output: ok   快照和原文互不影响
// #output: ok   slice、append、按行和按块遍历
// #output: ok   大文本按格点并行建块，块都在 56～128 字节
// #output: 6 passed, 0 failed
// #o2-again: skip 自举的生成器在这里第二遍 O2 还能再省（SumTree.seek / Blake3.final，docs/plan.md 记着、原因还没找到）
import std.core.mem;
import std.thread.tasks;
import std.core.testing;
import std.core.{List};
import engine.rope;

const Rope = rope.Rope;
const Point = rope.Point;
const PointUtf16 = rope.PointUtf16;
const TextSummary = rope.TextSummary;

// ---------------------------------------------------------------- 照字面算的参照实现

fn is_char_start(c: u8) bool {
    return c & 0xC0 != 0x80;
}

fn brute_point(s: []const u8, o: usize) Point {
    var p = Point{};
    for (s[0..o]) |c| p = if (c == '\n') Point{ .row = p.row + 1, .column = 0 } else Point{ .row = p.row, .column = p.column + 1 };
    return p;
}

fn brute_utf16(s: []const u8, o: usize) usize {
    var u: usize = 0;
    for (s[0..o]) |c| {
        if (is_char_start(c)) u += if (c >= 0xF0) 2 else 1;
    }
    return u;
}

fn brute_point_utf16(s: []const u8, o: usize) PointUtf16 {
    var start = o;
    while (start > 0 and s[start - 1] != '\n') start -= 1;
    return .{ .row = brute_point(s, o).row, .column = (brute_utf16(s, o) - brute_utf16(s, start)) as u32 };
}

// 固定种子的伪随机数（xorshift64*）：结果和平台无关
const Rng = struct {
    s: u64,

    fn next(self: *Rng) u32 {
        self.s ^= self.s >> 12;
        self.s ^= self.s << 25;
        self.s ^= self.s >> 27;
        return ((self.s *% 2685821657736338717) >> 32) as u32;
    }

    fn below(self: *Rng, n: usize) usize {
        return (self.next() as usize) % n;
    }
};

const alphabet = [_][]const u8{ "a", "b", "c", "x", " ", " ", "\n", "\t", "é", "中", "文", "😀", "𝄞" };

// 随机文字：ASCII、换行、制表符、两三四字节的字
fn random_text(a: mem.Allocator, rng: *Rng, pieces: usize) anyerror![]u8 {
    var s: List(u8) = .{};
    const outcome: anyerror![]u8 = finish: {
        for (0..pieces) |_| (s.append_slice(a, alphabet[rng.below(alphabet.len)]) catch |err| break :finish err);
        break :finish s.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { s.deinit(a); }
    return outcome;
}

// 随机的字符边界
fn random_boundary(rng: *Rng, s: []const u8) usize {
    var o = if (s.len == 0) 0 else rng.below(s.len + 1);
    while (o > 0 and o < s.len and !is_char_start(s[o])) o -= 1;
    return o;
}

fn check_all_positions(r: *const Rope, s: []const u8) anyerror!void {
    #expect(r.size() == s.len) catch |err| return err;
    #expect(r.summary().* == TextSummary.of(s)) catch |err| return err;
    var line_starts: List(usize) = .{};
    const a = testing.allocator();
    const failed_with: ?anyerror = finish: {
        line_starts.push(a, 0) catch |err| break :finish err;
        for (s, 0..) |c, i| {
            if (c == '\n') (line_starts.push(a, i + 1) catch |err| break :finish err);
        }
        #expect(r.line_count() as usize == line_starts.len()) catch |err| break :finish err;
        for (line_starts.items, 0..) |st, row| {
            #expect(r.line_start(row as u32) == st) catch |err| break :finish err;
            const e = if (row + 1 < line_starts.len()) line_starts.items[row + 1] - 1 else s.len;
            #expect(r.line_end(row as u32) == e) catch |err| break :finish err;
        }
        for (0 .. s.len + 1) |o| {
            if (o < s.len and !is_char_start(s[o])) continue;
            const p = brute_point(s, o);
            #expect(r.offset_to_point(o) == p) catch |err| break :finish err;
            #expect(r.point_to_offset(p) == o) catch |err| break :finish err;
            const u = brute_utf16(s, o);
            #expect(r.offset_to_utf16(o) == u) catch |err| break :finish err;
            #expect(r.utf16_to_offset(u) == o) catch |err| break :finish err;
            const pu = brute_point_utf16(s, o);
            #expect(r.offset_to_point_utf16(o) == pu) catch |err| break :finish err;
            #expect(r.point_utf16_to_offset(pu) == o) catch |err| break :finish err;
        }
        break :finish null;
    };
    line_starts.deinit(a);
    if (failed_with) |failure| return failure;
}

// ---------------------------------------------------------------- 测试

test "块的位图和摘要" {
    const c = rope.Chunk.make("a\t中\n😀b\n");
    const s = c.summary();
    #expect(s == TextSummary.of("a\t中\n😀b\n")) catch |err| return err;
    #expect(s.bytes == 12) catch |err| return err;
    #expect(s.chars == 7) catch |err| return err;
    #expect(s.utf16 == 8) catch |err| return err; // 😀 是代理对
    #expect(s.lines == Point{ .row = 2, .column = 0 }) catch |err| return err;
    #expect(s.longest_row == 0) catch |err| return err;
    #expect(s.longest_row_chars == 3) catch |err| return err;
    #expect(c.tabs == 2) catch |err| return err;
    // 摘要的拼接：最长行跨段
    var x = TextSummary.of("xx\nabc");
    const y = TextSummary.of("defg\nz");
    x.add(&y);
    #expect(x == TextSummary.of("xx\nabcdefg\nz")) catch |err| return err;
    #expect(x.longest_row == 1) catch |err| return err;
    #expect(x.longest_row_chars == 7) catch |err| return err;
}

test "各种换算和照字面算的一致（ASCII、中文、表情、制表符、空行）" {
    const a = testing.allocator();
    for ([_][]const u8{ "", "\n", "abc", "a\n\nb\n", "中文\t😀\n第二行𝄞x\n\n末行" }) |s| {
        var r = Rope.from_text(a, null, s);
        #expect(r.check()) catch |err| { r.deinit(a); return err; };
        #expect(r.equals(s)) catch |err| { r.deinit(a); return err; };
        check_all_positions(&r, s) catch |err| { r.deinit(a); return err; };
        r.deinit(a);
    }
    var r = Rope.from_text(a, null, "a😀b");
    const failed_with: ?anyerror = finish: {
        #expect(r.utf16_to_offset(2) == 5) catch |err| break :finish err; // 代理对中间：取这个字之后
        #expect(r.clip_offset(2, .left) == 1) catch |err| break :finish err;
        #expect(r.clip_offset(2, .right) == 5) catch |err| break :finish err;
        #expect(r.point_to_offset(.{ .row = 0, .column = 99 }) == 6) catch |err| break :finish err; // 列超过行尾夹到行尾
        #expect(r.point_to_offset(.{ .row = 5, .column = 0 }) == 6) catch |err| break :finish err;
        break :finish null;
    };
    r.deinit(a);
    if (failed_with) |failure| return failure;
}

test "随机编辑（插入、删除、替换）和数组对照，结构和块都合规" {
    const a = testing.allocator();
    var rng = Rng{ .s = 1234 };
    const start = random_text(a, &rng, 3000) catch |err| return err;
    var ref: List(u8) = .{};
    ref.append_slice(a, start) catch |err| { ref.deinit(a); mem.free(a, start); return err; };
    var r = Rope.from_text(a, null, ref.items);
    #expect(r.check()) catch |err| { r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
    for (0..3000) |round| {
        var lo = random_boundary(&rng, ref.items);
        var hi = random_boundary(&rng, ref.items);
        if (lo > hi) {
            const t = lo;
            lo = hi;
            hi = t;
        }
        if (rng.below(4) != 0) { // 多数是打字、小删除
            hi = #min(hi, lo + rng.below(8));
            while (hi < ref.len() and !is_char_start(ref.items[hi])) hi += 1;
        }
        const ins = random_text(a, &rng, if (rng.below(20) == 0) rng.below(400) else rng.below(4)) catch |err| { r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        const with = if (rng.below(10) == 0) ins[0..0] else ins;
        r.replace(a, lo, hi, with);
        var next: List(u8) = .{};
        next.append_slice(a, ref.items[0..lo]) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        next.append_slice(a, with) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        next.append_slice(a, ref.items[hi..]) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        ref.deinit(a);
        ref = next;
        #expect(r.size() == ref.len()) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        if (round % 97 == 0) {
            #expect(r.check()) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
            #expect(r.equals(ref.items)) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
            #expect(r.summary().* == TextSummary.of(ref.items)) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
        }
        if (round % 500 == 0) (check_all_positions(&r, ref.items) catch |err| { mem.free(a, ins); r.deinit(a); ref.deinit(a); mem.free(a, start); return err; });
        mem.free(a, ins);
    }
    #expect(r.check()) catch |err| { r.deinit(a); ref.deinit(a); mem.free(a, start); return err; };
    const all = r.to_string(a);
    const failed_with: ?anyerror = finish: {
        #expect(all == ref.items) catch |err| break :finish err;
        check_all_positions(&r, ref.items) catch |err| break :finish err;
        // 删光再打字
        r.erase(a, 0, r.size());
        #expect(r.is_empty()) catch |err| break :finish err;
        r.insert(a, 0, "x");
        #expect(r.equals("x")) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, all);
    r.deinit(a);
    ref.deinit(a);
    mem.free(a, start);
    if (failed_with) |failure| return failure;
}

test "快照和原文互不影响" {
    const a = testing.allocator();
    var rng = Rng{ .s = 99 };
    const text = random_text(a, &rng, 20000) catch |err| return err;
    var r = Rope.from_text(a, null, text);
    var snap = r.clone(); // O(1)
    #expect(snap.tree.same_root(&r.tree)) catch |err| { snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    const at = r.clip_offset(100, .left);
    r.insert(a, at, "插入");
    const lo = r.clip_offset(5000, .left);
    const hi = r.clip_offset(6000, .left);
    r.erase(a, lo, hi);
    #expect(snap.equals(text)) catch |err| { snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(snap.check()) catch |err| { snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(r.check()) catch |err| { snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var expect: List(u8) = .{};
    expect.append_slice(a, text[0..at]) catch |err| { expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    expect.append_slice(a, "插入") catch |err| { expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    expect.append_slice(a, text[at..]) catch |err| { expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var cut: List(u8) = .{};
    cut.append_slice(a, expect.items[0..lo]) catch |err| { cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    cut.append_slice(a, expect.items[hi..]) catch |err| { cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(r.equals(cut.items)) catch |err| { cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var b = snap.clone();
    b.append(a, &r);
    var both: List(u8) = .{};
    both.append_slice(a, text) catch |err| { both.deinit(a); b.deinit(a); cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    both.append_slice(a, cut.items) catch |err| { both.deinit(a); b.deinit(a); cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(b.equals(both.items)) catch |err| { both.deinit(a); b.deinit(a); cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(b.check()) catch |err| { both.deinit(a); b.deinit(a); cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(snap.equals(text)) catch |err| { both.deinit(a); b.deinit(a); cut.deinit(a); expect.deinit(a); snap.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var fresh = Rope.from_text(a, null, cut.items);
    const failed_with: ?anyerror = finish: {
        #expect(r.same_text(&fresh)) catch |err| break :finish err; // 分块不同、内容相同
        #expect(!r.same_text(&snap)) catch |err| break :finish err;
        break :finish null;
    };
    fresh.deinit(a);
    both.deinit(a);
    b.deinit(a);
    cut.deinit(a);
    expect.deinit(a);
    snap.deinit(a);
    r.deinit(a);
    mem.free(a, text);
    if (failed_with) |failure| return failure;
}

test "slice、append、按行和按块遍历" {
    const a = testing.allocator();
    var rng = Rng{ .s = 5 };
    const text = random_text(a, &rng, 5000) catch |err| return err;
    var r = Rope.from_text(a, null, text);
    for (0..200) |_| {
        var lo = random_boundary(&rng, text);
        var hi = random_boundary(&rng, text);
        if (lo > hi) {
            const t = lo;
            lo = hi;
            hi = t;
        }
        var s = r.slice(a, lo, hi);
        #expect(s.check()) catch |err| { s.deinit(a); r.deinit(a); mem.free(a, text); return err; };
        #expect(s.equals(text[lo..hi])) catch |err| { s.deinit(a); r.deinit(a); mem.free(a, text); return err; };
        const got = r.text(a, lo, hi);
        #expect(got == text[lo..hi]) catch |err| { mem.free(a, got); s.deinit(a); r.deinit(a); mem.free(a, text); return err; };
        mem.free(a, got);
        s.deinit(a);
    }
    // 拼回去
    const mid = r.clip_offset(1000, .left);
    var joined = r.slice(a, 0, mid);
    var rest = r.slice(a, mid, r.size());
    joined.append(a, &rest);
    #expect(joined.check()) catch |err| { rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(joined.same_text(&r)) catch |err| { rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    // 按行：和照字面切的一样
    var lines = r.lines(0);
    var start: usize = 0;
    var row: u32 = 0;
    while (lines.next(a)) |l| : (row += 1) {
        var e = start;
        while (e < text.len and text[e] != '\n') e += 1;
        #expect(l == text[start..e]) catch |err| { lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
        #expect(lines.last_row() == row) catch |err| { lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
        start = e + 1;
    }
    #expect(row == r.line_count()) catch |err| { lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var from3 = r.lines(3);
    const l3 = from3.next(a) orelse { from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return error.no_line; };
    const s3 = r.line_start(3);
    #expect(l3 == text[s3..r.line_end(3)]) catch |err| { from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    #expect(from3.last_row() == 3) catch |err| { from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    // 按块：正着拼回原文、倒着走回开头；read 给 tree-sitter 用
    var forward: List(u8) = .{};
    var cs = r.chunks(0);
    while (cs.valid()) : (cs.next()) (forward.append_slice(a, cs.text()) catch |err| { cs.deinit(a); forward.deinit(a); from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; });
    #expect(forward.items == text) catch |err| { cs.deinit(a); forward.deinit(a); from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var back = r.chunks(r.size());
    var pieces: usize = 0;
    while (back.valid()) : (back.prev()) pieces += 1;
    #expect(pieces >= text.len / 128) catch |err| { back.deinit(a); cs.deinit(a); forward.deinit(a); from3.deinit(a); lines.deinit(a); rest.deinit(a); joined.deinit(a); r.deinit(a); mem.free(a, text); return err; };
    var reader = r.chunks(0);
    var read_all: List(u8) = .{};
    const failed_with: ?anyerror = finish: {
        var o: usize = 0;
        while (o < r.size()) {
            const v = reader.read(o);
            #expect(v.len > 0) catch |err| break :finish err;
            read_all.append_slice(a, v) catch |err| break :finish err;
            o += v.len;
        }
        #expect(read_all.items == text) catch |err| break :finish err;
        #expect(reader.read(r.size()).len == 0) catch |err| break :finish err;
        #expect(reader.read(37) == text[37..reader.end()]) catch |err| break :finish err;
        break :finish null;
    };
    read_all.deinit(a);
    reader.deinit(a);
    back.deinit(a);
    cs.deinit(a);
    forward.deinit(a);
    from3.deinit(a);
    lines.deinit(a);
    rest.deinit(a);
    joined.deinit(a);
    r.deinit(a);
    mem.free(a, text);
    if (failed_with) |failure| return failure;
}

test "大文本按格点并行建块，块都在 56～128 字节" {
    const a = testing.allocator();
    const pool = tasks.Pool.init(a, .{ .threads = 3 }) catch |err| return err;
    var rng = Rng{ .s = 3 };
    const text = random_text(a, &rng, 300000) catch |err| { pool.deinit(); return err; };
    var r = Rope.from_text(a, pool, text);
    #expect(r.check()) catch |err| { r.deinit(a); mem.free(a, text); pool.deinit(); return err; };
    #expect(r.equals(text)) catch |err| { r.deinit(a); mem.free(a, text); pool.deinit(); return err; };
    #expect(r.summary().* == TextSummary.of(text)) catch |err| { r.deinit(a); mem.free(a, text); pool.deinit(); return err; };
    var lo: usize = 128;
    var hi: usize = 0;
    var n: usize = 0;
    var cs = r.chunks(0);
    const failed_with: ?anyerror = finish: {
        while (cs.valid()) : (cs.next()) {
            lo = #min(lo, cs.text().len);
            hi = #max(hi, cs.text().len);
            n += 1;
        }
        #expect(lo >= 56) catch |err| break :finish err;
        #expect(hi <= 128) catch |err| break :finish err;
        #expect(text.len / n >= 100) catch |err| break :finish err; // 读入时块接近装满
        for (0..1000) |_| {
            const o = random_boundary(&rng, text);
            #expect(r.point_to_offset(r.offset_to_point(o)) == o) catch |err| break :finish err;
            #expect(r.utf16_to_offset(r.offset_to_utf16(o)) == o) catch |err| break :finish err;
        }
        break :finish null;
    };
    cs.deinit(a);
    r.deinit(a);
    mem.free(a, text);
    pool.deinit();
    if (failed_with) |failure| return failure;
}
