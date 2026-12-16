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
    var b = Buffer.init(a, "a\r\nb\r\nc\n") catch |err| return err;
    #expect(b.text().equals("a\nb\nc\n")) catch |err| { b.deinit(); return err; };
    #expect(b.line_ending == .crlf) catch |err| { b.deinit(); return err; };
    const saved = b.save_text(a) catch |err| { b.deinit(); return err; };
    #expect(saved == "a\r\nb\r\nc\r\n") catch |err| { mem.free(a, saved); b.deinit(); return err; };
    var m = Buffer.init(a, "x\ny\nz\r\nold\rmac") catch |err| { mem.free(a, saved); b.deinit(); return err; };
    #expect(m.line_ending == .lf) catch |err| { m.deinit(); mem.free(a, saved); b.deinit(); return err; };
    #expect(m.text().equals("x\ny\nz\nold\nmac")) catch |err| { m.deinit(); mem.free(a, saved); b.deinit(); return err; };
    var plain = Buffer.init(a, "no newline") catch |err| { m.deinit(); mem.free(a, saved); b.deinit(); return err; };
    const out = plain.save_text(a) catch |err| { plain.deinit(); m.deinit(); mem.free(a, saved); b.deinit(); return err; };
    #expect(out == "no newline") catch |err| { mem.free(a, out); plain.deinit(); m.deinit(); mem.free(a, saved); b.deinit(); return err; };
    mem.free(a, out);
    plain.deinit();
    m.deinit();
    mem.free(a, saved);
    b.deinit();
}

test "多处编辑的补丁、锚点经补丁链懒变换（偏向、缓存）" {
    const a = testing.allocator();
    var b = Buffer.init(a, "0123456789") catch |err| return err;
    const before5 = b.anchor(5, .left);
    const after5 = b.anchor(5, .right);
    const at8 = b.anchor(8, .left);
    const p = b.edit(&.{ TextEdit{ .start = 1, .end = 3, .text = "ab" }, TextEdit{ .start = 5, .end = 5, .text = "XYZ" }, TextEdit{ .start = 7, .end = 9, .text = "" } }, .{}) catch |err| { b.deinit(); return err; };
    #expect(b.text().equals("0ab34XYZ569")) catch |err| { b.deinit(); return err; };
    #expect(p.edits.items.len == 3) catch |err| { b.deinit(); return err; };
    #expect(p.edits.items[1] == Edit{ .old_start = 5, .old_end = 5, .new_start = 5, .new_end = 8 }) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(before5) == 5) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(after5) == 8) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(at8) == 10) catch |err| { b.deinit(); return err; }; // 8 落在删掉的 [7,9) 里：左偏 → 删除点
    _ = b.edit_one(0, 0, ">>", .{}) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(after5) == 10) catch |err| { b.deinit(); return err; };
    var cached = after5;
    #expect(b.rebase(&cached) == 10) catch |err| { b.deinit(); return err; };
    #expect(cached.version == b.version) catch |err| { b.deinit(); return err; };
    _ = b.edit_one(0, 2, "", .{}) catch |err| { b.deinit(); return err; };
    #expect(b.rebase(&cached) == 8) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(after5) == 8) catch |err| { b.deinit(); return err; };
    // 从最初版本到现在的组合补丁
    var all = b.changes_since(a, 0) catch |err| { b.deinit(); return err; };
    #expect(all.map(5, .right) == 8) catch |err| { all.deinit(a); b.deinit(); return err; };
    all.deinit(a);
    b.deinit();
}

// 在主选区的光标处打 s（打字、给定的时间），选区跟着走，时间往后 50 ms
fn type_text(a: mem.Allocator, b: *Buffer, sel: *SelectionSet, t: *u64, s: []const u8) anyerror!void {
    const at = sel.primary_selection().head;
    var before = sel.clone(a) catch |err| return err;
    _ = b.edit_one(at, at, s, .{ .kind = .typing, .before = &before, .time_ms = t.* }) catch |err| { before.deinit(a); return err; };
    var p = b.changes_since(a, b.version - 1) catch |err| { before.deinit(a); return err; };
    sel.transform(a, &p, .right) catch |err| { p.deinit(a); before.deinit(a); return err; };
    t.* += 50;
    p.deinit(a);
    before.deinit(a);
}

