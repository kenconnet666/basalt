// 新手会写的：库的泛型报的错落在自己写的那一行，import 写错了位置说该写什么
import std.core.collections.{HashMap, RawList};
import std.core.heap; // #error(S012): module 'std.core' has no 'heap': it's 'import std.heap'
import std.core.math.random.{Random}; // #error(S004): 'std.core.math' doesn't export a module 'random' (other packages only see what its index.bsl exports): write 'import std.core.random.{Random};'
import std.core.random.{Random as Rng};
import std.core.mem;
import std.core.seq;
import std.io;

const Cell = struct { x: f32, call: *const fn () void };

fn keys(a: mem.Allocator, c: Cell) void {
    var m: HashMap(Cell, u32) = .{}; // #error(S002): '#hash' can't hash Cell (give it a 'hash' method or '@derive(.hash)')
    defer m.deinit(a);
    m.put(a, c, 3); // #error(S012): Cell has no 'operator=='; add '@derive(.eq)' or write 'operator=='
}

fn sums(a: mem.Allocator, m: *const HashMap(u32, u32)) void {
    _ = seq.of(m.*).count(); // #error(S029): seq.of takes an iterator: for a HashMap(u32, u32) write seq.of(x.iter())
    _ = seq.of(a).count(); // #error(S029): seq.of takes an iterator (something with next()), found Allocator; for a slice write seq.items(xs)
}

fn dice(r: *Rng) void {
    _ = r.range(1, 30); // #error(S010): 'range' takes 3 arguments, got 2: its parameters are (T, lo, hi); 'T' is a type, write it first: '(u32, 1, 30)'
}

fn count_words(a: mem.Allocator, words: []const []const u8) void {
    var counts: HashMap([]const u8, u32) = .{};
    defer counts.deinit(a);
    for w in words {
        counts.put(a, w, counts.get(w) or 0 + 1); // #error(S002): 'or' joins bools; a value to use when it's null is written 'x ?? other'
    }
    var all: RawList(u32) = .{};
    defer all.deinit(a);
    all.sort(|x, y| => x > y); // #error(S012): RawList(u32) has no method 'sort': its elements are in '.items' (a slice), write '.items.sort_by(…)'
}

fn reads(a: mem.Allocator) !void {
    const x = try io.read_file(io.blocking(), "x"); // #error(S010): its parameters are (io, a, path); it doesn't keep the allocator, pass one after it: 'io.blocking(), a, …'
    const y = try io.read_file("x"); // #error(S010): its parameters are (io, a, path); 'io' says how it waits and 'a' is where its memory comes from: '(io.blocking(), a, …)'
    _ = .{ x, y };
}

fn forgot_dollar(c: Cell, x: f32) void {
    io.println("cell {c.x}"); // #error(S118): this text has '{c.x}' in it, and 'c' is a variable here
    io.println("x = {x:.2}"); // #error(S118): this text has '{x:.2}' in it, and 'x' is a variable here
    io.println("{ x: 1 } {y.z} {c.}"); // 不是：花括号里有空格、没有这个名字、没写完
}

const Todo = struct {
    items: RawList(u32) = .{},

    fn add(self: Todo, a: mem.Allocator, x: u32) void {
        self.items.push(a, x); // #error(S009): 'push' changes a part of self, and 'self: Todo' is a copy of the caller's: write 'self: *Todo'
    }
};

fn fill(a: mem.Allocator, xs: RawList(u32)) void {
    xs.push(a, 1); // #error(S009): and 'xs' is a parameter, a copy: take a pointer ('xs: *RawList(u32)'), or copy it into a 'var'
}
