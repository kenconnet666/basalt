//*
Windows / Linux x86_64 本地调试器。平台层负责进程控制、断点、寄存器、内存和栈展开；符号来自 PDB 或 DWARF。
通过事件驱动命令行和编辑器。切换线程只改变查看的位置，继续运行时总是应答上一次事件。

    var d = try debugger.launch(a, "app.exe", "");
    // 用完后调用 d.deinit()，提前返回也要释放。
    _ = try d.break_function("main");
    const ev = try d.resume();   // .breakpoint：停在 main 的开头
    const here = d.location(a).?; // 函数、源文件、行
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import .sym.frame.{Frame, TypeInfo, offset_address};
import .sym.pe;
import .sym.pdb.{Pdb};
import .sym.dwarf.{Dwarf};
import .sym.unwind;
import .sym.eh_frame;
import .debugserver;
import .debugger_coro.{Suspension, suspended_locals};

pub const DebugError = error{ out_of_memory, unsupported, launch_failed, no_symbols, not_found, bad_state, system_error };

// 一个映像的地址范围和它的 .eh_frame
pub const EhMod = struct { lo: u64, hi: u64, path: []u8, bytes: []u8, live: bool = true, section: ?eh_frame.Section = null };

// 观察点：用硬件调试寄存器（DR0～3），最多 4 个；kind：写、读写
pub const WatchKind = enum { write, read_write };
pub const Watch = struct { id: u32, slot: u8, addr: u64, len: u8, kind: WatchKind };

// 调试表达式只读，整数用带溢出检查的 i64。设置断点时先验语法，停下时才按当前帧查变量。
pub const Evaluation = struct { text: []const u8, type_name: []const u8, local: ?LocalValue = null };

