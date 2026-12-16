import std.io;
import std.core.mem;
import .reference;

@inline(.never)
fn plain(a: i32, b: i32) i32 {
    return a + b;
}

@inline(.never)
fn unsigned_plain(a: u32, b: u32) u32 {
    return a + b;
}

@inline(.never)
fn wrapped(a: i32, b: i32) i32 {
    return a +% b;
}

@inline(.never)
fn saturated(a: i32, b: i32) i32 {
    return a +| b;
}

@inline(.never)
fn checked(a: i32, b: i32) ?i32 {
    return #checked_add(a, b);
}

@inline(.never)
fn unsigned_checked(a: u32, b: u32) ?u32 {
    return #checked_add(a, b);
}

@inline(.never)
fn unsigned_sat(a: u32, b: u32) u32 {
    return a +| b;
}

@inline(.never)
fn accumulate(n: i32) i32 {
    var sum: i32 = 0;
    var i: i32 = 0;
    while (i < n) : (i += 1) {
        if (i < 3) {
            sum += 2;
        } else {
            sum +%= i;
        }
    }
    return sum;
}

@inline(.never)
fn early(a: i32, b: i32) i32 {
    if (a < 0) return b;
    if (a == b) return 42;
    return a + b;
}

@inline(.never)
fn product(a: i32, b: i32) i32 {
    return a * b;
}

pub fn main() anyerror!void {
    const alloc = mem.c_allocator();
    var args = io.process.args(alloc) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const b = args.list.len as i32;
        const a: i32 = 2147483647;
        io.println($"normal {plain(41,b)} {unsigned_plain(41,b as u32)}");
        io.println($"wrap {wrapped(a,b)}");
        io.println($"sat {saturated(a,b)}");
        if (checked(a, b)) |_| break :finish error.checked;
        if (checked(41, b)) |x| io.println($"checked {x}");
        const u: u32 = 4294967295;
        const inc = b as u32;
        if (unsigned_sat(41, inc) != 41 + inc) break :finish error.sat;
        if (unsigned_checked(u, inc)) |_| break :finish error.checked;
        if ((unsigned_checked(41, inc) orelse break :finish error.missing) != 41 + inc) break :finish error.present;
        io.println($"unsigned {unsigned_sat(u,inc)}");
        var n: i32 = -1;
        while (n < 128) : (n += 1) {
            if (accumulate(n) != reference.total(n)) break :finish error.loop;
        }
        io.println($"flow {accumulate(b + 4)} {early(-1,b)} {early(b,b)} {early(2,b)} {product(3,b)}");
        if (b == 3) io.println($"overflow {unsigned_plain(u,inc)}");
        if (b == 2) io.println($"overflow {plain(a,b)}");
        break :finish null;
    };
    args.deinit(alloc);
    if (failed_with) |failure| return failure;
}
