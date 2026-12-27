//*
2026-12-26 照别的语言的习惯写的几处：把一段一段给的东西当数组、T.init() 写错以后照 T 接着查、[a, b] 后面不跟着报一串、
给映射里的数加一、一段时间怎么写。
*//
import std.core.collections.{HashMap, Set};
import std.core.co;
import std.core.mem;
import std.core.seq;
import std.core.testing;
import std.core.time;
import std.io;
import std.io.fs;
import std.thread;

const Job = struct { id: i32, done: bool = false };

fn first_of(line: []const u8) ?[]const u8 {
    const parts = line.split(",");
    if (parts.len != 4) return null; // #error(S012): Split has no field 'len': an iterator doesn't know how many there are before it has gone through them: 'seq.of(it).count()' (import std.core.seq)
    return parts[0]; // #error(S002): can't index Split: it gives its items one at a time, in order; take the next one with '.next()' (null after the last), or gather them all first: 'seq.of(it).collect(a)' (import std.core.seq)
}

fn totals(a: mem.Allocator) void {
    var m = HashMap(u32, f64).init(a); // #error(S012): HashMap(u32, f64) has no function 'init': every field has a default, so start from 'HashMap(u32, f64){}' (or '.{}' where the type is known)
    m[3] += 1.5; // #error(S002): can't index HashMap(u32, f64): look a key up with '.get(key)', change one in place with '.get_or_put(a, key, 0).* += …' (it starts at 0 when there's none) (it has no 'operator[]')
    for k, v in m { io.println($"{k} {v}"); } // #error(S010): for has 1 sequences but 2 captures: a map gives one item holding both: 'for .{ .key = k, .value = v } in m', or 'for e in m { … e.key … e.value … }'
}

fn visits(a: mem.Allocator) usize {
    var seen: Set(u32) = .{};
    defer seen.deinit(a);
    if (seen.insert(a, 3)) return 1; // #error(S012): Set(u32) has no method 'insert': 's.put(a, x)' puts it in and says whether it was there already: the new ones are 'if (!s.put(a, x))'
    return seen.len();
}

const Style = @flags enum(u8) { bold, italic }; // #error(P001): '@flags(…)' goes in front of the declaration: '@flags(…) const Name = struct { … };'

fn both() Style { return .{ .bold, .italic }; }

fn counts() co.Generator(u32) {
    return co.generator(u32, .{}, |y, n: u32| => { try y.put(n); }, .{3 as u32}); // #error(S026): nothing says what type 'y' has: 'generator' takes any function here, so its parameters are written with their types, '|y: T| => …'
}

fn results(a: mem.Allocator) !void {
    const twice: Fn(i32) i32 = |x| i32 => x * 2; // #error(P001): a lambda's result type isn't written: it comes from its body, or from what takes the lambda
    const half: Fn(i32) i32 = |x| -> i32 { return x / 2; }; // #error(P001): a lambda's result type isn't written: it comes from its body, or from what takes the lambda
    try fs.write_file(io.blocking(), "x", if (twice(2) == half(8) and a.is_null()) "a" else "b"); // #error(S012): Allocator has no method 'is_null'
}

const Op = enum { add, sub, halt };

fn picks(op: Op) i32 {
    return switch (op) {
        inline .add, .sub => op as i32, // #error(P001): prongs aren't written 'inline': inside one, the value switched on is still there, look at it again
        else => 0
    };
}

fn needs(a: mem.Allocator) void { _ = a; }

fn borrows() !void {
    const a = testing.allocator;
    needs(a); // #error(S002): expected Allocator, found Fn() Allocator (this is the function itself: call it, 'a()')
    _ = try thread.spawn(|| => picks(.add)); // #error(S010): 'spawn' takes 3 to 4 arguments, got 1: its parameters are (a, opts, f, args = .{})
    _ = try fs.list_dir(io.blocking(), "."); // #error(S012): module 'fs' has no 'list_dir': what's in one folder is 'io.blocking().read_dir(a, path)' (given back with 'fs.free_dir(a, entries)'); every file below one is 'fs.walk(io.blocking(), a, path, null)' (with 'fs.free_walk')
}

fn Square(comptime R: usize, comptime C: usize) type {
    return struct {
        fn identity() Self where (R == C) { return .{}; } // #error(P001): 'where' says what a type must have ('where T: Shape'); a condition between values goes first in the body: 'if (R != C) #compile_error("…");'
    };
}

fn shows(p: *const i32) void {
    io.println($"{p}"); // #error(S002): can't format *const i32 in a string: it's a pointer, what it points at is '{p.*}' (or write ':?')
}

pub fn main() void {
    var jobs = [Job{ .id = 1 }, Job{ .id = 2 }]; // #error(P001): an array is written with its type in front, '[_]i32{ 1, 2, 3 }' (just '.{ 1, 2, 3 }' where the type is known)
    for *j in &jobs { j.done = true; }
    io.println($"{jobs[0].id} {first_of("a,b") ?? ""}");
    thread.sleep(time.ms(10)); // #error(S012): module 'time' has no 'ms': a length of time is made with 'time.Duration.from_ms(10)' ('from_secs', 'from_ns' too)
    _ = seq.items(&jobs).count();
}
