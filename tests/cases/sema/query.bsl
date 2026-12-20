// 查询写法的编译期检查（syntax.md 第 14 节）
import std.core.mem;

const P = struct { x: u32 };

fn uses(a: mem.Allocator, xs: []const u32) void {
    var v = from x in xs select x; // 查询当值：惰性的序列 co.Generator(u32)
    v.deinit();
    for y in (from x in xs select x collect list(a)) { // #error(S002): a loop takes the query itself
        _ = y;
    }
    for y in (from x in xs orderby x select x) { // #error(S002): 'orderby' collects and sorts first: end the query with 'collect list(a)'
        _ = y;
    }
    for y in (from p in P{ .x = 1 } select p) { // #error(S002): a query takes an array, a slice
        _ = y;
    }
    for y in (from x in xs select 1) { // #error(S006): give the selected value a type
        _ = y;
        _ = x;
    }
    for x in (from x in xs select x) { // #error(S003): 'x' shadows a local
        _ = x;
    }
    const g = from x in xs group x by x collect list(a); // #error(S002): 'group … by …' collects with 'collect map(a)'
    _ = g;
    const o = from p in [_]P{} orderby p select p.x collect list(a); // #error(S012): P has no 'operator<'
    var sorted = o;
    for y in (from x in xs group x by x) { // #error(S002): 'group … by …' ends the query with 'collect map(a)'
        _ = y;
    }
    for y in (from x in xs join p in [_]P{} on x equals p select x) { // #error(S002): operands don't match: u32 and P
        _ = y;
    }
    const s = from p in [_]P{} select p collect sum; // #error(S002): 'collect sum' adds numbers, found P
    _ = s;
    const m = from p in [_]P{} select p collect max; // #error(S012): P has no 'operator<'
    _ = m;
    const c = from x in xs orderby x select x collect count; // #error(S002): 'orderby' collects and sorts first
    _ = c;
    sorted.deinit(a);
}

pub fn main() void {
    const xs = [_]u32{1};
    uses(mem.c_allocator(), &xs);
}

fn right_join_position(xs: []const u32, ys: []const u32) void {
    for r in (from x in xs where x > 0 right join y in ys on x equals y select y) { // #error(S002): 'right join' must directly follow the first 'from'
        _ = r;
    }
}
