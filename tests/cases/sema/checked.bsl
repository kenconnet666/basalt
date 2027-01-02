// 参数上的 @checked(f)：编译期就知道的实参当场拿 f 跑，说得出哪里不对就是错误（S035）；运行时才知道的不管
import std.io;

fn why_not(level: u8) ?[]const u8 {
    if (level == 7) return "seven isn't used";
    return if (level > 9) "a level goes from 0 to 9" else null;
}

fn pattern_of(s: []const u8) ?[]const u8 {
    var depth: u32 = 0;
    for c in s {
        if (c == '(') depth += 1;
        if (c == ')') { if (depth == 0) return "a ')' without its '('"; depth -= 1; }
    }
    return if (depth != 0) "a '(' without its ')'" else null;
}

fn pack(@checked(why_not) level: u8, name: []const u8 = "x") !u8 {
    if (why_not(level) != null) return error.bad_level;
    return level + name.len as u8;
}

const Glob = struct {
    n: usize,
    pub fn compile(@checked(pattern_of) s: []const u8) !Glob { return if (pattern_of(s) != null) error.syntax else .{ .n = s.len }; }
    pub fn all(self: Glob, @checked(pattern_of) s: []const u8) bool { return s.len == self.n; }
};

const nested = "((a)";

fn asked(n: u8) !u8 { return pack(n); } // 运行时才知道：不管

fn count(n: u8) ?u32 { return n as u32; }
fn wrong_kind(@checked(count) n: u8) u8 { return n; } // #error(S002): expected *const fn (u8) ?[]const u8, found 'count'
fn wrong_name(@checkd(count) n: u8) u8 { return n; } // #error(S025): the attributes for a parameter are '@like(T)', '@arena', '@keeps' and '@checked(f)'

// 编译期的参数、跟在类型参数后面的，一样查；属性写在 comptime 前后都行
const Look = struct { rows: ?[]const []const u8 = null, size: u32 = 1 };
fn look_mistake(s: Look) ?[]const u8 {
    if (s.rows) |r| if (r.len > 2) return "three rows don't fit";
    return if (s.size == 0) "a size of 0 shows nothing" else null;
}
fn styled(comptime @checked(look_mistake) s: Look) u32 { return s.size; }
fn styled_too(@checked(look_mistake) comptime s: Look) u32 { return s.size; }
fn times(T: type, x: T, @checked(level_mistake) level: u8) T { return x * level as T; }
fn level_mistake(n: u8) ?[]const u8 { return if (n > 9) "a level goes from 0 to 9 here too" else null; }
fn looks() void {
    _ = styled(.{ .size = 2 }) + styled_too(.{ .rows = &.{ "a", "b" } }) + times(u32, 100, 9);
    _ = styled(.{ .size = 0 }); // #error(S035): a size of 0 shows nothing
    _ = styled(.{ .rows = &.{ "a", "b", "c" } }); // #error(S035): three rows don't fit
    _ = styled_too(.{ .size = 0 }); // #error(S035): a size of 0 shows nothing
    _ = times(u32, 200, 10); // #error(S035): a level goes from 0 to 9 here too
}

pub fn main() !void {
    looks();
    _ = try pack(3);
    _ = try pack(12); // #error(S035): a level goes from 0 to 9
    _ = try pack(3 + 4, "y"); // #error(S035): seven isn't used
    _ = try asked(12);
    _ = try Glob.compile("(a)");
    const g = try Glob.compile(nested); // #error(S035): a '(' without its ')'
    io.println($"{g.all("a)")} {wrong_kind(1)} {wrong_name(1)}"); // #error(S035): a ')' without its '('
}

test "故意给错的" {
    try #expect_error(error.bad_level, pack(12));
}
