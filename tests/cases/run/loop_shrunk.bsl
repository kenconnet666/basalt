// for x in xs.items：长度是开始时记的，元素每一圈现取。循环里把它改短了，debug 档停下，不再悄悄往后读（2027-01-02）；
// 改长、换成一样长的没事；const 的切片照旧不查
// WebAssembly 上也跑
// #exit: 101
// #output: 1 2 3 | 1 2 3
// #output: 7 7 7
// #output: 0 2 4 
// #output: index 3 is out of bounds for length 3
import std.core.collections.{List};
import std.core.mem;
import std.io;

fn show(xs: []const u32) void { for x in xs { io.print($"{x} "); } }

@allow(.dangling) // 故意的：编译时本来会说
pub fn main() void {
    const a = mem.c_allocator();
    var xs = List(u32).init(a);
    defer xs.deinit();
    xs.append_slice(&.{ 1, 2, 3 });
    for x in xs.items { // 边走边长：只走原来那几个
        io.print($"{x} ");
        xs.push(x);
    }
    io.print("| ");
    show(xs.items[3..]);
    io.println("");

    var rest: []const u32 = &.{ 7, 7, 7 };
    for x in rest { // 换成一样长的
        io.print($"{x} ");
        rest = &.{ 7, 7, 7 };
    }
    io.println("");

    xs.clear();
    for i in [0 as u32 .. 6) { xs.push(i); }
    for x, i in xs.items, [0..) {
        io.print($"{x} ");
        if (x % 2 == 0) _ = xs.remove(i);
    }
}
