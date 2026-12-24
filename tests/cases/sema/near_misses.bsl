// 差一步就对的：if 里的 =、枚举成员没写点、遍历 List、改循环的项、println 给了数、算术碰到可空 / 可能出错的值
import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};

const Color = enum { red, green };

fn pick(c: ?Color) i32 {
    return if (c == .red) 1 else 2;
}

fn parse(s: []const u8) !i32 {
    return fmt.parse_int(i32, s, 10);
}

fn first(xs: []const i32) ?i32 {
    return if (xs.len == 0) null else xs[0];
}

fn conditions(n0: i32) void {
    var n = n0;
    if (n = 3) { // #error(P001): '=' assigns: to compare write '==' (a condition can't assign)
        n += 1;
    }
    while (n = 4) { // #error(P001): '=' assigns: to compare write '==' (a condition can't assign)
        n += 1;
    }
}

fn members() void {
    const c: Color = green; // #error(S001): unknown name 'green': a member of Color is written with a dot, '.green'
    _ = pick(red); // #error(S001): unknown name 'red': a member of Color is written with a dot, '.red'
    const d: Color = blue; // #error(S001): unknown name 'blue'
    _ = .{ c, d };
}

fn loops(a: mem.Allocator) void {
    var xs = List(i32).init(a);
    defer xs.deinit();
    for x in xs { // #error(S002): for needs a slice, an array or a range, found List(i32): loop over its '.items'
        _ = x;
    }
    for x in xs.items {
        x = 1; // #error(S009): 'x' is the loop's item (a copy) and can't be changed: to change the elements loop over pointers, 'for *x in …', and write 'x.* = …'
    }
    for x, i in xs.items, [0..) {
        i = 2; // #error(S009): 'i' is the loop's item (a copy) and can't be changed
        _ = x;
    }
    for *x in xs.items { x.* = 1; }
    for x in 3 { // #error(S002): for needs a slice, an array or a range, found integer literal
        _ = x;
    }
}

fn printing(n: i32, c: Color, p: *const i32) void {
    io.println(n); // #error(S002): this takes a string or an interpolated string, found i32: put the value in one, '$"{…}"'
    io.println(c); // #error(S002): found Color: put the value in one, '$"{…}"'
    io.println(n > 2); // #error(S002): found bool: put the value in one
    io.println(p); // #error(S002): this takes a string or an interpolated string, found *const i32
    io.println($"{n} {c}");
}

fn wrapped() void {
    const a = parse("1") + 1; // #error(S002): '+' needs numbers, found !i32 (it may be an error: handle it with 'try', 'catch' or '.!')
    const b = first(&.{}) * 2; // #error(S002): '*' needs numbers, found ?i32 (it may be null: give a default with '??', or unwrap it with '.!' or 'if (x) |v|')
    _ = .{ a, b };
}

pub fn main() void {
    conditions(1);
    members();
    loops(mem.c_allocator());
    var one: i32 = 1;
    one += 1;
    printing(1, .red, &one);
    wrapped();
}
