// 调试器的系统部分：Linux、macOS 上还没做（要 ptrace / Mach 的调试接口）

import std.core.mem;
import .sym.frame.{Frame};
import .sym.unwind;

pub fn os_read_file(a: mem.Allocator, path: []const u8) ?[]u8 {
    _ = a;
    _ = path;
    return null;
}

pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8) DebugError!void {
    _ = d;
    _ = exe;
    _ = args;
    return error.unsupported;
}

pub fn os_close(d: *Debugger) void {
    _ = d;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) DebugError!void {
    _ = d;
    _ = bp;
    return error.unsupported;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    _ = d;
    _ = bp;
}

pub fn os_resume(d: *Debugger, single: bool) DebugError!Event {
    _ = d;
    _ = single;
    return error.unsupported;
}

pub fn os_reg(d: *Debugger, r: Reg) DebugError!u64 {
    _ = d;
    _ = r;
    return error.unsupported;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) DebugError![]u8 {
    _ = d;
    _ = a;
    _ = addr;
    _ = n;
    return error.unsupported;
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    _ = d;
    _ = addr;
    _ = buf;
    return false;
}

pub fn os_regs(d: *Debugger) DebugError!unwind.Regs {
    _ = d;
    return error.unsupported;
}

pub fn os_load_symbols(d: *Debugger, exe: []const u8) DebugError!void {
    _ = d;
    _ = exe;
    return error.unsupported;
}

pub fn os_locate(d: *Debugger, out: mem.Allocator, addr: u64) ?Frame {
    _ = d;
    _ = out;
    _ = addr;
    return null;
}

pub fn os_find_function(d: *Debugger, name: []const u8) DebugError!?u64 {
    _ = d;
    _ = name;
    return error.unsupported;
}

pub fn os_find_line(d: *Debugger, file: []const u8, line: u32) DebugError!?u64 {
    _ = d;
    _ = file;
    _ = line;
    return error.unsupported;
}

pub fn os_backtrace(d: *Debugger, a: mem.Allocator, max: usize) DebugError![]u64 {
    _ = d;
    _ = a;
    _ = max;
    return error.unsupported;
}

pub fn os_locals(d: *Debugger, out: mem.Allocator) DebugError![]LocalValue {
    _ = d;
    _ = out;
    return error.unsupported;
}
