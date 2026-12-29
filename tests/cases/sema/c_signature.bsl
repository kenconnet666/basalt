// extern fn、export fn 的签名里 C 认不得的类型：指着那个类型说为什么（S030）；切片、可空、错误联合、联合当同样布局的结构体传
const Tag = union(enum) { a: u32, b };
const Point = struct { x: f32, y: f32 };
const Holds = struct { xs: [4]u32, name: []const u8 };
const Bad = struct { small: #Int(.unsigned, 24) };

extern fn fine(xs: []const u8, x: ?u32, t: Tag, p: Point, h: Holds, f: *fn (u32) u32) !u32;
extern fn odd(x: #Int(.unsigned, 24)) void; // #error(S030): 'odd' is called the C way, and C can't take 'x': u24: C's integers have 8, 16, 32, 64 or 128 bits
extern fn whole(xs: [4]u32) void; // #error(S030): C passes an array by pointer; take '*const [4]u32' and pass '&xs'
extern fn mask(m: #Vector(8, bool)) void; // #error(S030): C has no vector of bools; use a vector of u8
extern fn deep(b: Bad) void; // #error(S030): u24 (inside
extern fn gives() [2]f32; // #error(S030): 'gives' is called the C way, and C can't get its result

export fn wide(x: u128, v: #Vector(4, f32)) u32 { return #trunc(u32, x) + v[0] as u32; }
export fn risky(x: i32) !void { if (x < 0) return error.negative; } // #error(S030): 'risky' is exported for C, which has no errors
export fn cut(x: #Int(.unsigned, 12)) u32 { return x; } // #error(S030): 'cut' is called the C way

fn plain(x: #Int(.unsigned, 12), xs: [4]u32) u32 { return x + xs[0]; } // 自己的函数随便

pub fn main() void { _ = plain(3, .{ 1, 2, 3, 4 }); }
