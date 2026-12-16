//*
Cortex-M 的裸机（syntax.md 第 19.3 节，用户 2026-12-14 定的写法）：--target=thumbv6m / thumbv7m / thumbv7em / thumbv8m.main-none。
编译器总把这个包的 rt.bsl 读进来，它代替 C 的运行时：向量表、复位处理（拷 .data、清 .bss、调 main）、默认的异常处理、
panic 和错误的报告（经 semihosting）、LLVM 要调的 memcpy 这几个。内存的布局写在 package.jsonc 的 "memory"，链接脚本由编译器生成。
这里是写程序时用的：几条常用的指令、semihosting 的输出和退出。

    import std.cortex_m;

    const Gpio = struct { data: u32, dir: u32 };                 // 布局同 C
    const led: *volatile Gpio = #ptr_from_int(*volatile Gpio, 0x4002_5000);

    pub fn main() void {
        led.dir = 1;
        while (true) {
            led.data ^= 1;
            cortex_m.wfi();
        }
    }

    @interrupt(.SysTick)                                         // 进向量表的 SysTick 那一格
    fn tick() void { … }
*//

pub import .semihosting;

// 等中断（WFI）：睡到下一个中断来
@inline(.always)
pub fn wfi() void {
    #asm("wfi", .{});
}

// 等事件（WFE）
@inline(.always)
pub fn wfe() void {
    #asm("wfe", .{});
}

// 发事件（SEV）：叫醒在 WFE 上睡的核
@inline(.always)
pub fn sev() void {
    #asm("sev", .{});
}

// 空指令（NOP）
@inline(.always)
pub fn nop() void {
    #asm("nop", .{});
}

// 断点（BKPT）：接着调试器时停下来
@inline(.always)
pub fn breakpoint() void {
    #asm("bkpt #0", .{});
}

// 关中断（CPSID i）：PRIMASK 置 1，只有 NMI 和 HardFault 还进得来；也是编译器的屏障（读写不挪过它）
@inline(.always)
pub fn disable_interrupts() void {
    #asm("cpsid i", .{ .clobber = .{"memory"} });
}

// 开中断（CPSIE i）
@inline(.always)
pub fn enable_interrupts() void {
    #asm("cpsie i", .{ .clobber = .{"memory"} });
}

// 中断现在开着吗（PRIMASK 是 0）
@inline(.always)
pub fn interrupts_enabled() bool {
    const primask = #asm("mrs {0}, primask", .{ .out = .{ "=r", u32 }, .clobber = .{"memory"} });
    return primask & 1 == 0;
}

// 关着中断跑 body（照原来的状态恢复：在中断里、或者本来就关着时调也对）
pub fn critical(body: Fn() void) void {
    const was = interrupts_enabled();
    disable_interrupts();
    body();
    if (was) enable_interrupts();
}

// 数据同步屏障（DSB）：之前的读写都做完
@inline(.always)
pub fn dsb() void {
    #asm("dsb", .{ .clobber = .{"memory"} });
}

// 指令同步屏障（ISB）：改了系统控制寄存器以后，后面的指令按新的设置取
@inline(.always)
pub fn isb() void {
    #asm("isb", .{ .clobber = .{"memory"} });
}
