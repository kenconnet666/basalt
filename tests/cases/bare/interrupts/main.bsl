// 外设中断（IRQ）：package.jsonc 的 "interrupts" 给出按编号排的名字，@interrupt(.TIMER0) 进向量表 IRQ2 那格；
// 往 NVIC 的 ISER0 / ISPR0 写 IRQ2 那一位（使能、挂起）由软件触发它，处理函数置个标志。没写处理的（UART0）指到 DefaultHandler
// #targets: thumbv6m-none, thumbv7m-none, thumbv7em-none
// #output: irq ok 1
import std.cortex_m;

var fired: u32 = 0;

@interrupt(.TIMER0)
fn timer0() void {
    const f: *volatile u32 = &fired;
    f.* += 1;
}

pub fn main() void {
    const iser0: *volatile u32 = #ptr_from_int(*volatile u32, 0xE000_E100); // NVIC_ISER0：使能
    const ispr0: *volatile u32 = #ptr_from_int(*volatile u32, 0xE000_E200); // NVIC_ISPR0：挂起（软件触发）
    iser0.* = 1 << 2;
    ispr0.* = 1 << 2;
    const f: *volatile u32 = &fired;
    var spins: u32 = 0;
    while (f.* == 0 and spins < 1_000_000) spins += 1;
    cortex_m.semihosting.println(if (f.* == 1) "irq ok 1" else "irq wrong");
}
