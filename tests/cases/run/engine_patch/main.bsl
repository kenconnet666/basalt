// L7：engine.patch（移植自 C++ 引擎的 src/text/buffer/patch.cpp），测试照那边的两个搬：
// 映射的偏向（插入点、被换掉的区间、之后的位置）、取反；随机组合和逐个应用的结果一致，段外的位置组合后映射 = 先后映射
// #test
// #output: ok   映射的偏向（插入点、被换掉的区间、之后的位置）
// #output: ok   随机组合和逐个应用的结果一致
// #output: 2 passed, 0 failed
import std.core.mem;
import std.core.testing;
import std.core.{List};
import engine.patch;

const Patch = patch.Patch;
const Edit = patch.Edit;

test "映射的偏向（插入点、被换掉的区间、之后的位置）" {
    const a = testing.allocator();
    // 在 2 插 3 个字；把 [6, 9) 换成 1 个字
    var p = Patch.init(a, &.{ Edit{ .old_start = 2, .old_end = 2, .new_start = 2, .new_end = 5 }, Edit{ .old_start = 6, .old_end = 9, .new_start = 9, .new_end = 10 } }) catch |err| return err;
    #expect(p.map(1, .left) == 1) catch |err| { p.deinit(a); return err; };
    #expect(p.map(2, .left) == 2) catch |err| { p.deinit(a); return err; };
    #expect(p.map(2, .right) == 5) catch |err| { p.deinit(a); return err; };
    #expect(p.map(4, .left) == 7) catch |err| { p.deinit(a); return err; };
    #expect(p.map(6, .left) == 9) catch |err| { p.deinit(a); return err; };
    #expect(p.map(6, .right) == 10) catch |err| { p.deinit(a); return err; };
    #expect(p.map(7, .left) == 9) catch |err| { p.deinit(a); return err; };
    #expect(p.map(9, .left) == 10) catch |err| { p.deinit(a); return err; };
    #expect(p.map(20, .right) == 21) catch |err| { p.deinit(a); return err; };
    var inv = p.invert(a) catch |err| { p.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(inv.map(5, .left) == 2) catch |err| break :finish err;
        #expect(inv.map(10, .left) == 9) catch |err| break :finish err;
        break :finish null;
    };
    inv.deinit(a);
    p.deinit(a);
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

// 在 s 上随机做几处不重叠的替换，返回补丁（新文字写回 s）
fn random_edits(a: mem.Allocator, rng: *Rng, s: *List(u8)) anyerror!Patch {
    var cuts: [8]usize = undefined;
    const n = rng.below(5);
    for (0 .. 2 * n) |k| cuts[k] = if (s.len() == 0) 0 else rng.below(s.len() + 1);
    sort_small(cuts[0 .. 2 * n]);
    var p = Patch{};
    var out: List(u8) = .{};
    const outcome: anyerror!Patch = finish: {
        var pos: usize = 0;
        var k: usize = 0;
        while (k + 1 < 2 * n) : (k += 2) {
            const lo = #max(cuts[k], pos);
            const hi = #max(cuts[k + 1], lo);
            if (k > 0 and lo == pos and !p.is_empty() and p.edits.last().?.old_end == lo) continue; // 不要首尾相接的两段（规范形式）
            out.append_slice(a, s.items[pos..lo]) catch |err| break :finish err;
            const ins = rng.below(4);
            const c = 'A' + (rng.below(26) as u8);
            const ns = out.len();
            for (0..ins) |_| (out.push(a, c) catch |err| break :finish err);
            p.push(a, .{ .old_start = lo, .old_end = hi, .new_start = ns, .new_end = out.len() }) catch |err| break :finish err;
            pos = hi;
        }
        out.append_slice(a, s.items[pos..]) catch |err| break :finish err;
        s.clear();
        s.append_slice(a, out.items) catch |err| break :finish err;
        break :finish p;
    };
    out.deinit(a);
    if (outcome) |_| {} else |_| { p.deinit(a); }
    return outcome;
}

fn sort_small(xs: []usize) void {
    var i: usize = 1;
    while (i < xs.len) : (i += 1) {
        const x = xs[i];
        var j = i;
        while (j > 0 and xs[j - 1] > x) : (j -= 1) xs[j] = xs[j - 1];
        xs[j] = x;
    }
}

// 按补丁从旧文字和新文字拼出新文字，查补丁和文字对得上
fn applies(a: mem.Allocator, p: *const Patch, old_text: []const u8, new_text: []const u8) anyerror!bool {
    var out: List(u8) = .{};
    const outcome: anyerror!bool = finish: {
        var pos: usize = 0;
        for (p.edits.items) |e| {
            out.append_slice(a, old_text[pos..e.old_start]) catch |err| break :finish err;
            out.append_slice(a, new_text[e.new_start..e.new_end]) catch |err| break :finish err;
            pos = e.old_end;
        }
        out.append_slice(a, old_text[pos..]) catch |err| break :finish err;
        break :finish out.items == new_text;
    };
    out.deinit(a);
    return outcome;
}

test "随机组合和逐个应用的结果一致" {
    const a = testing.allocator();
    var rng = Rng{ .s = 11 };
    for (0..500) |_| {
        var s0: List(u8) = .{};
        for (0..rng.below(40)) |_| (s0.push(a, 'a' + (rng.below(26) as u8)) catch |err| { s0.deinit(a); return err; });
        var s1 = s0.clone(a) catch |err| { s0.deinit(a); return err; };
        var p1 = random_edits(a, &rng, &s1) catch |err| { s1.deinit(a); s0.deinit(a); return err; };
        #expect(applies(a, &p1, s0.items, s1.items) catch |err| { p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; }) catch |err| { p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; };
        var s2 = s1.clone(a) catch |err| { p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; };
        var p2 = random_edits(a, &rng, &s2) catch |err| { s2.deinit(a); p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; };
        var c = p1.compose(a, &p2) catch |err| { p2.deinit(a); s2.deinit(a); p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; };
        #expect(applies(a, &c, s0.items, s2.items) catch |err| { c.deinit(a); p2.deinit(a); s2.deinit(a); p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; }) catch |err| { c.deinit(a); p2.deinit(a); s2.deinit(a); p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; };
        // 段外的位置：组合后映射 = 先后映射
        for (0 .. s0.len() + 1) |o| {
            var touched = false;
            for (c.edits.items) |e| touched = touched or (o >= e.old_start and o <= e.old_end);
            if (!touched) (#expect(c.map(o, .left) == p2.map(p1.map(o, .left), .left)) catch |err| { c.deinit(a); p2.deinit(a); s2.deinit(a); p1.deinit(a); s1.deinit(a); s0.deinit(a); return err; });
        }
        c.deinit(a);
        p2.deinit(a);
        s2.deinit(a);
        p1.deinit(a);
        s1.deinit(a);
        s0.deinit(a);
    }
}
