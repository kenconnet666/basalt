// 里面变成只读的，外面也得是只读的：不然经它放进去一个只读的，原来那边就能写它了
fn take(xs: [][]const u8) void { xs[0] = "text"; }
fn look(xs: []const []const u8) usize { return xs.len; }
fn deep(xs: []const [][]const u8) void { _ = xs; }

pub fn main() void {
    var buf = [_]u8{ 'a', 'b' };
    var rows = [_][]u8{ &buf, &buf };
    _ = look(&rows);
    take(&rows); // #error(S002): expected [][]const u8, found *[2][]u8
    var one: []u8 = &buf;
    const p: *const []const u8 = &one;
    const q: *[]const u8 = &one; // #error(S002): expected *[]const u8, found *[]u8
    var three = [_][][]u8{&rows};
    deep(&three); // #error(S002): expected []const [][]const u8, found *[1][][]u8
    _ = p.*.len + q.*.len;
}
