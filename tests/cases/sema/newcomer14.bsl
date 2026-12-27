// 新手会写的：库的泛型报的错落在自己写的那一行，import 写错了位置说该写什么
import std.core.collections.{HashMap};
import std.core.heap; // #error(S012): module 'std.core' has no 'heap': it's 'import std.heap'
import std.core.math.random.{Random}; // #error(S004): 'std.core.math' doesn't export a module 'random' (other packages only see what its index.bsl exports): write 'std.core.random.{ … }'
import std.core.random.{Random as Rng};
import std.core.mem;
import std.core.seq;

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
    _ = r.range(1, 30); // #error(S010): 'range' takes 3 arguments, got 2: its parameters are (T, lo, hi); 'T' is a type, write it first: '(u32, …)'
}
