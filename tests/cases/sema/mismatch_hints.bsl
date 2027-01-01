// 类型对不上、不能赋值时常见的几种：差一步就对了的，报错里说出那一步
import std.io;
import std.core.mem;
import std.core.collections.{List};

const P = struct {
    x: i32,
    y: i32,

    pub fn bump(self: *P) void { self.x += 1; }
};
const Color = enum { red, green };

fn maybe(n: i32) ?i32 { return if (n > 0) n else null; }
fn risky(n: i32) !i32 { return if (n > 0) n else error.bad; }
fn takes_ptr(p: *P) void { p.x += 1; }
fn takes_val(p: P) i32 { return p.x; }
fn takes_many(p: [*]const u8, n: usize) usize { _ = p; return n; }
fn takes_slice(s: []const i32) usize { return s.len; }
fn fill(s: []u8) void { for *c in s { c.* = 0; } }
fn make() P { return .{ .x = 1, .y = 2 }; }
fn find(p: *P) ?*P { return if (p.x > 0) p else null; }
fn risky_p(n: i32) !P { return if (n > 0) P{ .x = n, .y = 0 } else error.bad; }

pub fn main() void {
    var xs = List(u8).init(mem.c_allocator());
    defer xs.deinit();
    xs.items.len -= 1; // #error(S009): a slice's 'len' can't be assigned: take a shorter slice, e.g. 's = s[0..n]'
    make().x = 3; // #error(S009): can't assign into the value a call returned (it's a temporary, the change would be lost): store it in a 'var' first
    const a: i32 = maybe(1); // #error(S002): expected i32, found ?i32 (it may be null: give a default with '??', or unwrap it with '.!' or 'if (x) |v|')
    const b: i32 = risky(1); // #error(S002): expected i32, found !i32 (it may be an error: handle it with 'try', 'catch' or '.!')
    var p = P{ .x = 1, .y = 2 };
    takes_ptr(p); // #error(S002): expected *P, found P (pass its address: '&p')
    _ = takes_val(&p); // #error(S002): expected P, found *P (it's a pointer: read what it points at with '.*')
    const s = "abc";
    _ = takes_many(s, 3); // #error(S002): expected [*]const u8, found []const u8 (a slice's pointer is its '.ptr')
    const arr = [_]i32{ 1, 2, 3 };
    _ = takes_slice(arr); // #error(S002): expected []const i32, found [3]i32 (take a slice of the array: '&x')
    _ = takes_one(&arr); // #error(S002): expected *const i32, found *const [3]i32 (this points at the whole array; a pointer to its first item is written '&arr[0]')
    fill(s); // #error(S002): expected []u8, found []const u8 (it's read-only: a '[]const' slice can't become a writable one)
    const flag: bool = 1; // #error(S002): expected bool, found integer literal (a bool is 'true' or 'false')
    const n: i32 = true; // #error(S002): expected i32, found bool (bool, enums and integers don't convert on their own: write 'as')
    const c: Color = 1; // #error(S002): expected Color, found integer literal (bool, enums and integers don't convert on their own: write 'as')
    const k: i32 = Color.red; // #error(S002): expected i32, found Color (bool, enums and integers don't convert on their own: write 'as')
    if (a) io.println("x"); // #error(S002): expected bool, found i32 (a bool is needed here: compare it, e.g. 'x != 0')
    const t: []const u8 = 'a'; // #error(S002): expected []const u8, found integer literal (a string is written with double quotes; single quotes are one character, an integer)
    const u: u8 = "a"; // #error(S002): expected u8, found []const u8 (one character is written with single quotes: 'a'; double quotes are a string)
    const wide: i64 = 1;
    const narrow: i32 = wide; // #error(S002): expected i32, found i64 (narrowing or changing the sign needs 'as')
    const other: P = Color.red; // #error(S002): expected P, found Color
    _ = takes_val("2"); // #error(S002): expected P, found []const u8
    // 可空的值、可能出错的值上取字段、调方法：先得取出里面的值
    const found = find(&p);
    _ = found.x; // #error(S002): this is ?*P: write '?.x' (null when it's empty) or '.!.x'
    found.bump(); // #error(S002): this is ?*P: write '?.bump(…)' (null when it's empty) or '.!.bump(…)'
    _ = risky_p(1).x; // #error(S002): this is !P, it may be an error: handle that first ('try', 'catch'), or write '.!.x' (panics on an error)
    risky_p(1).bump(); // #error(S002): this is !P, it may be an error: handle that first ('try', 'catch'), or write '.!.bump' (panics on an error)
    // 没写类型的 .{ … } 存进变量：它已经有自己的类型了，该在写它的地方写上
    const spot = .{ .x = 1 as i32 };
    _ = takes_val(spot); // #error(S002): expected P, found .{ .x: i32 } (a '.{ … }' kept in a variable has a type of its own; give it this one where it's written: 'spot = P{ … }')
    _ = reads_ptr(&spot); // #error(S002): expected *const P, found *const .{ .x: i32 } (a '.{ … }' kept in a variable has a type of its own; give it this one where it's written: 'spot = P{ … }')
    const list = .{ 1 as i32, 2 as i32 };
    _ = takes_slice(&list); // #error(S002): expected []const i32, found *const .{ i32, i32 } (a '.{ … }' kept in a variable has a type of its own; give it this one where it's written: 'list = [_]i32{ … }')
    io.println($"{a} {b} {flag} {n} {c == .red} {k} {t} {u} {narrow} {other.x}");
}

fn takes_one(p: *const i32) i32 {
    return p.*;
}

fn reads_ptr(p: *const P) i32 {
    return p.x;
}
