//*
调试器看机器那一层：寄存器、内存、反汇编。发布版里变量多半看不全，要看的往往是这些。

    for r in registers(d, out, &frame) { … }        // 这一层的寄存器（外层的只有调用前后不变的那几个）
    const bytes = memory(d, out, addr, 64);         // 读到哪算哪；断点写进去的那个字节换回原来的
    io.print(dump(out, addr, bytes));               // 16 个一行，右边是字符
    const code = disassemble(d, out, &dis, addr, 20);

std 里不带反汇编器：一条指令变成文字由 Disassembler 来做，编译器把 LLVM 的接上（selfhost/llvm/disasm.bsl）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import ..debugger.{Debugger, LocalValue, StackFrame};
import ..sym.frame.{Frame};

pub const Register = struct {
    name: []const u8,
    value: u64,
    note: []const u8 = "", // 指着哪个函数里；标志寄存器是哪几个标志置着
};

/// 这一层知道的寄存器。编号照平台：Windows 是 CONTEXT 里的先后，Linux 是 DWARF 的
pub fn registers(d: *Debugger, out: mem.Allocator, frame: *const StackFrame) []Register {
    @allow(.deinit) // 从 out 分配，归调的人
    var xs: RawList(Register) = .{};
    const names: []const []const u8 = if (builtin.arch != "x86_64") &.{}
        else if (builtin.os == .windows) &.{
            "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"
        }
        else &.{
            "rax", "rdx", "rcx", "rbx", "rsi", "rdi", "rbp", "rsp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"
        };
    for name, i in names, [0..) {
        if (frame.known >> i as u4 & 1 == 0) continue;
        xs.push(out, .{ .name, .value = frame.regs[i], .note = place_of(d, out, frame.regs[i]) });
    }
    if (names.len == 0) { // 别的架构只有这三个是跨平台知道的
        xs.push(out, .{ .name = "sp", .value = frame.rsp });
        xs.push(out, .{ .name = "fp", .value = frame.rbp });
    }
    xs.push(out, .{
        .name = if (names.len == 0) "pc" else "rip", .value = frame.pc, .note = place_of(d, out, frame.pc)
    });
    const now = d.pc() catch return xs.items;
    if (now != frame.pc) return xs.items;
    const flags = d.reg(.eflags) catch return xs.items;
    xs.push(out, .{
        .name = if (names.len == 0) "cpsr" else "eflags", .value = flags,
        .note = if (names.len == 0) "" else flag_names(out, flags)
    });
    return xs.items;
}

fn flag_names(out: mem.Allocator, flags: u64) []const u8 {
    const Flag = struct { bit: u6, name: []const u8 };
    const all = [_]Flag{
        .{ .bit = 0, .name = "CF" },
        .{ .bit = 2, .name = "PF" },
        .{ .bit = 4, .name = "AF" },
        .{ .bit = 6, .name = "ZF" },
        .{ .bit = 7, .name = "SF" }, .{ .bit = 8, .name = "TF" }, .{ .bit = 9, .name = "IF" },
        .{ .bit = 10, .name = "DF" }, .{ .bit = 11, .name = "OF" }
    };
    @allow(.deinit)
    var s: RawList(u8) = .{};
    for f in all {
        if (flags >> f.bit & 1 == 0) continue;
        if (s.items.len != 0) s.push(out, ' ');
        s.append_slice(out, f.name);
    }
    return s.items;
}

/// 地址在哪个函数里：main + 0x12；不在函数里是 ""
pub fn place_of(d: *Debugger, out: mem.Allocator, addr: u64) []const u8 {
    const range = function_range(d, addr) ?? return "";
    var frames: RawList(Frame) = .{};
    defer frames.deinit(out);
    d.frames_of(out, range[0], &frames);
    const name = if (frames.items.len == 0) "" else frames.items[^1].func; // 最外面的：开头就可能是贴进来的
    if (name.len == 0) return "";
    return if (addr == range[0]) name else fmt.alloc_print(out, $"{name} + 0x{addr - range[0]:x}");
}