fn type_char(a: mem.Allocator, b: *Buffer, sel: *SelectionSet, t: *u64, c: u8) anyerror!void {
    const one = [_]u8{c};
    type_text(a, b, sel, t, one[0..]) catch |err| return err;
}

test "连续打字按 300 ms 和同一个词合并成一步撤销，撤销恢复选区，重做" {
    const a = testing.allocator();
    var b = Buffer.init(a, "") catch |err| return err;
    var sel = SelectionSet.one(a, Selection.cursor(0)) catch |err| { b.deinit(); return err; };
    var t: u64 = 1000;
    for ("hello") |c| (type_char(a, &b, &sel, &t, c) catch |err| { sel.deinit(a); b.deinit(); return err; });
    type_text(a, &b, &sel, &t, " ") catch |err| { sel.deinit(a); b.deinit(); return err; };
    for ("world") |c| (type_char(a, &b, &sel, &t, c) catch |err| { sel.deinit(a); b.deinit(); return err; }); // 新词：另起一步
    #expect(b.text().equals("hello world")) catch |err| { sel.deinit(a); b.deinit(); return err; };
    #expect(b.modified()) catch |err| { sel.deinit(a); b.deinit(); return err; };
    var s1 = (b.undo() catch |err| { sel.deinit(a); b.deinit(); return err; }).?;
    #expect(b.text().equals("hello ")) catch |err| { s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    #expect(s1.primary_selection() == Selection.cursor(6)) catch |err| { s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    var s2 = (b.undo() catch |err| { s1.deinit(a); sel.deinit(a); b.deinit(); return err; }).?;
    #expect(b.text().equals("")) catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    #expect(s2.primary_selection() == Selection.cursor(0)) catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    #expect((b.undo() catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; }) == null) catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    #expect(!b.modified()) catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; };
    var r = (b.redo() catch |err| { s2.deinit(a); s1.deinit(a); sel.deinit(a); b.deinit(); return err; }).?;
    const failed_with: ?anyerror = finish: {
        #expect(b.text().equals("hello ")) catch |err| break :finish err;
        #expect(r.primary_selection() == Selection.cursor(6)) catch |err| break :finish err;
        var r2 = (b.redo() catch |err| break :finish err).?;
        r2.deinit(a);
        #expect(b.text().equals("hello world")) catch |err| break :finish err;
        // 超过 300 ms 另起一步
        sel.set(Selection.cursor(11));
        type_text(a, &b, &sel, &t, "!") catch |err| break :finish err;
        t += 1000;
        type_text(a, &b, &sel, &t, "?") catch |err| break :finish err;
        var u = (b.undo() catch |err| break :finish err).?;
        u.deinit(a);
        #expect(b.text().equals("hello world!")) catch |err| break :finish err;
        // 新的编辑清空重做栈
        _ = b.edit_one(0, 0, "X", .{}) catch |err| break :finish err;
        #expect(!b.can_redo()) catch |err| break :finish err;
        break :finish null;
    };
    r.deinit(a);
    s2.deinit(a);
    s1.deinit(a);
    sel.deinit(a);
    b.deinit();
    if (failed_with) |failure| return failure;
}

