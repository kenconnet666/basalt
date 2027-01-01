// 新手会写的：接数组、挑最大的、按枚举排的表、接流水线、数几个、时长和数比、堆和随机数（2027-01-01 照别的语言的习惯写了一遍看报错）
import std.core.collections.{Deque, EnumArray, HashMap, List, PriorityQueue};
import std.core.mem;
import std.core.random.{Random};
import std.core.seq;
import std.core.time.{Duration};

const Side = enum { left, right };
const P = struct { x: i32, y: i32 };

fn joins(a: [2]i32, b: [3]i32, s: []const i32, t: []const i32) void {
    _ = s ++ t; // #error(S002): '++' joins text and arrays as long as their types say, found []const i32 and []const i32: both, one after the other, in a new one is '.{ s, t }.concat(a)'
    _ = [_]i32{ ...a, ...b }; // #error(S002): arrays are joined with '++': 'xs ++ ys' (slices, in a new one: '.{ xs, ys }.concat(a)')
    _ = a.concat(b); // #error(S012): (two arrays as long as their types say: 'xs ++ ys')
}

fn biggest(xs: []const i32, p: P, q: P) void {
    _ = #max(xs); // #error(S010): '#max' takes two values or more, got 1: the largest of the items is 'xs.max()'
    _ = #max(p, q); // #error(S002): '#max' takes numbers, found P: it has no '<' to pick by; '@derive(.order)' on it gives one
}

fn tables() void {
    var t: EnumArray(Side, u32) = .{ 1, 2 }; // #error(S002): every member is named, '.init(.{ .first = …, .second = … })', or all alike, '.filled(x)'
    t[0] += 1; // #error(S012): has no 'operator[]' taking these indices: it's indexed by Side
}

fn by_side() [Side]u32 { // #error(S002): a place for every member of Side is 'EnumArray(Side, u32)' (import std.core.collections.{EnumArray})
    return undefined;
}

fn chains(xs: []const i32, m: *HashMap(u32, u32), l: *List(i32), q: *Deque(i32)) void {
    _ = m.filter(|e| => e.value > 1); // #error(S012): chains go over its entries: 'seq.of(&m).filter(|e| => e.value > 1)'
    _ = q.map(|x| => x + 1); // #error(S012): *Deque(i32) has no method 'map': chains go over what a 'for' goes over: 'seq.of(&x).filter(…).collect(a)'
    _ = seq.of(l).sum(); // #error(S029): the items of a List(i32) are in '.items': 'seq.of(x.items)'
    _ = seq.of(q.*).sum(); // #error(S029): the chain only borrows what it goes over: give the address of the Deque(i32), 'seq.of(&x)'
    _ = seq(xs); // #error(S011): 'seq' isn't a function: it's a module, what's in it is called 'seq.…(…)'
    _ = seq.of(xs).count(|x| => x > 1); // #error(S010): 'count' counts them all; the ones that fit a test: 'seq.of(xs).count_where(|x| => x > 1)'
    for x in l { _ = x; } // #error(S002): for needs a slice, an array or a range, found *List(i32): loop over its '.items'
}

fn sides(s: Side, d: Duration) void {
    switch (s) { .left | .right => {} } // #error(S002): a switch takes several values with ',' between them, '.a, .b => …'
    _ = s + 1; // #error(S002): '+' needs numbers, found Side: a member's own number is 'x as u32', and back '(n as Name)'
    _ = d > 500; // #error(S012): can't compare Duration with integer literal (it takes Duration): a length of time is '.from_ms(500)'
}

fn heaps(a: mem.Allocator, r: *Random, q: *PriorityQueue(u32)) void {
    _ = PriorityQueue(u32).init(a); // #error(S010): 'PriorityQueue(u32).init' doesn't take an allocator: leave it out, the methods that need memory take one
    _ = q.top(); // #error(S012): did you mean 'peek'?
    _ = r.random(); // #error(S012): it's written '&r' here (a number from 0 up to 1 is 'r.float()')
    _ = r.choice(&[_]u32{ 1, 2 }); // #error(S012): did you mean 'pick'?
}
