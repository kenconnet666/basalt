// M4F：复位处理开了 FPU（CPACR），单精度的浮点直接用硬件；SysTick 定时中断（@interrupt(.SysTick)）跑三次以后 main 往下走
// #targets: thumbv7em-none
// #release
// #output: float ok
// #output: ticks ok
import std.cortex_m;

var ticks: u32 = 0;

@interrupt(.SysTick)
fn on_tick() void {
    const t: *volatile u32 = &ticks;
    t.* += 1;
}

const SysTick = struct { ctrl: u32, reload: u32, current: u32 }; // 0xE000_E010（ARMv7-M 参考手册 B3.3）

pub fn main() void {
    const x: f32 = #black_box(1.5 as f32);
    cortex_m.semihosting.println(if (x * 4.0 + 0.25 == 6.25) "float ok" else "float wrong");
    const st = #ptr_from_int(*volatile SysTick, 0xE000_E010);
    st.reload = 10_000;
    st.current = 0;
    st.ctrl = 0b111; // 开、中断、用处理器的时钟
    const t: *volatile u32 = &ticks;
    while (t.* < 3) cortex_m.wfi();
    st.ctrl = 0;
    cortex_m.semihosting.println("ticks ok");
}
