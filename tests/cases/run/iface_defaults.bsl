// 接口的方法写了默认参数、类型自己那份没写：接口管着的地方（接口值、where T: Shape 里、默认实现里、Shape.f(&x)）没给的照接口的；
// 类型自己写了的照自己的；直接在类型上调还是要写全（2026-12-28：以前只有接口值上能省）
// #output: 3 3 3
// #output: 3 6
// #output: 30
// #output: 40 40
import std.io;

const Shape = interface {
    fn area(self: *const Self, scale: i32 = 1) i32;
    fn show(self: *const Self) void { io.println($"{self.area()} {self.area(2)}"); }
};

const Box = struct {
    w: i32,
    pub fn area(self: *const Box, scale: i32) i32 { return self.w * scale; }
};

const Tile = struct {
    pub fn area(_: *const Tile, scale: i32 = 4) i32 { return scale * 10; }
};

fn plain(s: *const $T) i32 where T: Shape { return s.area(); }

pub fn main() void {
    const b = Box{ .w = 3 };
    const s = &b as Shape;
    io.println($"{s.area()} {plain(&b)} {Shape.area(&b)}");
    s.show();
    io.println($"{b.area(10)}");
    const t = Tile{};
    io.println($"{plain(&t)} {t.area()}");
}
