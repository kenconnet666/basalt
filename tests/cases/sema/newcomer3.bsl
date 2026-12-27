// 照着猜写的小程序里撞上的（第三批，2026-12-26）
import std.io;
import std.core.mem;
import std.io.process;
import std.thread;
import std.core.random;
import std.core.regex;
import std.core.collections.{HashMap};

const Row = struct { name: []const u8, pay: f64 };

const Flag = enum(u8) { read = 1, write = 2 };
const Head = struct { magic: [4]u8 };

fn step(s: Flag, on: bool) u8 {
    return switch (s, on) { // #error(P001): several values are matched together as a tuple: 'switch (.{ a, b })
        else => 0,
    };
}

pub fn main() void {
    const a = mem.c_allocator();
    var n: i32 = 0;
    for dy in [-1..1] { for dx in (-1..2) { n += dy * dx; } } // 有负的区间是 i32
    io.println(); // #error(S010): 'println' takes 1 argument, got 0: its parameters are (s); with nothing to say it's 'println("")'
    const name: []const u8 = "x";
    const pay: f64 = 1;
    _ = Row{ name, pay }; // #error(S002): 'Row' is initialized by field name: '.{ .name, .pay }'
    var g: [2][3]bool = .{}; // #error(S002): [2][3]bool needs 2 elements, got 0 (all zeros are written '#zero', the same value everywhere '#splat(x)')
    _ = &g;
    for p in .{ .{ 1, 0 as i32 } } { _ = p; } // #error(S006): give the tuple element a type: write '1 as i32', or put a type in front of the whole list ('[_]T{ … }')
    const x = a.create(Row); // #error(S012): Allocator has no method 'create': 'mem.create' is a function, not a method: write 'mem.create(x, …)' with the value as its first argument
    a.destroy(x); // #error(S012): Allocator has no method 'destroy': 'mem.destroy' is a function
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    try m.put(a, 1, 2); // #error(S002): 'try' needs an error union, found void: this can't fail, drop the 'try'
    const count: u32 = 3;
    _ = pay / count; // #error(S002): the two sides have different types: f64 and u32 (convert the integer: 'count as f64')
    _ = (count + 1) * pay; // #error(S002): (convert the integer: '(count + 1) as f64')
    _ = io.read_file(a, "x"); // #error(S010): its parameters are (io, a, path); 'io' says how it waits: pass 'io.blocking()' first
    _ = process.env("PATH"); // #error(S012): an environment variable is 'process.env_var(a, "PATH")'
    io.delete_file("x"); // #error(S012): module 'io' has no 'delete_file': it's a method of Io: 'io.blocking().delete(…)'
    _ = random.init(1); // #error(S012): 'random.Random.init(seed)' makes one
    var re = regex.compile(a, "x") catch return;
    defer re.deinit();
    _ = re.match("x"); // #error(S012): Regex has no method 'match'; did you mean 'find'?
    const fs = [_]f32{ 1, 2, 3, 4 };
    const v: #Vector(4, f32) = fs[0..4].*; // #error(S002): (a vector is read from a slice with '#load(#Vector(4, f32), xs[i..])')
    _ = v;
    thread.sleep(10); // #error(S002): expected Duration, found integer literal (make one with '.from_ms(…)', '.from_ns(…)', '.from_secs(…)')
    var out = process.run(io.blocking(), a, &.{ "git", "--version" }) catch return; // #error(S002): expected Command, found '&.{ … }': a struct's fields are given by name, '.{ .argv = … }'
    defer out.deinit(a);
    const hit = re.find("x") ?? return;
    _ = hit[1]; // #error(S002): can't index Match (only arrays
    const bytes: []const u8 = "BSLT....";
    _ = Head{ .magic = bytes[0..4] }; // #error(S002): expected [4]u8, found []const u8 (a slice whose length is known is copied into an array with '.*': 'xs[0..4].*')
    const ok = Head{ .magic = bytes[0..4].* };
    io.println($"{ok.magic}"); // #error(S002): can't format [4]u8 in a string: as text it's a slice of it, 'x[0..]'
    _ = Flag.read | Flag.write; // #error(S002): '|' needs integers, found Flag: an enum whose members combine is declared with '@flags' in front
    _ = mem.read_int(u16, bytes, .little); // #error(S012): 'mem.int_at(u16, bytes, offset, .little)'
    io.println($"{n}");
}
