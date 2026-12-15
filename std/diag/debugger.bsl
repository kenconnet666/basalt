//*
自己写的调试器本体（用户 2026-12-15 定的“调试工具换成 basalt”里的 D 层，第一版：Windows，x86_64）。
用系统的调试 API（CreateProcess 的 DEBUG_ONLY_THIS_PROCESS、WaitForDebugEvent……）起一个程序、在它的函数 / 源文件行上下断点、
运行到断点、单步一条指令、按源码行单步（stepping 到行号变了）、读寄存器和内存；符号都走 sym/ 里 basalt 写的 PDB 读取（函数名 ↔ 地址、源文件行 ↔ 地址）。
没做：局部变量的值（要把 dwarf_write 那样的类型和位置信息读出来：CodeView 的 S_LOCAL / S_DEFRANGE）、调用栈（要按 .pdata 的展开信息走）、条件断点、观察点、多线程的切换、Linux（ptrace）。
Linux 上 launch 返回 error.unsupported。

    var d = try debugger.launch(a, "app.exe", "");
    defer d.deinit();
    _ = try d.break_function("main");
    const ev = try d.resume();   // .breakpoint：停在 main 的开头
    const here = d.location().?; // 函数、源文件、行
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .sym.frame.{Frame};
import .sym.pe;
import .sym.pdb.{Pdb};
import .sym.unwind;

pub const DebugError = error{ out_of_memory, unsupported, launch_failed, no_symbols, not_found, bad_state, system_error };

// 一个断点：地址、被换成 int3 的那个字节
pub const Breakpoint = struct { id: u32, addr: u64, saved: u8, inserted: bool };

pub const Event = union(enum) {
    breakpoint: u32, // 断点的编号
    stepped,
    exception: struct { code: u32, address: u64, first_chance: bool }, // 程序里的异常（访问违例……）
    exited: u32, // 退出码
};

