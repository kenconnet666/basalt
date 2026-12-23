// 拼错的名字：报错末尾给出最像的那个（did you mean）；差太远的不猜。类型没解析出来时，指着它的指针上不再连带报错
import std.io;
import std.core.mem;
import std.core.collections.{List};
import std.core.text.nearest.{Nearest}; // #error(S004): 'std.core.text' doesn't export a module 'nearest' (other packages only see what its index.bsl exports): pick the names from 'std.core.text' itself

const P = struct {
    x: i32,
    y: i32,
    width: f32,

    pub fn area(self: P) f32 { return self.width * 2; }
    pub fn origin() P { return .{ .x = 0, .y = 0, .width = 0 }; }
};
const Color = enum { red, green, blue };

fn total_of(p: P) f32 { return p.area(); }

fn lost(p: *Pnt) void { // #error(S001): unknown type 'Pnt'
    p.move(1); // 类型报过了：这里不再报
    _ = p.x;
}

fn sized(
    n: ussize, // #error(S001): unknown type 'ussize'; did you mean 'usize'?
    on: boool, // #error(S001): unknown type 'boool'; did you mean 'bool'?
    scale: flaot, // #error(S001): unknown type 'flaot'
) void {
    _ = n;
    _ = on;
    _ = scale;
}

pub fn main() void {
    var xs = List(u8).init(mem.c_allocator());
    defer xs.deinit();
    xs.pussh(1); // #error(S012): List(u8) has no method 'pussh'; did you mean 'push'?
    io.printn("x"); // #error(S012): module 'io' has no 'printn'; did you mean 'println'?
    var p = P{ .x = 1, .y = 2, .widht = 3 }; // #error(S012): 'P' has no field 'widht'; did you mean 'width'?
    p.X = 3; // #error(S012): 'P' has no field 'X'; did you mean 'x'?
    _ = p.aera(); // #error(S012): P has no method 'aera'; did you mean 'area'?
    _ = P.orgin(); // #error(S012): 'P' has no function 'orgin'; did you mean 'origin'?
    const c: Color = .gren; // #error(S012): 'Color' has no member 'gren'; did you mean 'green'?
    _ = Color.bleu; // #error(S012): 'Color' has no member 'bleu'; did you mean 'blue'?
    const total = totl_of(p); // #error(S001): unknown function 'totl_of'; did you mean 'total_of'?
    var count: i32 = 0;
    coutn += 1; // #error(S001): unknown name 'coutn'; did you mean 'count'?
    const q: Collor = .red; // #error(S001): unknown type 'Collor'; did you mean 'Color'?
    const name = "abc";
    _ = name.starts_wth("a"); // #error(S012): []const u8 has no method 'starts_wth'; did you mean 'starts_with'?
    _ = name.lenn; // #error(S012): []const u8 has no field 'lenn'
    _ = frobnicate; // #error(S001): unknown name 'frobnicate'
    _ = p.zz; // #error(S012): 'P' has no field 'zz'
    io.println($"{total} {c == .red} {count} {q == .red}");
}
