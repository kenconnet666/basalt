// 没有系统的目标（网页里的 wasm、单片机；build.md 第 1 节的变体）：没有别的进程可调试

import std.core.mem;
import std.core.collections.{RawList};
import ..sym.frame.{Frame, TypeInfo, Field, Signature};
import ..sym.unwind;

pub fn os_load_symbols(d: *Symbols, exe: []const u8) !void {
    _ = .{ d, exe };
    return error.unsupported;
}

pub fn os_launch(d: *Debugger, exe: []const u8, args: []const u8, how: *const Launch) !void {
    _ = .{ d, exe, args, how };
    return error.unsupported;
}

pub fn os_observe(d: *Debugger, pid: u32) !void {
    _ = .{ d, pid };
    return error.unsupported;
}

pub fn os_find_modules(d: *Debugger) !void {
    _ = d;
    return error.unsupported;
}

pub fn os_list_threads(d: *Debugger) !void {
    _ = d;
    return error.unsupported;
}

pub fn os_hold(d: *Debugger) bool {
    _ = d;
    return false;
}

pub fn os_release(d: *Debugger) void {
    _ = d;
}

pub fn os_thread_info(d: *Debugger, a: mem.Allocator) ThreadInfo {
    _ = a;
    return .{ .tid = d.tid };
}

pub const os_busy_min: u64 = 30_000;

pub fn os_busy(d: *Debugger) ?u64 {
    _ = d;
    return null;
}

pub fn os_running(d: *Debugger) bool {
    _ = d;
    return true;
}

pub fn os_copy_stack(d: *Debugger, sp: u64, buf: []u8) usize {
    _ = .{ d, sp, buf };
    return 0;
}

pub fn os_prepare(d: *Debugger) void {
    _ = d;
}

/// 还没做
pub fn os_attach(d: *Debugger, pid: u32) !void {
    _ = .{ d, pid };
    return error.unsupported;
}

pub fn os_close(d: *Debugger) void {
    _ = d;
}

pub fn os_mem_read(d: *Debugger, addr: u64, buf: []u8) bool {
    _ = .{ d, addr, buf };
    return false;
}

pub fn os_insert(d: *Debugger, bp: *Breakpoint) !void {
    _ = .{ d, bp };
    return error.unsupported;
}

pub fn os_remove(d: *Debugger, bp: *Breakpoint) void {
    _ = .{ d, bp };
}

pub fn os_reg(d: *Debugger, r: Reg) !u64 {
    _ = .{ d, r };
    return error.unsupported;
}

pub fn os_read(d: *Debugger, a: mem.Allocator, addr: u64, n: usize) ![]u8 {
    _ = .{ d, a, addr, n };
    return error.unsupported;
}

pub fn os_interrupt(d: *Debugger) bool {
    _ = d;
    return false;
}

pub fn os_resume(d: *Debugger, single: bool) !Event {
    _ = .{ d, single };
    return error.unsupported;
}

pub fn os_locations(d: *Symbols, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) bool {
    _ = .{ d, out, addr, frames };
    return false;
}

pub fn os_find_functions(
    d: *Symbols, name: []const u8, a: mem.Allocator, all: *RawList(u64), inlined: ?*RawList(u64) = null
) !void {
    _ = .{ d, name, a, all, inlined };
    return error.unsupported;
}

pub fn os_functions_like(
    d: *Symbols, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
) !void {
    _ = .{ d, a, typed, most, names };
    return error.unsupported;
}

pub fn os_signature(d: *Symbols, out: mem.Allocator, name: []const u8, entry: u64) !?Signature {
    _ = .{ d, out, name, entry };
    return error.unsupported;
}

pub fn os_find_global(d: *Symbols, name: []const u8) !?DataAt {
    _ = .{ d, name };
    return error.unsupported;
}

pub fn os_find_line(d: *Symbols, file: []const u8, line: u32, a: mem.Allocator, all: *RawList(u64)) !?u64 {
    _ = .{ d, file, line, a, all };
    return error.unsupported;
}

pub fn os_refresh(d: *Debugger) void {
    _ = d;
}

pub fn os_stack(d: *Debugger, a: mem.Allocator, max: usize) ![]StackFrame {
    _ = .{ d, a, max };
    return error.unsupported;
}

pub fn os_unwind(d: *Debugger, a: mem.Allocator, top: StackFrame, max: usize) ![]StackFrame {
    _ = .{ d, a, top, max };
    return error.unsupported;
}

pub fn os_type_info(d: *Symbols, out: mem.Allocator, ti: u32) !TypeInfo {
    _ = .{ d, out, ti };
    return error.unsupported;
}

pub fn os_fields(d: *Symbols, out: mem.Allocator, ti: u32) ![]Field {
    _ = .{ d, out, ti };
    return error.unsupported;
}

pub fn os_enum_name(d: *Symbols, ti: u32, value: u64) ?[]const u8 {
    _ = .{ d, ti, value };
    return null;
}

pub fn os_enum_value(d: *Symbols, ti: u32, name: []const u8) ?u64 {
    _ = .{ d, ti, name };
    return null;
}

pub fn os_function_range(d: *Debugger, addr: u64) ?[2]u64 {
    _ = .{ d, addr };
    return null;
}

pub fn os_frame(d: *Debugger) !StackFrame {
    _ = d;
    return error.unsupported;
}

pub fn os_local_line(d: *Debugger, s: *Symbols, out: mem.Allocator, pc: u64, name: []const u8) ?u32 {
    _ = .{ d, s, out, pc, name };
    return null;
}

pub fn os_locals(
    d: *Debugger, s: *Symbols, @arena out: mem.Allocator, pc_now: u64, frame: *const StackFrame, site: usize
) ![]LocalValue {
    _ = .{ d, s, out, pc_now, frame, site };
    return error.unsupported;
}

pub fn os_regs(d: *Debugger) !unwind.Regs {
    _ = d;
    return error.unsupported;
}

pub fn os_body_addr(d: *Symbols, entry: u64) !?u64 {
    _ = .{ d, entry };
    return error.unsupported;
}

pub fn os_set_watch(d: *Debugger, w: Watch, on: bool) !void {
    _ = .{ d, w, on };
    return error.unsupported;
}

pub fn os_observe_dump(d: *Debugger) void {
    _ = d;
}

pub fn os_export_name(d: *Debugger, out: mem.Allocator, addr: u64) ?[]const u8 {
    _ = .{ d, out, addr };
    return null;
}

pub fn os_set_pc(d: *Debugger, addr: u64) !void {
    _ = .{ d, addr };
    return error.unsupported;
}

pub fn os_set_reg(d: *Debugger, index: u8, value: u64) !void {
    _ = .{ d, index, value };
    return error.unsupported;
}

pub fn os_poke(d: *Debugger, addr: u64, bytes: []const u8) !void {
    _ = .{ d, addr, bytes };
    return error.unsupported;
}

pub fn os_thread_state(d: *Debugger, a: mem.Allocator) ![]u8 {
    _ = .{ d, a };
    return error.unsupported;
}

pub fn os_set_thread_state(d: *Debugger, state: []const u8) !void {
    _ = .{ d, state };
    return error.unsupported;
}

pub fn os_state_at(r: CallReg) usize {
    _ = r;
    return 0;
}

pub fn os_state_for_call(state: []u8) void {
    _ = state;
}
