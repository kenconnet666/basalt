// #release
// #not: wasm32（wasm 不能切栈（有栈协程））
// #output: grow 1 ok
// #output: grow 2 ok
// 有栈协程用到栈的深处：Windows 上按需提交，一开始只提交最上面几页，内核往下挪保护页（大的局部数组经 __chkstk 一页页碰到它）；
// 还回来的栈再给下一个协程时，TEB 的 StackLimit 照它上次提交到的地方，照样能接着长（std.sys.pages）
import std.core.co;
import std.io;

@inline(.never)
fn touch(p: *[1024]u8, n: u32) void {
    p[n % 1024] = #trunc(u8, n);
}

// 每层 1 KB 多：150 层大约 160 KB
@inline(.never)
fn deep(n: u32) u64 {
    var pad: [1024]u8 = undefined;
    touch(&pad, n);
    if (n == 0) return pad[0];
    return deep(n - 1) + pad[n % 1024];
}

// 64 KB 的局部数组：进函数时 __chkstk 一页页往下碰
@inline(.never)
fn big() u64 {
    var buf: [64 * 1024]u8 = undefined;
    buf[0] = 1;
    buf[buf.len - 1] = 2;
    touch(#ptr_from_int(*[1024]u8, #int_from_ptr(&buf[1024])), 7);
    return buf[0] + buf[buf.len - 1];
}

fn work(n: u32, out: *u64) void {
    out.* = deep(n) + big();
}

pub fn main() void {
    var want: u64 = 3;
    for n in [1..151) { want += n % 256; }
    for round in [1..3) {
        var r: u64 = 0;
        var c = co.spawn(.{ .stack_size = 256 * 1024 }, work, .{ 150 as u32, &r }) catch unreachable;
        c.resume();
        if (!c.is_done() or r != want) unreachable;
        c.deinit();
        io.println($"grow {round} ok");
    }
}
