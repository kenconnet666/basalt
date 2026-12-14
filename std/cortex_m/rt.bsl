//*
Cortex-M 上代替 C 运行时的（syntax.md 第 19.3 节）：目标是 Cortex-M 时编译器总把这个文件读进来（selfhost/load.bsl 的 bare_runtime），
不用 import。有向量表、复位处理（开 FPU、拷 .data、清 .bss、调编译器生成的 bs_main，返回了经 semihosting 退出）、默认的异常处理，
生成的代码要调的 panic 和错误报告（经 semihosting 打到宿主的标准错误），LLVM 要调的 memcpy、memset 这几个。

链接脚本由编译器按 package.jsonc 的 "memory" 生成（selfhost/driver/bare.bsl，照 cortex-m-rt 的 link.x）：向量表的第 0 格（栈顶，RAM 的末尾）
在那里写，没写处理的异常都指到 DefaultHandler（PROVIDE），@interrupt(.SysTick) 的函数导出成 SysTick、代替它。
还没有的（plan.md 的“嵌入式”一行）：外设中断（IRQ）的那段向量表、64 位除法和软件浮点这些编译器要的内建（compiler-rt 的 builtins）。
*//

import builtin;
import std.core.c;
import .semihosting;

// ---------------------------------------------------------------- 向量表和复位（ARMv7-M 参考手册 B1.5.2、B1.5.3；同 cortex-m-rt）

extern var __sidata: u32; // .data 的初值在 FLASH 里的起点（链接脚本给的）
extern var __sdata: u32; // .data 在 RAM 里的起止
extern var __edata: u32;
extern var __sbss: u32; // .bss 的起止
extern var __ebss: u32;

extern fn bs_main() i32; // 编译器生成：调用户的 main，返回退出码（main 返回错误时先经 bs_report_error 打出来）

// 异常的处理（名字同 cortex-m-rt，@interrupt(.名字) 用的就是这些）：没写的链接脚本指到 DefaultHandler
extern fn NonMaskableInt() void;
extern fn HardFault() void;
extern fn MemoryManagement() void;
extern fn BusFault() void;
extern fn UsageFault() void;
extern fn SecureFault() void;
extern fn SVCall() void;
extern fn DebugMonitor() void;
extern fn PendSV() void;
extern fn SysTick() void;

// 向量表：第 0 格（栈顶）在链接脚本里，这里是复位和第 2～15 格的异常（空着的是保留的格）；函数的地址最低位是 1（Thumb），链接器给
@export("__RESET_VECTOR")
@section(".vector_table.reset_vector")
const reset_vector: *fn () void = reset;

@export("__EXCEPTIONS")
@section(".vector_table.exceptions")
const exceptions = [14]?*fn () void{
    NonMaskableInt, HardFault, MemoryManagement, BusFault, UsageFault, SecureFault, null, null, null,
    SVCall, DebugMonitor, null, PendSV, SysTick,
};

