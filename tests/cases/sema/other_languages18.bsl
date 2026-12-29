// 别的语言里的语句和库函数：Rust 的宏（println!、vec!、assert!）、assert / del 语句、sleep / rand / strcmp、
// 切片和指针当条件、x in xs（List）
import std.io;
import std.core.mem;
import std.core.collections.{List};

fn macros(n: i32) void {
    println!("n = {}", n); // #error(P001): there are no macros here ('println!'): printing is 'io.println($"n = {n}")' (import std.io)
    const v = vec![1, 2, 3]; // #error(S005): there are no macros here ('vec!'): a list that grows is 'List(T).init(a)'
    assert!(n == 1); // #error(S005): there are no macros here ('assert!'): a check is 'if (!cond) #panic("…")' (in a test, 'try #expect(cond)')
    _ = v;
}

fn statements(n: i32) void {
    _ = n;
    assert n == 1; // #error(P001): there's no 'assert' here: write 'if (!cond) #panic("…")' (in a test, 'try #expect(cond)')
    del n; // #error(P001): nothing is deleted by hand here: a local lasts until its block ends
}

fn library(s: []const u8) void {
    sleep(1); // #error(S001): unknown function 'sleep': a thread waits with 'thread.sleep(.from_ms(5))' (import std.thread; the argument is a time.Duration)
    const r = rand(); // #error(S001): unknown function 'rand': random numbers come from a generator you seed: 'var rng = random.Random.init(io.random_seed());' then 'rng.range(i32, 1, 7)', 'rng.float()' (import std.core.random, std.io)
    const e = strcmp(s, s); // #error(S001): unknown function 'strcmp': text and slices are compared with '==' (the same bytes); which sorts first is 'mem.less(a, b)' (import std.core.mem)
    _ = .{ r, e };
}

fn conditions(a: mem.Allocator, s: []const u8, p: *i32) void {
    var xs = List(i32).init(a);
    defer xs.deinit();
    if (s) {} // #error(S002): expected bool, found []const u8 (a slice isn't true or false: whether it has anything in it is 'xs.len != 0')
    if (p) {} // #error(S002): expected bool, found *i32 (a pointer isn't true or false, and a plain one is never null: one that may be missing has the type '?*T' and is compared, 'p != null')
    const has = p.* in xs; // #error(S012): 'in' looks through a slice, and List(i32) keeps its elements in '.items': write 'x in xs.items'
    io.println($"{has}");
}
