//*
裸机的链接（syntax.md 第 19.3 节）：按根包 package.jsonc 的 "memory" 生成链接脚本、给 clang 驱动的 lld 的开关。
链接脚本照 Rust 的 cortex-m-rt 的 link.x：向量表在 FLASH 的开头（第 0 格是栈顶 = RAM 的末尾，后面是 std.cortex_m 的 rt.bsl 放进
.vector_table.* 的复位和异常），代码、常量在 FLASH，.data 在 RAM、初值在 FLASH（复位时拷），.bss 在 RAM；
没有处理的异常 PROVIDE 成 DefaultHandler（@interrupt(.名字) 的函数导出成那个名字、代替它）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..load.{MemRegion};
import ..platform;

pub fn linker_script(al: mem.Allocator, t: platform.Target, memory: []const MemRegion, interrupts: []const []const u8) []const u8 {
    var s: List(u8) = .{};
    s.append_slice(al, fmt.alloc_print(al, $"/* 生成的：basalt 按 package.jsonc 的 \"memory\" 给 {t.name()} 写的（selfhost/driver/bare.bsl） */\nMEMORY\n{{\n").!).!;
    for (memory) |r| s.append_slice(al, fmt.alloc_print(al, $"  {r.name} : ORIGIN = 0x{r.origin:08x}, LENGTH = {r.length}\n").!).!;
    s.append_slice(al,
        \\}
        \\
        \\ENTRY(Reset);
        \\EXTERN(__RESET_VECTOR);
        \\EXTERN(__EXCEPTIONS);
        \\
    ).!;
    for (platform.cortex_m_exceptions) |e| s.append_slice(al, fmt.alloc_print(al, $"PROVIDE({e} = DefaultHandler);\n").!).!;
    // 芯片的外设中断（根包的 "interrupts"）：没写处理的指到 DefaultHandler；__INTERRUPTS 是编译器生成的那段向量表
    if (interrupts.len != 0) s.append_slice(al, "EXTERN(__INTERRUPTS);\n").!;
    for (interrupts) |n| {
        if (n.len != 0) s.append_slice(al, fmt.alloc_print(al, $"PROVIDE({n} = DefaultHandler);\n").!).!;
    }
    s.append_slice(al,
        \\PROVIDE(_stack_start = ORIGIN(RAM) + LENGTH(RAM));
        \\
        \\SECTIONS
        \\{
        \\  .vector_table ORIGIN(FLASH) :
        \\  {
        \\    LONG(_stack_start);
        \\    KEEP(*(.vector_table.reset_vector));
        \\    KEEP(*(.vector_table.exceptions));
        \\    KEEP(*(.vector_table.interrupts));
        \\  } > FLASH
        \\
        \\  .text : { *(.text .text.*); } > FLASH
        \\  .rodata : ALIGN(4) { *(.rodata .rodata.*); . = ALIGN(4); } > FLASH
        \\
        \\  .data : ALIGN(4)
        \\  {
        \\    __sdata = .;
        \\    *(.data .data.*);
        \\    . = ALIGN(4);
        \\    __edata = .;
        \\  } > RAM AT > FLASH
        \\  __sidata = LOADADDR(.data);
        \\
        \\  .bss (NOLOAD) : ALIGN(4)
        \\  {
        \\    __sbss = .;
        \\    *(.bss .bss.*);
        \\    *(COMMON);
        \\    . = ALIGN(4);
        \\    __ebss = .;
        \\  } > RAM
        \\
        \\  /DISCARD/ : { *(.ARM.exidx .ARM.exidx.* .ARM.extab.*); }
        \\}
        \\
    ).!;
    return s.to_owned_slice(al).!;
}

// 链接的开关（clang 驱动 lld）：不要 C 库、启动文件，按生成的链接脚本链，丢掉没人用的段
pub fn link_flags(al: mem.Allocator, script: []const u8, cpu_flag: []const u8, out: *List([]const u8)) void {
    out.append_slice(al, &.{ fmt.alloc_print(al, $"-Wl,-T,{script}").!, "-Wl,--gc-sections" }).!;
    if (cpu_flag.len != 0) out.push(al, cpu_flag).!; // ThinLTO 在 lld 里建的目标机器跟着它（-mcpu=cortex-m4）
}

import std.core.testing;

test "裸机的链接脚本：内存、向量表、没有处理的异常指到 DefaultHandler" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const failed_with: ?anyerror = finish: {
        const al = arena.allocator();
        const t = platform.parse("thumbv7em-none").?;
        const ld = linker_script(al, t, &.{ .{ .name = "FLASH", .origin = 0, .length = 262144 }, .{ .name = "RAM", .origin = 0x2000_0000, .length = 65536 } }, &.{ "UART0", "", "TIMER0" });
        #expect(ld.index_of("EXTERN(__INTERRUPTS);") != null and ld.index_of("PROVIDE(TIMER0 = DefaultHandler);") != null and ld.index_of("PROVIDE( = ") == null) catch |err| break :finish err;
        #expect(ld.index_of("  RAM : ORIGIN = 0x20000000, LENGTH = 65536\n") != null) catch |err| break :finish err;
        #expect(ld.index_of("PROVIDE(SysTick = DefaultHandler);") != null) catch |err| break :finish err;
        #expect(ld.index_of("KEEP(*(.vector_table.exceptions));") != null and ld.index_of("> RAM AT > FLASH") != null) catch |err| break :finish err;
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}