/// addr 所在的函数从哪到哪（展开信息里写着的：没有调试信息的 DLL 也有）；不知道是 null
pub fn function_range(d: *Debugger, addr: u64) ?[2]u64 {
    return os_function_range(d, addr);
}

/// 从 addr 起读 n 个字节：读到哪算哪（后面的页没映射就短了）。断点写进去的指令换回原来的字节，看到的是程序自己的
pub fn memory(d: *Debugger, out: mem.Allocator, addr: u64, n: usize) []u8 {
    const buf = mem.alloc(out, u8, n);
    var got: usize = 0;
    while (got < n) {
        const at = #checked_add(addr, got as u64) ?? break;
        const page: usize = 4096 - (at & 4095) as usize;
        const want = #min(page, n - got);
        if (!os_mem_read(d, at, buf[got .. got + want])) break;
        got += want;
    }
    for b in d.bps.items {
        if (b.inserted and b.addr >= addr and b.addr - addr < got as u64) buf[(b.addr - addr) as usize] = b.saved;
    }
    return buf[0..got];
}

/// 往程序的内存里写。写着断点的那个字节记进原来的里面，断点还在
pub fn write(d: *Debugger, addr: u64, bytes: []const u8) !void {
    try os_poke(d, addr, bytes);
    for *b in d.bps.items {
        if (!b.inserted or b.addr < addr or b.addr - addr >= bytes.len as u64) continue;
        b.saved = bytes[(b.addr - addr) as usize];
        try os_poke(d, b.addr, &.{0xcc});
    }
}