// 复位：栈指针硬件已经按向量表的第 0 格装好
@export("Reset")
fn reset() void {
    // 有 FPU 的（M4F、M33）：复位以后 CP10、CP11 是关着的，先开（CPACR 置满权限）再用浮点（同 cortex-m-rt）
    if (builtin.arch == "thumbv7em" or builtin.arch == "thumbv8m.main") {
        const cpacr = #ptr_from_int(*volatile u32, 0xE000_ED88);
        cpacr.* |= 0xF << 20;
        #asm("dsb", .{ .clobber = .{"memory"} });
        #asm("isb", .{ .clobber = .{"memory"} });
    }
    // .data 从 FLASH 拷到 RAM、.bss 清零（链接脚本按 4 字节对齐过）；经 volatile 写，免得这两段循环被认成 memcpy、memset 的调用
    const data = &__sdata as [*]volatile u32;
    const init = &__sidata as [*]const u32;
    for (0 .. (#int_from_ptr(&__edata) - #int_from_ptr(&__sdata)) / 4) |i| data[i] = init[i];
    const bss = &__sbss as [*]volatile u32;
    for (0 .. (#int_from_ptr(&__ebss) - #int_from_ptr(&__sbss)) / 4) |i| bss[i] = 0;
    semihosting.exit(bs_main());
}

// 没写处理的异常、中断：经 semihosting 报出来、退出（测试里看得见）；没接调试器的真机上停在这里
@export("DefaultHandler")
fn default_handler() void {
    semihosting.eprint("panic: unhandled exception (no '@interrupt' handler for it)\n");
    semihosting.exit(101);
}

// ---------------------------------------------------------------- 生成的代码要调的（同 runtime/basalt_rt.c 的这几个，消息的写法一样）

// 不用除法打十进制（ARMv6-M 没有除法指令，这时还没有 compiler-rt）
fn eprint_dec(n0: usize) void {
    const pows = [_]usize{ 1_000_000_000, 100_000_000, 10_000_000, 1_000_000, 100_000, 10_000, 1000, 100, 10, 1 };
    var buf: [10]u8 = undefined;
    var len: usize = 0;
    var n = n0;
    for (pows) |p| {
        var d: u8 = 0;
        while (n >= p) {
            n -= p;
            d += 1;
        }
        if (d != 0 or len != 0 or p == 1) {
            buf[len] = '0' + d;
            len += 1;
        }
    }
    semihosting.eprint(buf[0..len]);
}

// panic 的后半：位置、退出（同宿主上 panic 的退出码 101）
fn panic_at(file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("\n    at ");
    semihosting.eprint(c.span(file));
    semihosting.eprint(":");
    eprint_dec(#bit_cast(u32, line));
    semihosting.eprint("\n");
    semihosting.exit(101);
}

export fn bs_panic(msg: [*:0]const u8, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: ");
    semihosting.eprint(c.span(msg));
    panic_at(file, line);
}

export fn bs_panic_bytes(ptr: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: ");
    semihosting.eprint(ptr[0..len]);
    panic_at(file, line);
}

export fn bs_panic_unwrap(name: [*]const u8, len: usize, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: '.!' got error.");
    semihosting.eprint(name[0..len]);
    panic_at(file, line);
}

export fn bs_panic_index(i: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: index ");
    eprint_dec(i);
    semihosting.eprint(" is out of bounds for length ");
    eprint_dec(len);
    panic_at(file, line);
}

export fn bs_panic_slice(lo: usize, hi: usize, len: usize, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: slice [");
    eprint_dec(lo);
    semihosting.eprint("..");
    eprint_dec(hi);
    semihosting.eprint("] is out of bounds for length ");
    eprint_dec(len);
    panic_at(file, line);
}

export fn bs_panic_same_len(a: usize, b: usize, file: [*:0]const u8, line: i32) noreturn {
    semihosting.eprint("panic: the sequences of the loop have different lengths (");
    eprint_dec(a);
    semihosting.eprint(" and ");
    eprint_dec(b);
    semihosting.eprint(")");
    panic_at(file, line);
}

// main 返回了错误：打出错误名，退出码 1（错误返回追踪在裸机上先不记，见 bs_err_trace）
export fn bs_report_error(e: u16, names: ?[*]const [*:0]const u8) i32 {
    semihosting.eprint("error.");
    if (names) |ns| semihosting.eprint(c.span(ns[e])) else eprint_dec(e);
    semihosting.eprint("\n");
    return 1;
}

// debug 档每次交出错误时记一笔（宿主上是错误返回追踪的环形缓冲）；裸机上先不记
export fn bs_err_trace(begin: bool, file: [*:0]const u8, line: i32, func: [*:0]const u8) void {
    _ = begin;
    _ = file;
    _ = line;
    _ = func;
}

// ---------------------------------------------------------------- LLVM 要调的内存函数（结构体的拷贝、清零；ARM 的 EABI 先叫 __aeabi_* 这些）
// 函数名是 memcpy / memset / memmove 时 LLVM 不把里面的循环认成对它们自己的调用

export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    for (0..n) |i| dst[i] = src[i];
    return dst;
}

export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    if (#int_from_ptr(dst) <= #int_from_ptr(src)) {
        for (0..n) |i| dst[i] = src[i];
    } else {
        var i = n;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dst;
}

export fn memset(dst: [*]u8, byte: i32, n: usize) [*]u8 {
    const b = #trunc(u8, byte);
    for (0..n) |i| dst[i] = b;
    return dst;
}

export fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for (0..n) |i| {
        if (a[i] != b[i]) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// ARM 的运行时 ABI（RTABI 第 4.3.4 节）：memset 的参数次序不一样（dest, n, c），memclr 是清零
export fn __aeabi_memcpy(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memcpy4(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memcpy8(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memcpy(dst, src, n);
}

export fn __aeabi_memmove(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memmove4(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memmove8(dst: [*]u8, src: [*]const u8, n: usize) void {
    _ = memmove(dst, src, n);
}

export fn __aeabi_memset(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memset4(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memset8(dst: [*]u8, n: usize, byte: i32) void {
    _ = memset(dst, byte, n);
}

export fn __aeabi_memclr(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}

export fn __aeabi_memclr4(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}

export fn __aeabi_memclr8(dst: [*]u8, n: usize) void {
    _ = memset(dst, 0, n);
}
