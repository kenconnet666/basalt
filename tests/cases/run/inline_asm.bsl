// #asm 进函数体（x86_64；别的架构走等价的 basalt 写法，输出一样）：指定寄存器、和输出同一个的输入（"0"）、"r" 挑的寄存器、
// 改了 rbx 的 cpuid（前后活着的值不能坏）、数字的局部标签和往后跳的名字标签、经指针写内存
// release 档内联到几处，起了名字的标号不重复定义
// #release
// #output: div 3 7
// #output: loop 15 true
// #output: cpuid true 42 43 44 45 46
// #output: store 77
// #output: flags 0 0
import std.io;
import builtin;

// (hi:lo) / d，hi < d（同 soft_int.small_divisor）
fn div128(hi: u64, lo: u64, d: u64) u64 {
    if (builtin.arch == "x86_64") {
        return #asm("movq {2}, %rdx\n\tdivq {3}", .{
            .out = .{ "={rax}", u64 },
            .in = .{ .{ "0", lo }, .{ "r", hi }, .{ "r", d } },
            .clobber = .{ "rdx", "cc" },
            .pure = true,
        });
    }
    return #trunc(u64, (((hi as u128) << 64) | (lo as u128)) / (d as u128));
}

// 1 + 2 + … + n：循环在汇编里（1: … jnz 1b），n 是 0 时跳到后面的名字标签。
// 先把 n 拷进 rcx（输入不能改）再清 rax：输入的寄存器可能就是 rax（输出不是 early clobber，LLVM 会这样挑）
fn sum_to(n: u64) u64 {
    if (builtin.arch == "x86_64") {
        return #asm(
            \\movq {1}, %rcx
            \\xorl %eax, %eax
            \\testq %rcx, %rcx
            \\jz done
            \\1:
            \\addq %rcx, %rax
            \\decq %rcx
            \\jnz 1b
            \\done:
        , .{ .out = .{ "={rax}", u64 }, .in = .{.{ "r", n }}, .clobber = .{ "rcx", "cc" } });
    }
    var s: u64 = 0;
    for i in [1 .. n + 1) { s += i; }
    return s;
}

// cpuid 第 0 页：厂商名的 12 个字节（ebx、edx、ecx）写进 out
fn vendor(out: *[3]u32) void {
    if (builtin.arch == "x86_64") {
        #asm(
            \\xorl %eax, %eax
            \\xorl %ecx, %ecx
            \\cpuid
            \\movl %ebx, ({0})
            \\movl %edx, 4({0})
            \\movl %ecx, 8({0})
        , .{ .in = .{.{ "r", out }}, .clobber = .{ "eax", "ebx", "ecx", "edx", "memory" } });
        return;
    }
    out.* = .{ 1, 2, 3 };
}

fn put(p: *u64, v: u64) void {
    if (builtin.arch == "x86_64") {
        #asm("movq {1}, ({0})", .{ .in = .{ .{ "r", p }, .{ "r", v } }, .clobber = .{"memory"} });
        return;
    }
    p.* = v;
}

// 移位量过没过 64 那个标志，隔着一段改标志的汇编还要用：汇编总当改了标志（以前只写 "cc" 不管用，用到的是汇编留下的）
@inline(.never)
fn shifted(n: u128, s: u7) u128 {
    const high = #trunc(u64, (n << s) >> 64);
    const q = if (builtin.arch == "x86_64") #asm("movq {1}, %rax\n\torq $1, %rcx", .{ // 或完一定不是 0：ZF 清掉
        .out = .{ "={rax}", u64 }, .in = .{.{ "r", high }}, .clobber = .{ "rcx", "cc" }, .pure = true
    }) else high;
    return (q as u128 << s) >> 3;
}

fn shifts_wrong() u32 {
    var bad: u32 = 0;
    for i in [0 as u32..128) {
        const s = i as u7;
        const n: u128 = 0x1234_5678_9abc_def1_0fed_cba9_8765_4321;
        const high = #trunc(u64, (n << s) >> 64);
        var want: u128 = high;
        for _ in [0..s) { want = want *% 2; }
        if (shifted(n, s) != want >> 3) bad += 1;
    }
    return bad;
}

pub fn main() void {
    io.println($"div {div128(1, 5, 0x5555555555555556)} {div128(0, 21, 3)}");
    io.println($"loop {sum_to(5)} {sum_to(0) == 0}");
    // 跨 cpuid 活着的几个值（寄存器分配可能放在 rbx）：前后一样
    var a: u64 = 42;
    var b: u64 = a + 1;
    var c: u64 = b + 1;
    var d: u64 = c + 1;
    var e: u64 = d + 1;
    var v1: [3]u32 = undefined;
    var v2: [3]u32 = undefined;
    vendor(&v1);
    vendor(&v2);
    io.println($"cpuid {v1[0] == v2[0] and v1[1] == v2[1] and v1[2] == v2[2]} {a} {b} {c} {d} {e}");
    var x: u64 = 0;
    put(&x, 77);
    io.println($"store {x}");
    a += 0;
    b += 0;
    c += 0;
    d += 0;
    e += 0;
    io.println($"flags {shifts_wrong()} {shifts_wrong()}");
}
