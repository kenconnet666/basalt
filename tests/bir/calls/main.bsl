import mathx;
import std.io;

extern fn record(value: i32) i32;
extern fn consume() i32;
extern fn through_c(op: *fn (i8, i8) i8, a: i8, b: i8) i8;

@inline(.never)
fn plus(a: $T, b: T) T {
    return a + b;
}

@inline(.never)
fn narrow(a: i8, b: i8) i8 {
    return plus(a, b);
}

@export("bir_apply")
@inline(.never)
fn apply(op: *fn (i8, i8) i8, a: i8, b: i8) i8 {
    return op(a, b);
}

@inline(.never)
fn roundtrip(a: i8, b: i8) i8 {
    return through_c(narrow, a, b);
}

@inline(.never)
fn across(x: u32) u32 {
    const base = mathx.uses_geo();
    return plus(base, x) + mathx.value();
}

@inline(.never)
fn logic(a: bool, b: bool) bool {
    return (a and record(1) > 0) or (b and record(2) > 0);
}

@inline(.never)
fn loop(n: i32) i32 {
    var i: i32 = 0;
    while (i < n and record(3) == 3) i += 1;
    return i;
}

@inline(.never)
fn choose(flag: bool) i32 {
    return plus(if (flag) record(4) else record(5), record(6));
}

extern fn through_view(items: []u32) []u32;

@export("bir_tail")
@inline(.never)
fn tail(items: []u32) []u32 {
    return items[1..];
}

@inline(.never)
fn view(items: []u32) []u32 {
    return through_view(items);
}

extern var shared_number: u32;
extern fn read_number() u32;

@inline(.never)
fn through_global(n: u32) u32 {
    shared_number += n;
    return read_number();
}

pub fn main() anyerror!void {
    if (through_global(2) != 42) return error.shared;
    if (logic(false, false) or consume() != 0) return error.none;
    if (!logic(true, true) or consume() != 1) return error.first;
    if (!logic(false, true) or consume() != 2) return error.second;
    if (loop(0) != 0 or consume() != 0) return error.empty;
    if (loop(3) != 3 or consume() != 333) return error.loop;
    if (choose(true) != 10 or consume() != 46) return error.then;
    if (choose(false) != 11 or consume() != 56) return error.otherwise;
    var data = [_]u32{ 12, 34, 56, 78 };
    const part = view(&data);
    if (part.len != 2 or part[1] != 78 or part[0] != 56) return error.view;
    const total = across(23);
    const negative = roundtrip(-91, 23);
    if (total != 42 or negative != -91) return error.result;
    io.println($"calls {total} {negative}");
}
