// 调试器里的 .frame 虚拟字段。只读有状态标记的帧，不能把任意句柄当成协程。
// 保存的恢复地址和状态取自被调试进程，变量的作用域与偏移来自对应映像的调试记录。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .runtime.coro.{CoroHeader};
import .sym.frame.{coro_marker};
import .debugger.{Debugger, Symbols, ValueRef, LocalValue, read_value};

pub const Suspension = struct {
    handle: u64,
    entry: u64,
    state: u32,
    done: bool,

    pub fn read(d: *Debugger, address: u64) ?Suspension {
        var raw: [8]u8 = undefined;
        if (!os_mem_read(d, address, &raw)) return null;
        const handle = mem.read(u64, &raw, .little);
        if (handle == 0 or handle % 16 != 0) return null;
        var header: [#size_of(CoroHeader)]u8 = undefined;
        if (!os_mem_read(d, handle, &header)) return null;
        const resume = mem.read(u64, header[#offset_of(CoroHeader, "resume")..].ptr, .little);
        const destroy = mem.read(u64, header[#offset_of(CoroHeader, "destroy")..].ptr, .little);
        const state = mem.read(u32, header[#offset_of(CoroHeader, "state")..].ptr, .little);
        if (destroy == 0 or (resume != 0 and resume != destroy)) return null;
        return .{ .handle, .entry = destroy, .state, .done = resume == 0 };
    }

    fn location(self: Suspension, s: *Symbols, label: []const u8) ?u64 {
        if (self.entry < s.base) return null;
        const relative = self.entry - s.base;
        if (s.dwarf) |*dw| {
            const at = (dw.coro_site(relative, label) catch return null);
            if (at == null) return null;
            return #checked_add(s.base, at);
        }
        if (s.image == null or s.pdb == null or relative > 0xffffffff) return null;
        const start = s.image.!.locate(relative as u32);
        if (start == null) return null;
        const spot = (s.pdb.!.coro_site(start.isect, start.off, label) catch return null);
        if (spot == null) return null;
        const rva = s.image.!.rva_of(spot.isect, spot.off);
        if (rva == null) return null;
        return #checked_add(s.base, rva as u64);
    }

    pub fn view(self: Suspension, d: *Debugger, out: mem.Allocator, s: *Symbols) ?LocalValue {
        // 已完成时只能用销毁入口和初始标记确认身份，不能重新暴露已结束的局部变量。
        const state = if (self.done) 0 else self.state;
        const marker = fmt.alloc_print(out, $"{coro_marker}{state}") catch return null;
        const pc = self.location(s, marker);
        if (pc == null) return null;
        const where = d.locate(out, if (state == 0) self.entry else pc);
        if (where == null) return null;
        const status = if (self.done) "completed" else if (state == 0) "initial" else fmt.alloc_print(out, $"state {state} at {where.file}:{where.line}") catch return null;
        const text = fmt.alloc_print(out, $"{where.func} ({status})") catch return null;
        return .{
            .name = "frame", .type_name = "coroutine", .is_param = false, .address = self.handle, .text,
            .expandable = !self.done, .ref = .{ .symbols = s, .address = self.handle, .type_index = 0, .size = 0,
                .coro_pc = pc, .initial = state == 0 },
        };
    }
};

// 只取跨挂起点存放在帧里的值。恢复函数栈上的临时量和寄存器在这里都已失效。
fn append(d: *Debugger, out: mem.Allocator, vars: *List(LocalValue), parent: ValueRef, name: []const u8, param: bool, ty: u32, indirect: ?i64) !void {
    const delta = indirect;
    if (delta == null) return;
    if ((parent.initial and !param) or delta < (#size_of(CoroHeader) as i64)) return;
    const address = #checked_add(parent.address, delta as u64);
    if (address == null) return;
    const ti = os_type_info(parent.symbols, out, ty) catch return;
    vars.push(out, read_value(d, parent.symbols, out, name, param, address, ti, ty)) catch return error.out_of_memory;
}

pub fn suspended_locals(d: *Debugger, out: mem.Allocator, parent: ValueRef) ![]LocalValue {
    const s = parent.symbols;
    if (parent.coro_pc < s.base) return error.no_symbols;
    const pc = parent.coro_pc - s.base;
    var result: List(LocalValue) = .{};
    const run_suspended_locals: Fn() ![]LocalValue = || => {
        if (s.dwarf) |*dw| {
            const vars = dw.locals_at(out, pc) catch return error.no_symbols;
            for v in vars { (try append(d, out, &result, parent, v.name, v.is_param, v.type_ref, v.indirect)); }
        } else if (s.pdb != null and s.image != null and pc <= 0xffffffff) {
            const spot = s.image.!.locate(pc as u32);
            if (spot == null) return error.not_found;
            const vars = (s.pdb.!.locals_at(out, spot.isect, spot.off) catch return error.no_symbols);
            if (vars == null) return error.not_found;
            for v in vars.items { (try append(d, out, &result, parent, v.name, v.is_param, v.type_index, v.indirect)); }
        }
        return result.to_owned_slice(out) catch return error.out_of_memory;
    };
    const outcome = run_suspended_locals();
    result.deinit(out);
    return outcome;
}
