// L7：engine.buffer（移植自 C++ 引擎的 src/text/buffer/buffer.cpp），测试照那边的六个搬：
// 行尾、补丁和锚点、打字合并成一步撤销、退格合并和存盘点、外部修改、随机编辑 / 撤销 / 重做和快照一致
// #test
// #output: ok   读入时 \r\n 换成 \n、记下多数的行尾，存盘换回
// #output: ok   多处编辑的补丁、锚点经补丁链懒变换（偏向、缓存）
// #output: ok   连续打字按 300 ms 和同一个词合并成一步撤销，撤销恢复选区，重做
// #output: ok   连续退格合并；关掉事务后不再合并；存盘点
// #output: ok   外部修改按行差异合成一次编辑，没改的行上的锚点不动，可以撤销
// #output: ok   随机编辑、撤销、重做和每一步的文字快照一致
// #output: 6 passed, 0 failed
// #o2-again: skip 自举的生成器在这里第二遍 O2 还能再省（SumTree.seek / Blake3.final，docs/plan.md 记着、原因还没找到）
import std.core.mem;
import std.core.testing;
import std.core.{List};
import engine.patch.{Edit};
import engine.selection.{Selection, SelectionSet};
import engine.buffer.{Buffer, TextEdit};

test "读入时 \\r\\n 换成 \\n、记下多数的行尾，存盘换回" {
    const a = testing.allocator();
    var b = try Buffer.init(a, "a\r\nb\r\nc\n");
    defer b.deinit();
    try #expect(b.text().equals("a\nb\nc\n"));
    try #expect(b.line_ending == .crlf);
    const saved = try b.save_text(a);
    defer mem.free(a, saved);
    try #expect(saved == "a\r\nb\r\nc\r\n");
    var m = try Buffer.init(a, "x\ny\nz\r\nold\rmac");
    defer m.deinit();
    try #expect(m.line_ending == .lf);
    try #expect(m.text().equals("x\ny\nz\nold\nmac"));
    var plain = try Buffer.init(a, "no newline");
    defer plain.deinit();
    const out = try plain.save_text(a);
    defer mem.free(a, out);
    try #expect(out == "no newline");
}

test "多处编辑的补丁、锚点经补丁链懒变换（偏向、缓存）" {
    const a = testing.allocator();
    var b = try Buffer.init(a, "0123456789");
    defer b.deinit();
    const before5 = b.anchor(5, .left);
    const after5 = b.anchor(5, .right);
    const at8 = b.anchor(8, .left);
    const p = try b.edit(&.{ TextEdit{ .start = 1, .end = 3, .text = "ab" }, TextEdit{ .start = 5, .end = 5, .text = "XYZ" }, TextEdit{ .start = 7, .end = 9, .text = "" } }, .{});
    try #expect(b.text().equals("0ab34XYZ569"));
    try #expect(p.edits.items.len == 3);
    try #expect(p.edits.items[1] == Edit{ .old_start = 5, .old_end = 5, .new_start = 5, .new_end = 8 });
    try #expect(b.resolve(before5) == 5);
    try #expect(b.resolve(after5) == 8);
    try #expect(b.resolve(at8) == 10); // 8 落在删掉的 [7,9) 里：左偏 → 删除点
    _ = try b.edit_one(0, 0, ">>", .{});
    try #expect(b.resolve(after5) == 10);
    var cached = after5;
    try #expect(b.rebase(&cached) == 10);
    try #expect(cached.version == b.version);
    _ = try b.edit_one(0, 2, "", .{});
    try #expect(b.rebase(&cached) == 8);
    try #expect(b.resolve(after5) == 8);
    // 从最初版本到现在的组合补丁
    var all = try b.changes_since(a, 0);
    defer all.deinit(a);
    try #expect(all.map(5, .right) == 8);
}

// 在主选区的光标处打 s（打字、给定的时间），选区跟着走，时间往后 50 ms
fn type_text(a: mem.Allocator, b: *Buffer, sel: *SelectionSet, t: *u64, s: []const u8) anyerror!void {
    const at = sel.primary_selection().head;
    var before = try sel.clone(a);
    defer before.deinit(a);
    _ = try b.edit_one(at, at, s, .{ .kind = .typing, .before = &before, .time_ms = t.* });
    var p = try b.changes_since(a, b.version - 1);
    defer p.deinit(a);
    try sel.transform(a, &p, .right);
    t.* += 50;
}

fn type_char(a: mem.Allocator, b: *Buffer, sel: *SelectionSet, t: *u64, c: u8) anyerror!void {
    const one = [_]u8{c};
    try type_text(a, b, sel, t, one[0..]);
}