pub const Debugger = struct {
    a: mem.Allocator,
    // 平台的句柄（os 文件里填）
    process: isize = 0,
    thread: isize = 0, // 主线程
    pid: u32 = 0,
    tid: u32 = 0, // 最近一次事件的线程
    main_tid: u32 = 0,
    loader_pending: bool = true, // 系统在程序入口前给的第一个断点还没遇到
    base: u64 = 0, // 主映像的加载地址
    // 符号
    image: ?pe.Pe = null,
    pdb: ?Pdb = null,
    files: List([]u8) = .{}, // 读进来的文件内容（Pdb 要它们活着）
    // 状态
    bps: List(Breakpoint) = .{},
    next_id: u32 = 1,
    at_bp: ?u32 = null, // 现在停在这个断点的地址上（继续前要先越过它）
    pending_exception: bool = false, // 上一次停在程序的异常上：继续时交还给程序
    stepping_over: ?u32 = null, // 单步越过断点，越过后重新插回
    done: bool = false,
    module_bases: List(u64) = .{}, // 进程里的模块（主映像、DLL）：展开栈要它们的异常表
    mods: List(unwind.Module) = .{}, // module_bases 里读过异常表的

    pub fn deinit(self: *Debugger) void {
        os_close(self);
        if (self.pdb) |*p| p.deinit();
        if (self.image) |*i| i.deinit(self.a);
        for (self.files.items) |f| mem.free(self.a, f);
        self.files.deinit(self.a);
        self.bps.deinit(self.a);
        for (self.mods.items) |*m| m.deinit(self.a);
        self.mods.deinit(self.a);
        self.module_bases.deinit(self.a);
    }

    // 地址（进程里的）→ 符号
    pub fn locate(self: *Debugger, out: mem.Allocator, addr: u64) ?Frame {
        if (self.image == null or self.pdb == null) return null;
        const img = &self.image.?;
        const db = &self.pdb.?;
        if (addr < self.base or addr - self.base > 0xffffffff) return null;
        const spot = img.locate(#trunc(u32, addr - self.base)) orelse return null;
        return db.lookup(out, spot.isect, spot.off) catch null;
    }

    fn addr_of(self: *Debugger, isect: u16, off: u32) ?u64 {
        if (self.image == null) return null;
        const rva = self.image.?.rva_of(isect, off) orelse return null;
        return self.base + rva;
    }

    // 在函数上下断点（名字或名字最后一段）；断点打在函数的第一条指令上
    pub fn break_function(self: *Debugger, name: []const u8) DebugError!u32 {
        if (self.pdb == null) return error.no_symbols;
        const db = &self.pdb.?;
        const spot = (db.find_function(name) catch return error.no_symbols) orelse return error.not_found;
        return self.add_break(self.addr_of(spot.isect, spot.off) orelse return error.not_found);
    }

    // 在源文件（路径结尾对得上）的某一行上下断点；这一行没有代码时落在后面最近有代码的行
    pub fn break_line(self: *Debugger, file: []const u8, line: u32) DebugError!u32 {
        if (self.pdb == null) return error.no_symbols;
        const db = &self.pdb.?;
        const spot = (db.find_line(file, line) catch return error.no_symbols) orelse return error.not_found;
        return self.add_break(self.addr_of(spot.isect, spot.off) orelse return error.not_found);
    }

    fn add_break(self: *Debugger, addr: u64) DebugError!u32 {
        for (self.bps.items) |b| if (b.addr == addr) return b.id;
        const id = self.next_id;
        self.next_id += 1;
        var bp = Breakpoint{ .id, .addr, .saved = 0, .inserted = false };
        try os_insert(self, &bp);
        self.bps.push(self.a, bp) catch return error.out_of_memory;
        return id;
    }

    pub fn clear_break(self: *Debugger, id: u32) void {
        for (self.bps.items, 0..) |*b, i| {
            if (b.id != id) continue;
            os_remove(self, b);
            _ = self.bps.swap_remove(i);
            return;
        }
    }

    pub fn break_addr(self: *const Debugger, id: u32) ?u64 {
        for (self.bps.items) |b| if (b.id == id) return b.addr;
        return null;
    }

    // 运行到下一个断点、异常或者退出
    pub fn resume(self: *Debugger) DebugError!Event {
        return os_resume(self, false);
    }

    // 执行一条指令
    pub fn step(self: *Debugger) DebugError!Event {
        return os_resume(self, true);
    }

    // 按源码行单步：一直单步到行号或者函数变了（走进别的函数也算；上限 100 万条指令防死循环）
    pub fn step_line(self: *Debugger, out: mem.Allocator) DebugError!Event {
        const start = self.locate(out, try self.pc());
        var n: u32 = 0;
        while (n < 1000000) : (n += 1) {
            const ev = try self.step();
            switch (ev) {
                .stepped => {},
                else => return ev,
            }
            const now = self.locate(out, try self.pc()) orelse continue; // 没有行号的代码（系统库）接着走
            if (now.line == 0) continue;
            if (start == null or now.line != start.?.line or now.func != start.?.func) return ev;
        }
        return error.bad_state;
    }

    pub fn pc(self: *Debugger) DebugError!u64 {
        return os_reg(self, .rip);
    }

    pub fn reg(self: *Debugger, r: Reg) DebugError!u64 {
        return os_reg(self, r);
    }

    pub fn read(self: *Debugger, a: mem.Allocator, addr: u64, n: usize) DebugError![]u8 {
        return os_read(self, a, addr, n);
    }

    // 当前线程的调用栈：每一帧的指令地址（第 0 帧是现在的 rip，后面是各层的返回地址）；按 .pdata 的展开信息走，穿过系统库
    pub fn backtrace(self: *Debugger, a: mem.Allocator, max: usize) DebugError![]u64 {
        // 读新出现的模块的异常表
        while (self.mods.items.len < self.module_bases.items.len) {
            const base = self.module_bases.items[self.mods.items.len];
            const m = unwind.Mem{ .ctx = self, .read = mem_callback };
            const loaded = unwind.load_module(self.a, m, base) orelse unwind.Module{ .base, .size = 0, .pdata = &.{} };
            self.mods.push(self.a, loaded) catch return error.out_of_memory;
        }
        var regs = try os_regs(self);
        const m = unwind.Mem{ .ctx = self, .read = mem_callback };
        var out: List(u64) = .{};
        errdefer out.deinit(a);
        while (out.items.len < max) {
            out.push(a, regs.rip) catch return error.out_of_memory;
            if (!unwind.step(self.mods.items, m, &regs)) break;
        }
        return out.to_owned_slice(a) catch return error.out_of_memory;
    }

    // 当前停下的函数里此刻有效的局部变量和形参：名字、类型名、值的文字（基本类型按值、指针是地址、[]u8 是字符串、别的聚合类型给长度和前几个字节）
    pub fn locals(self: *Debugger, out: mem.Allocator) DebugError![]LocalValue {
        if (self.image == null or self.pdb == null) return error.no_symbols;
        const pc_now = try self.pc();
        if (pc_now < self.base) return error.not_found;
        const spot = self.image.?.locate(#trunc(u32, pc_now - self.base)) orelse return error.not_found;
        const db = &self.pdb.?;
        const found = (db.locals_at(out, spot.isect, spot.off) catch return error.no_symbols) orelse return error.not_found;
        var vals: List(LocalValue) = .{};
        for (found.items) |l| {
            const base_kind = if (l.is_param) found.param_base else found.local_base;
            const base_reg: Reg = switch (base_kind) {
                1 => .rsp,
                2 => .rbp,
                else => return error.not_found, // 帧寄存器是 R13 或者没有：这一版不认
            };
            const base = try self.reg(base_reg);
            const addr = base +% #bit_cast(u64, l.offset as i64);
            const ti = db.type_info(out, l.type_index) catch return error.no_symbols;
            const bytes = os_read(self, out, addr, #min(ti.size, 4096) as usize) catch "";
            vals.push(out, .{ .name = l.name, .type_name = ti.name, .is_param = l.is_param, .address = addr, .text = format_value(self, out, ti, l.type_index, bytes, 0) }) catch return error.out_of_memory;
        }
        return vals.to_owned_slice(out) catch return error.out_of_memory;
    }

    // 现在停在哪（函数、文件、行）
    pub fn location(self: *Debugger, out: mem.Allocator) ?Frame {
        return self.locate(out, self.pc() catch return null);
    }
};

fn mem_callback(ctx: ?*anyopaque, addr: u64, buf: []u8) bool {
    const d: *Debugger = #ptr_from_int(*Debugger, #int_from_ptr(ctx.?));
    return os_mem_read(d, addr, buf);
}

pub const LocalValue = struct { name: []const u8, type_name: []const u8, is_param: bool, address: u64, text: []const u8 };

fn le_u64(b: []const u8) u64 {
    var v: u64 = 0;
    for (b, 0..) |x, i| {
        if (i >= 8) break;
        v |= (x as u64) << #trunc(u6, i * 8);
    }
    return v;
}

fn format_value(d: *Debugger, out: mem.Allocator, ti: Pdb.TypeInfo, type_index: u32, b: []const u8, depth: u32) []const u8 {
    if (b.len == 0 and ti.size != 0) return "<unreadable>";
    const empty = "?";
    switch (ti.kind) {
        .signed => {
            const bits: u7 = #trunc(u7, b.len * 8);
            var v = le_u64(b);
            if (bits < 64 and bits > 0 and (v >> #trunc(u6, bits - 1)) & 1 == 1) v |= ~((1 as u64 << #trunc(u6, bits)) - 1);
            return fmt.alloc_print(out, $"{#bit_cast(i64, v)}") catch empty;
        },
        .unsigned, .enumeration => return fmt.alloc_print(out, $"{le_u64(b)}") catch empty,
        .boolean => return if (le_u64(b) != 0) "true" else "false",
        .float => {
            if (b.len == 4) return fmt.alloc_print(out, $"{#bit_cast(f32, #trunc(u32, le_u64(b)))}") catch empty;
            if (b.len == 8) return fmt.alloc_print(out, $"{#bit_cast(f64, le_u64(b))}") catch empty;
            return empty;
        },
        .pointer => return fmt.alloc_print(out, $"0x{le_u64(b):x}") catch empty,
        .aggregate, .array, .other => {
            // 切片 []T：{ ptr, len }。[]u8 当字符串读出来
            if (ti.name.starts_with("[") and b.len == 16) {
                const p = le_u64(b[0..8]);
                const n = le_u64(b[8..16]);
                if (ti.name.ends_with("]u8") or ti.name.ends_with("]const u8")) {
                    const want = #min(n, 64) as usize;
                    const more = if (n > 64) "..." else "";
                    const s = os_read(d, out, p, want) catch "";
                    if (s.len != 0 or n == 0) return fmt.alloc_print(out, $"\"{s}\"{more} len={n}") catch empty;
                }
                return fmt.alloc_print(out, $"len={n} ptr=0x{p:x}") catch empty;
            }
            if (ti.kind == .aggregate and depth < 3 and d.pdb != null) {
                const fs = d.pdb.?.fields(out, type_index) catch &.{};
                if (fs.len != 0) {
                    var txt: List(u8) = .{};
                    defer txt.deinit(out);
                    txt.append_slice(out, "{ ") catch return empty;
                    for (fs, 0..) |f, i| {
                        const fti = d.pdb.?.type_info(out, f.type_index) catch continue;
                        const lo = f.offset as usize;
                        const hi = #min(lo + fti.size as usize, b.len);
                        const shown = if (lo <= hi) format_value(d, out, fti, f.type_index, b[lo..hi], depth + 1) else "?";
                        if (i != 0) txt.append_slice(out, ", ") catch return empty;
                        txt.append_slice(out, f.name) catch return empty;
                        txt.append_slice(out, " = ") catch return empty;
                        txt.append_slice(out, shown) catch return empty;
                    }
                    txt.append_slice(out, " }") catch return empty;
                    return fmt.alloc_print(out, $"{txt.items}") catch empty;
                }
            }
            var hex: List(u8) = .{};
            defer hex.deinit(out);
            const shown = #min(b.len, 16);
            for (b[0..shown]) |x| {
                const digits = "0123456789abcdef";
                hex.push(out, digits[x >> 4]) catch return empty;
                hex.push(out, digits[x & 15]) catch return empty;
            }
            const dots = if (b.len > 16) "..." else "";
            return fmt.alloc_print(out, $"{b.len} bytes: {hex.items}{dots}") catch empty;
        },
    }
}

pub const Reg = enum { rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, rip, eflags };

// 起一个程序，停在它第一次事件（进程建好）之后、还没跑到 main：符号已经读好，可以下断点
pub fn launch(a: mem.Allocator, exe: []const u8, args: []const u8) DebugError!Debugger {
    var d = Debugger{ .a };
    errdefer d.deinit();
    const bytes = os_read_file(a, exe) orelse return error.launch_failed;
    d.files.push(a, bytes) catch return error.out_of_memory;
    d.image = pe.parse(a, bytes) catch return error.launch_failed;
    if (!d.image.?.has_pdb) return error.no_symbols;
    const pdb_bytes = os_read_file(a, d.image.?.pdb_path) orelse return error.no_symbols;
    d.files.push(a, pdb_bytes) catch return error.out_of_memory;
    d.pdb = Pdb.open(a, pdb_bytes) catch return error.no_symbols;
    try os_launch(&d, exe, args);
    d.module_bases.push(a, d.base) catch return error.out_of_memory;
    return d;
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.io;

// 被调试的目标：下面的调试测试起这个测试程序自己、只跑这一个测试（名字片段 “目标程序里的函数”）
const Pair = struct { a: u32, b: bool };

@inline(.never)
fn debuggee_marker(x: u32) u32 {
    const tag: []const u8 = "dbg-tag";
    const half: f64 = 2.5;
    const pair = Pair{ .a = 7, .b = true };
    const y = x + 1;
    const z = y * 2;
    if (tag.len == 0 or half < 0 or !pair.b) return 0;
    return z;
}

test "目标程序里的函数" {
    try #expect(debuggee_marker(1) == 4);
}

test "调试器：函数断点、行断点、单步、退出码（Windows）" {
    if (builtin.os != .windows) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).?;
    var d = try launch(a, me, "目标程序里的函数");
    defer d.deinit();
    const id = try d.break_function("debuggee_marker");
    // 运行到函数开头
    const ev = try d.resume();
    try #expect(ev == .breakpoint);
    try #expect(ev.breakpoint == id);
    const here = d.location(a).?;
    try #expect(here.func.contains("debuggee_marker"));
    try #expect(here.file.ends_with("debugger.bsl"));
    const l0 = here.line;
    // 参数 x 在 rcx 里（Windows x64 的调用约定，函数入口处）；断点只是 int3，寄存器是原样的
    try #expect((try d.reg(.rcx)) == 1);
    // 调用栈：第 0 帧是目标函数，往上是调用它的测试，一直到线程的启动函数（穿过系统的 kernel32 / ntdll）
    const bt = try d.backtrace(a, 32);
    try #expect(bt.len >= 4);
    try #expect(d.locate(a, bt[0]).?.func.contains("debuggee_marker"));
    try #expect(d.locate(a, bt[1] - 1).?.func.contains("debugger.test"));
    try #expect(d.locate(a, bt[^1]) == null); // 最外层是 ntdll 的线程启动，不在主映像里
    // 单步到行变了，再变一次：行号往下走
    _ = try d.step_line(a);
    const l1 = d.location(a).?.line;
    try #expect(l1 != l0);
    // 再走四行：tag、half、pair、y 都赋好了，停在 const z 那一行
    _ = try d.step_line(a);
    _ = try d.step_line(a);
    _ = try d.step_line(a);
    _ = try d.step_line(a);
    const l2 = d.location(a).?.line;
    try #expect(l2 > l1);
    // 局部变量：停在 const y = x + 1 之后（单步两次后），x 是 1、y 是 2
    const vars = try d.locals(a);
    var found_x = false;
    var found_y = false;
    for (vars) |v| {
        if (v.name == "x") {
            found_x = true;
            try #expect(v.is_param);
            try #expect(v.text == "1");
            try #expect(v.type_name == "u32");
        }
        if (v.name == "y") {
            found_y = true;
            try #expect(v.text == "2");
        }
    }
    try #expect(found_x and found_y);
    for (vars) |v| {
        if (v.name == "tag") try #expect(v.text.contains("dbg-tag") and v.text.contains("len=7"));
        if (v.name == "half") try #expect(v.text == "2.5");
        if (v.name == "pair") try #expect(v.text == "{ a = 7, b = true }");
    }
    // 行断点：落在 return z 那一行（比 l2 还靠后的行）
    const rid = try d.break_line("debugger.bsl", l2 + 1);
    _ = rid;
    const ev2 = try d.resume();
    try #expect(ev2 == .breakpoint);
    try #expect(d.location(a).?.line >= l2 + 1);
    // 跑到结束：退出码 0（测试通过）
    d.clear_break(id);
    const ev3 = try d.resume();
    try #expect(ev3 == .exited);
    try #expect(ev3.exited == 0);
}
