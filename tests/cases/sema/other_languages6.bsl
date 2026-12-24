// 别的语言的 switch（C 的 case 值: … break;、Rust 的 _ => 和 .circle(r) =>）、联合体的值、枚举写成文本；参数个数不对时说出参数的名字
import std.io;
import std.core.mem;
import std.core.collections.{HashMap};

const Color = enum { red, green, blue };
const Shape = union(enum) { circle: f64, square: f64, none };

fn name(c: Color) []const u8 {
    switch (c) {
        case .red: return "r"; // #error(P001): a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'
        .green => return "g"; // #error(P001): a switch prong ends with ',' (not ';')
        default: return "?"; // #error(P001): the prong for everything else is 'else => …' here
    }
}

fn count(n: i32) i32 {
    var total: i32 = 0;
    switch (n) {
        case 1: // #error(P001): a switch prong is 'VALUE => …' (no 'case', several values with commas)
        case 2:
            total += 1;
            total += wrong; // #error(S001): unknown name 'wrong'
            break;
        case 3: total = 3; break; // #error(P001): a switch prong is 'VALUE => …'
        default: // #error(P001): the prong for everything else is 'else => …' here
            total = -1;
    }
    return total;
}

fn area(s: Shape) f64 {
    return switch (s) {
        .circle(r) => r * r, // #error(P001): a variant's value is captured after the arrow: '.circle => |r| …'
        .square => |w| w * w,
        _ => 0, // #error(P001): the prong for everything else is 'else => …' here
    };
}

fn values(a: mem.Allocator, c: Color) void {
    const s = Shape.circle(2.0); // #error(S012): Shape has no function 'circle': a union value is written 'Shape{ .circle = … }' (or '.{ .circle = … }' where the type is known)
    if (c == "red") {} // #error(S002): the two sides have different types: Color and []const u8 (a member is written with a dot: '.red')
    const d: Color = "green"; // #error(S002): expected Color, found []const u8 (a member is written with a dot: '.green')
    const e: Color = "purple"; // #error(S002): expected Color, found []const u8
    var m: HashMap([]const u8, i32) = .{};
    defer m.deinit(a);
    m.put("a", 1); // #error(S010): 'HashMap([]const u8, i32).put' takes 3 arguments, got 2: its parameters are (a, k, v)
    _ = .{ s, d, e };
}

// 上面教的写法
fn taught(a: mem.Allocator, c: Color, n: i32) f64 {
    var total: i32 = 0;
    switch (n) {
        1, 2 => {
            total += 1;
            total += n;
        },
        3 => total = 3,
        else => total = -1,
    }
    const s = Shape{ .circle = 2.0 };
    const t: Shape = .{ .square = 1.0 };
    var m: HashMap([]const u8, i32) = .{};
    defer m.deinit(a);
    m.put(a, "a", total);
    if (c == .red) return 0;
    return switch (if (m.contains("a")) s else t) {
        .circle => |r| r * r,
        .square => |w| w * w,
        else => 0,
    };
}

pub fn main() void {
    values(mem.c_allocator(), .red);
    io.println($"{name(.red)} {count(2)} {area(.none)} {taught(mem.c_allocator(), .blue, 2)}");
}