/// 十六进制列出来：一行 16 个，右边是能印的字符（同 xxd、gdb 的 x/xb）
pub fn dump(out: mem.Allocator, addr: u64, bytes: []const u8) []const u8 {
    @allow(.deinit)
    var s: RawList(u8) = .{};
    var at: usize = 0;
    while (at < bytes.len) : (at += 16) {
        const line = bytes[at..#min(at + 16, bytes.len)];
        s.append_slice(out, fmt.alloc_print(out, $"0x{addr + at as u64:012x} "));
        for i in [0..16) {
            if (i == 8) s.push(out, ' ');
            s.append_slice(out, if (i < line.len) fmt.alloc_print(out, $" {line[i]:02x}") else "   ");
        }
        s.append_slice(out, "  |");
        for c in line { s.push(out, if (c >= ' ' and c < 0x7f) c else '.'); }
        s.append_slice(out, "|\n");
    }
    return s.items;
}

/// 把一条机器指令变成文字的人（编译器接上 LLVM 的）
pub const Disassembler = struct {
    ctx: *anyopaque,
    // bytes 开头那一条（它在 pc）写进 text：几个字节、写了多长；不是一条指令是 null
    run: *fn (*anyopaque, []const u8, u64, []u8) ?[2]usize
};

pub const Instruction = struct {
    addr: u64,
    bytes: []const u8,
    text: []const u8, // 认不出的是 .byte 0x..
    func: []const u8 = "", // 在哪个函数里（内联进来的写最里面那个），离它开头多远
    offset: u64 = 0,
    file: []const u8 = "", // 哪一行源码；没有行号的是空的、0
    line: u32 = 0,
};

/// 从 start 起 count 条
pub fn disassemble(
    d: *Debugger, out: mem.Allocator, how: *const Disassembler, start: u64, count: usize
) []Instruction {
    const longest = 16;
    @allow(.deinit)
    var xs: RawList(Instruction) = .{};
    const code = memory(d, out, start, count * longest);
    var at: usize = 0;
    while (xs.items.len < count and at < code.len) {
        const addr = start + at as u64;
        var text: [256]u8 = undefined;
        const got = how.run(how.ctx, code[at..#min(at + longest, code.len)], addr, &text);
        const len = if (got) |g| g[0] else 1;
        var x = Instruction{
            .addr, .bytes = code[at..#min(at + len, code.len)],
            .text = if (got) |g| mem.dupe(out, u8, text[0..g[1]]) else fmt.alloc_print(out, $".byte 0x{code[at]:02x}")
        };
        if (d.locate(out, addr)) |f| {
            x.func = f.func;
            x.file = f.file;
            x.line = f.line;
        }
        if (function_range(d, addr)) |r| x.offset = addr - r[0];
        xs.push(out, x);
        at += len;
    }
    return xs.items;
}

/// addr 所在的函数从头到尾；太长的（most 条以外）只给前面的。不知道函数从哪起的从 addr 起
pub fn disassemble_function(
    d: *Debugger, out: mem.Allocator, how: *const Disassembler, addr: u64, most: usize
) []Instruction {
    const r = function_range(d, addr) ?? return disassemble(d, out, how, addr, #min(most, 32));
    const xs = disassemble(d, out, how, r[0], #min(most, (r[1] - r[0]) as usize));
    var n: usize = 0;
    while (n < xs.len and xs[n].addr < r[1]) n += 1;
    return xs[0..n];
}

/// 看内存时写的“哪里”：addr 起 len 个字节（不知道多长是 null）
pub const Area = struct { addr: u64, len: ?u64 = null };

/// 0x1234、寄存器（rsp、rsp + 16）、变量和式子：切片是它的元素，指针是它指着的，别的是它自己放在哪。
/// 认不出、没有地址的（在寄存器里）是 null
pub fn area(
    d: *Debugger, out: mem.Allocator, frame: *const StackFrame, vars: []const LocalValue, text: []const u8
) ?Area {
    const s = text.trim();
    if (s.starts_with("0x")) return .{ .addr = fmt.parse_int(u64, s[2..], 16) catch return null };
    const op = s.index_of("+") ?? s.index_of("-");
    const word = (if (op) |at| s[0..at] else s).trim();
    for r in registers(d, out, frame) {
        if (r.name != word) continue;
        const off = if (op) |at| fmt.parse_int(u64, s[at + 1 ..].trim(), 10) catch return null else 0;
        return .{ .addr = if (op != null and s[op] == '-') r.value -% off else r.value +% off };
    }
    const v = d.evaluate(out, vars, s) catch return null;
    if (is_slice(v.type_name)) {
        const ptr = d.evaluate(out, vars, fmt.alloc_print(out, $"{s}.ptr")) catch return null;
        const len = d.evaluate(out, vars, fmt.alloc_print(out, $"{s}.len")) catch return null;
        const size = if (d.evaluate(out, vars, fmt.alloc_print(out, $"{s}[0]"))) |x| (x.ref.size as u64)
            else |_| 1;
        return .{ .addr = #bit_cast(u64, ptr.number ?? return null), .len = #bit_cast(u64, len.number ?? 0) *% size };
    }
    if (v.type_name.starts_with("*") or v.type_name.starts_with("?*") or v.type_name.starts_with("[*"))
        return .{ .addr = #bit_cast(u64, v.number ?? return null) };
    if (v.in_register or v.lost) return null;
    return .{ .addr = v.address, .len = v.ref.size as u64 };
}

fn is_slice(type_name: []const u8) bool {
    return type_name.starts_with("[]") or type_name.starts_with("[:");
}

/// 这个值在内存里从哪看：指针是它指着的，切片是头一个元素，别的是它自己；在寄存器里、优化掉的是 null
pub fn memory_of(d: *Debugger, v: *const LocalValue) ?u64 {
    if (v.lost) return null;
    if (is_slice(v.type_name) and !v.in_register) { // 开头 8 个字节是指针
        var buf: [8]u8 = undefined;
        return if (os_mem_read(d, v.address, &buf)) mem.read(u64, &buf, .little) else null;
    }
    if (v.ref.pointee != 0) return v.ref.pointee;
    return if (v.in_register or v.address == 0) null else v.address;
}

import std.core.testing;

test "内存列成十六进制：一行 16 个，最后一行短了照样对齐，不能印的是点；标志寄存器写成名字" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const text = dump(a, 0x1000, "hello, basalt\x00\x01\x02!?");
    try #expect(text == "0x000000001000  68 65 6c 6c 6f 2c 20 62  61 73 61 6c 74 00 01 02  |hello, basalt...|\n" ++
        "0x000000001010  21 3f                                             |!?|\n");
    try #expect(flag_names(a, 0x246) == "PF ZF IF" and flag_names(a, 0) == "");
}
