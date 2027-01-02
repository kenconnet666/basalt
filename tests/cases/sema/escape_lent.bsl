// 经函数转了一手的地址（lent.bsl）：函数给回来的总是交进去的那一段，交进去的又是局部的，带出去就悬空（S031）
import std.core.fmt;
import std.core.io.{FixedWriter, Writer};
import std.core.mem;
import std.core.text;

fn tail(s: []const u8) []const u8 { return s[1..]; }
fn twice(s: []const u8) []const u8 { return tail(tail(s)); }
fn first(xs: []const i32) ?*const i32 { return if (xs.len == 0) null else &xs[0]; }
fn skip(s: []const u8, c: u8) []const u8 { // 循环里换来换去，还是它的一段
    var rest = s;
    while (rest.len != 0 and rest[0] == c) rest = rest[1..];
    return rest;
}
fn past(s: []const u8, n: usize) []const u8 { return if (n == 0) s else past(s[1..], n - 1); } // 调自己
fn checked(s: []const u8) ![]const u8 {
    if (s.len == 0) return error.empty;
    return s;
}
const Id = struct {
    b: [8]u8 = undefined,

    fn text(self: *const Id) []const u8 { return self.b[0..]; }
};

fn plain(n: u32) []const u8 {
    var buf: [32]u8 = undefined;
    buf.fill('a' + n as u8);
    return tail(&buf); // #error(S031): 'tail' gives back what it's handed, and that points into 'buf', a local variable of this function, so it can't be returned (it's gone when the function returns): give back a copy
}

fn printed(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    return fmt.buf_print(&buf, $"{n}"); // #error(S031): this points into 'buf', a local variable of this function, so it can't be returned
}

fn printed2(n: u32) ![]const u8 {
    var buf: [32]u8 = undefined;
    const s = try fmt.buf_print(&buf, $"{n}");
    return s.trim(); // #error(S031): 'trim' gives back what it's handed, and that points into 'buf', a local variable of this function, so it can't be returned (it's gone when the function returns): give back a copy, '….dupe(a)', or let the caller hand in the room
}

fn trimmed() []const u8 {
    var buf = [4]u8{ ' ', 'a', 'b', ' ' };
    return buf[0..].trim(); // #error(S031): 'trim' gives back what it's handed
}

fn one() *const i32 {
    var xs = [2]i32{ 1, 2 };
    xs[0] = 3;
    return first(&xs) ?? unreachable; // #error(S031): 'first' gives back what it's handed
}

fn through_names(k: u32) ![]const u8 {
    var buf: [16]u8 = undefined;
    buf.fill(k as u8);
    const all = twice(&buf);
    const some = skip(all, ' ');
    const last = past(some, 2);
    return checked(last); // #error(S031): 'checked' gives back what it's handed, and that points into 'buf'
}

fn method() []const u8 {
    var id: Id = .{};
    id.b.fill('x');
    return id.text(); // #error(S031): 'Id.text' gives back what it's handed, and that points into 'id'
}

const Named = struct { name: []const u8, n: u32 };
fn inside(n: u32) Named {
    var buf: [8]u8 = undefined;
    buf.fill(n as u8);
    return .{ .name = tail(&buf), .n }; // #error(S031): 'tail' gives back what it's handed
}

fn stored(out: *Named) void {
    var buf: [8]u8 = undefined;
    buf.fill(1);
    out.name = tail(&buf); // #error(S031): so it can't be stored outside this function's frame
}

fn writer() Writer {
    var w = FixedWriter{ .buf = &.{} };
    return w.writer(); // #error(S031): gives back what it's handed, and that points into 'w'
}

// ---------------------------------------------------------------- 没事的

fn or_copy(a: mem.Allocator, s: []const u8) []const u8 { return if (s.len > 4) s[0..4] else s.dupe(a); } // 有时另给一份：看不准
fn kept(a: mem.Allocator, n: u32) []const u8 {
    var buf: [8]u8 = undefined;
    buf.fill(n as u8);
    return or_copy(a, &buf);
}
fn handed(s: []const u8) []const u8 { return tail(s.trim()); } // 交进来的是调用的人的
fn copied(a: mem.Allocator, n: u32) []const u8 {
    var buf: [8]u8 = undefined;
    buf.fill(n as u8);
    const t = tail(&buf);
    return t.dupe(a);
}
fn replaced(out: *Named) void {
    var buf: [8]u8 = undefined;
    buf.fill(1);
    out.name = tail(&buf); // 借着用一下，走以前换回来
    out.n = out.name.len as u32;
    out.name = "";
}
fn replaced_var(a: mem.Allocator) []const u8 {
    var buf: [8]u8 = undefined;
    buf.fill(1);
    var t = tail(&buf);
    t = t.dupe(a);
    return t;
}
fn count() usize {
    var buf: [8]u8 = undefined;
    buf.fill(1);
    return tail(&buf).len;
}
fn literal() []const u8 { return tail("abc"); }
fn clip(s: []const u8) []const u8 { return text.clip(s, 3); }

pub fn main() !void {
    const a = mem.c_allocator();
    var n = Named{ .name = "", .n = 0 };
    stored(&n);
    replaced(&n);
    _ = .{
        plain(1), try printed(1), try printed2(1), trimmed(), one(), try through_names(1), method(), inside(1), writer(), kept(a, 1),
        handed("a b"), copied(a, 2), replaced_var(a), count(), literal(), clip("abcd")
    };
}
