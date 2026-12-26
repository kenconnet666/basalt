// 别的语言的语句：++i / --i、pass、unless / until、delete、x!、x!!、a // 2、lambda、数字的类型后缀、for k, v in m、printf 式的打印
import std.io;
import std.core.collections.{HashMap};

const Point = struct { x: i32, y: i32 };

fn first(o: ?usize) usize {
    return o!; // #error(P001): taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)
}

fn second(o: ?usize) usize {
    return o!! + 1; // #error(P001): taking the value out of an optional is written '.!'
}

fn empty() void {
    pass; // #error(P001): there's no 'pass' here: a body with nothing in it is just '{}'
}

fn count(m: *const HashMap([]const u8, i32), xs: []const i32) i32 {
    var total: i32 = 0;
    for k, v in m { total += v + (k.len as i32); } // #error(S010): for has 1 sequences but 2 captures: a map gives one item holding both: 'for .{ .key = k, .value = v } in m', or 'for e in m { … e.key … e.value … }'
    for i, x in xs { total += x + (i as i32); } // #error(S010): for has 1 sequences but 2 captures: an index comes from a second sequence, 'for x, i in xs, [0..)'
    return total;
}

fn steps() i32 {
    var y: i32 = 1;
    var p = Point{ .x = 1, .y = 2 };
    ++y; // #error(P001): there's no '++i' here: write 'i += 1'
    --y; // #error(P001): there's no '--i' here: write 'i -= 1'
    ++p.x; // #error(P001): there's no '++i' here: write 'i += 1'
    unless (y == 1) { y = 2; } // #error(P001): there's no 'unless' here: write 'if (!(cond)) { … }'
    until (y > 3) { y += 1; } // #error(P001): there's no 'until' here: write 'while (!(cond)) { … }'
    delete p; // #error(P001): there's no 'delete' here: what was allocated goes back through its allocator ('mem.destroy(a, p)', 'mem.free(a, xs)'), or the value's own 'deinit()'
    const u = y // 2;
    y += 1; // #error(P001): expected ';' before the comment: '//' starts a comment here (dividing whole numbers is '/')
    return y + p.x + u;
}

fn values() void {
    const l = lambda x: x + 1; // #error(P001): a lambda is written with its parameters between bars: '|x| => x + 1'
    const f = 1.5f; // #error(L003): a number takes no type suffix: write it bare ('1.5', '10'); its type comes from where it lands, or from 'x as f32'
    const g = 10L; // #error(L003): a number takes no type suffix
    const y: i32 = 3;
    io.println("%d and %s", y, "text"); // #error(S010): 'println' takes one text, with the values written inside it: '$"n = {n}"' (not a format and its arguments)
    io.print("{} items", y); // #error(S010): 'print' takes one text, with the values written inside it
    _ = .{ l, f, g };
}

// 上面教的写法
fn taught(m: *const HashMap([]const u8, i32), xs: []const i32, o: ?usize) i32 {
    var total: i32 = 0;
    for e in m { total += e.value + (e.key.len as i32); }
    for x, i in xs, [0..) { total += x + (i as i32); }
    var y: i32 = 1;
    y += 1;
    y -= 1;
    if (!(y == 1)) { y = 2; }
    while (!(y > 3)) { y += 1; }
    const u = y / 2;
    const inc: Fn(i32) i32 = |x| => x + 1;
    const f: f32 = 1.5;
    io.println($"{y} and text {f}");
    io.print($"{y} items");
    return total + inc(u) + ((o ?? 0) as i32) + (o.! as i32);
}

pub fn main() void {
    _ = .{ first, second, empty, count, steps, values, taught };
}
