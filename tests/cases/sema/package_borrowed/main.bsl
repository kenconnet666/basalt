import std.io;
import .shape;

pub fn main() void {
    const s = shape.Size{ .w = 3 }; // #error(S012): it's in 'borrowed', where shape takes it from: 'import borrowed.{Size};'
    const c: shape.Color = .red; // #error(S017): 'shape' uses 'Color' itself but doesn't pass it on: it's in 'borrowed', where shape takes it from
    io.println($"{shape.area(s)} {shape.paint(c)}");
}
