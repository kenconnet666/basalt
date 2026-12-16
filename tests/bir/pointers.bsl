// 同一块已分配的内存经不同指针视图访问。还原可写性只针对原来可写的对象。
import std.io;
import std.core.mem;

const Pair = struct { lo: u32, hi: u32 };

@inline(.never)
fn erase(p: *Pair) *anyopaque {
    return p;
}

@inline(.never)
fn read_hi(p: *const anyopaque) u32 {
    const typed = p as *const Pair;
    return typed.hi;
}

@inline(.never)
fn write_hi(p: *anyopaque, hi: u32) void {
    const typed = p as *Pair;
    typed.hi = hi;
}

@inline(.never)
fn restore_ptr(p: *const Pair, n: u32) u32 {
    const writable = #const_cast(p);
    writable.lo = n;
    return p.lo;
}

@inline(.never)
fn restore_view(xs: []const u32, n: u32) u32 {
    const writable = #const_cast(xs);
    writable[xs.len - 1] = n;
    return xs[^1];
}

@inline(.never)
fn round_trip(p: *Pair) *Pair {
    const addr = #int_from_ptr(p);
    return #ptr_from_int(*Pair, addr);
}

@inline(.never)
fn advance(p: [*]const Pair, n: usize) u32 {
    const last = p + n;
    return (last - 1)[0].hi;
}

@inline(.never)
fn from_array(p: *[3]Pair) [*]Pair {
    return p;
}

@inline(.never)
fn shift(p: *[*]Pair, n: usize) void {
    p.* += n;
    p.* -= 1;
}

@inline(.never)
fn read_register(p: *volatile u32) u32 {
    const bytes = p as *const volatile u8;
    return (bytes as *const volatile u32).*;
}

@inline(.never)
fn boxed(a: mem.Allocator, n: u32) anyerror!u32 {
    const f: Fn(u32) u32 = #fn_box(a, [n] |x| => x + n) catch |err| return err;
    const result = f(4);
    #fn_free(a, f);
    return result;
}

@inline(.never)
fn optional_eq(a: ?*Pair, b: ?*Pair) bool {
    return a == b;
}

@inline(.never)
fn optional_ne(a: *Pair, b: ?*Pair) bool {
    return a != b;
}

pub fn main() anyerror!void {
    var xs = [_]Pair{ .{ .lo = 1, .hi = 2 }, .{ .lo = 3, .hi = 4 }, .{ .lo = 5, .hi = 6 } };
    if (!optional_eq(null, null) or !optional_eq(&xs[1], &xs[1]) or optional_eq(null, &xs[1])) return error.optional_eq;
    if (!optional_ne(&xs[0], null) or !optional_ne(&xs[0], &xs[1]) or optional_ne(&xs[1], &xs[1])) return error.optional_ne;
    const raw = erase(&xs[1]);
    if (read_hi(raw) != 4) return error.read;
    write_hi(raw, 42);
    if (restore_ptr(&xs[1], 123) != 123 or xs[1].lo != 123) return error.restore_ptr;
    if (round_trip(&xs[2]) != &xs[2]) return error.round_trip;
    var numbers = [_]u32{ 3, 4, 5 };
    if (restore_view(&numbers, 77) != 77 or numbers[2] != 77) return error.restore_view;
    var p = from_array(&xs);
    if (advance(p, 2) != 42) return error.stride;
    shift(&p, 2);
    if (&p[0] != &xs[1] or read_register(&p[0].lo) != 123) return error.address;
    if ((boxed(mem.c_allocator(), 38) catch |err| return err) != 42) return error.boxed;
    io.println("pointers ok");
}
