// is 对 union(enum) 也有效：当布尔用，或者起个名字接住变体带的值
// #output: circle 3 not-rect empty
import std.io;

const Shape = union(enum) { circle: i32, rect: i32, empty };

fn show(s: Shape) void {
    if (s is .circle r) {
        io.print($"circle {r} ");
        if (!(s is .rect)) io.print("not-rect ");
        return;
    }
    if (s is .empty) io.println("empty");
}

pub fn main() void {
    show(.{ .circle = 3 });
    show(.empty);
}
