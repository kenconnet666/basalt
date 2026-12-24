// 用 == 比不了的常见几种：说怎么办——接口的值没有相等，切片、数组按内容比是 std 的 eql；别的照旧
import std.core.mem;

fn same_allocator(a: mem.Allocator, b: mem.Allocator) bool {
    return a == b; // #error(S002): can't compare Allocator with '==': an interface value is a pointer and a method table and has no '=='; compare something kept next to it (an id)
}

fn same_items(xs: []const i32, ys: []const i32) bool {
    return xs == ys; // #error(S002): can't compare []const i32 with '==': slices compare by content with 'xs.eql(ys)'
}

fn same_array(a: [3]i32, b: [3]i32) bool {
    return a != b; // #error(S002): can't compare [3]i32 with '!=': arrays compare by content as slices, 'a[0..].eql(b[0..])'
}

fn fine(xs: []const i32, a: [3]i32, b: [3]i32) bool {
    return xs.eql(a[0..]) and a[0..].eql(b[0..]) and "ab" == "ab";
}

pub fn main() void {
    _ = fine(&.{ 1, 2, 3 }, .{ 1, 2, 3 }, .{ 1, 2, 3 });
}
