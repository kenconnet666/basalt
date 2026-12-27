//*
2026-12-26 照别的语言的习惯写的几处：把一段一段给的东西当数组、T.init() 写错以后照 T 接着查、[a, b] 后面不跟着报一串、
给映射里的数加一、一段时间怎么写。
*//
import std.core.collections.{HashMap};
import std.core.mem;
import std.core.seq;
import std.core.time;
import std.io;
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

pub fn main() void {
    var jobs = [Job{ .id = 1 }, Job{ .id = 2 }]; // #error(P001): an array is written with its type in front, '[_]i32{ 1, 2, 3 }' (just '.{ 1, 2, 3 }' where the type is known)
    for *j in &jobs { j.done = true; }
    io.println($"{jobs[0].id} {first_of("a,b") ?? ""}");
    thread.sleep(time.ms(10)); // #error(S012): module 'time' has no 'ms': a length of time is made with 'time.Duration.from_ms(10)' ('from_secs', 'from_ns' too)
    _ = seq.items(&jobs).count();
}
