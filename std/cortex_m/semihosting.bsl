//*
ARM 的 semihosting（ARM 的“Semihosting for AArch32 and AArch64”；同 Rust 的 cortex-m-semihosting）：调试器或者 qemu
（-semihosting-config enable=on）接管 `bkpt 0xAB`，替程序读写宿主的终端、退出并给出退出码。测试经它报结果（syntax.md 第 19.3 节）。
没接调试器的真机上 bkpt 会进 HardFault：只在调试、测试时用。
*//

const sys_open: u32 = 0x01;
const sys_write: u32 = 0x05;
const sys_exit_extended: u32 = 0x20; // 带退出码的退出（semihosting 2.0；qemu、OpenOCD 都认）

// 一次调用：r0 是操作号、r1 是参数（多半是参数块的地址），结果在 r0；参数块在内存里，所以要 "memory"
@inline(.always)
pub fn call(op: u32, arg: usize) usize {
    return #asm("bkpt #0xab", .{
        .out = .{ "={r0}", usize },
        .in = .{ .{ "{r0}", op }, .{ "{r1}", arg } },
        .clobber = .{"memory"}
    });
}

var stdout_handle: usize = 0; // ":tt" 打开以后的句柄（0 是还没打开：句柄从 1 起）
var stderr_handle: usize = 0;

// 宿主的终端：":tt" 按 "w" 打开是标准输出、按 "a" 打开是标准错误（规范的 SYS_OPEN）；第一次用时打开
fn handle(err: bool) usize {
    const h = if (err) &stderr_handle else &stdout_handle;
    if (h.* == 0) {
        const name = ":tt";
        var block = [3]usize{ #int_from_ptr(name.ptr), if (err) 8 else 4, name.len }; // 模式 4 是 "w"、8 是 "a"
        h.* = call(sys_open, #int_from_ptr(&block)) + 1; // 存成 句柄 + 1，0 留给“还没打开”
    }
    return h.* - 1;
}

fn write(err: bool, s: []const u8) void {
    var block = [3]usize{ handle(err), #int_from_ptr(s.ptr), s.len };
    _ = call(sys_write, #int_from_ptr(&block));
}

// 写到宿主的标准输出
pub fn print(s: []const u8) void {
    write(false, s);
}

pub fn println(s: []const u8) void {
    write(false, s);
    write(false, "\n");
}

// 写到宿主的标准错误
pub fn eprint(s: []const u8) void {
    write(true, s);
}

// 退出，退出码交给宿主（qemu 的进程退出码就是它）；没接调试器时停在这里
pub fn exit(code: i32) noreturn {
    var block = [2]usize{ 0x20026, #bit_cast(u32, code) }; // ADP_Stopped_ApplicationExit、退出码
    _ = call(sys_exit_extended, #int_from_ptr(&block));
    while (true) #asm("wfi", .{});
}
