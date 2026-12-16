// 有栈协程在 AddressSanitizer 下（--sanitize=address）：切栈时告诉 ASan（__sanitizer_start_switch_fiber / finish_switch_fiber），
// 协程的栈上用局部变量、递归、来回让出都不误报；协程里真的越界照样报出来、指到 .bsl 的行
// #sanitize: address
// #exit: 1
// #output: depth 30 sum 465 rounds 31
// #output: AddressSanitizer: stack-buffer-overflow
// #output: asan_co.bsl:32
import std.io;
import std.core.co;

// 每层一块栈上的数组，往下递归、回来的路上每层让出一次
fn deep(n: u32) u32 {
    var buf: [64]u8 = undefined;
    buf[n % 64] = n as u8;
    if (n == 0) return 0;
    const r = n + deep(n - 1);
    co.yield_now() catch {};
    return r + (buf[n % 64] as u32) - n;
}

fn run_deep(out: *u32) co.Error!void {
    out.* = deep(30);
}

// 协程的栈上越界写一个字节（[*]T 不查边界）：ASan 查到
fn overflow() co.Error!void {
    var buf: [16]u8 = undefined;
    const p: [*]u8 = &buf;
    var i: usize = 16;
    _ = &i;
    co.yield_now() catch {};
    p[i] = 1;
}

pub fn main() anyerror!void {
    var sum: u32 = 0;
    var c = co.spawn(.{}, run_deep, .{&sum}) catch |err| return err;
    var rounds: u32 = 0;
    while (!c.is_done()) {
        c.resume();
        rounds += 1;
    }
    io.println($"depth 30 sum {sum} rounds {rounds}");
    var bad = co.spawn(.{}, overflow, .{}) catch |err| { c.deinit(); return err; };
    bad.resume();
    bad.resume();
    bad.deinit();
    c.deinit();
}
