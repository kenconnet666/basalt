//*
补丁（移植自 C++ 引擎的 src/text/buffer/patch.h / patch.cpp；结构同 Zed 的 Patch）：一次（或几次）编辑造成的“旧坐标 → 新坐标”的分段映射。
所有“位置跟着文字走”的东西都用它变换：锚点、选区、诊断、断点、折叠区、语法树的编辑。
一个补丁是按旧坐标排好、互不重叠的一串 Edit；位置都是字节偏移。

    var p = try Patch.init(a, &.{ .{ .old_start = 2, .old_end = 2, .new_start = 2, .new_end = 5 } });
    // 用完后调用 p.deinit(a)，提前返回也要释放。
    const at = p.map(4, .left);             // 7
    var both = try p.compose(a, &next);     // 先 p 再 next
*//

import std.core.mem;
import std.core.text.diff;
import std.core.{List};
import engine.text.sum_tree.{Bias};

// 旧文字里 [old_start, old_end) 换成了新文字里的 [new_start, new_end)（std 的差异给的也是它）
pub const Edit = diff.Edit;

pub const Patch = struct {
    edits: List(Edit) = .{},

    // edits 要按旧坐标排好、互不重叠，新坐标和旧坐标一致（每段之间不变的部分一样长）；debug 档查
    pub fn init(a: mem.Allocator, edits: []const Edit) mem.Error!Patch {
        var p = Patch{};
        for (edits) |e| (p.push(a, e) catch |err| return err);
        return p;
    }

    pub fn deinit(self: *Patch, a: mem.Allocator) void {
        self.edits.deinit(a);
    }

    pub fn is_empty(self: *const Patch) bool {
        return self.edits.len() == 0;
    }

    // 接一段在已有各段之后的编辑（坐标照上面的规矩，debug 档查）
    pub fn push(self: *Patch, a: mem.Allocator, e: Edit) mem.Error!void {
        if (e.old_start > e.old_end or e.new_start > e.new_end) #panic("patch: bad edit");
        if (self.edits.last()) |p| {
            if (p.old_end > e.old_start or e.old_start - p.old_end != e.new_start - p.new_end) #panic("patch: edit out of order or inconsistent");
        } else if (e.old_start != e.new_start) {
            #panic("patch: the first edit's unchanged prefix differs");
        }
        self.edits.push(a, e) catch |err| return err;
    }

    // 旧坐标 → 新坐标。落在被换掉的区间里（含起点、不含终点）或纯插入的位置上时：left 到换上的开头，right 到结尾
    pub fn map(self: *const Patch, old_offset: usize, bias: Bias) usize {
        return map_edits(self.edits.items, old_offset, bias);
    }

    // 先 self 再 next：旧 → 更新的坐标（相邻、重叠的段合并）
    pub fn compose(self: *const Patch, a: mem.Allocator, next: *const Patch) mem.Error!Patch {
        // 在中间坐标（self 的新坐标 = next 的旧坐标）上扫：两边的段按中间坐标的区间重叠或相接就并成一组；
        // 组的起点、终点在中间坐标上，换回最旧的坐标减去 self 在它之前的增量，换到最新的坐标加上 next 在它之前的增量
        const xs = self.edits.items;
        const ys = next.edits.items;
        var out = Patch{};
        const outcome: mem.Error!Patch = finish: {
            var i: usize = 0;
            var j: usize = 0;
            var dx: i64 = 0; // self / next 已经扫过的段带来的长度变化
            var dy: i64 = 0;
            const none: usize = ~(0 as usize);
            while (i < xs.len or j < ys.len) {
                const sx = if (i < xs.len) xs[i].new_start else none;
                const sy = if (j < ys.len) ys[j].old_start else none;
                const start = #min(sx, sy);
                var end = start;
                const start_dx = dx;
                const start_dy = dy;
                var grew = true;
                while (grew) {
                    grew = false;
                    if (i < xs.len and xs[i].new_start <= end) {
                        end = #max(end, xs[i].new_end);
                        dx += (xs[i].new_len() as i64) - (xs[i].old_len() as i64);
                        i += 1;
                        grew = true;
                    }
                    if (j < ys.len and ys[j].old_start <= end) {
                        end = #max(end, ys[j].old_end);
                        dy += (ys[j].new_len() as i64) - (ys[j].old_len() as i64);
                        j += 1;
                        grew = true;
                    }
                }
                out.edits.push(a, .{
                    .old_start = ((start as i64) - start_dx) as usize,
                    .old_end = ((end as i64) - dx) as usize,
                    .new_start = ((start as i64) + start_dy) as usize,
                    .new_end = ((end as i64) + dy) as usize,
                }) catch |err| break :finish err;
            }
            break :finish out;
        };
        if (outcome) |_| {} else |_| { out.deinit(a); }
        return outcome;
    }

    // 新 → 旧
    pub fn invert(self: *const Patch, a: mem.Allocator) mem.Error!Patch {
        var out = Patch{};
        const outcome: mem.Error!Patch = finish: {
            out.edits.ensure_capacity(a, self.edits.len()) catch |err| break :finish err;
            for (self.edits.items) |e| (out.edits.push(a, .{ .old_start = e.new_start, .old_end = e.new_end, .new_start = e.old_start, .new_end = e.old_end }) catch |err| break :finish err);
            break :finish out;
        };
        if (outcome) |_| {} else |_| { out.deinit(a); }
        return outcome;
    }
};

// 同 Patch.map，对一串排好的段（缓冲区的版本历史把各版的段扁平地存在一起）
pub fn map_edits(edits: []const Edit, o: usize, bias: Bias) usize {
    // 最后一个 old_start <= o 的段（二分）
    var lo: usize = 0;
    var hi: usize = edits.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (o < edits[mid].old_start) hi = mid else lo = mid + 1;
    }
    if (lo == 0) return o;
    const e = edits[lo - 1];
    const insertion = e.old_start == e.old_end;
    if (if (insertion) o > e.old_start else o >= e.old_end) return o - e.old_end + e.new_end;
    // o 落在 [old_start, old_end) 里，或者正好在一个纯插入的位置上
    return if (bias == .left) e.new_start else e.new_end;
}
