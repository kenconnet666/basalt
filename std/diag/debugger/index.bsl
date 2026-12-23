//*
Windows / Linux x86_64 本地调试器。平台层负责进程控制、断点、寄存器、内存和栈展开；符号来自 PDB 或 DWARF。
通过事件驱动命令行和编辑器。切换线程只改变查看的位置，继续运行时总是应答上一次事件。

    var d = try debugger.launch(a, "app.exe", "");
    // 用完后调用 d.deinit()，提前返回也要释放。
    _ = try d.break_function("main");
    const ev = try d.resume();   // .breakpoint：停在 main 的开头
    const here = d.location(a).!; // 函数、源文件、行
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList, HashMap};
import ..sym.frame.{Frame, TypeInfo, offset_address};
import ..sym.pe;
import ..sym.elf;
import ..sym.macho;
import ..sym.pdb.{Pdb};
import ..sym.dwarf.{Dwarf};
import ..sym.unwind;
import ..sym.eh_frame;
import .debugserver;
pub import .profile;
import ..minidump;
import std.core.mem.owners;

// 一个映像的地址范围和它的 .eh_frame
pub const EhMod = struct {
    lo: u64,
    hi: u64,
    path: []u8,
    bytes: []u8,
    live: bool = true,
    section: ?eh_frame.Section = null,
    fdes: []eh_frame.Fde = &.{}
};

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

    fn atom(self: *Expression, depth: u32) !i64 {
        if (depth >= 48) return error.bad_state;
        if (self.take("(")) {
            const n = try self.sum(depth + 1);
            if (!self.take(")")) return error.bad_state;
            return n;
        }
        if (self.take("-")) return #checked_sub(0 as i64, try self.atom(depth + 1)) ?? return error.bad_state;
        if (self.take("+")) return self.atom(depth + 1);
        var i: usize = 0;
        for ch in self.rest {
            if (!(ch >= '0' and ch <= '9'
                or ch >= 'a' and ch <= 'z'
                or ch >= 'A' and ch <= 'Z'
                or ch == '_'
                or ch == '.'
                or ch == '['
                or ch == ']'
                or ch >= 128))
                break;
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
            while (try path.next()) |_| {}
            return 0;
        }
        const vars = self.vars.!;
        const local = try self.d.evaluate(self.a, vars, word);
        if (local.text == "true") return 1;
        if (local.text == "false") return 0;
        return fmt.parse_int(i64, local.text, 0) catch return error.bad_state;
    }

    fn product(self: *Expression, depth: u32) !i64 {
        var x = try self.atom(depth);
        while (true) {
            if (self.take("*")) {
                const y = try self.atom(depth);
                if (self.vars != null) x = #checked_mul(x, y) ?? return error.bad_state;
            } else {
                const div = self.take("/");
                if (!div and !self.take("%")) return x;
                const y = try self.atom(depth);
                if (self.vars == null) continue;
                if (y == 0 or (x == -9223372036854775808 and y == -1)) return error.bad_state;
                x = if (div) x / y else x % y;
            }
        }
    }

    fn sum(self: *Expression, depth: u32) !i64 {
        var x = try self.product(depth);
        while (true) {
            const add = self.take("+");
            if (!add and !self.take("-")) return x;
            const y = try self.product(depth);
            if (self.vars != null) x = (if (add) #checked_add(x, y) else #checked_sub(x, y)) ?? return error.bad_state;
        }
    }

    fn comparison(self: *Expression, left: i64) !?bool {
        const op = if (self.take("==")) CondOp.eq
            else if (self.take("!=")) CondOp.ne
            else if (self.take("<=")) CondOp.le
            else if (self.take(">=")) CondOp.ge
            else if (self.take("<")) CondOp.lt
            else if (self.take(">")) CondOp.gt
            else return null;
        const right = try self.sum(0);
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
    // 这一层的通用寄存器（编号照平台：Windows 是 CONTEXT 里的先后，Linux 是 DWARF 的）和其中哪些知道：最里层全知道，
    // 外层只有调用前后不变的那几个（展开栈时一层层还原）。发布版的变量多半在它们里面
    regs: [16]u64 = #zero([16]u64),
    known: u16 = 0,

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
    elf_image: ?elf.Elf = null, // ELF 的符号表：没有 DWARF 的函数（运行时里汇编写的跳板）退回这里取名字；借用 files 里的字节
    macho_image: ?macho.MachO = null, // 同上，macOS：dSYM 里的符号表
    macho_uuid: [16]u8 = undefined, // 只在已匹配 dSYM 的符号上读取
    elf_dyn: bool = false, // Linux：可执行文件是 ET_DYN（PIE）
    files: RawList([]u8) = .{},

    pub fn deinit(self: *Symbols) void {
        if (self.pdb) |*p| p.deinit();
        if (self.dwarf) |*w| w.deinit();
        if (self.image) |*i| i.deinit(self.a);
        if (self.macho_image) |*m| m.deinit(self.a);
        for f in self.files.items { mem.free(self.a, f); }
        self.files.deinit(self.a);
    }
};

// 全局变量在进程里的地址、类型号
pub const DataAt = struct { address: u64, type_index: u32 };
pub const GlobalAt = struct { symbols: *Symbols, at: DataAt };
const GlobalPath = struct { value: LocalValue, rest: []const u8 }; // rest：名字后面还没走的路径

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
    tids: RawList(u32) = .{}, // 进程里现在的线程
    fresh_tids: RawList(u32) = .{}, // Linux：clone 事件到了、初始的 SIGSTOP 还没到的新线程
    parked: RawList(u32) = .{}, // 其他暂停的线程（Linux 停下检查时、Windows 临时移除断点时）
    delayed: RawList(ThreadStop) = .{}, // 收其他线程时遇到的真实断点、信号和线程事件
    stop_sent: RawList(u32) = .{}, // 发出暂停后，先撞上真实事件的线程还会再收到一次 SIGSTOP
    thandles: RawList(isize) = .{}, // Windows：和 tids 一一对应的线程句柄
    loader_pending: bool = true, // 系统在程序入口前给的第一个断点还没遇到
    primary: Symbols,
    libraries: RawList(*Symbols) = .{},
    mem_fd: i32 = -1, // Linux：/proc/<pid>/mem
    eh_mods: RawList(EhMod) = .{}, // Linux：进程里各个映像的 .eh_frame（第一次展开栈时按 /proc/<pid>/maps 读）
    eh_loaded: bool = false,
    pending_sig: u32 = 0, // Linux：上次停在这个信号上，继续时交还
    // 状态
    bps: RawList(Breakpoint) = .{},
    watches: RawList(Watch) = .{},
    next_id: u32 = 1,
    at_bp: ?u64 = null, // 现在停在这个断点的地址上（继续前要先越过它）
    pending_exception: bool = false, // 继续时处理上次的异常。Windows / Linux 交回程序，Apple ARM64 越过调试停点
    stepping_over: ?u64 = null, // 单步越过断点，越过后重新插回
    done: bool = false,
    // 采样时（profile.bsl）：栈的一份拷贝、代码和异常表的页，展开栈先在这些里面找
    view: []const u8 = &.{},
    view_base: u64 = 0,
    view_room: []u8 = &.{},
    cache_code: bool = false,
    code_pages: HashMap(u64, []u8) = .{},
    dump: ?*minidump.Opened = null, // 看的是一份转储（open_dump）
    observing: bool = false, // 只是从外面看（observe），不是它的调试器
    interrupt_pending: u32 = 0, // 控制线程只写这个原子量，事件线程识别到主动暂停再清掉
    module_bases: RawList(u64) = .{}, // 进程里的模块（主映像、DLL）：展开栈要它们的异常表
    mods: RawList(unwind.Module) = .{}, // module_bases 里读过异常表的

    pub fn deinit(self: *Debugger) void {
        os_close(self);
        if (self.output) |f| f.close(io.blocking());
        if (self.dump) |x| {
            x.deinit();
            mem.destroy(self.a, x);
        }
        self.primary.deinit();
        for lib in self.libraries.items {
            lib.deinit();
            mem.destroy(lib.a, lib);
        }
        self.libraries.deinit(self.a);
        for b in self.bps.items {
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
        for mod in self.eh_mods.items {
            mem.free(mem.c_allocator(), mod.bytes);
            mem.free(mem.c_allocator(), mod.fdes);
            mem.free(mem.c_allocator(), mod.path);
        }
        self.eh_mods.deinit(self.a);
        for *m in self.mods.items { m.deinit(self.a); }
        for x in self.code_pages { mem.free(self.a, x.value); }
        self.code_pages.deinit(self.a);
        self.mods.deinit(self.a);
        self.module_bases.deinit(self.a);
    }

    fn symbols(self: *Debugger, pc_now: u64) *Symbols {
        if (builtin.os == .macos and !self.eh_loaded and (pc_now < self.primary.lo or pc_now >= self.primary.hi))
            os_refresh(self);
        for lib in self.libraries.items {
            if (lib.lo <= pc_now and pc_now < lib.hi) return lib;
        }
        return &self.primary;
    }

    fn find_function(self: *Debugger, name: []const u8) !u64 {
        if (try os_find_function(&self.primary, name)) |addr| return addr;
        os_refresh(self);
        for lib in self.libraries.items {
            if (os_find_function(lib, name) catch null) |addr| return addr;
        }
        return error.not_found;
    }

    // 名字开头的几段是全局变量（最后一段也行："counter"、"app.counter.x"）：它的值和剩下的路径
    fn global(self: *Debugger, out: mem.Allocator, text: []const u8) ?GlobalPath {
        for i in [1 .. text.len + 1) {
            if (i != text.len and text[i] != '.' and text[i] != '[') continue;
            const name = std_trim(text[0..i]);
            if (self.find_global(name)) |g| {
                const ti = os_type_info(g.symbols, out, g.at.type_index) catch return null;
                const v = read_value(self, g.symbols, out, name, false, g.at.address, ti, g.at.type_index);
                return .{ .value = v, .rest = text[i..] };
            }
            if (i != text.len and text[i] == '[') return null;
        }
        return null;
    }

    pub fn find_global(self: *Debugger, name: []const u8) ?GlobalAt {
        if (os_find_global(&self.primary, name) catch null) |at| return .{ .symbols = &self.primary, .at };
        for lib in self.libraries.items {
            if (os_find_global(lib, name) catch null) |at| return .{ .symbols = lib, .at };
        }
        return null;
    }

    fn find_line(self: *Debugger, a: mem.Allocator, file: []const u8, line: u32, all: *RawList(u64)) !u64 {
        if (try os_find_line(&self.primary, file, line, a, all)) |addr| return addr;
        os_refresh(self);
        for lib in self.libraries.items {
            all.clear();
            if (os_find_line(lib, file, line, a, all) catch null) |addr| return addr;
        }
        return error.not_found;
    }

    // 地址（进程里的）→ 符号
    fn locations(self: *Debugger, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) void {
        frames.clear();
        if (os_locations(self.symbols(addr), out, addr, frames)) return;
        frames.clear();
        if (!self.eh_loaded) {
            os_refresh(self);
            if (os_locations(self.symbols(addr), out, addr, frames)) return;
            frames.clear();
        }
        if (os_export_name(self, out, addr)) |name| frames.push(out, .{ .func = name });
    }

    /// 这个地址是哪几个函数（内联进来的各算一层，最里层在前）；查不到是空的
    pub fn frames_of(self: *Debugger, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) void {
        self.locations(out, addr, frames);
    }

    pub fn locate(self: *Debugger, out: mem.Allocator, addr: u64) ?Frame {
        var frames: RawList(Frame) = .{};
        defer frames.deinit(out);
        self.locations(out, addr, &frames);
        return if (frames.items.len == 0) null else frames.items[0];
    }

    // 显示、切帧和分页都在展开内联链后计数。符号文本与结果一起放在调用者的临时 arena。
    pub fn source_stack(self: *Debugger, out: mem.Allocator, max: usize) ![]SourceFrame {
        if (max == 0) return &.{};
        const physical = try self.stack(out, max);
        defer mem.free(out, physical);
        return self.describe(out, physical, max);
    }

    /// 一串栈帧配上函数、文件、行；内联进来的也各算一层
    pub fn describe(self: *Debugger, out: mem.Allocator, physical: []const StackFrame, max: usize) ![]SourceFrame {
        var chain: RawList(Frame) = .{};
        defer chain.deinit(out);
        var result = List(SourceFrame).init(out);
        errdefer result.deinit();
        for state, i in physical, [0..) {
            self.locations(out, state.source_pc(i), &chain);
            if (chain.items.len == 0) result.push(.{ .state, .physical = i });
            for loc in chain.items {
                result.push(.{ .state, .physical = i, .loc });
                if (result.items.len == max) break;
            }
            if (result.items.len == max) break;
        }
        return result.to_owned_slice();
    }

    // 在函数上下断点（名字或名字最后一段）；断点打在函数的第一条指令上
    pub fn break_function(self: *Debugger, name: []const u8) !u32 {
        return self.add_break(try self.find_function(name));
    }

    // 在函数体开头（跳过序言，帧指针、形参都建好了：局部变量和形参的值这时才读得对）下断点；条件断点用这个
    pub fn break_function_body(self: *Debugger, name: []const u8) !u32 {
        const entry = try self.find_function(name);
        return self.add_break((try os_body_addr(self.symbols(entry), entry)) ?? entry);
    }

    // 给断点加条件：`name == 5`、`n >= 10`、`x != 0`（局部变量或形参，和整数比；布尔当 0 / 1）；条件不成立时 resume 自动继续
    pub fn set_condition(self: *Debugger, id: u32, text: []const u8) !void {
        var expr = Expression{ .d = self, .a = self.a, .vars = null, .rest = text };
        const left = try expr.sum(0);
        if ((try expr.comparison(left)) == null) return error.bad_state;
        for *b in self.bps.items {
            if (b.id != id or b.secondary) continue;
            const copy = mem.dupe(self.a, u8, text);
            if (b.condition.len != 0) mem.free(self.a, b.condition);
            b.condition = copy;
            return;
        }
        return error.not_found;
    }

    // 观察点：盯住 addr 起 len（1、2、4、8）字节，被写（或读写）以后停在那条指令后面；硬件调试寄存器，最多 4 个，作用于进程中的线程
    pub fn watch(self: *Debugger, addr: u64, len: u8, kind: WatchKind) !u32 {
        if (len != 1 and len != 2 and len != 4 and len != 8) return error.bad_state;
        if (addr % len != 0) return error.bad_state; // 硬件要求对齐
        var slot: u8 = 0;
        while (slot < 4) : (slot += 1) {
            var used = false;
            for w in self.watches.items { used = used or w.slot == slot; }
            if (!used) break;
        }
        if (slot == 4) return error.bad_state;
        const id = self.next_id;
        self.next_id += 1;
        const w = Watch{ .id, .slot, .addr, .len, .kind };
        try os_set_watch(self, w, true);
        self.watches.push(self.a, w);
        return id;
    }

    pub fn clear_watch(self: *Debugger, id: u32) void {
        for w, i in self.watches.items, [0..) {
            if (w.id != id) continue;
            os_set_watch(self, w, false) catch {};
            _ = self.watches.swap_remove(i);
            return;
        }
    }

    // 进程里现在的线程（线程号）；停下的那个（最近一次事件的线程）是 current_thread
    pub fn threads(self: *Debugger, a: mem.Allocator) []u32 {
        return mem.dupe(a, u32, self.tids.items);
    }

    pub fn current_thread(self: *const Debugger) u32 {
        return self.tid;
    }

    // 切换查看的线程；继续和单步仍须应答原来的事件
    pub fn select_thread(self: *Debugger, tid: u32) !void {
        for t in self.tids.items {
            if (t == tid) {
                self.tid = tid;
                return;
            }
        }
        return error.not_found;
    }

    // 前 n 次命中不停
    pub fn set_ignore(self: *Debugger, id: u32, n: u32) void {
        for *b in self.bps.items {
            if (b.id == id and !b.secondary) b.ignore = n;
        }
    }

    // 在源文件（路径结尾对得上）的某一行上下断点；这一行没有代码时落在后面最近有代码的行
    pub fn break_line(self: *Debugger, file: []const u8, line: u32) !u32 {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        var all: RawList(u64) = .{};
        defer all.deinit(arena.allocator());
        const addr = try self.find_line(arena.allocator(), file, line, &all);
        if (self.break_at(addr)) |id| return id;
        const id = try self.add_break(addr);
        errdefer self.clear_break(id);
        for other in all.items {
            if (other == addr or self.break_at(other) != null) continue;
            try self.insert_break(other, id, true);
        }
        return id;
    }

    pub fn break_at(self: *const Debugger, addr: u64) ?u32 {
        for b in self.bps.items { if (b.addr == addr) return b.id; }
        return null;
    }

    fn insert_break(self: *Debugger, addr: u64, id: u32, secondary: bool) !void {
        var bp = Breakpoint{ .id, .addr, .saved = 0, .inserted = false, .secondary };
        try os_insert(self, &bp);
        self.bps.push(self.a, bp);
    }

    fn add_break(self: *Debugger, addr: u64) !u32 {
        if (self.break_at(addr)) |id| return id;
        const id = self.next_id;
        try self.insert_break(addr, id, false);
        self.next_id += 1;
        return id;
    }

    // 映像已被卸载，原地址可能重用；丢掉断点时不能再向原地址写保存的指令。
    pub fn forget_range(self: *Debugger, lo: u64, hi: u64) void {
        // 同一映像内的多个落点可能一起失效，先把它们全部标为已卸载。
        for *b in self.bps.items { if (b.addr >= lo and b.addr < hi) b.inserted = false; }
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
        for b in self.bps.items { if (b.id == id and !b.secondary) return b.addr; }
        return null;
    }

    // 唯一允许在等待事件时由另一个线程调用的操作，调用者在返回前要保证进程句柄有效。
    pub fn interrupt(self: *Debugger) !void {
        if (#atomic_cmpxchg(&self.interrupt_pending, 0, 1, .acq_rel, .acquire) != null) return;
        if (!os_interrupt(self)) {
            #atomic_store(&self.interrupt_pending, 0, .release);
            return error.system_error;
        }
    }

    // 运行到下一个断点、异常或者退出
    pub fn resume(self: *Debugger) !Event {
        while (true) {
            const ev = try self.advance(false);
            switch (ev) {
                .breakpoint => |id| if (!(self.should_stop(id))) continue,
                .watchpoint => {}, // 条件不成立 / 还在忽略的次数里：接着跑（os_resume 会先越过这个断点）
                else => {},
            }
            return ev;
        }
    }

    fn should_stop(self: *Debugger, id: u32) bool {
        var idx: ?usize = null;
        for b, i in self.bps.items, [0..) {
            if (b.id == id and !b.secondary) idx = i;
        }
        const bp = &self.bps.items[idx ?? return true];
        bp.hits += 1;
        if (bp.hits <= bp.ignore) return false;
        if (bp.condition.len == 0) return true;
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const vars = self.locals(arena.allocator()) catch return true; // 读不到变量：停下，让人看
        var expr = Expression{ .d = self, .a = arena.allocator(), .vars, .rest = bp.condition };
        const left = expr.sum(0) catch return true;
        return (expr.comparison(left) catch return true) ?? true;
    }

    pub fn expression(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !Evaluation {
        if (self.evaluate(out, vars, input)) |v| {
            return .{ .text = v.text, .type_name = v.type_name, .local = v };
        } else |_| {}
        var expr = Expression{ .d = self, .a = out, .vars, .rest = input };
        const n = try expr.sum(0);
        if (try expr.comparison(n)) |yes| return .{ .text = if (yes) "true" else "false", .type_name = "bool" };
        if (std_trim(expr.rest).len != 0) return error.bad_state;
        return .{ .text = fmt.alloc_print(out, $"{n}"), .type_name = "i64" };
    }

    fn advance(self: *Debugger, single: bool) !Event {
        if (single and self.tid != self.event_tid) return error.bad_state;
        self.tid = self.event_tid;
        const ev = try os_resume(self, single);
        if (!single and (builtin.os == .linux or builtin.os == .macos)) self.eh_loaded = false;
        self.event_tid = self.tid;
        return ev;
    }

    // 执行一条指令
    pub fn step(self: *Debugger) !Event {
        return self.advance(true);
    }

    // 临时断点只由这次单步持有，途中碰到用户断点、观察点或异常时原样报告。
    fn run_to(self: *Debugger, addr: u64) !Event {
        if (self.break_at(addr) != null) return self.resume();
        const id = try self.add_break(addr);
        defer self.clear_break(id);
        const tid = self.event_tid;
        while (true) {
            const ev = try self.resume();
            if (ev != .breakpoint or ev.breakpoint != id) return ev;
            if (self.event_tid == tid) return .stepped;
        }
    }

    pub fn step_out(self: *Debugger, out: mem.Allocator) !Event {
        if (self.tid != self.event_tid) return error.bad_state;
        const frames = try self.backtrace(out, 2);
        defer mem.free(out, frames);
        if (frames.len < 2 or frames[1] == 0) return error.not_found;
        return self.run_to(frames[1]);
    }

    pub fn step_line(self: *Debugger, out: mem.Allocator) !Event {
        return self.source_step(out, false);
    }

    pub fn next_line(self: *Debugger, out: mem.Allocator) !Event {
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

    fn source_step(self: *Debugger, out: mem.Allocator, over: bool) !Event {
        const start = self.locate(out, try self.pc());
        var scratch = mem.Arena.init(mem.c_allocator());
        defer scratch.deinit();
        const t = scratch.allocator();
        for _ in [0..1000000) {
            scratch.reset();
            const before = try self.pc();
            const sp = try self.reg(.rsp);
            const ev = try self.step();
            if (ev != .stepped) return ev;
            const pc_after = try self.pc();
            if (self.call_return(before, sp, pc_after)) |ret| {
                // 步过和无符号的调用跑到返回地址；步入停在序言之后，参数已经可读。
                if (!over) {
                    if (self.locate(t, pc_after)) |entry| {
                        if (entry.file.len != 0) {
                            const body = (try os_body_addr(self.symbols(pc_after), pc_after)) ?? return ev;
                            const loc = self.locate(t, body) ?? return ev;
                            if (body <= pc_after or loc.func != entry.func) return ev;
                            return self.run_to(body);
                        }
                    }
                }
                const back = try self.run_to(ret);
                if (back != .stepped) return back;
            }
            const now = self.locate(t, try self.pc()) ?? continue;
            if (now.line == 0) continue;
            if (start == null or now.line != start.line or now.func != start.func or now.file != start.file) return ev;
        }
        return error.bad_state;
    }

    pub fn pc(self: *Debugger) !u64 {
        return os_reg(self, .rip);
    }

    pub fn reg(self: *Debugger, r: Reg) !u64 {
        return os_reg(self, r);
    }

    pub fn read(self: *Debugger, a: mem.Allocator, addr: u64, n: usize) ![]u8 {
        return os_read(self, a, addr, n);
    }

    // 当前线程的调用栈：每一帧的指令地址（第 0 帧是现在的 rip，后面是各层的返回地址）。Windows 按 .pdata 的展开信息走（穿过系统库）；Linux 按帧指针链走
    pub fn backtrace(self: *Debugger, a: mem.Allocator, max: usize) ![]u64 {
        const frames = try self.stack(a, max);
        defer mem.free(a, frames);
        const pcs = mem.alloc(a, u64, frames.len);
        for f, i in frames, [0..) { pcs[i] = f.pc; }
        return pcs;
    }

    pub fn stack(self: *Debugger, a: mem.Allocator, max: usize) ![]StackFrame {
        return os_stack(self, a, max);
    }

    // 当前停下的函数里此刻有效的局部变量和形参：名字、类型名、值的文字（基本类型按值、指针是地址、[]u8 是字符串、结构体按字段展开）
    pub fn locals(self: *Debugger, out: mem.Allocator) ![]LocalValue {
        const frame = try os_frame(self);
        const site = if (self.locate(out, frame.pc)) |loc| loc.site else 0;
        return os_locals(self, self.symbols(frame.pc), out, frame.pc, &frame, site);
    }

    pub fn locals_at(
        self: *Debugger, out: mem.Allocator, frame: StackFrame, index: usize, site: usize = 0
    ) ![]LocalValue {
        const pc = frame.source_pc(index);
        return os_locals(self, self.symbols(pc), out, pc, &frame, site);
    }

    // 数组的地址和元素类型在引用中固定。切片保存的是头部地址，请求一页时重新读取一次。
    fn indexed(self: *Debugger, out: mem.Allocator, parent: ValueRef) !Indexed {
        if (parent.count == 0) return error.not_found;
        if (parent.element != 0) {
            const ty = try os_type_info(parent.symbols, out, parent.element);
            if (ty.size == 0 or parent.size % ty.size != 0 or parent.size / ty.size != parent.count)
                return error.no_symbols;
            return .{ .address = parent.address, .element = parent.element, .ty };
        }
        const ti = try os_type_info(parent.symbols, out, parent.type_index);
        var header: [16]u8 = undefined;
        if (!os_mem_read(self, parent.address, &header)) return error.bad_state;
        if (le_u64(header[8..]) != parent.count) return error.bad_state;
        return slice_info(parent.symbols, out, ti, parent.type_index, &header) ?? return error.no_symbols;
    }

    fn element(self: *Debugger, out: mem.Allocator, parent: ValueRef, index: usize) !LocalValue {
        if (index >= parent.count) return error.not_found;
        const view = try self.indexed(out, parent);
        return view.read(self, out, parent.symbols, index);
    }

    // 只读取编辑器请求的页，单次最多 4096 项。
    pub fn elements(self: *Debugger, out: mem.Allocator, parent: ValueRef, start: usize, count: usize) ![]LocalValue {
        const available = (parent.count as usize) -| start;
        const n = if (count == 0) available else #min(count, available);
        if (n == 0) return &.{};
        if (n > 4096) return error.bad_state;
        const view = try self.indexed(out, parent);
        const values = mem.alloc(out, LocalValue, n);
        errdefer mem.free(out, values);
        for *v, i in values, [0..) { v.* = try view.read(self, out, parent.symbols, start + i); }
        return values;
    }

    // 按调试信息里的偏移和类型读字段，不解析展示给人的字符串。
    pub fn children(self: *Debugger, out: mem.Allocator, parent: ValueRef) ![]LocalValue {
        if (parent.element != 0) return self.elements(out, parent, 0, 0);
        const fields = try os_fields(parent.symbols, out, parent.type_index);
        var values = List(LocalValue).init(out);
        for field in fields {
            const ti = os_type_info(parent.symbols, out, field.type_index) catch continue;
            if (field.offset > parent.size or ti.size > parent.size - field.offset) continue;
            const addr = parent.address +% field.offset;
            if (addr < parent.address) continue;
            values.push(read_value(self, parent.symbols, out, field.name, false, addr, ti, field.type_index));
        }
        return values.to_owned_slice();
    }

    // 命令行、条件断点和 DAP 共用只读求值。数组和切片只接受非负十进制常量下标。
    pub fn evaluate(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, expression: []const u8) !LocalValue {
        var path = ValuePath{ .rest = std_trim(expression) };
        var current: ?LocalValue = null;
        while (try path.next()) |part| {
            switch (part) {
                .index => |i| current = try self.element(out, (current ?? return error.not_found).ref, i),
                .name => |name| {
                    var scope = vars;
                    if (current) |parent| {
                        if (!parent.expandable or parent.ref.element != 0) return error.not_found;
                        scope = try self.children(out, parent.ref);
                    }
                    current = null;
                    for v in scope {
                        if (v.name == name) {
                            current = v;
                            break;
                        }
                    }
                    if (current == null and path.depth == 1) { // 不是局部的：全局变量
                        const g = self.global(out, std_trim(expression)) ?? return error.not_found;
                        current = g.value;
                        path.rest = std_trim(g.rest);
                    }
                    if (current == null) return error.not_found;
                },
            }
        }
        return current ?? return error.not_found;
    }

    // 现在停在哪（函数、文件、行）
    pub fn location(self: *Debugger, out: mem.Allocator) ?Frame {
        return self.locate(out, self.pc() catch return null);
    }
};

// 只有地址和类型号可以跨请求保存；名字、格式化后的文字都在这一次请求的分配器里。
// element 非零表示固定数组；切片保留 ptr 和 len 两个具名字段，count 为可按下标读取的长度。
pub const ValueRef = struct {
    symbols: *Symbols,
    address: u64,
    type_index: u32,
    size: u32,
    element: u32 = 0,
    count: u32 = 0
};

const ValuePath = struct {
    rest: []const u8,
    depth: u32 = 0,
    const Part = union(enum) { name: []const u8, index: usize };

    fn next(self: *ValuePath) !?Part {
        if (self.rest.len == 0) return null;
        if (self.depth >= 64) return error.bad_state;
        self.depth += 1;
        if (self.depth > 1) {
            if (self.rest[0] == '[') {
                const close = self.rest.index_of_byte(']') ?? return error.bad_state;
                const digits = self.rest[1..close];
                if (digits.len == 0) return error.bad_state;
                for c in digits { if (c < '0' or c > '9') return error.bad_state; }
                const index = fmt.parse_int(usize, digits, 10) catch return error.bad_state;
                self.rest = std_trim(self.rest[close + 1 ..]);
                return .{ .index = index };
            }
            if (self.rest[0] != '.') return error.bad_state;
            self.rest = std_trim(self.rest[1..]);
        }
        var end: usize = 0;
        for ch in self.rest {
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
    lost: bool = false, // 优化掉了：调试信息里有这个变量，此刻哪里都没有它的值
};

// 优化过的程序里常见：变量还在作用域里，值已经没有了（用完就被覆盖、算进别的式子里）。列出名字、说明白，不能当它不存在
pub fn lost_value(symbols: *Symbols, name: []const u8, param: bool, ti: TypeInfo, index: u32) LocalValue {
    return .{ .name, .type_name = ti.name, .is_param = param, .address = 0, .in_register = true, .lost = true,
        .text = "<optimized out>",
        .expandable = false, .ref = .{ .symbols, .address = 0, .type_index = index, .size = ti.size } };
}

// 拆成两半放在两个寄存器里的 16 字节的值（切片的 ptr、len）
pub fn register_pair(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32,
    lo: u64, hi: u64
) LocalValue {
    if (ti.size != 16) return lost_value(symbols, name, param, ti, index);
    var storage: [16]u8 = undefined;
    mem.write(u64, &storage, lo, .little);
    mem.write(u64, storage[8..].ptr, hi, .little);
    var v = lost_value(symbols, name, param, ti, index);
    v.lost = false;
    v.text = format_value(d, symbols, out, ti, index, &storage, 0);
    return v;
}

// 只使用通用寄存器里有完整表示的标量。没有可观察的内存地址。
pub fn register_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32,
    bits: u64
) LocalValue {
    if (ti.size == 0 or ti.size > 8 or ti.kind == .aggregate or ti.kind == .array)
        return lost_value(symbols, name, param, ti, index);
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

    fn read(self: Indexed, d: *Debugger, out: mem.Allocator, symbols: *Symbols, index: usize) !LocalValue {
        const offset = #checked_mul(index as u64, self.ty.size as u64) ?? return error.bad_state;
        const addr = #checked_add(self.address, offset) ?? return error.bad_state;
        const name = fmt.alloc_print(out, $"[{index}]");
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
    if (fs.len != 2 or fs[0].name != "ptr" or fs[0].offset != 0 or fs[1].name != "len" or fs[1].offset != 8)
        return null;
    const ptr = os_type_info(symbols, out, fs[0].type_index) catch return null;
    const len = os_type_info(symbols, out, fs[1].type_index) catch return null;
    if (ptr.kind != .pointer or ptr.size != 8 or ptr.target == 0 or len.kind != .unsigned or len.size != 8) return null;
    const elem = os_type_info(symbols, out, ptr.target) catch return null;
    if (elem.size == 0) return null;
    const width = #checked_mul(count, elem.size as u64) ?? return null;
    _ = #checked_add(address, width - 1) ?? return null;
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
    const slot = offset_address(base, offset) ?? return null;
    const delta = indirect ?? return slot;
    var bytes: [8]u8 = undefined;
    if (!os_mem_read(d, slot, &bytes)) return null;
    const ptr = mem.read(u64, &bytes, .little);
    if (ptr == 0) return null;
    return offset_address(ptr, delta);
}

pub fn read_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, addr: u64, ti: TypeInfo,
    index: u32
) LocalValue {
    const bytes = os_read(d, out, addr, #min(ti.size, 4096) as usize) catch "";
    var ref = ValueRef{ .symbols, .address = addr, .type_index = index, .size = ti.size };
    var type_name = ti.name;
    if (array_info(symbols, out, ti)) |array| {
        ref.element = ti.target;
        ref.count = array.count;
        type_name = fmt.alloc_print(out, $"[{array.count}]{array.element.name}");
    } else if (slice_info(symbols, out, ti, index, bytes) != null) {
        ref.count = le_u64(bytes[8..]) as u32;
    }
    return .{ .name, .type_name, .is_param = param, .address = addr,
        .text = format_value(d, symbols, out, ti, index, bytes, 0),
        .ref, .expandable = ti.kind == .aggregate or ref.count != 0 };
}

fn le_u64(b: []const u8) u64 {
    var v: u64 = 0;
    for x, i in b, [0..) {
        if (i >= 8) break;
        v |= (x as u64) << #trunc(u6, i * 8);
    }
    return v;
}

fn format_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, type_index: u32, b: []const u8, depth: u32
) []const u8 {
    if (b.len == 0 and ti.size != 0) return "<unreadable>";
    const empty = "?";
    switch (ti.kind) {
        .signed => {
            const bits: u7 = #trunc(u7, b.len * 8);
            var v = le_u64(b);
            if (bits < 64 and bits > 0 and (v >> #trunc(u6, bits - 1)) & 1 == 1)
                v |= ~((1 as u64 << #trunc(u6, bits)) - 1);
            return fmt.alloc_print(out, $"{#bit_cast(i64, v)}");
        },
        .unsigned, .enumeration => return fmt.alloc_print(out, $"{le_u64(b)}"),
        .boolean => return if (le_u64(b) != 0) "true" else "false",
        .float => {
            if (b.len == 4) return fmt.alloc_print(out, $"{#bit_cast(f32, #trunc(u32, le_u64(b)))}");
            if (b.len == 8) return fmt.alloc_print(out, $"{#bit_cast(f64, le_u64(b))}");
            return empty;
        },
        .pointer => return fmt.alloc_print(out, $"0x{le_u64(b):x}"),
        .aggregate, .array, .other => {
            // 固定数组直接从父值的字节里预览，展开或取单个下标时再读取对应地址。
            if (depth <= 3) {
                if (array_info(symbols, out, ti)) |array| {
                    const width = array.element.size as usize;
                    const count = #min(#min(array.count as usize, 8), b.len / width);
                    var text = List(u8).init(out);
                    text.push('[');
                    for i in [0..count) {
                        if (i != 0) text.append_slice(", ");
                        const item = format_value(
                            d, symbols, out, array.element, ti.target, b[i * width .. (i + 1) * width], depth + 1
                        );
                        text.append_slice(item);
                    }
                    if (count < array.count) text.append_slice(if (count == 0) "..." else ", ...");
                    text.push(']');
                    return text.to_owned_slice();
                }
            }
            // 切片 []T：{ ptr, len }。[]u8 当字符串读出来
            if (ti.kind == .aggregate and ti.name.starts_with("[") and b.len == 16) {
                const p = le_u64(b[0..8]);
                const n = le_u64(b[8..16]);
                const one = !ti.name[1..].contains("["); // [][]u8 是一串切片，不是字符串
                if (one and (ti.name.ends_with("]u8") or ti.name.ends_with("]const u8"))) {
                    const want = #min(n, 64) as usize;
                    const more = if (n > 64) "..." else "";
                    const s = os_read(d, out, p, want) catch "";
                    if (s.len != 0 or n == 0) return fmt.alloc_print(out, $"\"{s}\"{more} len={n}");
                }
                return fmt.alloc_print(out, $"len={n} ptr=0x{p:x}");
            }
            if (ti.kind == .aggregate and depth < 3) {
                const fs = os_fields(symbols, out, type_index) catch &.{};
                if (fs.len != 0) {
                    var txt = List(u8).init(out);
                    defer txt.deinit();
                    txt.append_slice("{ ");
                    for f, i in fs, [0..) {
                        const fti = os_type_info(symbols, out, f.type_index) catch continue;
                        const lo = f.offset as usize;
                        const hi = #min(lo + fti.size as usize, b.len);
                        const shown = if (lo <= hi) format_value(
                            d, symbols, out, fti, f.type_index, b[lo..hi], depth + 1
                        )
                            else "?";
                        if (i != 0) txt.append_slice(", ");
                        txt.append_slice(f.name);
                        txt.append_slice(" = ");
                        txt.append_slice(shown);
                    }
                    txt.append_slice(" }");
                    return fmt.alloc_print(out, $"{txt.items}");
                }
            }
            var hex = List(u8).init(out);
            defer hex.deinit();
            const shown = #min(b.len, 16);
            for x in b[0..shown] {
                const digits = "0123456789abcdef";
                hex.push(digits[x >> 4]);
                hex.push(digits[x & 15]);
            }
            const dots = if (b.len > 16) "..." else "";
            return fmt.alloc_print(out, $"{b.len} bytes: {hex.items}{dots}");
        },
    }
}

pub const Reg = enum { rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, rip, eflags };

// 命令行和编辑器传入的是已经分开的参数。沿用进程库的引号规则，保留空参数、空格、引号和末尾反斜杠。
pub fn launch_argv(a: mem.Allocator, exe: []const u8, args: []const []const u8) !Debugger {
    return start_argv(a, exe, args, false);
}

// 调用者在继续之前要读走 output 管道的数据；管道随调试器一起关。
pub fn launch_captured(a: mem.Allocator, exe: []const u8, args: []const []const u8) !Debugger {
    return start_argv(a, exe, args, true);
}

fn start_argv(a: mem.Allocator, exe: []const u8, args: []const []const u8, capture: bool) !Debugger {
    var line: RawList(u8) = .{};
    defer line.deinit(a);
    io.process.append_command_line(a, args, &line) catch return error.launch_failed;
    return start_session(a, exe, line.items, capture);
}

// 展开栈时读内存：先看拷出来的栈、缓存的代码页
pub fn unwind_read(d: *Debugger, addr: u64, buf: []u8) bool {
    if (addr >= d.view_base and addr - d.view_base <= d.view.len as u64) {
        const at = (addr - d.view_base) as usize;
        if (buf.len <= d.view.len - at) {
            mem.copy(buf, d.view[at .. at + buf.len]);
            return true;
        }
    }
    if (!d.cache_code or !in_image(d, addr)) return os_mem_read(d, addr, buf);
    var done: usize = 0;
    while (done < buf.len) {
        const x = addr + done as u64;
        const page = code_page(d, x & ~(4095 as u64)) ?? return os_mem_read(d, addr, buf);
        const at = (x & 4095) as usize;
        const n = #min(buf.len - done, 4096 - at);
        mem.copy(buf[done .. done + n], page[at .. at + n]);
        done += n;
    }
    return true;
}

fn in_image(d: *const Debugger, addr: u64) bool {
    for *m in d.mods.items { if (addr >= m.base and addr - m.base < m.size as u64) return true; }
    return false;
}

fn code_page(d: *Debugger, base: u64) ?[]u8 {
    if (d.code_pages.get(base)) |x| return x;
    const x = mem.alloc(d.a, u8, 4096);
    if (!os_mem_read(d, base, x)) {
        mem.free(d.a, x);
        return null;
    }
    d.code_pages.put(d.a, base, x);
    return x;
}

/// 从外面看一个正在跑的进程：抓调用栈用。不当它的调试器，看完、出错都不影响它；用完 deinit
pub fn observe(a: mem.Allocator, pid: u32) !Debugger {
    var d = Debugger{ .a, .primary = .{ .a }, .observing = true };
    errdefer d.deinit();
    try os_observe(&d, pid);
    os_prepare(&d);
    return d;
}

/// 看一份 minidump（Windows）：调用栈、全局变量、当时的内存；用完 deinit
pub fn open_dump(a: mem.Allocator, path: []const u8) !Debugger {
    if (builtin.os != .windows) return error.unsupported; // 展开栈、找符号照这个系统的做
    const x = mem.create(a, minidump.Opened);
    errdefer mem.destroy(a, x);
    x.* = try minidump.open(a, path);
    var d = Debugger{ .a, .primary = .{ .a }, .observing = true, .dump = x };
    os_observe_dump(&d);
    os_prepare(&d);
    return d;
}

/// 一个线程这会儿的样子
pub const ThreadStack = struct {
    info: ThreadInfo,
    frames: []SourceFrame,
    locals: [][]LocalValue = &.{}, // 每一层的形参和局部变量（thread_locals 才有）
};
pub const ThreadInfo = struct { tid: u32, name: []const u8 = "", cpu: f64 = 0 }; // cpu：用了几秒处理器

/// 每个线程的调用栈（observe 打开的）：一个线程只停住读它的栈那一会儿，查符号在放开以后。结果都放在 out 里（给区）
pub fn thread_stacks(d: *Debugger, out: mem.Allocator, max: usize) ![]ThreadStack {
    try os_list_threads(d);
    var all = List(ThreadStack).init(out);
    for tid in mem.dupe(out, u32, d.tids.items) {
        d.tid = tid;
        const info = os_thread_info(d, out);
        if (!os_hold(d)) continue;
        const raw = os_stack(d, out, max);
        os_release(d);
        all.push(.{ .info, .frames = try d.describe(out, raw catch continue, max) });
    }
    return all.to_owned_slice();
}

/// 选中的线程（tid）的调用栈和每一层的变量：读变量时它得停着，所以查符号也在停着的时候——比 thread_stacks 停得久（几十毫秒）
pub fn thread_locals(d: *Debugger, out: mem.Allocator, tid: u32, max: usize) !ThreadStack {
    d.tid = tid;
    const info = os_thread_info(d, out);
    if (!os_hold(d)) return error.not_found;
    defer os_release(d);
    const frames = try d.describe(out, try os_stack(d, out, max), max);
    const locals = mem.alloc(out, []LocalValue, frames.len);
    for *f, i in frames, [0..) { locals[i] = d.locals_at(out, f.state, f.physical, f.site()) catch &.{}; }
    return .{ .info, .frames, .locals };
}

/// 现在有哪些线程
pub fn thread_ids(d: *Debugger, out: mem.Allocator) ![]u32 {
    try os_list_threads(d);
    return mem.dupe(out, u32, d.tids.items);
}

/// 让正在跑的程序从现在起每要一大块都记下调用栈（不等占到 256 MB）：改它的 std.core.mem.owners.state.from
pub fn heap_record(d: *Debugger) !void {
    const g = d.find_global("std.core.mem.owners.state") ?? return error.not_found;
    var word = #zero([#size_of(usize)]u8);
    word[0] = 1; // 每块都记：用的人要细的（大端的机器上也就是个大数，照样能用）
    try os_poke(d, g.at.address + #offset_of(owners.Owners, "step") as u64, &word);
    word[0] = 0;
    try os_poke(d, g.at.address + #offset_of(owners.Owners, "from") as u64, &word);
}

/// 一处占着内存的地方（std.core.mem.owners 记的）
pub const HeapSite = struct { live: u64, blocks: u64, total: u64, frames: []SourceFrame };
pub const HeapView = struct { held: u64, from: u64, missed: u64, sites: []HeapSite };

/// 大块内存是谁要的：读那个进程自己记的表（占到 256 MB 以后才开始记）。
/// 不是 basalt 写的、没有符号的，或者布局不是这一版的是 error.not_found
pub fn heap_sites(d: *Debugger, out: mem.Allocator) !HeapView {
    const g = d.find_global("std.core.mem.owners.state") ?? return error.not_found;
    const s = &(try read_as(d, out, owners.Owners, g.at.address, 1))[0];
    const mine = owners.Owners{};
    if (s.magic != mine.magic or s.version != mine.version) return error.not_found;
    @allow(.deinit) // 都在 out 里
    var all = List(HeapSite).init(out);
    if (s.sites) |at| {
        for *x in try read_as(d, out, owners.Site, #int_from_ptr(at) as u64, owners.max_sites) {
            if (x.live == 0) continue;
            @allow(.deinit)
            var pcs = List(StackFrame).init(out);
            for pc, i in x.pcs[0..x.count], [0..) { // 全是返回地址：describe 不退第 0 帧，这里先退
                pcs.push(.{ .pc = pc as u64 - (if (i == 0) 1 else 0), .rsp = 0, .rbp = 0 });
            }
            all.push(.{
                .live = x.live as u64,
                .blocks = x.blocks as u64,
                .total = x.total as u64,
                .frames = try d.describe(out, pcs.items, 64)
            });
        }
    }
    return .{
        .held = s.held as u64,
        .from = s.from as u64,
        .missed = s.missed as u64,
        .sites = all.items
    };
}

// 那个进程 addr 起的 n 个 T（布局和我们的一样）
fn read_as(d: *Debugger, out: mem.Allocator, T: type, addr: u64, n: usize) ![]T {
    const items = mem.alloc(out, T, n);
    const bytes = try d.read(out, addr, n * #size_of(T));
    if (bytes.len != n * #size_of(T)) return error.not_found;
    mem.copy((items.ptr as [*]u8)[0..bytes.len], bytes);
    return items;
}

// 起一个程序，停在它第一次事件（进程建好）之后、还没跑到 main：符号已经读好，可以下断点
pub fn launch(a: mem.Allocator, exe: []const u8, args: []const u8) !Debugger {
    return start_session(a, exe, args, false);
}

fn start_session(a: mem.Allocator, exe: []const u8, args: []const u8, capture: bool) !Debugger {
    var d = Debugger{ .a, .primary = .{ .a }, .capture };
    errdefer d.deinit();
    try os_load_symbols(&d.primary, exe);
    try os_launch(&d, exe, args);
    d.event_tid = d.tid;
    return d;
}

// ---------------------------------------------------------------- 测试

import builtin;
import std.core.testing;
import std.io;
import std.thread;
import std.core.time;
import std.sys.posix;

test "调试器：字段和定长数组下标只接受非负十进制整数" {
    var path = ValuePath{ .rest = "table[12][0].id" };
    try #expect((try path.next()).!.name == "table");
    try #expect((try path.next()).!.index == 12);
    try #expect((try path.next()).!.index == 0);
    try #expect((try path.next()).!.name == "id");
    try #expect((try path.next()) == null);
    for text in ([_][]const u8{ "x[-1]", "x[]", "x[3", "x.[1]", "x..y", "x[18446744073709551616]" }) {
        var invalid = ValuePath{ .rest = text };
        _ = try invalid.next();
        try #expect_error(error.bad_state, invalid.next());
    }
}

// 下面的调试测试启动测试程序自身，按名字片段选取目标。
const Pair = struct { a: u32, b: bool };

// 让目标调用的输入在优化档仍是运行时值，同时保留测试需要观察的栈存储。
@inline(.never)
fn opaque_input(x: u32) u32 {
    return #black_box(x);
}

@inline(.never)
fn observed_address(p: *u32) *volatile u32 {
    return #black_box(p);
}

@inline(.never)
fn observed_value(p: *const $T) T {
    return #black_box(p).*;
}

@inline(.never)
fn debuggee_marker(x: u32) u32 {
    const tag: []const u8 = "dbg-tag";
    const half: f64 = 2.5;
    const pair = Pair{ .a = 7, .b = true };
    const y = observed_value(&x) + 1;
    const z = observed_value(&y) * 2;
    if (observed_value(&tag).len == 0 or observed_value(&half) < 0 or !observed_value(&pair).b) return 0;
    return z;
}

@inline(.never)
fn debuggee_two(x: u32) u32 {
    return x + 3;
}

@inline(.never)
fn debuggee_three(x: u32) u32 {
    var acc: u32 = x;
    const p = observed_address(&acc);
    p.* = 0;
    p.* = x + 10;
    p.* = p.* + 1;
    return p.*;
}

// 在另一个线程里跑的函数（多线程调试的测试用）
@inline(.never)
fn debuggee_thread(x: u32) u32 {
    const y = opaque_input(x) * 3;
    return y + 1;
}

fn run_in_thread() !void {
    var t = try thread.spawn(testing.allocator(), .{ .name = "debuggee" }, debuggee_thread, .{opaque_input(4)});
    const r = t.join();
    try #expect(r == 13);
}

fn repeat_marker(seed: u32) u32 {
    var sum: u32 = 0;
    for i in [0..6) { sum += debuggee_thread(seed + i as u32); }
    return sum;
}

test "并发断点目标 parallel marker fixture" {
    var first = try thread.spawn(testing.allocator(), .{}, repeat_marker, .{1 as u32});
    defer first.deinit();
    var second = try thread.spawn(testing.allocator(), .{}, repeat_marker, .{11 as u32});
    defer second.deinit();
    try #expect(first.join() == 69);
    try #expect(second.join() == 249);
}

test "调试器：两个线程重复经过同一断点不漏报" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(a, me, "parallel marker fixture");
    defer d.deinit();
    const id = try d.break_function_body("debuggee_thread");
    var seen: u32 = 0;
    for _ in [0..12) {
        const ev = try d.resume();
        try #expect(ev == .breakpoint and ev.breakpoint == id);
        for v in (try d.locals(a)) {
            if (v.name == "x") {
                const x = fmt.parse_int(u32, v.text, 10) catch return error.invalid_number;
                try #expect(x <= 16);
                seen |= (1 as u32) << #trunc(u5, x);
            }
        }
    }
    try #expect(seen == 0x1f87e);
    const end = try d.resume();
    try #expect(end == .exited and end.exited == 0);
}

test "debuggee target functions" {
    try run_in_thread();
    try #expect(debuggee_three(opaque_input(5)) == 16);
    try #expect(debuggee_marker(opaque_input(1)) == 4);
    try #expect(debuggee_two(opaque_input(2)) == 5);
}

test "调试器：函数断点、行断点、单步、退出码（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(a, me, "debuggee target");
    defer d.deinit();
    const id = try d.break_function("debuggee_marker");
    // 运行到函数开头
    const ev = try d.resume();
    try #expect(ev == .breakpoint);
    try #expect(ev.breakpoint == id);
    const here = d.location(a).!;
    try #expect(here.func.contains("debuggee_marker"));
    try #expect(here.file.ends_with("debugger/index.bsl") or here.file.ends_with("debugger\\index.bsl")); // 路径照编译时给的写，Windows 上可能是反斜杠
    const l0 = here.line;
    // 参数 x 在 rcx 里（Windows x64 的调用约定，函数入口处）；断点只是 int3，寄存器是原样的
    try #expect((try d.reg(if (builtin.os == .windows) .rcx else .rdi)) == 1);
    // 调用栈：第 0 帧是目标函数，往上是调用它的测试和运行器；测试跑在运行器给的栈上（std.diag.runner），栈到它的入口跳板为止
    const bt = try d.backtrace(a, 32);
    try #expect(bt.len >= 3);
    try #expect(d.locate(a, bt[0]).!.func.contains("debuggee_marker"));
    try #expect(d.locate(a, bt[1] - 1).!.func.contains("debugger.test"));
    // 单步到行变了，再变一次：行号往下走
    _ = try d.step_line(a);
    const l1 = d.location(a).!.line;
    try #expect(l1 != l0);
    // 不同优化档的行表可能合并或拆分初始化。跨过调用，直到 y 的值在当前帧可读。
    for _ in [0..10) {
        _ = try d.next_line(a);
        const at = d.location(a) ?? return error.no_symbols;
        try #expect(at.func.contains("debuggee_marker"));
        var ready = false;
        for v in (try d.locals(a)) {
            if (v.name == "y" and v.text == "2") ready = true;
        }
        if (ready) break;
    }
    const l2 = d.location(a).!.line;
    try #expect(l2 > l1);
    const vars = try d.locals(a);
    var found_x = false;
    var found_y = false;
    for v in vars {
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
    for v in vars {
        if (v.lost) continue; // release 档（tests/codegen 也按它跑）没再用到的变量没有值
        if (v.name == "tag") (try #expect(v.text.contains("dbg-tag") and v.text.contains("len=7")));
        if (v.name == "half") (try #expect(v.text == "2.5"));
        if (v.name == "pair") {
            try #expect(v.text == "{ a = 7, b = true }");
            try #expect((try d.evaluate(a, vars, "pair.a")).text == "7");
            try #expect((try d.evaluate(a, vars, "pair.b")).text == "true");
        }
    }
    // 行断点：解析到的地址回头查，就是这一行（不靠“后面会不会执行到”，各台机器上编出来的指令顺序不同）
    const rid = try d.break_line("debugger/index.bsl", l2);
    try #expect(d.locate(a, d.break_addr(rid).!).!.line == l2);
    d.clear_break(rid);
    // 继续：先拿掉第一个断点（已经过了），再停在第二个函数开头
    d.clear_break(id);
    const id2 = try d.break_function("debuggee_two");
    const ev2 = try d.resume();
    try #expect(ev2 == .breakpoint);
    try #expect(ev2.breakpoint == id2);
    try #expect(d.location(a).!.func.contains("debuggee_two"));
    d.clear_break(id2);
    // 跑到结束：退出码 0（测试通过）
    const ev3 = try d.resume();
    try #expect(ev3 == .exited);
    try #expect(ev3.exited == 0);
}

fn std_trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and s[a] == ' ') a += 1;
    while (b > a and s[b - 1] == ' ') b -= 1;
    return s[a..b];
}

test "调试器：条件断点不成立时一路跑到退出（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer d.deinit();
    try d.set_condition(try d.break_function_body("debuggee_two"), "x == 99");
    const ev = try d.resume();
    try #expect(ev == .exited);
    try #expect(ev.exited == 0);
}

test "调试器：条件断点成立时停下，形参 x 就是 2（Windows、Linux）" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer d.deinit();
    try d.set_condition(try d.break_function_body("debuggee_two"), "x >= 2");
    try #expect((try d.resume()) == .breakpoint);
    var got = false;
    for v in try d.locals(a) {
        if (v.name == "x") {
            got = true;
            try #expect(v.text == "2");
        }
    }
    try #expect(got);
}

test "调试器：忽略第一次命中，只调一次的函数就不停（Windows、Linux）" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer d.deinit();
    d.set_ignore(try d.break_function_body("debuggee_two"), 1);
    try #expect((try d.resume()) == .exited);
}

test "调试器：观察点（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(a, me, "debuggee target");
    defer d.deinit();
    _ = try d.break_function_body("debuggee_three");
    const ev = try d.resume();
    try #expect(ev == .breakpoint);
    // 先越过初始化，acc 进入词法作用域后才查地址。
    _ = try d.next_line(a);
    var addr: u64 = 0;
    for v in (try d.locals(a)) {
        if (v.name == "acc") addr = v.address;
    }
    try #expect(addr != 0);
    const wid = try d.watch(addr, 4, .write);
    // 初值为 x，观察随后三次写入，依次为 0、x + 10 和前一次的值加一。
    for want in ([_]u8{ 0, 15, 16 }) {
        const evw = try d.resume();
        try #expect(evw == .watchpoint);
        try #expect(evw.watchpoint == wid);
        const cur = try d.read(a, addr, 4);
        try #expect(cur[0] == want);
    }
    d.clear_watch(wid);
    const ev4 = try d.resume();
    try #expect(ev4 == .exited);
    try #expect(ev4.exited == 0);
}

test "调试器：别的线程里命中断点、切线程、局部变量和调用栈（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(a, me, "debuggee target");
    defer d.deinit();
    const id = try d.break_function_body("debuggee_thread");
    const ev = try d.resume();
    try #expect(ev == .breakpoint);
    try #expect(ev.breakpoint == id);
    // 停下的是新起的那个线程，不是主线程
    try #expect(d.current_thread() != d.main_tid);
    const here = d.location(a).!;
    try #expect(here.func.contains("debuggee_thread"));
    var found = false;
    for v in (try d.locals(a)) {
        if (v.name == "x") {
            found = true;
            try #expect(v.text == "4");
        }
    }
    try #expect(found);
    const bt = try d.backtrace(a, 16);
    try #expect(bt.len >= 2);
    try #expect(d.locate(a, bt[0]).!.func.contains("debuggee_thread"));
    // 线程列表里有主线程和这个线程；切回主线程，再切回来
    const tids = d.threads(a);
    try #expect(tids.len >= 2);
    const worker = d.current_thread();
    try d.select_thread(d.main_tid);
    try #expect(d.current_thread() == d.main_tid);
    // 主线程在等工作线程。即使在 Linux 上也必须能读它，而非只有线程号。
    try #expect((try d.pc()) != 0);
    try #expect((try d.backtrace(a, 8)).len != 0);
    try d.select_thread(worker);
    try #expect(d.current_thread() == worker);
    d.clear_break(id);
    try d.select_thread(d.main_tid); // 不切回去也能继续原来的事件
    const ev2 = try d.resume();
    try #expect(ev2 == .exited);
    try #expect(ev2.exited == 0);
}

var watched_total: u32 = 77; // 从外面读的全局变量

// 算上几秒：给采样看的
@inline(.never)
fn spin_here(ms: u64) u64 {
    const start = time.Instant.now();
    var x = opaque_u64(ms);
    while (start.elapsed().ns < ms * 1_000_000) {
        for i in [0..200_000) { x = (x ^ (x >> 7)) *% 6364136223846793005 +% i; }
    }
    return x;
}

// 等到标准输入关掉：给别的进程看的
@inline(.never)
fn watched_wait(seed: u64) u64 {
    watched_total += 1;
    var b: [1]u8 = undefined;
    while ((io.stdin().read(&b) catch 0) != 0) {}
    return opaque_u64(seed) + b.len as u64; // 等完还要用：发布版里也得留在调用前后不变的寄存器里
}

@inline(.never)
fn opaque_u64(x: u64) u64 {
    return x *% 3 +% watched_total as u64;
}

const watched_name = "watched marker fixture";

test "从外面看的目标 watched marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list {
        if (x == watched_name) watched_total = #trunc(u32, watched_wait(4242 + args.list.len as u64));
    } // 只有下面那个测试单独起它时才等
}

// 那个线程的栈里有 watched_wait
fn sees_wait(d: *Debugger, a: mem.Allocator) bool {
    for *t in (thread_stacks(d, a, 64) catch return false) {
        for *f in t.frames { if (f.loc) |*l| if (l.func.contains("watched_wait")) return true; }
    }
    return false;
}

// watched_wait 那一层的形参 seed：它不是最里层，要一层层还原寄存器才看得到
fn seed_of(d: *Debugger, a: mem.Allocator) ![]const u8 {
    for tid in try thread_ids(d, a) {
        const t = thread_locals(d, a, tid, 64) catch continue;
        for *f, i in t.frames, [0..) {
            const l = f.loc ?? continue;
            if (!l.func.contains("watched_wait")) continue;
            for *v in t.locals[i] { if (v.name == "seed") return v.text; }
        }
    }
    return error.not_found;
}

const busy_name = "busy marker fixture";

test "采样的目标 busy marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list { if (x == busy_name) watched_total = #trunc(u32, spin_here(5000)); }
}

test "采样：时间花在哪个函数看得出来；目标退出了就停（Windows、Linux）" {
    if (posix.darwin or builtin.arch != "x86_64") return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var child = try io.process.spawn(io.blocking(), .{
        .argv = &.{ me, busy_name },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore
    });
    defer { child.kill(io.blocking()); _ = child.wait(io.blocking()); }
    thread.sleep(time.Duration.from_ms(300)); // 让它起来
    var d = try observe(testing.allocator(), child.id());
    defer d.deinit();
    var p = try profile.record(&d, testing.allocator(), .{ .seconds = 0.4 });
    defer p.deinit();
    var hit: usize = 0;
    for s in p.stacks.items {
        const f = d.locate(a, p.stack(s)[0]) ?? continue;
        if (f.func.contains("spin_here")) hit += 1;
    }
    try #expect(p.stacks.items.len >= 20);
    try #expect(hit * 10 >= p.stacks.items.len * 8);
}

test "调试器：从外面看正在跑的进程的调用栈、变量和全局变量，存一份转储再看也一样（Windows、Linux）" {
    if (posix.darwin or builtin.arch != "x86_64") return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var child = try io.process.spawn(io.blocking(), .{
        .argv = &.{ me, watched_name },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore
    });
    defer _ = child.wait(io.blocking()); // 关掉它的标准输入，它就走到头
    var found = false;
    for _ in [0..200) { // 等它起来
        var d = observe(testing.allocator(), child.id()) catch { thread.sleep(time.Duration.from_ms(50)); continue; };
        defer d.deinit();
        found = sees_wait(&d, a);
        if (found) {
            try #expect((try d.evaluate(a, &.{}, "watched_total")).text == "78");
            try #expect(try seed_of(&d, a) == "4244"); // 参数：程序名、测试名
            try heap_record(&d); // 从外面打开内存的记录
            try #expect((try heap_sites(&d, a)).from == 0);
            break;
        }
        thread.sleep(time.Duration.from_ms(50));
    }
    try #expect(found);
    if (builtin.os != .windows) return; // 转储只有 Windows 有
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-snapshot-test");
    defer tmp.deinit();
    for full in ([_]bool{ false, true }) {
        const path = tmp.file(a, if (full) "full.dmp" else "small.dmp");
        _ = try minidump.write_process(testing.allocator(), child.id(), path, full);
        var d = try open_dump(testing.allocator(), path);
        defer d.deinit();
        try #expect(sees_wait(&d, a));
        // 不带全部内存的没有全局变量当时的值：说没有，不拿磁盘上的初值充数
        const text = (try d.evaluate(a, &.{}, "watched_total")).text;
        try #expect((text == "78") == full and text != "77");
    }
}
