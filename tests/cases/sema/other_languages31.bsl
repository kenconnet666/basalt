// 名字写在箭头前面、写在括号外面的 lambda、const 的变量给要写的指针、几支全是字面量的 switch
import std.core.collections.{List};
import std.core.mem;

const Size = union(enum) { px: f32, em: f32, none };
const Counter = struct { n: i32 = 0 };
fn add(c: *Counter) void { c.n += 1; }
fn write(p: *i32) void { p.* = 1; }

fn tall(m: Size) f32 {
    return switch (m) {
        .px |v| => v, // #error(P001): a prong's names go after the arrow: '=> |v| …'
        .em |v| => v * 14, // #error(P001): a prong's names go after the arrow: '=> |v| …'
        else => 0
    };
}

fn flags(x: u8) bool {
    return switch (x) { 1 | 2 => true, else => false }; // 按位或照旧
}

fn many(b: bool) void {
    const m = Size{ .px = 3 };
    const x = switch (m) { .px => 1.5, else => 0 }; // #error(S006): the switch gives a literal; it needs a type to land on
    const y = if (b) 1 else 0; // #error(S006): both branches are literals
}

fn change() void {
    const c = Counter{};
    add(&c); // #error(S002): ('c' is declared 'const', so it can only be read through its address: declare it with 'var')
    write(&c.n); // #error(S002): ('c' is declared 'const', so it can only be read through its address: declare it with 'var')
}

fn bounds(x: i32) i32 {
    return #clamp(x, 1, 3); // #error(S001): unknown builtin '#clamp': numbers have it as a method: 'x.clamp(lo, hi)'
}

fn twice(xs: *List(i32)) void {
    _ = xs.map { it * 2 }; // #error(P001): a lambda goes inside the parentheses, with its names in bars: '(|it| => it * 2)'
    _ = xs.items.filter { x -> x > 2 }; // #error(P001): a lambda goes inside the parentheses, with its names in bars: '(|x| => x > 2)'
    _ = xs.items.reduce { a, b in a + b }; // #error(P001): '(|a, b| => a + b)'
}

// Zig 的内存次序、生成器、标准输出、分配器；子模块里的名字；空的 List 当字段的默认值
import std.core.atomic;
import std.core.math.random; // #error(S012): module 'std.core.math' has no 'random': the file 'random.bsl' is there, but other packages only see what index.bsl exports; import 'std.core.random'
import std.core.random as rng;
import std.io;
import std.thread;

const Shared = struct {
    n: atomic.Atomic(u64) = comptime .init(0),
    lock: thread.Mutex = .{}, // #error(S012): module 'thread' has no 'Mutex': it's in 'std.thread.sync': 'import std.thread.sync;', then 'sync.Mutex'
    log: List(u8) = .empty // #error(S012): List(u8) has no 'empty': an empty one is '.init(a)'; a 'RawList(T) = .{}' keeps no allocator, each call is given one ('xs.push(a, x)')
};

fn count(s: *Shared, words: []const u8) []const []const u8 {
    _ = s.n.fetch_add(1, .monotonic); // #error(S012): Order has no member 'monotonic': it's '.relaxed' here
    var prng = rng.Random.init(1);
    const rand = prng.random(); // #error(S012): Random has no method 'random': it's written '&prng' here
    _ = prng.uintLessThan(usize, 9); // #error(S012): Random has no method 'uintLessThan': it's written 'prng.range(usize, 0, 9)' here
    const out = io.getStdOut().writer(); // #error(S012): module 'io' has no 'getStdOut': it's 'io.stdout()' here, and it's written to and read from as it is
    return words.split(" "); // #error(S002): expected []const []const u8, found Split (it gives its pieces one at a time
}
