//*
反汇编：一条机器指令变成文字，用 LLVM 的（llvm-c 的 Disassembler.h）。调试器的 disas、编辑器里的反汇编视图经它。

    const how = disasm.open(a, |addr| => 这个地址叫什么) ?? …;    // LLVM 头一次用到才载；库里没有反汇编的是 null
    cli.disassembler = how;

x86 照 Intel 的写法（mov rax, qword ptr [rsp + 8]）：和手册、别的 Windows 工具一样，自己定的。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.diag.debugger;
import basalt.platform.target as platform;
import .emit;

const Context = struct {};
const Lookup = *fn (?*anyopaque, u64, *u64, u64, *?[*:0]const u8) ?[*:0]const u8;

// 一个反汇编的会话：问一个地址叫什么（call 0x… 后面写上函数名），答案放在 name 里到下一次问
const Session = struct {
    dc: *Context,
    step: *fn (*Context, [*]u8, u64, u64, [*]u8, usize) usize,
    names: *debugger.Debugger,
    name: [256]u8 = undefined,

    fn run(ctx: *anyopaque, bytes: []const u8, pc: u64, out: []u8) ?[2]usize {
        const self = ctx as *Session;
        const n = self.step(self.dc, #const_cast(bytes.ptr), bytes.len as u64, pc, out.ptr, out.len);
        if (n == 0) return null;
        var len: usize = 0;
        while (len < out.len and out[len] != 0) len += 1;
        // LLVM 写的开头有个制表符、助记符和操作数之间也是制表符
        var from: usize = 0;
        while (from < len and (out[from] == '\t' or out[from] == ' ')) from += 1;
        var to: usize = 0;
        for i in [from..len) {
            if (out[i] == '"') continue; // 名字里有空格的（main + 0x12）LLVM 加了引号
            out[to] = if (out[i] == '\t') ' ' else out[i];
            to += 1;
        }
        return .{ n, relative(self.names, out, to, pc + n as u64) };
    }

    // lea rcx, [rip + 343740]：后面写上算好的地址，是函数的写名字
    fn relative(d: *debugger.Debugger, out: []u8, len: usize, next: u64) usize {
        const s = out[0..len];
        const at = (s.index_of("[rip ") ?? return len) + "[rip ".len;
        const end = at + (s[at..].index_of_byte(']') ?? return len);
        const off = fmt.parse_int(u64, s[at + 1 .. end].trim(), 0) catch return len;
        const target = if (s[at] == '-') next -% off else next +% off;
        var arena = mem.Arena.init(mem.c_allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const name = debugger.machine.place_of(d, a, target);
        const note = fmt.alloc_print(a, $"  ; {if (name.len != 0) name else fmt.alloc_print(a, $"0x{target:x}")}");
        if (len + note.len > out.len) return len;
        mem.copy(out[len .. len + note.len], note);
        return len + note.len;
    }

    fn look(ctx: ?*anyopaque, value: u64, kind: *u64, _: u64, name: *?[*:0]const u8) ?[*:0]const u8 {
        name.* = null;
        const branch = kind.* == 1; // LLVMDisassembler_ReferenceType_In_Branch
        kind.* = 0;
        if (!branch) return null;
        const self = ctx.! as *Session;
        var arena = mem.Arena.init(mem.c_allocator());
        defer arena.deinit();
        const s = debugger.machine.place_of(self.names, arena.allocator(), value);
        if (s.len == 0 or s.len >= self.name.len) return null;
        mem.copy(self.name[0..s.len], s);
        self.name[s.len] = 0;
        return &self.name as [*:0]const u8;
    }
};

/// 给 d 用的（问地址叫什么也问它）；活到进程结束（一个进程里没几个调试会话）。载不了 LLVM、库里没有这几个函数是 null
pub fn open(a: mem.Allocator, d: *debugger.Debugger) ?debugger.machine.Disassembler {
    @allow(.deinit) // 库载了就一直留着
    const llvm = emit.Llvm.open(a) catch return null;
    const create = llvm.lib.symbol(
        *fn ([*:0]const u8, [*:0]const u8, ?*anyopaque, i32, ?*anyopaque, ?Lookup) ?*Context, "LLVMCreateDisasmCPU"
    ) ?? return null;
    const options = llvm.lib.symbol(*fn (*Context, u64) i32, "LLVMSetDisasmOptions") ?? return null;
    const step = llvm.lib.symbol(*fn (*Context, [*]u8, u64, u64, [*]u8, usize) usize, "LLVMDisasmInstruction")
        ?? return null;
    const s = mem.create(a, Session);
    s.* = .{ .dc = undefined, .step, .names = d };
    s.dc = create(platform.host.triple(), "", s, 0, null, Session.look) ?? {
        mem.destroy(a, s);
        return null;
    };
    _ = options(s.dc, if (builtin.arch == "x86_64") 2 | 4 else 2); // 立即数写十六进制；Intel 的写法
    return .{ .ctx = s, .run = Session.run };
}