test "连续打字按 300 ms 和同一个词合并成一步撤销，撤销恢复选区，重做" {
    const a = testing.allocator();
    var b = try Buffer.init(a, "");
    defer b.deinit();
    var sel = try SelectionSet.one(a, Selection.cursor(0));
    defer sel.deinit(a);
    var t: u64 = 1000;
    for ("hello") |c| try type_char(a, &b, &sel, &t, c);
    try type_text(a, &b, &sel, &t, " ");
    for ("world") |c| try type_char(a, &b, &sel, &t, c); // 新词：另起一步
    try #expect(b.text().equals("hello world"));
    try #expect(b.modified());
    var s1 = (try b.undo()).?;
    defer s1.deinit(a);
    try #expect(b.text().equals("hello "));
    try #expect(s1.primary_selection() == Selection.cursor(6));
    var s2 = (try b.undo()).?;
    defer s2.deinit(a);
    try #expect(b.text().equals(""));
    try #expect(s2.primary_selection() == Selection.cursor(0));
    try #expect((try b.undo()) == null);
    try #expect(!b.modified());
    var r = (try b.redo()).?;
    defer r.deinit(a);
    try #expect(b.text().equals("hello "));
    try #expect(r.primary_selection() == Selection.cursor(6));
    var r2 = (try b.redo()).?;
    r2.deinit(a);
    try #expect(b.text().equals("hello world"));
    // 超过 300 ms 另起一步
    sel.set(Selection.cursor(11));
    try type_text(a, &b, &sel, &t, "!");
    t += 1000;
    try type_text(a, &b, &sel, &t, "?");
    var u = (try b.undo()).?;
    u.deinit(a);
    try #expect(b.text().equals("hello world!"));
    // 新的编辑清空重做栈
    _ = try b.edit_one(0, 0, "X", .{});
    try #expect(!b.can_redo());
}

test "连续退格合并；关掉事务后不再合并；存盘点" {
    const a = testing.allocator();
    var b = try Buffer.init(a, "abcdef");
    defer b.deinit();
    var t: u64 = 0;
    var at: usize = 6;
    while (at > 3) : (at -= 1) {
        t += 10;
        _ = try b.edit_one(at - 1, at, "", .{ .kind = .deleting, .time_ms = t });
    }
    try #expect(b.text().equals("abc"));
    b.mark_saved();
    try #expect(!b.modified());
    t += 10;
    _ = try b.edit_one(2, 3, "", .{ .kind = .deleting, .time_ms = t }); // 存盘点之后：另起一步
    try #expect(b.modified());
    var u1 = (try b.undo()).?;
    u1.deinit(a);
    try #expect(b.text().equals("abc"));
    try #expect(!b.modified());
    var u2 = (try b.undo()).?;
    u2.deinit(a);
    try #expect(b.text().equals("abcdef")); // 三次退格是一步
    try #expect(b.modified());
}

test "外部修改按行差异合成一次编辑，没改的行上的锚点不动，可以撤销" {
    const a = testing.allocator();
    var b = try Buffer.init(a, "line1\nline2\nline3\n");
    defer b.deinit();
    const a3 = b.anchor(b.text().line_start(2), .left);
    _ = try b.reload("line1\nchanged\nline3\nline4\r\n");
    try #expect(b.text().equals("line1\nchanged\nline3\nline4\n"));
    try #expect(b.resolve(a3) == 14);
    try #expect(b.line_ending == .lf);
    var last = try b.changes_since(a, b.version - 1);
    defer last.deinit(a);
    try #expect(last.edits.items.len == 2);
    var u = (try b.undo()).?;
    u.deinit(a);
    try #expect(b.text().equals("line1\nline2\nline3\n"));
    try #expect(b.resolve(a3) == 12);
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

test "随机编辑、撤销、重做和每一步的文字快照一致" {
    const a = testing.allocator();
    var rng = Rng{ .s = 77 };
    var b = try Buffer.init(a, "seed text\n");
    defer b.deinit();
    var past: List([]u8) = .{}; // 每一步的文字（自己的一份）
    defer {
        for (past.items) |s| mem.free(a, s);
        past.deinit(a);
    }
    var future: List([]u8) = .{};
    defer {
        for (future.items) |s| mem.free(a, s);
        future.deinit(a);
    }
    try past.push(a, b.text().to_string(a));
    for (0..400) |_| {
        const op = rng.below(10);
        if (op < 6) {
            const n = b.size();
            const at = rng.below(n + 1);
            const end = #min(n, at + rng.below(5));
            var ins: [2]u8 = undefined;
            var k = rng.below(3);
            for (0..k) |j| ins[j] = 'a' + (rng.below(26) as u8);
            if (at == end and k == 0) {
                ins[0] = 'z';
                k = 1;
            }
            _ = try b.edit_one(at, end, ins[0..k], .{});
            try past.push(a, b.text().to_string(a));
            for (future.items) |s| mem.free(a, s);
            future.clear();
        } else if (op < 8) {
            const got = try b.undo();
            try #expect((got != null) == (past.items.len > 1));
            if (got) |s| {
                var sel = s;
                sel.deinit(a);
                try future.push(a, past.pop().?);
            }
        } else {
            const got = try b.redo();
            try #expect((got != null) == (future.items.len > 0));
            if (got) |s| {
                var sel = s;
                sel.deinit(a);
                try past.push(a, future.pop().?);
            }
        }
        try #expect(b.text().equals(past.items[^1]));
    }
}
