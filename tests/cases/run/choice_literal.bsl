// .名字、.{ … } 落在 A | B 上：成员里只有一个认得它时就是那个
// #output: Color{ ._accent } Color{ .rgba = 5 } Grad{ .from = 0, .to = 2 }
// #output: .left Color{ ._accent } null
import std.io;

const Color = union(enum) { _accent, rgba: u32 };
const Grad = struct { from: f32 = 0, to: f32 };
const Ink = Color | Grad;
const Side = enum { left, right };

fn show(x: Ink) void {
    if (x is Color c) io.print($"{c:?}") else if (x is Grad g) io.print($"{g:?}");
}

fn pick(i: i32) Side | Color | null {
    return if (i == 0) .left else if (i == 1) ._accent else null;
}

const Style = struct { ink: Ink = ._accent };

pub fn main() void {
    const s = Style{};
    show(s.ink);
    io.print(" ");
    show(.{ .rgba = 5 });
    io.print(" ");
    show(.{ .to = 2 });
    io.println("");
    for i in [0..3) {
        switch (pick(i as i32)) {
            Side v => io.print($"{v:?} "),
            Color c => io.print($"{c:?} "),
            null => io.println("null"),
        }
    }
}
