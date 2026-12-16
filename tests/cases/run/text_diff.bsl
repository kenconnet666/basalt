// std.core.text.diff（移植自 C++ 引擎的 src/text/buffer/diff.cpp，2026-12-14 从 engine 挪进 std），测试也照那边的三个搬：
// 随机序列上 Myers 最短、histogram 正确；按行的改动集中在真正改了的行；重复很多、改动很多也正确
// #test
// #output: ok   随机序列上 Myers 最短、histogram 正确
// #output: ok   按行：改动集中在真正改了的行
// #output: ok   重复很多的行和改动很多也正确
// #output: 3 passed, 0 failed
import std.core.mem;
import std.core.testing;
import std.core.{List};
import std.core.text.diff;

// 按段把 a 改成 b，查段确实把一边变成另一边；返回改动的记号数
fn check_hunks(a: []const u32, b: []const u32, hunks: []const diff.Hunk) anyerror!usize {
    const al = testing.allocator();
    var out: List(u32) = .{};
    const run_check_hunks: Fn() anyerror!usize = || => {
        var pos: usize = 0;
        var changed: usize = 0;
        for h in hunks {
            #expect(h.old_start as usize >= pos) catch |err| return err;
            #expect((h.old_start as usize) - pos == (h.new_start as usize) - out.len()) catch |err| return err;
            out.append_slice(al, a[pos..h.old_start]) catch |err| return err;
            out.append_slice(al, b[h.new_start..h.new_end]) catch |err| return err;
            changed += ((h.old_end - h.old_start) + (h.new_end - h.new_start)) as usize;
            pos = h.old_end;
        }
        out.append_slice(al, a[pos..]) catch |err| return err;
        #expect(out.len() == b.len) catch |err| return err;
        for t, i in b, [0..) { (#expect(out.items[i] == t) catch |err| return err); }
        return changed;
    };
    const outcome = run_check_hunks();
    out.deinit(al);
    return outcome;
}

// 最短编辑距离（只有插入删除），O(nm) 的动态规划，给小例子对照 Myers 是不是最短
fn edit_distance(a: []const u32, b: []const u32) anyerror!usize {
    const al = testing.allocator();
    var prev = mem.alloc(al, usize, b.len + 1) catch |err| return err;
    var cur = mem.alloc(al, usize, b.len + 1) catch |err| { mem.free(al, prev); return err; };
    for j in [0 .. b.len + 1) { prev[j] = j; }
    for i in [1 .. a.len + 1) {
        cur[0] = i;
        for j in [1 .. b.len + 1) { cur[j] = if (a[i - 1] == b[j - 1]) prev[j - 1] else #min(prev[j], cur[j - 1]) + 1; }
        const t = prev;
        prev = cur;
        cur = t;
    }
    const exit_value: anyerror!usize = prev[b.len];
    mem.free(al, cur);
    mem.free(al, prev);
    return exit_value;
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
};

test "随机序列上 Myers 最短、histogram 正确" {
    const al = testing.allocator();
    var rng = Rng{ .s = 17 };
    for _ in [0..400) {
        var a: List(u32) = .{};
        for _ in [0 .. rng.next() % 60) { (a.push(al, rng.next() % 8) catch |err| { a.deinit(al); return err; }); }
        var b = a.clone(al) catch |err| { a.deinit(al); return err; };
        for _ in [0 .. rng.next() % 6) { // 在 a 上做几处增删改
            const at: usize = if (b.len() == 0) 0 else rng.next() % (b.len() as u32);
            const op = rng.next() % 3;
            if (op == 0) {
                b.insert(al, at, rng.next() % 8) catch |err| { b.deinit(al); a.deinit(al); return err; };
            } else if (op == 1) {
                if (b.len() > 0) _ = b.remove(at);
            } else if (b.len() > 0) {
                b.items[at] = rng.next() % 8;
            }
        }
        const hm = diff.tokens(al, a.items, b.items, .myers) catch |err| { b.deinit(al); a.deinit(al); return err; };
        #expect((check_hunks(a.items, b.items, hm) catch |err| { mem.free(al, hm); b.deinit(al); a.deinit(al); return err; }) == (edit_distance(a.items, b.items) catch |err| { mem.free(al, hm); b.deinit(al); a.deinit(al); return err; })) catch |err| { mem.free(al, hm); b.deinit(al); a.deinit(al); return err; };
        const hh = diff.tokens(al, a.items, b.items, .histogram) catch |err| { mem.free(al, hm); b.deinit(al); a.deinit(al); return err; };
        _ = check_hunks(a.items, b.items, hh) catch |err| { mem.free(al, hh); mem.free(al, hm); b.deinit(al); a.deinit(al); return err; };
        mem.free(al, hh);
        mem.free(al, hm);
        b.deinit(al);
        a.deinit(al);
    }
}

test "按行：改动集中在真正改了的行" {
    const al = testing.allocator();
    const a = "int main() {\n    int x = 1;\n    return x;\n}\n";
    const b = "int main() {\n    int x = 2;\n    int y = 3;\n    return x;\n}\n";
    const hunks = diff.lines(al, a, b, .histogram) catch |err| return err;
    #expect(hunks.len == 1) catch |err| { mem.free(al, hunks); return err; };
    #expect(hunks[0] == diff.Hunk{ .old_start = 1, .old_end = 2, .new_start = 1, .new_end = 3 }) catch |err| { mem.free(al, hunks); return err; };
    const p = diff.edits(al, a, b, .histogram) catch |err| { mem.free(al, hunks); return err; };
    #expect(p.len == 1) catch |err| { mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(a[p[0].old_start..p[0].old_end] == "    int x = 1;\n") catch |err| { mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(b[p[0].new_start..p[0].new_end] == "    int x = 2;\n    int y = 3;\n") catch |err| { mem.free(al, p); mem.free(al, hunks); return err; };
    // 末行没有换行、一边是空的
    const e1 = diff.edits(al, "", "abc", .histogram) catch |err| { mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(e1.len == 1) catch |err| { mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    const e2 = diff.edits(al, "a\nb", "a\nc", .histogram) catch |err| { mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(e2[0] == diff.Edit{ .old_start = 2, .old_end = 3, .new_start = 2, .new_end = 3 }) catch |err| { mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    const e3 = diff.edits(al, "same\n", "same\n", .histogram) catch |err| { mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(e3.len == 0) catch |err| { mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    // 公共头尾按字节去掉后行号、偏移照样对
    var head: List(u8) = .{};
    for _ in [0..1000) { (head.push(al, 'h') catch |err| { head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    head.push(al, '\n') catch |err| { head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    var tail: List(u8) = .{};
    for _ in [0..1000) { (tail.push(al, 't') catch |err| { tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    var x: List(u8) = .{};
    var y: List(u8) = .{};
    for part in ([_][]const u8{ head.items, head.items, "old\n", tail.items }) { (x.append_slice(al, part) catch |err| { y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    for part in ([_][]const u8{ head.items, head.items, "new\n", tail.items }) { (y.append_slice(al, part) catch |err| { y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    const big = diff.lines(al, x.items, y.items, .histogram) catch |err| { y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(big.len == 1) catch |err| { mem.free(al, big); y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    #expect(big[0] == diff.Hunk{ .old_start = 2, .old_end = 3, .new_start = 2, .new_end = 3 }) catch |err| { mem.free(al, big); y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; };
    x.clear();
    y.clear();
    for part in ([_][]const u8{ head.items, "abc", tail.items }) { (x.append_slice(al, part) catch |err| { mem.free(al, big); y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    for part in ([_][]const u8{ head.items, "abd", tail.items }) { (y.append_slice(al, part) catch |err| { mem.free(al, big); y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }); }
    const bp = diff.edits(al, x.items, y.items, .histogram) catch |err| { mem.free(al, big); y.deinit(al); x.deinit(al); tail.deinit(al); head.deinit(al); mem.free(al, e3); mem.free(al, e2); mem.free(al, e1); mem.free(al, p); mem.free(al, hunks); return err; }; // 同一行里的改动：整行换
    const run_checks: Fn() anyerror!void = || => {
        #expect(bp.len == 1) catch |err| return err;
        #expect(bp[0] == diff.Edit{ .old_start = 1001, .old_end = 2004, .new_start = 1001, .new_end = 2004 }) catch |err| return err;
    };
    const result = run_checks();
    mem.free(al, bp);
    mem.free(al, big);
    y.deinit(al);
    x.deinit(al);
    tail.deinit(al);
    head.deinit(al);
    mem.free(al, e3);
    mem.free(al, e2);
    mem.free(al, e1);
    mem.free(al, p);
    mem.free(al, hunks);
    return result;
}

test "重复很多的行和改动很多也正确" {
    const al = testing.allocator();
    const a = mem.alloc(al, u32, 5000) catch |err| return err;
    const b = mem.alloc(al, u32, 5000) catch |err| { mem.free(al, a); return err; };
    var rng = Rng{ .s = 23 };
    for i in [0..a.len) {
        a[i] = rng.next() % 3; // 每个记号出现上千次：histogram 退回 Myers，Myers 碰到代价上限
        b[i] = rng.next() % 3;
    }
    const hh = diff.tokens(al, a, b, .histogram) catch |err| { mem.free(al, b); mem.free(al, a); return err; };
    _ = check_hunks(a, b, hh) catch |err| { mem.free(al, hh); mem.free(al, b); mem.free(al, a); return err; };
    const hm = diff.tokens(al, a, b, .myers) catch |err| { mem.free(al, hh); mem.free(al, b); mem.free(al, a); return err; };
    _ = check_hunks(a, b, hm) catch |err| { mem.free(al, hm); mem.free(al, hh); mem.free(al, b); mem.free(al, a); return err; };
    mem.free(al, hm);
    mem.free(al, hh);
    mem.free(al, b);
    mem.free(al, a);
}
