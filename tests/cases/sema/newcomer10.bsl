// 照新手写法写小程序撞到的：带内容的模式（.op('+')）、条件写在箭头前面、loop、少给了分配器、方法忘了括号
import std.io;
import std.core.mem;
import std.core.time;
import std.core.collections.{HashMap, List, PriorityQueue};
test import std.core.testing; // #error(P001): tests use the file's own imports: just 'import …;' at the top (no 'test')

const Token = union(enum) { number: f64, op: u8, end };

fn first(t: Token) i32 {
    switch (t) {
        .op('+') => return 1, // #error(P001): a prong names the variant; what's inside it is compared after the arrow: '.op => |v| where (v == '+') …'
        .number if (true) => return 2, // #error(P001): a prong's condition goes after the arrow: '=> where (true) …'
        else => return 0,
    }
}

fn half(n: i32) !i32 {
    if (n % 2 != 0) return error.odd;
    return n / 2;
}

fn each(xs: []const i32, f: Fn(i32) void) void {
    for x in xs { f(x); }
}

fn ticks() i32 {
    var n: i32 = 0;
    loop { // #error(P001): there's no 'loop' here: write 'while (true) { … }'
        n += 1;
        if (n > 3) return n;
    }
}

pub fn main() void {
    const a = mem.c_allocator();
    var m: HashMap([]const u8, u32) = .{};
    defer m.deinit(); // #error(S010): 'HashMap([]const u8, u32).deinit' takes 1 argument, got 0: its parameters are (a); it doesn't keep the allocator, pass one first: 'a'
    m.put("one", 1); // #error(S010): 'HashMap([]const u8, u32).put' takes 3 arguments, got 2: its parameters are (a, k, v); it doesn't keep the allocator, pass one first: 'a, …'
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.push(first(.end));
    var q = PriorityQueue(i32, i32).init(a); // #error(S010): 'PriorityQueue' takes 1 parameter (T), got 2
    io.println($"{m.len} {ticks()}"); // #error(S012): 'len' is a method; call it: 'len()'
    for i, x in xs.items { io.println($"{i} {x}"); } // #error(S010): for has 1 sequence but 2 captures: an index comes from a second sequence, 'for x, i in xs, [0..)'
    m.get_or_put(a, "two", 0) += 1; // #error(S009): this gives a pointer to the value: write 'm.get_or_put(a, "two", 0).*' to change what it points at
    const word = "ten";
    io.println($"{word:-20}|"); // #error(S002): left-aligned is '<' here: ':<20'
    io.println($"{time.since(1)}"); // #error(S012): module 'time' has no 'since': how long it has been is asked of the start: 'const start = time.Instant.now();' … 'start.elapsed()'
    if (half(3) == error.odd) io.println("odd"); // #error(S002): a !i32 holds a value or an error, take it apart first: 'if (x) |v| { … } else |e| { … e == error.name … }' (in a test: 'try #expect_error(error.name, f())')
    expectError(error.odd, half(3)); // #error(S001): unknown function 'expectError': a test checks which error comes out with 'try #expect_error(error.name, f())'
    each(xs.items, |x| { io.println($"{x}"); }); // #error(P001): a lambda's body comes after '=>': '|x| => { … }'
    _ = time.DateTime.now(); // #error(S012): DateTime has no function 'now'; did you mean 'now_local'?
    var row = #zero([8]bool);
    row[1..4] = true; // #error(S009): to set a whole part at once write 'row[1..4].fill(true)'
    row[4..8] = row[0..4]; // #error(S009): part of an array is copied over: 'mem.copy(row[4..8], row[0..4])'
}