test "连续退格合并；关掉事务后不再合并；存盘点" {
    const a = testing.allocator();
    var b = Buffer.init(a, "abcdef") catch |err| return err;
    const failed_with: ?anyerror = finish: {
        var t: u64 = 0;
        var at: usize = 6;
        while (at > 3) : (at -= 1) {
            t += 10;
            _ = b.edit_one(at - 1, at, "", .{ .kind = .deleting, .time_ms = t }) catch |err| break :finish err;
        }
        #expect(b.text().equals("abc")) catch |err| break :finish err;
        b.mark_saved();
        #expect(!b.modified()) catch |err| break :finish err;
        t += 10;
        _ = b.edit_one(2, 3, "", .{ .kind = .deleting, .time_ms = t }) catch |err| break :finish err; // 存盘点之后：另起一步
        #expect(b.modified()) catch |err| break :finish err;
        var u1 = (b.undo() catch |err| break :finish err).?;
        u1.deinit(a);
        #expect(b.text().equals("abc")) catch |err| break :finish err;
        #expect(!b.modified()) catch |err| break :finish err;
        var u2 = (b.undo() catch |err| break :finish err).?;
        u2.deinit(a);
        #expect(b.text().equals("abcdef")) catch |err| break :finish err; // 三次退格是一步
        #expect(b.modified()) catch |err| break :finish err;
        break :finish null;
    };
    b.deinit();
    if (failed_with) |failure| return failure;
}

test "外部修改按行差异合成一次编辑，没改的行上的锚点不动，可以撤销" {
    const a = testing.allocator();
    var b = Buffer.init(a, "line1\nline2\nline3\n") catch |err| return err;
    const a3 = b.anchor(b.text().line_start(2), .left);
    _ = b.reload("line1\nchanged\nline3\nline4\r\n") catch |err| { b.deinit(); return err; };
    #expect(b.text().equals("line1\nchanged\nline3\nline4\n")) catch |err| { b.deinit(); return err; };
    #expect(b.resolve(a3) == 14) catch |err| { b.deinit(); return err; };
    #expect(b.line_ending == .lf) catch |err| { b.deinit(); return err; };
    var last = b.changes_since(a, b.version - 1) catch |err| { b.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(last.edits.items.len == 2) catch |err| break :finish err;
        var u = (b.undo() catch |err| break :finish err).?;
        u.deinit(a);
        #expect(b.text().equals("line1\nline2\nline3\n")) catch |err| break :finish err;
        #expect(b.resolve(a3) == 12) catch |err| break :finish err;
        break :finish null;
    };
    last.deinit(a);
    b.deinit();
    if (failed_with) |failure| return failure;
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
    var b = Buffer.init(a, "seed text\n") catch |err| return err;
    var past: List([]u8) = .{}; // 每一步的文字（自己的一份）
    const release: Fn() void = || => {
        for (past.items) |s| mem.free(a, s);
    };
    var future: List([]u8) = .{};
    const release_next: Fn() void = || => {
        for (future.items) |s| mem.free(a, s);
    };
    const failed_with: ?anyerror = finish: {
        past.push(a, b.text().to_string(a)) catch |err| break :finish err;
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
                _ = b.edit_one(at, end, ins[0..k], .{}) catch |err| break :finish err;
                past.push(a, b.text().to_string(a)) catch |err| break :finish err;
                for (future.items) |s| mem.free(a, s);
                future.clear();
            } else if (op < 8) {
                const got = b.undo() catch |err| break :finish err;
                #expect((got != null) == (past.items.len > 1)) catch |err| break :finish err;
                if (got) |s| {
                    var sel = s;
                    sel.deinit(a);
                    future.push(a, past.pop().?) catch |err| break :finish err;
                }
            } else {
                const got = b.redo() catch |err| break :finish err;
                #expect((got != null) == (future.items.len > 0)) catch |err| break :finish err;
                if (got) |s| {
                    var sel = s;
                    sel.deinit(a);
                    past.push(a, future.pop().?) catch |err| break :finish err;
                }
            }
            #expect(b.text().equals(past.items[^1])) catch |err| break :finish err;
        }
        break :finish null;
    };
    release_next(); future.deinit(a);
    release(); past.deinit(a);
    b.deinit();
    if (failed_with) |failure| return failure;
}