const Expression = struct {
    d: *Debugger,
    a: mem.Allocator,
    vars: ?[]const LocalValue,
    rest: []const u8,

    fn take(self: *Expression, token: []const u8) bool {
        self.rest = std_trim(self.rest);
        if (!self.rest.starts_with(token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    fn atom(self: *Expression, depth: u32) DebugError!i64 {
        if (depth >= 48) return error.bad_state;
        if (self.take("(")) {
            const n = self.sum(depth + 1) catch |err| return err;
            if (!self.take(")")) return error.bad_state;
            return n;
        }
        if (self.take("-")) return #checked_sub(0 as i64, self.atom(depth + 1) catch |err| return err) orelse return error.bad_state;
        if (self.take("+")) return self.atom(depth + 1);
        var i: usize = 0;
        for (self.rest) |ch| {
            if (!(ch >= '0' and ch <= '9' or ch >= 'a' and ch <= 'z' or ch >= 'A' and ch <= 'Z' or ch == '_' or ch == '.' or ch == '[' or ch == ']' or ch >= 128)) break;
            i += 1;
        }
        if (i == 0) return error.bad_state;
        const word = self.rest[0..i];
        self.rest = self.rest[i..];
        if (word[0] >= '0' and word[0] <= '9') return fmt.parse_int(i64, word, 0) catch return error.bad_state;
        if (word == "true") return 1;
        if (word == "false") return 0;
        if (self.vars == null) {
            var path = ValuePath{ .rest = word };
            while (path.next() catch |err| return err) |_| {}
            return 0;
        }
        const vars = self.vars.?;
        const local = self.d.evaluate(self.a, vars, word) catch |err| return err;
        if (local.text == "true") return 1;
        if (local.text == "false") return 0;
        return fmt.parse_int(i64, local.text, 0) catch return error.bad_state;
    }

    fn product(self: *Expression, depth: u32) DebugError!i64 {
        var x = self.atom(depth) catch |err| return err;
        while (true) {
            if (self.take("*")) {
                const y = self.atom(depth) catch |err| return err;
                if (self.vars != null) x = #checked_mul(x, y) orelse return error.bad_state;
            } else {
                const div = self.take("/");
                if (!div and !self.take("%")) return x;
                const y = self.atom(depth) catch |err| return err;
                if (self.vars == null) continue;
                if (y == 0 or (x == -9223372036854775808 and y == -1)) return error.bad_state;
                x = if (div) x / y else x % y;
            }
        }
    }

    fn sum(self: *Expression, depth: u32) DebugError!i64 {
        var x = self.product(depth) catch |err| return err;
        while (true) {
            const add = self.take("+");
            if (!add and !self.take("-")) return x;
            const y = self.product(depth) catch |err| return err;
            if (self.vars != null) x = (if (add) #checked_add(x, y) else #checked_sub(x, y)) orelse return error.bad_state;
        }
    }

    fn comparison(self: *Expression, left: i64) DebugError!?bool {
        const op = if (self.take("==")) CondOp.eq else if (self.take("!=")) CondOp.ne else if (self.take("<=")) CondOp.le else if (self.take(">=")) CondOp.ge else if (self.take("<")) CondOp.lt else if (self.take(">")) CondOp.gt else return null;
        const right = self.sum(0) catch |err| return err;
        if (std_trim(self.rest).len != 0) return error.bad_state;
        return switch (op) {
            .eq => left == right,
            .ne => left != right,
            .lt => left < right,
            .le => left <= right,
            .gt => left > right,
            .ge => left >= right,
        };
    }
};

const CondOp = enum { eq, ne, lt, le, gt, ge };

// 一个断点：地址、被换成 int3 的那个字节、比较表达式和忽略命中次数
pub const Breakpoint = struct {
    id: u32,
    addr: u64,
    saved: u8,
    inserted: bool,
    secondary: bool = false, // 同一源码行的其他落点。命中计数和条件保存在主落点。
    condition: []const u8 = "",
    ignore: u32 = 0,
    hits: u32 = 0,
};

pub const Event = union(enum) {
    breakpoint: u32, // 断点的编号
    watchpoint: u32, // 观察点的编号（被盯的内存刚被写 / 读了，停在那条指令之后）
    stepped,
    paused, // 调试器主动中断了运行
    exception: struct { code: u32, address: u64, first_chance: bool }, // 程序里的异常（访问违例……）
    exited: u32, // 退出码
};

// 栈展开时保留下定位变量需要的寄存器。上层帧的返回地址指向调用之后，查行号和变量作用域时退一字节。
pub const StackFrame = struct {
    pc: u64,
    rsp: u64,
    rbp: u64,

    pub fn source_pc(self: StackFrame, index: usize) u64 {
        return if (index == 0 or self.pc == 0) self.pc else self.pc - 1;
    }
};

// 源码帧和寄存器快照分开。内联链共享一个实体帧，只有真正的调用者才把返回地址退一字节。
pub const SourceFrame = struct {
    state: StackFrame,
    physical: usize,
    loc: ?Frame = null,

    pub fn site(self: SourceFrame) usize {
        return if (self.loc) |fr| fr.site else 0;
    }
};

pub const ThreadStop = struct { tid: u32, status: i32 };

// 每个映像有自己的地址偏移和类型编号空间。跨帧查看变量时也必须使用声明该变量的映像。
pub const Symbols = struct {
    a: mem.Allocator,
    lo: u64 = 0,
    hi: u64 = 0,
    base: u64 = 0, // 映像的加载地址
    image: ?pe.Pe = null,
    pdb: ?Pdb = null,
    dwarf: ?Dwarf = null, // ELF 或 Mach-O 的调试信息
    macho_uuid: [16]u8 = undefined, // 只在已匹配 dSYM 的符号上读取
    elf_dyn: bool = false, // Linux：可执行文件是 ET_DYN（PIE）
    files: List([]u8) = .{},

    pub fn deinit(self: *Symbols) void {
        if (self.pdb) |*p| p.deinit();
        if (self.dwarf) |*w| w.deinit();
        if (self.image) |*i| i.deinit(self.a);
        for (self.files.items) |f| mem.free(self.a, f);
        self.files.deinit(self.a);
    }
};

pub const Debugger = struct {
    a: mem.Allocator,
    // 平台的句柄（os 文件里填）
    remote: ?*debugserver.Session = null, // macOS 的系统调试服务
    capture: bool = false, // 编辑器独占标准输入输出，子进程输出经管道送给调试适配器
    output: ?io.File = null,
    process: isize = 0,
    thread: isize = 0, // 主线程
    pid: u32 = 0,
    tid: u32 = 0, // 查看寄存器、变量和调用栈的线程
    event_tid: u32 = 0, // 继续时必须应答原来停下的线程，不能用后来选中的线程
    main_tid: u32 = 0,
    tids: List(u32) = .{}, // 进程里现在的线程
    fresh_tids: List(u32) = .{}, // Linux：clone 事件到了、初始的 SIGSTOP 还没到的新线程
    parked: List(u32) = .{}, // 其他暂停的线程（Linux 停下检查时、Windows 临时移除断点时）
    delayed: List(ThreadStop) = .{}, // 收其他线程时遇到的真实断点、信号和线程事件
    stop_sent: List(u32) = .{}, // 发出暂停后，先撞上真实事件的线程还会再收到一次 SIGSTOP
    thandles: List(isize) = .{}, // Windows：和 tids 一一对应的线程句柄
    loader_pending: bool = true, // 系统在程序入口前给的第一个断点还没遇到
    primary: Symbols,
    libraries: List(*Symbols) = .{},
    mem_fd: i32 = -1, // Linux：/proc/<pid>/mem
    eh_mods: List(EhMod) = .{}, // Linux：进程里各个映像的 .eh_frame（第一次展开栈时按 /proc/<pid>/maps 读）
    eh_loaded: bool = false,
    pending_sig: u32 = 0, // Linux：上次停在这个信号上，继续时交还
    // 状态
    bps: List(Breakpoint) = .{},
    watches: List(Watch) = .{},
    next_id: u32 = 1,
    at_bp: ?u64 = null, // 现在停在这个断点的地址上（继续前要先越过它）
    pending_exception: bool = false, // 继续时处理上次的异常。Windows / Linux 交回程序，Apple ARM64 越过调试停点
    stepping_over: ?u64 = null, // 单步越过断点，越过后重新插回
    done: bool = false,
    interrupt_pending: u32 = 0, // 控制线程只写这个原子量，事件线程识别到主动暂停再清掉
    module_bases: List(u64) = .{}, // 进程里的模块（主映像、DLL）：展开栈要它们的异常表
    mods: List(unwind.Module) = .{}, // module_bases 里读过异常表的

    pub fn deinit(self: *Debugger) void {
        os_close(self);
        if (self.output) |f| f.close(io.blocking());
        self.primary.deinit();
        for (self.libraries.items) |lib| {
            lib.deinit();
            mem.destroy(lib.a, lib);
        }
        self.libraries.deinit(self.a);
        for (self.bps.items) |b| {
            if (b.condition.len != 0) mem.free(self.a, b.condition);
        }
        self.bps.deinit(self.a);
        self.watches.deinit(self.a);
        self.tids.deinit(self.a);
        self.thandles.deinit(self.a);
        self.fresh_tids.deinit(self.a);
        self.parked.deinit(self.a);
        self.delayed.deinit(self.a);
        self.stop_sent.deinit(self.a);
        for (self.eh_mods.items) |mod| {
            mem.free(mem.c_allocator(), mod.bytes);
            mem.free(mem.c_allocator(), mod.path);
        }
        self.eh_mods.deinit(self.a);
        for (self.mods.items) |*m| m.deinit(self.a);
        self.mods.deinit(self.a);
        self.module_bases.deinit(self.a);
    }

    fn symbols(self: *Debugger, pc_now: u64) *Symbols {
        if (builtin.os == .macos and !self.eh_loaded and (pc_now < self.primary.lo or pc_now >= self.primary.hi)) os_refresh(self);
        for (self.libraries.items) |lib| {
            if (lib.lo <= pc_now and pc_now < lib.hi) return lib;
        }
        return &self.primary;
    }

    fn find_function(self: *Debugger, name: []const u8) DebugError!u64 {
        if (os_find_function(&self.primary, name) catch |err| return err) |addr| return addr;
        os_refresh(self);
        for (self.libraries.items) |lib| {
            if (os_find_function(lib, name) catch null) |addr| return addr;
        }
        return error.not_found;
    }

    fn find_line(self: *Debugger, a: mem.Allocator, file: []const u8, line: u32, all: *List(u64)) DebugError!u64 {
        if (os_find_line(&self.primary, file, line, a, all) catch |err| return err) |addr| return addr;
        os_refresh(self);
        for (self.libraries.items) |lib| {
            all.clear();
            if (os_find_line(lib, file, line, a, all) catch null) |addr| return addr;
        }
        return error.not_found;
    }

    // 地址（进程里的）→ 符号
    fn locations(self: *Debugger, out: mem.Allocator, addr: u64, frames: *List(Frame)) void {
        frames.clear();
        if (os_locations(self.symbols(addr), out, addr, frames)) return;
        frames.clear();
        if (!self.eh_loaded) {
            os_refresh(self);
            if (!os_locations(self.symbols(addr), out, addr, frames)) frames.clear();
        }
    }

    pub fn locate(self: *Debugger, out: mem.Allocator, addr: u64) ?Frame {
        var frames: List(Frame) = .{};
        self.locations(out, addr, &frames);
        const exit_value: ?Frame = if (frames.items.len == 0) null else frames.items[0];
        frames.deinit(out);
        return exit_value;
    }

    // 显示、切帧和分页都在展开内联链后计数。符号文本与结果一起放在调用者的临时 arena。
    pub fn source_stack(self: *Debugger, out: mem.Allocator, max: usize) DebugError![]SourceFrame {
        if (max == 0) return &.{};
        const physical = self.stack(out, max) catch |err| return err;
        var chain: List(Frame) = .{};
        var result: List(SourceFrame) = .{};
        const outcome: DebugError![]SourceFrame = finish: {
            for (physical, 0..) |state, i| {
                self.locations(out, state.source_pc(i), &chain);
                if (chain.items.len == 0) result.push(out, .{ .state, .physical = i }) catch break :finish error.out_of_memory;
                for (chain.items) |loc| {
                    result.push(out, .{ .state, .physical = i, .loc }) catch break :finish error.out_of_memory;
                    if (result.items.len == max) break;
                }
                if (result.items.len == max) break;
            }
            break :finish result.to_owned_slice(out) catch break :finish error.out_of_memory;
        };
        if (outcome) |_| {} else |_| { result.deinit(out); }
        chain.deinit(out);
        mem.free(out, physical);
        return outcome;
    }

    // 在函数上下断点（名字或名字最后一段）；断点打在函数的第一条指令上
    pub fn break_function(self: *Debugger, name: []const u8) DebugError!u32 {
        return self.add_break(self.find_function(name) catch |err| return err);
    }

    // 在函数体开头（跳过序言，帧指针、形参都建好了：局部变量和形参的值这时才读得对）下断点；条件断点用这个
    pub fn break_function_body(self: *Debugger, name: []const u8) DebugError!u32 {
        const entry = self.find_function(name) catch |err| return err;
        return self.add_break((os_body_addr(self.symbols(entry), entry) catch |err| return err) orelse entry);
    }

    // 给断点加条件：`name == 5`、`n >= 10`、`x != 0`（局部变量或形参，和整数比；布尔当 0 / 1）；条件不成立时 resume 自动继续
    pub fn set_condition(self: *Debugger, id: u32, text: []const u8) DebugError!void {
        var expr = Expression{ .d = self, .a = self.a, .vars = null, .rest = text };
        const left = expr.sum(0) catch |err| return err;
        if ((expr.comparison(left) catch |err| return err) == null) return error.bad_state;
        for (self.bps.items) |*b| {
            if (b.id != id or b.secondary) continue;
            const copy = mem.dupe(self.a, u8, text) catch return error.out_of_memory;
            if (b.condition.len != 0) mem.free(self.a, b.condition);
            b.condition = copy;
            return;
        }
        return error.not_found;
    }

    // 观察点：盯住 addr 起 len（1、2、4、8）字节，被写（或读写）以后停在那条指令后面；硬件调试寄存器，最多 4 个，作用于进程中的线程
    pub fn watch(self: *Debugger, addr: u64, len: u8, kind: WatchKind) DebugError!u32 {
        if (len != 1 and len != 2 and len != 4 and len != 8) return error.bad_state;
        if (addr % len != 0) return error.bad_state; // 硬件要求对齐
        var slot: u8 = 0;
        while (slot < 4) : (slot += 1) {
            var used = false;
            for (self.watches.items) |w| used = used or w.slot == slot;
            if (!used) break;
        }
        if (slot == 4) return error.bad_state;
        const id = self.next_id;
        self.next_id += 1;
        const w = Watch{ .id, .slot, .addr, .len, .kind };
        os_set_watch(self, w, true) catch |err| return err;
        self.watches.push(self.a, w) catch return error.out_of_memory;
        return id;
    }

    pub fn clear_watch(self: *Debugger, id: u32) void {
        for (self.watches.items, 0..) |w, i| {
            if (w.id != id) continue;
            os_set_watch(self, w, false) catch {};
            _ = self.watches.swap_remove(i);
            return;
        }
    }

    // 进程里现在的线程（线程号）；停下的那个（最近一次事件的线程）是 current_thread
    pub fn threads(self: *Debugger, a: mem.Allocator) DebugError![]u32 {
        return mem.dupe(a, u32, self.tids.items) catch return error.out_of_memory;
    }

    pub fn current_thread(self: *const Debugger) u32 {
        return self.tid;
    }

    // 切换查看的线程；继续和单步仍须应答原来的事件
    pub fn select_thread(self: *Debugger, tid: u32) DebugError!void {
        for (self.tids.items) |t| {
            if (t == tid) {
                self.tid = tid;
                return;
            }
        }
        return error.not_found;
    }

    // 前 n 次命中不停
    pub fn set_ignore(self: *Debugger, id: u32, n: u32) void {
        for (self.bps.items) |*b| {
            if (b.id == id and !b.secondary) b.ignore = n;
        }
    }

    // 在源文件（路径结尾对得上）的某一行上下断点；这一行没有代码时落在后面最近有代码的行
    pub fn break_line(self: *Debugger, file: []const u8, line: u32) DebugError!u32 {
        var arena = mem.Arena.init(self.a);
        var all: List(u64) = .{};
        const addr = self.find_line(arena.allocator(), file, line, &all) catch |err| { all.deinit(arena.allocator()); arena.deinit(); return err; };
        if (self.break_at(addr)) |id| { const exit_value = id; all.deinit(arena.allocator()); arena.deinit(); return exit_value; };
        const id = self.add_break(addr) catch |err| { all.deinit(arena.allocator()); arena.deinit(); return err; };
        const outcome: DebugError!u32 = finish: {
            for (all.items) |other| {
                if (other == addr or self.break_at(other) != null) continue;
                self.insert_break(other, id, true) catch |err| break :finish err;
            }
            break :finish id;
        };
        if (outcome) |_| {} else |_| { self.clear_break(id); }
        all.deinit(arena.allocator());
        arena.deinit();
        return outcome;
    }

    pub fn break_at(self: *const Debugger, addr: u64) ?u32 {
        for (self.bps.items) |b| if (b.addr == addr) return b.id;
        return null;
    }

    fn insert_break(self: *Debugger, addr: u64, id: u32, secondary: bool) DebugError!void {
        var bp = Breakpoint{ .id, .addr, .saved = 0, .inserted = false, .secondary };
        os_insert(self, &bp) catch |err| return err;
        self.bps.push(self.a, bp) catch {
            os_remove(self, &bp);
            return error.out_of_memory;
        };
    }

    fn add_break(self: *Debugger, addr: u64) DebugError!u32 {
        if (self.break_at(addr)) |id| return id;
        const id = self.next_id;
        self.insert_break(addr, id, false) catch |err| return err;
        self.next_id += 1;
        return id;
    }

    // 映像已被卸载，原地址可能重用；丢掉断点时不能再向原地址写保存的指令。
    pub fn forget_range(self: *Debugger, lo: u64, hi: u64) void {
        // 同一映像内的多个落点可能一起失效，先把它们全部标为已卸载。
        for (self.bps.items) |*b| if (b.addr >= lo and b.addr < hi) b.inserted = false;
        var i: usize = 0;
        while (i < self.bps.items.len) {
            const b = self.bps.items[i];
            if (b.addr >= lo and b.addr < hi) {
                self.clear_break(b.id);
                i = 0;
            } else i += 1;
        }
    }

    pub fn clear_break(self: *Debugger, id: u32) void {
        var i: usize = 0;
        while (i < self.bps.items.len) {
            const b = &self.bps.items[i];
            if (b.id != id) {
                i += 1;
                continue;
            }
            os_remove(self, b);
            if (b.condition.len != 0) mem.free(self.a, b.condition);
            _ = self.bps.swap_remove(i);
        }
    }

    pub fn break_addr(self: *const Debugger, id: u32) ?u64 {
        for (self.bps.items) |b| if (b.id == id and !b.secondary) return b.addr;
        return null;
    }

    // 唯一允许在等待事件时由另一个线程调用的操作，调用者在返回前要保证进程句柄有效。
    pub fn interrupt(self: *Debugger) DebugError!void {
        if (#atomic_cmpxchg(&self.interrupt_pending, 0, 1, .acq_rel, .acquire) != null) return;
        if (!os_interrupt(self)) {
            #atomic_store(&self.interrupt_pending, 0, .release);
            return error.system_error;
        }
    }

    // 运行到下一个断点、异常或者退出
    pub fn resume(self: *Debugger) DebugError!Event {
        while (true) {
            const ev = self.advance(false) catch |err| return err;
            switch (ev) {
                .breakpoint => |id| if (!(self.should_stop(id) catch |err| return err)) continue,
                .watchpoint => {}, // 条件不成立 / 还在忽略的次数里：接着跑（os_resume 会先越过这个断点）
                else => {},
            }
            return ev;
        }
    }

    fn should_stop(self: *Debugger, id: u32) DebugError!bool {
        var idx: ?usize = null;
        for (self.bps.items, 0..) |b, i| {
            if (b.id == id and !b.secondary) idx = i;
        }
        const bp = &self.bps.items[idx orelse return true];
        bp.hits += 1;
        if (bp.hits <= bp.ignore) return false;
        if (bp.condition.len == 0) return true;
        var arena = mem.Arena.init(self.a);
        const outcome: DebugError!bool = finish: {
            const vars = self.locals(arena.allocator()) catch break :finish true; // 读不到变量：停下，让人看
            var expr = Expression{ .d = self, .a = arena.allocator(), .vars, .rest = bp.condition };
            const left = expr.sum(0) catch break :finish true;
            break :finish (expr.comparison(left) catch break :finish true) orelse true;
        };
        arena.deinit();
        return outcome;
    }

    pub fn expression(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) DebugError!Evaluation {
        if (self.evaluate(out, vars, input)) |v| {
            return .{ .text = v.text, .type_name = v.type_name, .local = v };
        } else |_| {}
        var expr = Expression{ .d = self, .a = out, .vars, .rest = input };
        const n = expr.sum(0) catch |err| return err;
        if (expr.comparison(n) catch |err| return err) |yes| return .{ .text = if (yes) "true" else "false", .type_name = "bool" };
        if (std_trim(expr.rest).len != 0) return error.bad_state;
        return .{ .text = fmt.alloc_print(out, $"{n}") catch return error.out_of_memory, .type_name = "i64" };
    }

    fn advance(self: *Debugger, single: bool) DebugError!Event {
        if (single and self.tid != self.event_tid) return error.bad_state;
        self.tid = self.event_tid;
        const ev = os_resume(self, single) catch |err| return err;
        if (!single and (builtin.os == .linux or builtin.os == .macos)) self.eh_loaded = false;
        self.event_tid = self.tid;
        return ev;
    }

    // 执行一条指令
    pub fn step(self: *Debugger) DebugError!Event {
        return self.advance(true);
    }

    // 临时断点只由这次单步持有，途中碰到用户断点、观察点或异常时原样报告。
    fn run_to(self: *Debugger, addr: u64) DebugError!Event {
        if (self.break_at(addr) != null) return self.resume();
        const id = self.add_break(addr) catch |err| return err;
        const outcome: DebugError!Event = finish: {
            const tid = self.event_tid;
            while (true) {
                const ev = self.resume() catch |err| break :finish err;
                if (ev != .breakpoint or ev.breakpoint != id) break :finish ev;
                if (self.event_tid == tid) break :finish .stepped;
            }
        };
        self.clear_break(id);
        return outcome;
    }

    pub fn step_out(self: *Debugger, out: mem.Allocator) DebugError!Event {
        if (self.tid != self.event_tid) return error.bad_state;
        const frames = self.backtrace(out, 2) catch |err| return err;
        const outcome: DebugError!Event = finish: {
            if (frames.len < 2 or frames[1] == 0) break :finish error.not_found;
            break :finish self.run_to(frames[1]);
        };
        mem.free(out, frames);
        return outcome;
    }

    pub fn step_line(self: *Debugger, out: mem.Allocator) DebugError!Event {
        return self.source_step(out, false);
    }

    pub fn next_line(self: *Debugger, out: mem.Allocator) DebugError!Event {
        return self.source_step(out, true);
    }

    // x86_64 的近调用把返回地址压栈。单步后从栈顶核对返回地址，直接、间接调用都不需要自己解码指令长度。
    fn call_return(self: *Debugger, pc_before: u64, sp_before: u64, pc_after: u64) ?u64 {
        if (builtin.arch == "aarch64") {
            // BL / BLR 把下一条指令的地址放进 x30，不在栈上压返回地址。
            var instruction: [4]u8 = undefined;
            if (!os_mem_read(self, pc_before, &instruction)) return null;
            const word = mem.read(u32, &instruction, .little);
            if ((word & 0xfc000000) == 0x94000000 or (word & 0xfffffc1f) == 0xd63f0000) return pc_before +% 4;
            return null;
        }
        const sp = self.reg(.rsp) catch return null;
        if (sp +% 8 != sp_before) return null;
        var buf: [8]u8 = undefined;
        if (!os_mem_read(self, sp, &buf)) return null;
        const ret = mem.read(u64, &buf, .little);
        if (ret <= pc_before or ret - pc_before > 15 or ret == pc_after) return null;
        return ret;
    }

    fn source_step(self: *Debugger, out: mem.Allocator, over: bool) DebugError!Event {
        const start = self.locate(out, self.pc() catch |err| return err);
        var scratch = mem.Arena.init(mem.c_allocator());
        const outcome: DebugError!Event = finish: {
            const t = scratch.allocator();
            for (0..1000000) |_| {
                scratch.reset();
                const before = self.pc() catch |err| break :finish err;
                const sp = self.reg(.rsp) catch |err| break :finish err;
                const ev = self.step() catch |err| break :finish err;
                if (ev != .stepped) break :finish ev;
                const pc_after = self.pc() catch |err| break :finish err;
                if (self.call_return(before, sp, pc_after)) |ret| {
                    // 步过和无符号的调用跑到返回地址；步入停在序言之后，参数已经可读。
                    if (!over) {
                        if (self.locate(t, pc_after)) |entry| {
                            if (entry.file.len != 0) {
                                const body = (os_body_addr(self.symbols(pc_after), pc_after) catch |err| break :finish err) orelse break :finish ev;
                                const loc = self.locate(t, body) orelse break :finish ev;
                                if (body <= pc_after or loc.func != entry.func) break :finish ev;
                                break :finish self.run_to(body);
                            }
                        }
                    }
                    const back = self.run_to(ret) catch |err| break :finish err;
                    if (back != .stepped) break :finish back;
                }
                const now = self.locate(t, self.pc() catch |err| break :finish err) orelse continue;
                if (now.line == 0) continue;
                if (start == null or now.line != start.?.line or now.func != start.?.func or now.file != start.?.file) break :finish ev;
            }
            break :finish error.bad_state;
        };
        scratch.deinit();
        return outcome;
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

    // 当前线程的调用栈：每一帧的指令地址（第 0 帧是现在的 rip，后面是各层的返回地址）。Windows 按 .pdata 的展开信息走（穿过系统库）；Linux 按帧指针链走
    pub fn backtrace(self: *Debugger, a: mem.Allocator, max: usize) DebugError![]u64 {
        const frames = self.stack(a, max) catch |err| return err;
        const outcome: DebugError![]u64 = finish: {
            const pcs = mem.alloc(a, u64, frames.len) catch break :finish error.out_of_memory;
            for (frames, 0..) |f, i| pcs[i] = f.pc;
            break :finish pcs;
        };
        mem.free(a, frames);
        return outcome;
    }

    pub fn stack(self: *Debugger, a: mem.Allocator, max: usize) DebugError![]StackFrame {
        return os_stack(self, a, max);
    }

    // 当前停下的函数里此刻有效的局部变量和形参：名字、类型名、值的文字（基本类型按值、指针是地址、[]u8 是字符串、结构体按字段展开）
    pub fn locals(self: *Debugger, out: mem.Allocator) DebugError![]LocalValue {
        const regs = os_regs(self) catch |err| return err;
        const site = if (self.locate(out, regs.rip)) |loc| loc.site else 0;
        return os_locals(self, self.symbols(regs.rip), out, regs.rip, regs.r[4], regs.r[5], true, site);
    }

    pub fn locals_at(self: *Debugger, out: mem.Allocator, frame: StackFrame, index: usize, site: usize = 0) DebugError![]LocalValue {
        return os_locals(self, self.symbols(frame.source_pc(index)), out, frame.source_pc(index), frame.rsp, frame.rbp, index == 0, site);
    }

    // 数组的地址和元素类型在引用中固定。切片保存的是头部地址，请求一页时重新读取一次。
    fn indexed(self: *Debugger, out: mem.Allocator, parent: ValueRef) DebugError!Indexed {
        if (parent.count == 0) return error.not_found;
        if (parent.element != 0) {
            const ty = os_type_info(parent.symbols, out, parent.element) catch |err| return err;
            if (ty.size == 0 or parent.size % ty.size != 0 or parent.size / ty.size != parent.count) return error.no_symbols;
            return .{ .address = parent.address, .element = parent.element, .ty };
        }
        const ti = os_type_info(parent.symbols, out, parent.type_index) catch |err| return err;
        var header: [16]u8 = undefined;
        if (!os_mem_read(self, parent.address, &header)) return error.bad_state;
        if (le_u64(header[8..]) != parent.count) return error.bad_state;
        return slice_info(parent.symbols, out, ti, parent.type_index, &header) orelse return error.no_symbols;
    }

    fn element(self: *Debugger, out: mem.Allocator, parent: ValueRef, index: usize) DebugError!LocalValue {
        if (index >= parent.count) return error.not_found;
        const view = self.indexed(out, parent) catch |err| return err;
        return view.read(self, out, parent.symbols, index);
    }

    // 只读取编辑器请求的页，单次最多 4096 项。
    pub fn elements(self: *Debugger, out: mem.Allocator, parent: ValueRef, start: usize, count: usize) DebugError![]LocalValue {
        const available = (parent.count as usize) -| start;
        const n = if (count == 0) available else #min(count, available);
        if (n == 0) return &.{};
        if (n > 4096) return error.bad_state;
        const view = self.indexed(out, parent) catch |err| return err;
        const values = mem.alloc(out, LocalValue, n) catch return error.out_of_memory;
        const outcome: DebugError![]LocalValue = finish: {
            for (values, 0..) |*v, i| v.* = view.read(self, out, parent.symbols, start + i) catch |err| break :finish err;
            break :finish values;
        };
        if (outcome) |_| {} else |_| { mem.free(out, values); }
        return outcome;
    }

    // 按调试信息里的偏移和类型读字段，不解析展示给人的字符串。
    pub fn children(self: *Debugger, out: mem.Allocator, parent: ValueRef) DebugError![]LocalValue {
        if (parent.coro_pc != 0) return suspended_locals(self, out, parent);
        if (parent.element != 0) return self.elements(out, parent, 0, 0);
        const fields = os_fields(parent.symbols, out, parent.type_index) catch |err| return err;
        var values: List(LocalValue) = .{};
        const outcome: DebugError![]LocalValue = finish: {
            var has_frame = false;
            var has_handle = false;
            for (fields, 0..) |field, i| {
                if (field.name == "frame") has_frame = true;
                const ti = os_type_info(parent.symbols, out, field.type_index) catch continue;
                if (field.offset > parent.size or ti.size > parent.size - field.offset) continue;
                const addr = parent.address +% field.offset;
                if (addr < parent.address) continue;
                if (i == 0 and field.offset == 0 and field.name == "handle" and ti.kind == .pointer and ti.size == 8) has_handle = true;
                values.push(out, read_value(self, parent.symbols, out, field.name, false, addr, ti, field.type_index)) catch break :finish error.out_of_memory;
            }
            // 与 async fn 的句柄布局一致，真实字段优先于调试器的虚拟字段。
            if (has_handle and !has_frame) {
                if (Suspension.read(self, parent.address)) |info| {
                    var view = info.view(self, out, self.symbols(info.entry));
                    if (view == null and !self.eh_loaded) {
                        // 刚加载的共享库可能尚未参与回溯或断点查找。
                        os_refresh(self);
                        view = info.view(self, out, self.symbols(info.entry));
                    }
                    if (view) |child| values.push(out, child) catch break :finish error.out_of_memory;
                }
            }
            break :finish values.to_owned_slice(out) catch break :finish error.out_of_memory;
        };
        values.deinit(out);
        return outcome;
    }

    // 命令行、条件断点和 DAP 共用只读求值。数组和切片只接受非负十进制常量下标。
    pub fn evaluate(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, expression: []const u8) DebugError!LocalValue {
        var path = ValuePath{ .rest = std_trim(expression) };
        var current: ?LocalValue = null;
        while (path.next() catch |err| return err) |part| {
            switch (part) {
                .index => |i| current = self.element(out, (current orelse return error.not_found).ref, i) catch |err| return err,
                .name => |name| {
                    var scope = vars;
                    if (current) |parent| {
                        if (!parent.expandable or parent.ref.element != 0) return error.not_found;
                        scope = self.children(out, parent.ref) catch |err| return err;
                    }
                    current = null;
                    for (scope) |v| {
                        if (v.name == name) {
                            current = v;
                            break;
                        }
                    }
                    if (current == null) return error.not_found;
                },
            }
        }
        return current orelse return error.not_found;
    }

    // 现在停在哪（函数、文件、行）
    pub fn location(self: *Debugger, out: mem.Allocator) ?Frame {
        return self.locate(out, self.pc() catch return null);
    }
};

// 只有地址和类型号可以跨请求保存；名字、格式化后的文字都在这一次请求的分配器里。
// element 非零表示固定数组；切片保留 ptr 和 len 两个具名字段，count 为可按下标读取的长度。
pub const ValueRef = struct { symbols: *Symbols, address: u64, type_index: u32, size: u32, element: u32 = 0, count: u32 = 0, coro_pc: u64 = 0, initial: bool = false };

const ValuePath = struct {
    rest: []const u8,
    depth: u32 = 0,
    const Part = union(enum) { name: []const u8, index: usize };

    fn next(self: *ValuePath) DebugError!?Part {
        if (self.rest.len == 0) return null;
        if (self.depth >= 64) return error.bad_state;
        self.depth += 1;
        if (self.depth > 1) {
            if (self.rest[0] == '[') {
                const close = self.rest.index_of_byte(']') orelse return error.bad_state;
                const digits = self.rest[1..close];
                if (digits.len == 0) return error.bad_state;
                for (digits) |c| if (c < '0' or c > '9') return error.bad_state;
                const index = fmt.parse_int(usize, digits, 10) catch return error.bad_state;
                self.rest = std_trim(self.rest[close + 1 ..]);
                return .{ .index = index };
            }
            if (self.rest[0] != '.') return error.bad_state;
            self.rest = std_trim(self.rest[1..]);
        }
        var end: usize = 0;
        for (self.rest) |ch| {
            if (ch == '.' or ch == '[') break;
            if (ch == ']') return error.bad_state;
            end += 1;
        }
        const name = std_trim(self.rest[0..end]);
        if (name.len == 0) return error.bad_state;
        self.rest = self.rest[end..];
        return .{ .name = name };
    }
};
pub const LocalValue = struct {
    name: []const u8,
    type_name: []const u8,
    is_param: bool,
    address: u64,
    text: []const u8,
    ref: ValueRef,
    expandable: bool,
    in_register: bool = false,
};

// 只使用通用寄存器里有完整表示的标量。没有可观察的内存地址。
pub fn register_value(d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32, bits: u64) ?LocalValue {
    if (ti.size == 0 or ti.size > 8 or ti.kind == .aggregate or ti.kind == .array) return null;
    var storage: [8]u8 = undefined;
    mem.write(u64, &storage, bits, .little);
    return .{ .name, .type_name = ti.name, .is_param = param, .address = 0, .in_register = true,
        .text = format_value(d, symbols, out, ti, index, storage[0..ti.size], 0), .expandable = false,
        .ref = .{ .symbols, .address = 0, .type_index = index, .size = ti.size } };
}

const Indexed = struct {
    address: u64,
    element: u32,
    ty: TypeInfo,

    fn read(self: Indexed, d: *Debugger, out: mem.Allocator, symbols: *Symbols, index: usize) DebugError!LocalValue {
        const offset = #checked_mul(index as u64, self.ty.size as u64) orelse return error.bad_state;
        const addr = #checked_add(self.address, offset) orelse return error.bad_state;
        const name = fmt.alloc_print(out, $"[{index}]") catch return error.out_of_memory;
        return read_value(d, symbols, out, name, false, addr, self.ty, self.element);
    }
};

// 仅识别调试信息已给出完整元素类型的 Basalt 切片，不能把普通双字段结构或裸指针当成数组。
fn slice_info(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, index: u32, bytes: []const u8) ?Indexed {
    if (ti.kind != .aggregate or ti.size != 16 or bytes.len != 16) return null;
    if (!ti.name.starts_with("[]") and !ti.name.starts_with("[:0]")) return null;
    const address = le_u64(bytes[0..8]);
    const count = le_u64(bytes[8..]);
    if (address == 0 or count == 0 or count > 0xffffffff) return null;
    const fs = os_fields(symbols, out, index) catch return null;
    if (fs.len != 2 or fs[0].name != "ptr" or fs[0].offset != 0 or fs[1].name != "len" or fs[1].offset != 8) return null;
    const ptr = os_type_info(symbols, out, fs[0].type_index) catch return null;
    const len = os_type_info(symbols, out, fs[1].type_index) catch return null;
    if (ptr.kind != .pointer or ptr.size != 8 or ptr.target == 0 or len.kind != .unsigned or len.size != 8) return null;
    const elem = os_type_info(symbols, out, ptr.target) catch return null;
    if (elem.size == 0) return null;
    const width = #checked_mul(count, elem.size as u64) orelse return null;
    _ = #checked_add(address, width - 1) orelse return null;
    return .{ .address, .element = ptr.target, .ty = elem };
}

const ArrayInfo = struct { element: TypeInfo, count: u32 };

fn array_info(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo) ?ArrayInfo {
    if (ti.kind != .array or ti.target == 0 or ti.size == 0) return null;
    const element = os_type_info(symbols, out, ti.target) catch return null;
    if (element.size == 0 or ti.size % element.size != 0) return null;
    return .{ .element, .count = ti.size / element.size };
}

// DWARF 的 deref + plus_uconst 和 CodeView 的寄存器间接位置共用此路径。
// 读的是被调试进程的指针。指针不可读、为空或偏移越界时，不把槽地址当成变量值。
pub fn local_address(d: *Debugger, base: u64, offset: i64, indirect: ?i64) ?u64 {
    const slot = offset_address(base, offset) orelse return null;
    const delta = indirect orelse return slot;
    var bytes: [8]u8 = undefined;
    if (!os_mem_read(d, slot, &bytes)) return null;
    const ptr = mem.read(u64, &bytes, .little);
    if (ptr == 0) return null;
    return offset_address(ptr, delta);
}

pub fn read_value(d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, addr: u64, ti: TypeInfo, index: u32) LocalValue {
    const bytes = os_read(d, out, addr, #min(ti.size, 4096) as usize) catch "";
    var ref = ValueRef{ .symbols, .address = addr, .type_index = index, .size = ti.size };
    var type_name = ti.name;
    if (array_info(symbols, out, ti)) |array| {
        ref.element = ti.target;
        ref.count = array.count;
        type_name = fmt.alloc_print(out, $"[{array.count}]{array.element.name}") catch "array";
    } else if (slice_info(symbols, out, ti, index, bytes) != null) {
        ref.count = le_u64(bytes[8..]) as u32;
    }
    return .{ .name, .type_name, .is_param = param, .address = addr, .text = format_value(d, symbols, out, ti, index, bytes, 0),
        .ref, .expandable = ti.kind == .aggregate or ref.count != 0 };
}

fn le_u64(b: []const u8) u64 {
    var v: u64 = 0;
    for (b, 0..) |x, i| {
        if (i >= 8) break;
        v |= (x as u64) << #trunc(u6, i * 8);
    }
    return v;
}

fn format_value(d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, type_index: u32, b: []const u8, depth: u32) []const u8 {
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
            // 固定数组直接从父值的字节里预览，展开或取单个下标时再读取对应地址。
            if (depth <= 3) {
                if (array_info(symbols, out, ti)) |array| {
                    const width = array.element.size as usize;
                    const count = #min(#min(array.count as usize, 8), b.len / width);
                    var text: List(u8) = .{};
                    text.push(out, '[') catch { const exit_value = empty; text.deinit(out); return exit_value; };
                    for (0..count) |i| {
                        if (i != 0) text.append_slice(out, ", ") catch { const exit_value = empty; text.deinit(out); return exit_value; };
                        const item = format_value(d, symbols, out, array.element, ti.target, b[i * width .. (i + 1) * width], depth + 1);
                        text.append_slice(out, item) catch { const exit_value = empty; text.deinit(out); return exit_value; };
                    }
                    if (count < array.count) text.append_slice(out, if (count == 0) "..." else ", ...") catch { const exit_value = empty; text.deinit(out); return exit_value; };
                    text.push(out, ']') catch { const exit_value = empty; text.deinit(out); return exit_value; };
                    const exit_value: []const u8 = text.to_owned_slice(out) catch empty;
                    text.deinit(out);
                    return exit_value;
                }
            }
            // 切片 []T：{ ptr, len }。[]u8 当字符串读出来
            if (ti.kind == .aggregate and ti.name.starts_with("[") and b.len == 16) {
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
            if (ti.kind == .aggregate and depth < 3) {
                const fs = os_fields(symbols, out, type_index) catch &.{};
                if (fs.len != 0) {
                    var txt: List(u8) = .{};
                    txt.append_slice(out, "{ ") catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                    for (fs, 0..) |f, i| {
                        const fti = os_type_info(symbols, out, f.type_index) catch continue;
                        const lo = f.offset as usize;
                        const hi = #min(lo + fti.size as usize, b.len);
                        const shown = if (lo <= hi) format_value(d, symbols, out, fti, f.type_index, b[lo..hi], depth + 1) else "?";
                        if (i != 0) txt.append_slice(out, ", ") catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                        txt.append_slice(out, f.name) catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                        txt.append_slice(out, " = ") catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                        txt.append_slice(out, shown) catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                    }
                    txt.append_slice(out, " }") catch { const exit_value = empty; txt.deinit(out); return exit_value; };
                    const exit_value: []const u8 = fmt.alloc_print(out, $"{txt.items}") catch empty;
                    txt.deinit(out);
                    return exit_value;
                }
            }
            var hex: List(u8) = .{};
            const shown = #min(b.len, 16);
            for (b[0..shown]) |x| {
                const digits = "0123456789abcdef";
                hex.push(out, digits[x >> 4]) catch { const exit_value = empty; hex.deinit(out); return exit_value; };
                hex.push(out, digits[x & 15]) catch { const exit_value = empty; hex.deinit(out); return exit_value; };
            }
            const dots = if (b.len > 16) "..." else "";
            const exit_value: []const u8 = fmt.alloc_print(out, $"{b.len} bytes: {hex.items}{dots}") catch empty;
            hex.deinit(out);
            return exit_value;
        },
    }
}

pub const Reg = enum { rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, rip, eflags };

// 命令行和编辑器传入的是已经分开的参数。沿用进程库的引号规则，保留空参数、空格、引号和末尾反斜杠。
pub fn launch_argv(a: mem.Allocator, exe: []const u8, args: []const []const u8) DebugError!Debugger {
    return start_argv(a, exe, args, false);
}

// 调用者在继续之前要读走 output 管道的数据；管道随调试器一起关。
pub fn launch_captured(a: mem.Allocator, exe: []const u8, args: []const []const u8) DebugError!Debugger {
    return start_argv(a, exe, args, true);
}

fn start_argv(a: mem.Allocator, exe: []const u8, args: []const []const u8, capture: bool) DebugError!Debugger {
    var line: List(u8) = .{};
    const outcome: DebugError!Debugger = finish: {
        io.process.append_command_line(a, args, &line) catch break :finish error.launch_failed;
        break :finish start_session(a, exe, line.items, capture);
    };
    line.deinit(a);
    return outcome;
}

// 起一个程序，停在它第一次事件（进程建好）之后、还没跑到 main：符号已经读好，可以下断点
pub fn launch(a: mem.Allocator, exe: []const u8, args: []const u8) DebugError!Debugger {
    return start_session(a, exe, args, false);
}

fn start_session(a: mem.Allocator, exe: []const u8, args: []const u8, capture: bool) DebugError!Debugger {
    var d = Debugger{ .a, .primary = .{ .a }, .capture };
    const outcome: DebugError!Debugger = finish: {
        os_load_symbols(&d.primary, exe) catch |err| break :finish err;
        os_launch(&d, exe, args) catch |err| break :finish err;
        d.event_tid = d.tid;
        break :finish d;
    };
    if (outcome) |_| {} else |_| { d.deinit(); }
    return outcome;
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.io;
import std.thread;
import std.sys.posix;

test "调试器：字段和定长数组下标只接受非负十进制整数" {
    var path = ValuePath{ .rest = "table[12][0].id" };
    #expect((path.next() catch |err| return err).?.name == "table") catch |err| return err;
    #expect((path.next() catch |err| return err).?.index == 12) catch |err| return err;
    #expect((path.next() catch |err| return err).?.index == 0) catch |err| return err;
    #expect((path.next() catch |err| return err).?.name == "id") catch |err| return err;
    #expect((path.next() catch |err| return err) == null) catch |err| return err;
    for ([_][]const u8{ "x[-1]", "x[]", "x[3", "x.[1]", "x..y", "x[18446744073709551616]" }) |text| {
        var invalid = ValuePath{ .rest = text };
        _ = invalid.next() catch |err| return err;
        #expect_error(error.bad_state, invalid.next()) catch |err| return err;
    }
}

// 下面的调试测试启动测试程序自身，按名字片段选取目标。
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

@inline(.never)
fn debuggee_two(x: u32) u32 {
    return x + 3;
}

@inline(.never)
fn debuggee_three(x: u32) u32 {
    var acc: u32 = 0;
    acc = x + 10;
    acc = acc + 1;
    return acc;
}

// 在另一个线程里跑的函数（多线程调试的测试用）
@inline(.never)
fn debuggee_thread(x: u32) u32 {
    const y = x * 3;
    return y + 1;
}

fn run_in_thread() anyerror!void {
    var t = thread.spawn(testing.allocator(), .{ .name = "debuggee" }, debuggee_thread, .{4 as u32}) catch |err| return err;
    const r = t.join();
    #expect(r == 13) catch |err| return err;
}

fn repeat_marker(seed: u32) u32 {
    var sum: u32 = 0;
    for (0..6) |i| sum += debuggee_thread(seed + i as u32);
    return sum;
}

test "并发断点目标 parallel marker fixture" {
    var first = thread.spawn(testing.allocator(), .{}, repeat_marker, .{1 as u32}) catch |err| return err;
    var second = thread.spawn(testing.allocator(), .{}, repeat_marker, .{11 as u32}) catch |err| { first.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        #expect(first.join() == 69) catch |err| break :finish err;
        #expect(second.join() == 249) catch |err| break :finish err;
        break :finish null;
    };
    second.deinit();
    first.deinit();
    if (failed_with) |failure| return failure;
}

test "调试器：两个线程重复经过同一断点不漏报" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const me = (io.process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var d = launch(a, me, "parallel marker fixture") catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        const id = d.break_function_body("debuggee_thread") catch |err| break :finish err;
        var seen: u32 = 0;
        for (0..12) |_| {
            const ev = d.resume() catch |err| break :finish err;
            #expect(ev == .breakpoint and ev.breakpoint == id) catch |err| break :finish err;
            for (d.locals(a) catch |err| break :finish err) |v| {
                if (v.name == "x") {
                    const x = fmt.parse_int(u32, v.text, 10) catch |err| break :finish err;
                    #expect(x <= 16) catch |err| break :finish err;
                    seen |= (1 as u32) << #trunc(u5, x);
                }
            }
        }
        #expect(seen == 0x1f87e) catch |err| break :finish err;
        const end = d.resume() catch |err| break :finish err;
        #expect(end == .exited and end.exited == 0) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "debuggee target functions" {
    run_in_thread() catch |err| return err;
    #expect(debuggee_three(5) == 16) catch |err| return err;
    #expect(debuggee_marker(1) == 4) catch |err| return err;
    #expect(debuggee_two(2) == 5) catch |err| return err;
}

test "调试器：函数断点、行断点、单步、退出码（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const me = (io.process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var d = launch(a, me, "debuggee target") catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        const id = d.break_function("debuggee_marker") catch |err| break :finish err;
        // 运行到函数开头
        const ev = d.resume() catch |err| break :finish err;
        #expect(ev == .breakpoint) catch |err| break :finish err;
        #expect(ev.breakpoint == id) catch |err| break :finish err;
        const here = d.location(a).?;
        #expect(here.func.contains("debuggee_marker")) catch |err| break :finish err;
        #expect(here.file.ends_with("debugger.bsl")) catch |err| break :finish err;
        const l0 = here.line;
        // 参数 x 在 rcx 里（Windows x64 的调用约定，函数入口处）；断点只是 int3，寄存器是原样的
        #expect((d.reg(if (builtin.os == .windows) .rcx else .rdi) catch |err| break :finish err) == 1) catch |err| break :finish err;
        // 调用栈：第 0 帧是目标函数，往上是调用它的测试，一直到线程的启动函数（穿过系统的 kernel32 / ntdll）
        const bt = d.backtrace(a, 32) catch |err| break :finish err;
        #expect(bt.len >= if (builtin.os == .windows) 4 else 5) catch |err| break :finish err; // 两个平台都走过系统库：Windows 到线程启动函数，Linux 穿过 libc 的 .eh_frame 到 _start
        #expect(d.locate(a, bt[0]).?.func.contains("debuggee_marker")) catch |err| break :finish err;
        #expect(d.locate(a, bt[1] - 1).?.func.contains("debugger.test")) catch |err| break :finish err;
        if (builtin.os == .windows) (#expect(d.locate(a, bt[^1]) == null) catch |err| break :finish err); // 最外层是 ntdll 的线程启动，不在主映像里
        // 单步到行变了，再变一次：行号往下走
        _ = d.step_line(a) catch |err| break :finish err;
        const l1 = d.location(a).?.line;
        #expect(l1 != l0) catch |err| break :finish err;
        // 再走四行：tag、half、pair、y 都赋好了，停在 const z 那一行
        _ = d.step_line(a) catch |err| break :finish err;
        _ = d.step_line(a) catch |err| break :finish err;
        _ = d.step_line(a) catch |err| break :finish err;
        _ = d.step_line(a) catch |err| break :finish err;
        const l2 = d.location(a).?.line;
        #expect(l2 > l1) catch |err| break :finish err;
        // 局部变量：停在 const y = x + 1 之后（单步两次后），x 是 1、y 是 2
        const vars = d.locals(a) catch |err| break :finish err;
        var found_x = false;
        var found_y = false;
        for (vars) |v| {
            if (v.name == "x") {
                found_x = true;
                #expect(v.is_param) catch |err| break :finish err;
                #expect(v.text == "1") catch |err| break :finish err;
                #expect(v.type_name == "u32") catch |err| break :finish err;
            }
            if (v.name == "y") {
                found_y = true;
                #expect(v.text == "2") catch |err| break :finish err;
            }
        }
        #expect(found_x and found_y) catch |err| break :finish err;
        for (vars) |v| {
            if (v.name == "tag") (#expect(v.text.contains("dbg-tag") and v.text.contains("len=7")) catch |err| break :finish err);
            if (v.name == "half") (#expect(v.text == "2.5") catch |err| break :finish err);
            if (v.name == "pair") {
                #expect(v.text == "{ a = 7, b = true }") catch |err| break :finish err;
                #expect((d.evaluate(a, vars, "pair.a") catch |err| break :finish err).text == "7") catch |err| break :finish err;
                #expect((d.evaluate(a, vars, "pair.b") catch |err| break :finish err).text == "true") catch |err| break :finish err;
            }
        }
        // 行断点：解析到的地址回头查，就是这一行（不靠“后面会不会执行到”，各台机器上编出来的指令顺序不同）
        const rid = d.break_line("debugger.bsl", l2) catch |err| break :finish err;
        #expect(d.locate(a, d.break_addr(rid).?).?.line == l2) catch |err| break :finish err;
        d.clear_break(rid);
        // 继续：先拿掉第一个断点（已经过了），再停在第二个函数开头
        d.clear_break(id);
        const id2 = d.break_function("debuggee_two") catch |err| break :finish err;
        const ev2 = d.resume() catch |err| break :finish err;
        #expect(ev2 == .breakpoint) catch |err| break :finish err;
        #expect(ev2.breakpoint == id2) catch |err| break :finish err;
        #expect(d.location(a).?.func.contains("debuggee_two")) catch |err| break :finish err;
        d.clear_break(id2);
        // 跑到结束：退出码 0（测试通过）
        const ev3 = d.resume() catch |err| break :finish err;
        #expect(ev3 == .exited) catch |err| break :finish err;
        #expect(ev3.exited == 0) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

fn std_trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and s[a] == ' ') a += 1;
    while (b > a and s[b - 1] == ' ') b -= 1;
    return s[a..b];
}

test "调试器：条件断点和忽略次数（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    const failed_with: ?anyerror = finish: {
        const a = arena.allocator();
        const me = (io.process.exe_path(a) catch |err| break :finish err).?;
        // 条件不成立：一路跑到退出
        {
            var d = launch(a, me, "debuggee target") catch |err| break :finish err;
            const id = d.break_function_body("debuggee_two") catch |err| { d.deinit(); break :finish err; };
            d.set_condition(id, "x == 99") catch |err| { d.deinit(); break :finish err; };
            const ev = d.resume() catch |err| { d.deinit(); break :finish err; };
            #expect(ev == .exited) catch |err| { d.deinit(); break :finish err; };
            #expect(ev.exited == 0) catch |err| { d.deinit(); break :finish err; };
            d.deinit();
        }
        // 条件成立：停下，形参 x 就是 2
        {
            var d = launch(a, me, "debuggee target") catch |err| break :finish err;
            const id = d.break_function_body("debuggee_two") catch |err| { d.deinit(); break :finish err; };
            d.set_condition(id, "x >= 2") catch |err| { d.deinit(); break :finish err; };
            const ev = d.resume() catch |err| { d.deinit(); break :finish err; };
            #expect(ev == .breakpoint) catch |err| { d.deinit(); break :finish err; };
            const vars = d.locals(a) catch |err| { d.deinit(); break :finish err; };
            var got = false;
            for (vars) |v| {
                if (v.name == "x") {
                    got = true;
                    #expect(v.text == "2") catch |err| { d.deinit(); break :finish err; };
                }
            }
            #expect(got) catch |err| { d.deinit(); break :finish err; };
            d.deinit();
        }
        // 忽略第一次命中：这个函数只调一次，所以不会停
        {
            var d = launch(a, me, "debuggee target") catch |err| break :finish err;
            const id = d.break_function_body("debuggee_two") catch |err| { d.deinit(); break :finish err; };
            d.set_ignore(id, 1);
            const ev = d.resume() catch |err| { d.deinit(); break :finish err; };
            #expect(ev == .exited) catch |err| { d.deinit(); break :finish err; };
            d.deinit();
        }
        break :finish null;
    };
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "调试器：观察点（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const me = (io.process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var d = launch(a, me, "debuggee target") catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        _ = d.break_function_body("debuggee_three") catch |err| break :finish err;
        const ev = d.resume() catch |err| break :finish err;
        #expect(ev == .breakpoint) catch |err| break :finish err;
        // 找局部变量 acc 的地址，盯住它的写
        var addr: u64 = 0;
        for (d.locals(a) catch |err| break :finish err) |v| {
            if (v.name == "acc") addr = v.address;
        }
        #expect(addr != 0) catch |err| break :finish err;
        const wid = d.watch(addr, 4, .write) catch |err| break :finish err;
        // 断点在函数体开头（var acc = 0 之前）：之后 acc 被写三次：0、x + 10（15）、acc + 1（16）
        for ([_]u8{ 0, 15, 16 }) |want| {
            const evw = d.resume() catch |err| break :finish err;
            #expect(evw == .watchpoint) catch |err| break :finish err;
            #expect(evw.watchpoint == wid) catch |err| break :finish err;
            const cur = d.read(a, addr, 4) catch |err| break :finish err;
            #expect(cur[0] == want) catch |err| break :finish err;
        }
        d.clear_watch(wid);
        const ev4 = d.resume() catch |err| break :finish err;
        #expect(ev4 == .exited) catch |err| break :finish err;
        #expect(ev4.exited == 0) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "调试器：别的线程里命中断点、切线程、局部变量和调用栈（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    const a = arena.allocator();
    const me = (io.process.exe_path(a) catch |err| { arena.deinit(); return err; }).?;
    var d = launch(a, me, "debuggee target") catch |err| { arena.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        const id = d.break_function_body("debuggee_thread") catch |err| break :finish err;
        const ev = d.resume() catch |err| break :finish err;
        #expect(ev == .breakpoint) catch |err| break :finish err;
        #expect(ev.breakpoint == id) catch |err| break :finish err;
        // 停下的是新起的那个线程，不是主线程
        #expect(d.current_thread() != d.main_tid) catch |err| break :finish err;
        const here = d.location(a).?;
        #expect(here.func.contains("debuggee_thread")) catch |err| break :finish err;
        var found = false;
        for (d.locals(a) catch |err| break :finish err) |v| {
            if (v.name == "x") {
                found = true;
                #expect(v.text == "4") catch |err| break :finish err;
            }
        }
        #expect(found) catch |err| break :finish err;
        const bt = d.backtrace(a, 16) catch |err| break :finish err;
        #expect(bt.len >= 2) catch |err| break :finish err;
        #expect(d.locate(a, bt[0]).?.func.contains("debuggee_thread")) catch |err| break :finish err;
        // 线程列表里有主线程和这个线程；切回主线程，再切回来
        const tids = d.threads(a) catch |err| break :finish err;
        #expect(tids.len >= 2) catch |err| break :finish err;
        const worker = d.current_thread();
        d.select_thread(d.main_tid) catch |err| break :finish err;
        #expect(d.current_thread() == d.main_tid) catch |err| break :finish err;
        // 主线程在等工作线程。即使在 Linux 上也必须能读它，而非只有线程号。
        #expect((d.pc() catch |err| break :finish err) != 0) catch |err| break :finish err;
        #expect((d.backtrace(a, 8) catch |err| break :finish err).len != 0) catch |err| break :finish err;
        d.select_thread(worker) catch |err| break :finish err;
        #expect(d.current_thread() == worker) catch |err| break :finish err;
        d.clear_break(id);
        d.select_thread(d.main_tid) catch |err| break :finish err; // 不切回去也能继续原来的事件
        const ev2 = d.resume() catch |err| break :finish err;
        #expect(ev2 == .exited) catch |err| break :finish err;
        #expect(ev2.exited == 0) catch |err| break :finish err;
        break :finish null;
    };
    d.deinit();
    arena.deinit();
    if (failed_with) |failure| return failure;
}
