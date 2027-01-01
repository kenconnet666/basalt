// 写了却不起作用的：局部变量只写不读（S103）、赋给自己、两边一样、和类型的头尾比大小（S125）
import std.io;

const Point = struct {
    x: f32,
    y: f32 = 0,

    fn shift(self: Point, by: f32) void {
        var p = self; // #error(S103): it's a copy, 'self' stays as it was: to change the caller's, take 'self: *Point'
        p.x += by;
    }

    fn set(self: *Point, x: f32) void {
        self.x = self.x; // #error(S125): 'self.x' is set to itself: nothing changes
        _ = x;
    }
};

const Dir = enum { left, right };

fn pair() .{ u32, u32 } { return .{ 1, 2 }; }

// 泛型里换一个 T 就不是一直成立了：不说
fn count_down(T: type, n: T) u32 {
    var i = n;
    var k: u32 = 0;
    while (i >= 0) : (k += 1) {
        if (i == 0) break;
        i -= 1;
    }
    return k;
}

fn copies(ps: []Point) void {
    var one = ps[0]; // #error(S103): it's a copy, 'ps[0]' stays as it was: to change that one, point at it, 'const one = &ps[0];'
    one.x = 9;
    for q in ps {
        var w = q; // #error(S103): to change the elements loop over pointers, 'for *q in …'
        w.x = 3;
    }
    for *q in ps { q.x = 3; }
    ps[0].x = 4;
}

// 先转再遮：遮的是满的。本来就这么宽的、遮掉几位的、转以前遮的不说
pub fn low_byte(port: u16, b: u8) [4]u8 {
    return .{
        port as u8 & 0xff, // #error(S125): 'as' comes before the '&', so 'port' has to fit u8 already and the mask changes nothing: to keep the low bits, '#trunc(u8, port)'
        (port & 0xff) as u8, port as u8 & 0x0f, b & 0xff
    };
}

fn written() void {
    var a: u32 = 0; // #error(S103): 'a' is written, but nothing reads it (name it '_a' if that's on purpose)
    var b: u32 = 0;
    .{ a, b } = pair();
    var line = #zero([4]u8); // #error(S103): 'line' is written, but nothing reads it
    line[1] = 2;
    var total: usize = 0; // #error(S103): 'total' is written, but nothing reads it
    for i in [0..4) { total += i; }
    var _spare: u32 = 0;
    _spare = b;
    var xs = [_]u32{ 1, 2, 3 }; // 经切片写到的、下标里读了它自己的，都算用了
    const s = xs[0..];
    s[0] = 1;
    var next = [_]usize{ 1, 2, 0 };
    next[next[0]] = 1;
}

fn always(i: u32, c: u8, d: Dir, f: f32, p: *const Point) void {
    if (i >= 0) io.println("a"); // #error(S125): 'i' is u32, never below 0: this is always true; to count down, 'while (i > 0) { i -= 1; … }'
    if (0 > i) io.println("b"); // #error(S125): 'i' is u32, never below 0: this is always false
    if (c <= 255) io.println("c"); // #error(S125): 'c' is u8, never above 255: this is always true
    if (d == d) io.println("d"); // #error(S125): both sides of '==' are 'd': one of them should be something else
    if (i - i == 0) io.println("e"); // #error(S125): both sides of '-' are 'i'
    if (i > 3 or i > 3) io.println("f"); // #error(S125): both sides of 'or' are 'i > 3'
    if (f != f or f - f != 0) io.println("nan"); // 小数这样写是看它是不是 NaN、无穷
    if (p.x == p.x) io.println("g");
    if (c > 0 and c < 255 and i > 0) io.println("h");
}

pub fn main() void {
    var p = Point{ .x = 1 };
    p.shift(3);
    p.set(2);
    var ps = [_]Point{ p, p };
    copies(&ps);
    written();
    always(1, 2, .left, 3, &p);
    io.println($"{count_down(u32, 3)} {count_down(i32, 3)}");
}
