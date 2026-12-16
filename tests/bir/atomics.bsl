// 两条生成路径都要保留操作数的求值顺序、内存序、强弱交换与内存中的布尔表示。
import std.io;
import std.thread;
import std.core.mem;

const State = enum(u8) { idle, running };
var shared_count: u32 = 0;

@inline(.never)
fn load(p: *const u32) u32 {
    return #atomic_load(p, .acquire);
}

@inline(.never)
fn store(p: *u32, v: u32) void {
    #atomic_store(p, v, .release);
}

@inline(.never)
fn increment(p: *u32) u32 {
    return #atomic_rmw(p, .add, 1, .relaxed);
}

@inline(.never)
fn worker() void {
    for _ in [0..1000) {
        _ = increment(&shared_count);
    }
}

@inline(.never)
fn exchange(p: *u32, expected: u32, value: u32) ?u32 {
    return #atomic_cmpxchg(p, expected, value, .acq_rel, .acquire);
}

@inline(.never)
fn weak_increment(p: *u32) void {
    var current = load(p);
    while (true) {
        current = #atomic_cmpxchg_weak(p, current, current +% 1, .release, .relaxed) orelse break;
        #spin_hint();
    }
    #fence(.seq_cst);
}

@inline(.never)
fn nand_flag(p: *bool, value: bool) bool {
    return #atomic_rmw(p, .nand, value, .acq_rel);
}

@inline(.never)
fn flag_test(before: bool, value: bool) bool {
    var flag = before;
    if (nand_flag(&flag, value) != before) return false;
    const expected = !(before and value);
    if (#atomic_load(&flag, .acquire) != expected) return false;
    return #atomic_cmpxchg(&flag, expected, !expected, .seq_cst, .seq_cst) == null;
}

@inline(.never)
fn update(p: *volatile u32, n: u32) u32 {
    #atomic_store(p, n, .release);
    _ = #atomic_rmw(p, .xor, 3, .acquire);
    _ = #atomic_cmpxchg(p, 6, 9, .seq_cst, .relaxed);
    return #atomic_load(p, .seq_cst);
}

@inline(.never)
fn bit_ops(p: *u8) u8 {
    _ = #atomic_rmw(p, .or_, 3, .relaxed);
    _ = #atomic_rmw(p, .and_, 6, .relaxed);
    return #atomic_rmw(p, .nand, 2, .relaxed);
}

@inline(.never)
fn signed_min(p: *i32) i32 {
    return #atomic_rmw(p, .min, -1, .acq_rel);
}

@inline(.never)
fn unsigned_max(p: *u32) u32 {
    return #atomic_rmw(p, .max, 0x80000000, .release);
}

@inline(.never)
fn swap_state(p: *State) State {
    return #atomic_rmw(p, .xchg, State.running, .acquire);
}

@inline(.never)
fn point(p: **u32, expected: *u32, value: *u32) ?*u32 {
    return #atomic_cmpxchg(p, expected, value, .acq_rel, .relaxed);
}

@inline(.never)
fn float_sub(p: *f32) f32 {
    return #atomic_rmw(p, .sub, 0.5, .seq_cst);
}

@inline(.never)
fn mark(trace: *u32, digit: u32) u32 {
    trace.* = trace.* * 10 + digit;
    return digit;
}

@inline(.never)
fn ordered(items: []u32, trace: *u32) ?u32 {
    return #atomic_cmpxchg(&items[mark(trace, 1)], mark(trace, 2), mark(trace, 3), .acq_rel, .acquire);
}

pub fn main() anyerror!void {
    var thread_handle = thread.spawn(mem.c_allocator(), .{}, worker, .{}) catch |err| return err;
    worker();
    thread_handle.join();
    if (load(&shared_count) != 2000) return error.lost_update;
    var n: u32 = 0;
    store(&n, 10);
    if ((exchange(&n, 9, 3) orelse return error.unexpected) != 10) return error.old;
    if (exchange(&n, 10, 5) != null) return error.exchange;
    weak_increment(&n);
    if (n != 6) return error.weak;
    if (!flag_test(false, false) or !flag_test(false, true) or !flag_test(true, false) or !flag_test(true, true)) return error.nand;
    if (update(&n, 5) != 9) return error.volatile_access;
    var bits: u8 = 0;
    if (bit_ops(&bits) != 2 or bits != 253) return error.bits;
    var signed: i32 = 7;
    if (signed_min(&signed) != 7 or signed != -1) return error.min;
    if (unsigned_max(&n) != 9 or n != 0x80000000) return error.max;
    var state = State.idle;
    if (swap_state(&state) != State.idle or state != State.running) return error.state;
    var other: u32 = 0;
    var ptr = &n;
    if (point(&ptr, &other, &n) != &n or point(&ptr, &n, &other) != null or ptr != &other) return error.pointer;
    var f: f32 = 2.0;
    if (float_sub(&f) != 2.0 or f != 1.5) return error.float;
    var items = [_]u32{ 0, 2 };
    var trace: u32 = 0;
    if (ordered(&items, &trace) != null or trace != 123 or items[1] != 3) return error.order;
    io.println("atomics ok");
}
