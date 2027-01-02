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
import std.core.text.ascii;
import std.core.collections.{List, RawList, HashMap};
import ..sym.frame.{Frame, is_made_up, is_thunk, name_match, offset_address};
import ..sym.pe;
import ..sym.elf;
import ..sym.macho;
import ..sym.pdb.{Pdb};
import ..sym.dwarf.{Dwarf};
import ..sym.unwind;
import ..sym.eh_frame;
import .debugserver;
import .call;
import .complete;
pub import .complete.{Completion, Word, WordKind};
pub import .machine;
pub import .profile;
pub import .memory.{HeapPoint, HeapShot, HeapSite, HeapTrace, HeapView, HeapWatch, describe_heap, heap_sites};
import .fibers;
pub import .fibers.{FiberStacks, roster_of, fiber_stacks};
pub import .values.{ValueRef, LocalValue, Evaluation, assign_problem};
pub import .expr.{in_base};
import .values;
pub import .call.{CallReg, call_problem, is_call};
import ..minidump;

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

/// 写进程序里的一条断点指令：一个地址一份（原来的那个字节记在 saved 里）。id 是落在这里的断点里的一个（事件里报它）
pub const Breakpoint = struct {
    id: u32,
    addr: u64,
    saved: u8,
    inserted: bool,
};

/// 一个断点（人看到的编号）：条件、前几次不停、到过几次。落在哪些地址记在 Debugger.places 里——一行拆成几段、泛型函数的
/// 几个实例是一个断点的几处；几个断点也可以落在同一个地址（条件不一样的、日志断点、until 的临时断点），到了各判各的
pub const Point = struct {
    id: u32,
    condition: []const u8 = "",
    ignore: u32 = 0,
    hits: u32 = 0,
    // 下在哪：一行上的是文件和行号，函数上的是写的函数名（站在内联函数门口时，靠它知道该算停在哪一层）
    file: []const u8 = "",
    line: u32 = 0,
    func: []const u8 = ""
};

/// 断点 id 落在 addr 上；secondary：同一个断点的其他落点（主落点是下它时给的那一处）
pub const Place = struct { id: u32, addr: u64, secondary: bool = false };

pub const Event = union(enum) {
    breakpoint: u32, // 断点的编号
    watchpoint: u32, // 观察点的编号（被盯的内存刚被写 / 读了，停在那条指令之后）
    stepped,
    paused, // 调试器主动中断了运行
    exception: Exception, // 程序里的异常（访问违例……）
    exited: u32, // 退出码
};

pub const Exception = struct { code: u32, address: u64, first_chance: bool };

// 栈展开时保留下定位变量需要的寄存器。上层帧的返回地址指向调用之后，查行号和变量作用域时退一字节。
pub const StackFrame = struct {
    pc: u64,
    rsp: u64,
    rbp: u64,
    // 这一层的通用寄存器（编号照平台：Windows 是 CONTEXT 里的先后，Linux 是 DWARF 的）和其中哪些知道：最里层全知道，
    // 外层只有调用前后不变的那几个（展开栈时一层层还原）。发布版的变量多半在它们里面
    regs: [16]u64 = #zero([16]u64),
    known: u16 = 0,
    // 最里层停在程序自己的断点指令后面（Linux 的 SIGTRAP 报的是 int3 的下一条；Windows 报的就是 int3 本身）：
    // 查源码位置时和外层的返回地址一样退一字节，不然落到下一行或者函数收尾的第 0 行上
    past: bool = false,

    pub fn source_pc(self: StackFrame, index: usize) u64 {
        return if (self.pc == 0 or index == 0 and !self.past) self.pc else self.pc - 1;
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

/// panic、断言没过时运行时自己停进调试器（bs_stop_in_debugger 里的那个断点）：停的那层在运行时里，
/// 人要看的是外面出事的那一层
pub const Fault = struct {
    frame: usize, // 调用栈里的下标：运行时、断言库的几层过去以后第一层有行号的
    message: []const u8, // panic 说的话；断言没过的（话已经印在输出里）是 ""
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
pub const GlobalPath = struct { value: LocalValue, rest: []const u8 }; // rest：名字后面还没走的路径

pub const Debugger = struct {
    a: mem.Allocator,
    // 平台的句柄（os 文件里填）
    remote: ?*debugserver.Session = null, // macOS 的系统调试服务
    capture: bool = false, // 编辑器独占标准输入输出，子进程输出经管道送给调试适配器
    output: ?io.File = null,
    input: ?io.File = null, // capture 时接着被调进程的标准输入（写的那头）；end_input 以后、没接上的系统上是 null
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
    bps: RawList(Breakpoint) = .{}, // 写进程序里的断点指令，一个地址一份
    points: RawList(Point) = .{}, // 断点（编号、条件、次数）
    places: RawList(Place) = .{}, // 哪个断点落在哪个地址
    passed: RawList(u32) = .{}, // 刚停下的这个地址上，条件成立、该停（或者该打日志）的那几个断点，编号从小到大
    watches: RawList(Watch) = .{},
    next_id: u32 = 1,
    looked_from: u64 = 0, // 最近一次列局部变量是在哪条指令：找不到一个名字时看它是不是还没走到
    door_pc: u64 = 0, // 停在内联函数的门口：hidden 层还没进去（见 outside）
    hidden: usize = 0,
    at_bp: ?u64 = null, // 现在停在这个断点的地址上（继续前要先越过它）
    past_trap: u64 = 0, // 停在程序自己的断点指令（#breakpoint()）后面时的指令地址，见 StackFrame.past
    pending_exception: bool = false, // 继续时处理上次的异常。Windows / Linux 交回程序，Apple ARM64 越过调试停点
    stepping_over: ?u64 = null, // 单步越过断点，越过后重新插回
    why: []const u8 = "", // 上一次求值走到哪一步不行（"main.Obj has no field 'x'…"）：在求值用的那个区里，当场就用
    kept: u64 = 0, // 式子里先算出来的调用结果放在它栈上的哪以下（call.bsl 的 keep）；0 是还没有
    done: bool = false,
    // 采样时（profile.bsl）：栈的一份拷贝、代码和异常表的页，展开栈先在这些里面找
    view: []const u8 = &.{},
    view_base: u64 = 0,
    view_room: []u8 = &.{},
    cache_code: bool = false,
    code_pages: HashMap(u64, []u8) = .{},
    dump: ?*minidump.Opened = null, // 看的是一份转储（open_dump）
    observing: bool = false, // 只是从外面看（observe），不是它的调试器
    attached: bool = false, // 附加上去的（attach）：关的时候放手，不结束它
    peb: u64 = 0, // Windows：附加上去的那个进程的环境块在哪
    reply_tid: u32 = 0, // Windows：继续时要应答的是这个线程的事件（暂停以后 tid 换到了主线程）；0 是 tid 自己
    fiber: ?u64 = null, // 选中的是一个停着的协程（select_coroutine）：stack、locals 看它的；tid 还是停住的那个线程，读内存用
    interrupt_pending: u32 = 0, // 控制线程只写这个原子量，事件线程识别到主动暂停再清掉
    module_bases: RawList(u64) = .{}, // 进程里的模块（主映像、DLL）：展开栈要它们的异常表
    mods: RawList(unwind.Module) = .{}, // module_bases 里读过异常表的

    pub fn deinit(self: *Debugger) void {
        os_close(self);
        if (self.output) |f| f.close(io.blocking());
        self.end_input();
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
        for b in self.points.items {
            mem.free(self.a, b.condition);
            mem.free(self.a, b.file);
            mem.free(self.a, b.func);
        }
        self.points.deinit(self.a);
        self.places.deinit(self.a);
        self.passed.deinit(self.a);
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

    pub fn symbols(self: *Debugger, pc_now: u64) *Symbols {
        if (builtin.os == .macos and !self.eh_loaded and (pc_now < self.primary.lo or pc_now >= self.primary.hi))
            os_refresh(self);
        for lib in self.libraries.items {
            if (lib.lo <= pc_now and pc_now < lib.hi) return lib;
        }
        return &self.primary;
    }

    // 对得上这个名字的函数的入口（sym/frame.bsl 的 name_match）：一字不差的只要它，
    // 不然泛型函数的各个实例、几个模块里同名的函数都算。先找主程序，没有再找各个库。
    // inlined 收它被内联进去的各处（下断点用；调用它、看它从哪到哪的只要入口）
    pub fn find_functions(
        self: *Debugger, a: mem.Allocator, name: []const u8, all: *RawList(u64), inlined: ?*RawList(u64) = null
    ) !void {
        try os_find_functions(&self.primary, name, a, all, inlined);
        if (all.items.len != 0 or (inlined != null and inlined.items.len != 0)) return;
        os_refresh(self);
        for lib in self.libraries.items {
            os_find_functions(lib, name, a, all, inlined) catch {};
            if (all.items.len != 0 or (inlined != null and inlined.items.len != 0)) return;
        }
        return error.not_found;
    }

    /// 程序自己的函数里最后一段是 typed 开头的（补全用）：名字接到 names 后面，不重复，最多 most 个；
    /// 泛型的实例、编译器和标准库自己的不算。只看主程序
    pub fn functions_like(
        self: *Debugger, out: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
    ) void {
        os_functions_like(&self.primary, out, typed, most, names) catch {};
    }

    // 名字开头的几段是全局变量（最后一段也行："counter"、"app.counter.x"）：它的值和剩下的路径
    pub fn global(self: *Debugger, out: mem.Allocator, text: []const u8) ?GlobalPath {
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

    // ---- 站在内联函数的门口
    // out.print($"…") 贴进来以后，调用那一行的头一条指令就是 print 里面的头一条：停在这儿时人还没进去（参数也还没放好），
    // 算停在调用的那一行；步过把它整个跨过去，步入才进门（LLDB 同样）。hidden 是藏起来的几层，只在 door_pc 这个地址上算数。

    // pc 上最里面的几层藏着不显示
    fn outside(self: *const Debugger, pc_now: u64, levels: usize) usize {
        return if (self.hidden != 0
            and pc_now == self.door_pc
            and self.tid == self.event_tid) #min(self.hidden, levels -| 1)
            else 0;
    }

    // chain（最里层在前）里有几层是刚到门口的：前一个字节还不在那次内联里
    fn doors(self: *Debugger, t: mem.Allocator, pc_now: u64, chain: []const Frame) usize {
        if (chain.len < 2 or !chain[0].inlined) return 0;
        @allow(.deinit) // 在区里
        var before: RawList(Frame) = .{};
        self.frames_of(t, pc_now - 1, &before);
        for f, i in chain, [0..) {
            if (!f.inlined) return i;
            for b in before.items { if (same_level(&b, &f)) return i; }
        }
        return chain.len - 1;
    }

    // 断点 p 停在 pc：藏几层。门口的几层里，第一个在那个文件、不早于那一行的（或者就叫那个名字的）是要停的那层
    fn hide_for(self: *Debugger, t: mem.Allocator, pc_now: u64, p: *const Point) usize {
        if (p.file.len == 0 and p.func.len == 0) return 0;
        @allow(.deinit) // 在区里
        var chain: RawList(Frame) = .{};
        self.frames_of(t, pc_now, &chain);
        const most = self.doors(t, pc_now, chain.items);
        for f, i in chain.items[0..#min(most + 1, chain.items.len)], [0..) {
            if (if (p.func.len != 0) name_match(f.func, p.func) != .none
                    else f.line >= p.line and same_file(f.file, p.file))
                return i;
        }
        return 0;
    }

    // 走到了一个地方：正好在内联调用的门口的，算在调用它的那一行
    fn arrived(self: *Debugger, ev: Event) !Event {
        if (ev != .stepped) return ev;
        var scratch = mem.Arena.init(self.a);
        defer scratch.deinit();
        const at = try self.pc();
        @allow(.deinit) // 在区里
        var chain: RawList(Frame) = .{};
        self.frames_of(scratch.allocator(), at, &chain);
        self.stand_at_door(at, self.doors(scratch.allocator(), at, chain.items));
        return ev;
    }

    fn stand_at_door(self: *Debugger, pc_now: u64, hidden: usize) void {
        self.door_pc = pc_now;
        self.hidden = hidden;
    }

    /// 断点落在哪（函数、文件、行）：在内联函数的门口的，是调用它的那一行
    pub fn break_location(self: *Debugger, out: mem.Allocator, id: u32) ?Frame {
        const addr = self.break_addr(id) ?? return null;
        var chain: RawList(Frame) = .{};
        defer chain.deinit(out);
        self.frames_of(out, addr, &chain);
        if (chain.items.len == 0) return null;
        for *p in self.points.items { if (p.id == id) return chain.items[self.hide_for(out, addr, p)]; }
        return chain.items[0];
    }

    // 显示、切帧和分页都在展开内联链后计数。符号文本与结果一起放在调用者的临时 arena。
    pub fn source_stack(self: *Debugger, out: mem.Allocator, max: usize) ![]SourceFrame {
        if (max == 0) return &.{};
        const physical = try self.stack(out, max);
        defer mem.free(out, physical);
        return self.describe(out, physical, max);
    }

    /// 一串栈帧配上函数、文件、行；内联进来的也各算一层
    /// 进程里 addr 起的一段读进 buf；读不全是 false
    pub fn read_into(self: *Debugger, addr: u64, buf: []u8) bool {
        return os_mem_read(self, addr, buf);
    }

    pub fn describe(self: *Debugger, out: mem.Allocator, physical: []const StackFrame, max: usize) ![]SourceFrame {
        var chain: RawList(Frame) = .{};
        defer chain.deinit(out);
        var result = List(SourceFrame).init(out);
        errdefer result.deinit();
        for state, i in physical, [0..) {
            self.locations(out, state.source_pc(i), &chain);
            if (chain.items.len == 0) result.push(.{ .state, .physical = i });
            const skip = if (i == 0 and !state.past) self.outside(state.pc, chain.items.len) else 0;
            for loc in chain.items[skip..] {
                if (i != 0 and is_made_up(&loc)) continue;
                result.push(.{ .state, .physical = i, .loc });
                if (result.items.len == max) break;
            }
            if (result.items.len == max) break;
        }
        return result.to_owned_slice();
    }

    // 在函数上下断点（全名、末尾几段，泛型的不用写实参：一个断点落在它的每个实例上）；断点打在函数的第一条指令上
    pub fn break_function(self: *Debugger, name: []const u8) !u32 {
        return self.break_functions(name, false);
    }

    // 在函数体开头（跳过序言，帧指针、形参都建好了：局部变量和形参的值这时才读得对）下断点；条件断点用这个
    pub fn break_function_body(self: *Debugger, name: []const u8) !u32 {
        return self.break_functions(name, true);
    }

    fn break_functions(self: *Debugger, name: []const u8, body: bool) !u32 {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        var all: RawList(u64) = .{};
        var inlined: RawList(u64) = .{};
        defer inlined.deinit(a);
        try self.find_functions(a, name, &all, &inlined);
        const own = all.items.len;
        all.append_slice(a, inlined.items);
        var id: ?u32 = null;
        errdefer if (id) |made| self.clear_break(made);
        for entry, i in all.items, [0..) { // 内联进去的没有开场白可跳
            const addr = if (body and i < own) (try os_body_addr(self.symbols(entry), entry)) ?? entry else entry;
            if (id) |main| {
                try self.attach(main, addr, true);
            } else {
                id = try self.add_break(addr);
                self.points.items[^1].func = mem.dupe(self.a, u8, name);
            }
        }
        return id ?? return error.not_found;
    }

    /// 这个断点落在几处（一行拆成几段、泛型函数的几个实例）
    pub fn break_places(self: *const Debugger, id: u32) u32 {
        var n: u32 = 0;
        for b in self.places.items { if (b.id == id) n += 1; }
        return n;
    }

    // 给断点加条件（写法见 values.bsl 的 condition：`n >= 10`、`x != 0`、`name == "mail"`、`color == .blue`）；条件不成立时 resume 自动继续
    pub fn set_condition(self: *Debugger, id: u32, text: []const u8) !void {
        _ = try condition(self, self.a, null, text);
        for *b in self.points.items {
            if (b.id != id) continue;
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
            self.watches.swap_remove(i);
            return;
        }
    }

    // 进程里现在的线程（线程号）；停下的那个（最近一次事件的线程）是 current_thread
    pub fn threads(self: *Debugger, a: mem.Allocator) []u32 {
        return mem.dupe(a, u32, self.tids.items);
    }

    /// 一个线程叫什么（thread.spawn 的 .name；没起名是空的）、用了几秒处理器。字在 out 里
    pub fn thread_info(self: *Debugger, out: mem.Allocator, tid: u32) ThreadInfo {
        const selected = self.tid;
        defer self.tid = selected;
        self.tid = tid;
        return os_thread_info(self, out);
    }

    pub fn current_thread(self: *const Debugger) u32 {
        return self.tid;
    }

    // 切换查看的线程；继续和单步仍须应答原来的事件
    pub fn select_thread(self: *Debugger, tid: u32) !void {
        for t in self.tids.items {
            if (t == tid) {
                self.tid = tid;
                self.fiber = null;
                return;
            }
        }
        return error.not_found;
    }

    /// 看停着的协程 at（fiber_stacks 给的）：之后 stack、source_stack、locals 都是它的，到 select_thread 或者再跑起来为止
    pub fn select_coroutine(self: *Debugger, at: u64) void {
        self.fiber = at;
    }

    // 前 n 次命中不停
    pub fn set_ignore(self: *Debugger, id: u32, n: u32) void {
        for *b in self.points.items {
            if (b.id == id) b.ignore = n;
        }
    }

    /// 跑到 file 的第 line 行停下：下一个临时的断点、继续，停下以后（停在哪都算：别的断点、出错、退出）撤掉。
    /// 那里本来有别的断点也不相干（它的条件不成立、它是日志断点，到了照样停）。那一行以后没有代码是 error.not_found
    pub fn run_to_line(self: *Debugger, file: []const u8, line: u32) !Event {
        const id = try self.break_line(file, line);
        defer self.drop_temporary(id);
        return self.resume();
    }

    /// 把下一条要执行的语句挪到 file 的第 line 行（各家 IDE 的“设执行点”）：中间的代码不跑，变量照现在的样子；往回挪就是再跑一遍。
    /// 只能在停着的那个函数里挪（error.other_function：那一行在别的函数里）；那一行没有代码时是后面最近有代码的一行；
    /// 返回落在哪。优化过的构建里变量在寄存器里挪来挪去，挪过去以后的值不一定对得上那一行
    pub fn jump(self: *Debugger, out: mem.Allocator, file: []const u8, line: u32) !Frame {
        return self.jump_to(out, try self.jump_place(file, line));
    }

    /// 执行点能不能挪到那一行：能的话是那里的地址（交给 jump_to），不能的错误同 jump。只看，不动
    pub fn jump_place(self: *Debugger, file: []const u8, line: u32) !u64 {
        if (self.done or self.tid != self.event_tid) return error.bad_state;
        var scratch = mem.Arena.init(self.a);
        defer scratch.deinit();
        const t = scratch.allocator();
        const here = self.outer_function(t, try self.pc()) ?? return error.no_symbols;
        @allow(.deinit) // 在区里
        var all: RawList(u64) = .{};
        all.push(t, try self.find_line(t, file, line, &all));
        var best: ?u64 = null; // 一行拆成几段的（for 的头、几个实例）：现在这个函数里最前面的那段
        for addr in all.items {
            if (best != null and addr >= best) continue;
            const there = self.outer_function(t, addr) ?? continue;
            if (there == here) best = addr;
        }
        return best ?? return error.other_function;
    }

    /// 执行点挪到 to（jump_place 给的）
    pub fn jump_to(self: *Debugger, out: mem.Allocator, to: u64) !Frame {
        if (self.done or self.tid != self.event_tid) return error.bad_state;
        // 停在断点上的那个，指令是拿掉了的：人不在那里了，插回去
        if (mem.replace(&self.at_bp, null)) |left| {
            for *b in self.bps.items { if (b.addr == left and !b.inserted) try os_insert(self, b); }
        }
        try os_set_pc(self, to);
        self.past_trap = 0;
        self.pending_exception = false; // 从出错的那一行挪开：那次出错不再交给程序
        for *b in self.bps.items { // 挪到的地方有断点：已经停在那里了，继续时越过它
            if (b.addr != to or !b.inserted) continue;
            os_remove(self, b);
            self.at_bp = to;
        }
        return self.locate(out, to) ?? return error.no_symbols;
    }

    // 这个地址在哪个实体函数里（内联进来的算外面那个）
    fn outer_function(self: *Debugger, t: mem.Allocator, addr: u64) ?[]const u8 {
        @allow(.deinit) // 在区里
        var frames: RawList(Frame) = .{};
        self.frames_of(t, addr, &frames);
        return if (frames.items.len == 0) null else frames.items[^1].func;
    }

    /// 同 run_to_line，跑到一个函数的开头
    pub fn run_to_function(self: *Debugger, name: []const u8) !Event {
        const id = try self.break_function(name);
        defer self.drop_temporary(id);
        return self.resume();
    }

    // 在源文件（路径结尾对得上）的某一行上下断点；这一行没有代码时落在后面最近有代码的行
    pub fn break_line(self: *Debugger, file: []const u8, line: u32) !u32 {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        var all: RawList(u64) = .{};
        defer all.deinit(arena.allocator());
        const addr = self.past_opening(try self.find_line(arena.allocator(), file, line, &all));
        for *x in all.items { x.* = self.past_opening(x.*); }
        const id = try self.add_break(addr);
        const point = &self.points.items[^1];
        point.file = mem.dupe(self.a, u8, file);
        point.line = line;
        errdefer self.clear_break(id);
        for other in all.items {
            if (other == addr) continue;
            if (self.inside_call(arena.allocator(), other, all.items)) continue;
            try self.attach(id, other, true);
        }
        return id;
    }

    // 落点正好是函数的头一条指令（|p| => p.day 整个写在一行、断在 fn 那一行）：挪到开场以后，参数存好了才看得到（同按名字断）
    fn past_opening(self: *Debugger, at: u64) u64 {
        const r = os_function_range(self, at) ?? return at;
        if (r[0] != at) return at;
        const body = (os_body_addr(self.symbols(at), at) catch null) ?? return at;
        return if (body < r[1]) body else at;
    }

    // 这一行的落点 at 是不是在一个内联进来的函数里面，而同一个函数里这一行另有不在内联里的落点（places 里）：
    // 贴进调用处的函数（io.println($"…") 这种）体里的指令也记着调用那一行，在那里再停一次只是同一行停两遍
    fn inside_call(self: *Debugger, out: mem.Allocator, at: u64, places: []const u64) bool {
        var here: RawList(Frame) = .{};
        defer here.deinit(out);
        self.frames_of(out, at, &here);
        if (here.items.len < 2 or !here.items[0].inlined) return false;
        const outer = here.items[here.items.len - 1].func;
        for p in places {
            if (p == at) continue;
            var there: RawList(Frame) = .{};
            defer there.deinit(out);
            self.frames_of(out, p, &there);
            if (there.items.len == 0 or there.items[0].inlined) continue;
            if (there.items[there.items.len - 1].func == outer) return true;
        }
        return false;
    }

    /// 这个地址上写着断点指令的话，落在这里的断点里的一个
    pub fn break_at(self: *const Debugger, addr: u64) ?u32 {
        for b in self.bps.items { if (b.addr == addr) return b.id; }
        return null;
    }

    // 断点 id 多一处落点：这个地址上还没写断点指令的写上；这个断点已经落在这里的不重复记
    fn attach(self: *Debugger, id: u32, addr: u64, secondary: bool) !void {
        for p in self.places.items { if (p.id == id and p.addr == addr) return; }
        if (self.break_at(addr) == null) {
            var bp = Breakpoint{ .id, .addr, .saved = 0, .inserted = false };
            try os_insert(self, &bp);
            self.bps.push(self.a, bp);
        }
        self.places.push(self.a, .{ .id, .addr, .secondary });
    }

    // 新的一个断点，落在 addr（那里已经有别的断点也是新的一个：各有各的条件）
    /// 在一条指令的地址上下断点（反汇编里点的）
    pub fn break_address(self: *Debugger, addr: u64) !u32 {
        return self.add_break(addr);
    }

    fn add_break(self: *Debugger, addr: u64) !u32 {
        const id = self.next_id;
        try self.attach(id, addr, false);
        self.points.push(self.a, .{ .id });
        self.next_id += 1;
        return id;
    }

    // 映像已被卸载，原地址可能重用；丢掉断点时不能再向原地址写保存的指令。
    pub fn forget_range(self: *Debugger, lo: u64, hi: u64) void {
        // 同一映像内的多个落点可能一起失效，先把它们全部标为已卸载。
        for *b in self.bps.items { if (b.addr >= lo and b.addr < hi) b.inserted = false; }
        // 有落点在这段里的断点整个撤掉（它别处的落点也撤）
        var i: usize = 0;
        while (i < self.places.items.len) {
            const p = self.places.items[i];
            if (p.addr >= lo and p.addr < hi) {
                self.clear_break(p.id);
                i = 0;
            } else i += 1;
        }
        // 剩下的是没有断点认领的指令（不该有）：一并丢掉
        i = 0;
        while (i < self.bps.items.len) {
            const b = self.bps.items[i];
            if (b.addr >= lo and b.addr < hi) _ = self.bps.swap_remove(i) else i += 1;
        }
    }

    /// 撤掉一个断点：它的落点都不算了；一个地址上没有别的断点了才把那里的断点指令拿掉
    pub fn clear_break(self: *Debugger, id: u32) void {
        var i: usize = 0;
        while (i < self.places.items.len) {
            if (self.places.items[i].id != id) {
                i += 1;
                continue;
            }
            const addr = self.places.swap_remove(i).addr;
            var heir: ?u32 = null; // 这个地址上剩下的断点里的一个
            for p in self.places.items { if (p.addr == addr) heir = p.id; }
            for *b, k in self.bps.items, [0..) {
                if (b.addr != addr) continue;
                if (heir) |other| {
                    b.id = other;
                } else {
                    os_remove(self, b);
                    self.bps.swap_remove(k);
                }
                break;
            }
        }
        for b, k in self.points.items, [0..) {
            if (b.id != id) continue;
            mem.free(self.a, b.condition);
            mem.free(self.a, b.file);
            mem.free(self.a, b.func);
            self.points.swap_remove(k);
            break;
        }
    }

    // 走到某处用的那个用完撤掉，号还回去：用户下一个断点接着自己上一个数
    pub fn drop_temporary(self: *Debugger, id: u32) void {
        self.clear_break(id);
        if (self.next_id == id + 1) self.next_id = id;
    }

    pub fn break_addr(self: *const Debugger, id: u32) ?u64 {
        for b in self.places.items { if (b.id == id and !b.secondary) return b.addr; }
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
        self.fiber = null; // 走的总是停住的那个线程
        while (true) {
            const ev = try self.advance(false);
            switch (ev) {
                // 都不该停（条件不成立 / 还在忽略的次数里）：接着跑（os_resume 会先越过这个断点）
                .breakpoint => |site| return .{ .breakpoint = self.decide(site) ?? continue },
                .watchpoint => {},
                else => {},
            }
            return ev;
        }
    }

    // 停在一条断点指令上：落在这个地址的断点各判各的（次数、条件），该停的记进 passed（编号从小到大）、给最小的那个；
    // 一个都不该停是 null。site 是系统那层报的编号（这个地址上的断点里的一个）
    fn decide(self: *Debugger, site: u32) ?u32 {
        self.passed.clear();
        var at = self.at_bp;
        if (at == null) {
            for b in self.bps.items { if (b.id == site) at = b.addr; }
        }
        var here = RawList(u32){};
        defer here.deinit(self.a);
        if (at) |addr| {
            for p in self.places.items { if (p.addr == addr) here.push(self.a, p.id); }
        }
        if (here.items.len == 0) return site; // 没有断点认领的指令：停下，让人看
        var scratch = mem.Arena.init(self.a);
        defer scratch.deinit();
        var hidden: usize = 0;
        for id in here.items {
            // 条件里的名字按它要停的那层认
            var own: usize = 0;
            for *p in self.points.items { if (p.id == id) own = self.hide_for(scratch.allocator(), at.!, p); }
            self.stand_at_door(at.!, own);
            if (!self.should_stop(id)) continue;
            if (self.passed.items.len == 0 or id < self.passed.items[0]) hidden = own;
            var k = self.passed.items.len;
            self.passed.push(self.a, id);
            while (k > 0 and self.passed.items[k - 1] > id) : (k -= 1) {
                self.passed.items[k] = self.passed.items[k - 1];
                self.passed.items[k - 1] = id;
            }
        }
        self.stand_at_door(at.!, hidden);
        return if (self.passed.items.len != 0) self.passed.items[0] else null;
    }

    fn should_stop(self: *Debugger, id: u32) bool {
        var idx: ?usize = null;
        for b, i in self.points.items, [0..) {
            if (b.id == id) idx = i;
        }
        const bp = &self.points.items[idx ?? return true];
        bp.hits += 1;
        if (bp.hits <= bp.ignore) return false;
        if (bp.condition.len == 0) return true;
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const vars = self.locals(arena.allocator()) catch return true; // 读不到变量：停下，让人看
        return (condition(self, arena.allocator(), vars, bp.condition) catch return true) ?? true;
    }

    // 放开跑到下一个事件，不看断点的条件、不记命中次数（resume、单步、call.bsl 的调用都走它）
    pub fn advance(self: *Debugger, single: bool) !Event {
        if (single and self.tid != self.event_tid) return error.bad_state;
        self.tid = self.event_tid;
        self.hidden = 0;
        const ev = try os_resume(self, single);
        if (!single and (builtin.os == .linux or builtin.os == .macos)) self.eh_loaded = false;
        self.event_tid = self.tid;
        return ev;
    }

    // 执行一条指令
    pub fn step(self: *Debugger) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        return self.advance(true);
    }

    /// 执行一条指令，是调用的话跑到它返回（反汇编视图里的“步过”）
    pub fn next_instruction(self: *Debugger) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        const before = try self.pc();
        const sp = try self.reg(.rsp);
        const ev = try self.step();
        if (ev != .stepped) return ev;
        return self.run_to(self.call_return(before, sp, try self.pc()) ?? return ev);
    }

    // 临时断点只由这次单步持有，途中碰到用户断点、观察点或异常时原样报告。
    fn run_to(self: *Debugger, addr: u64) !Event {
        const id = try self.add_break(addr); // 那里有用户的断点也另下一个：它的条件不成立时这一步照样要停在那里
        defer self.drop_temporary(id);
        const tid = self.event_tid;
        while (true) {
            const ev = try self.resume();
            if (ev != .breakpoint or ev.breakpoint != id) return ev;
            if (self.event_tid == tid) return .stepped;
        }
    }

    /// 走完现在这个函数（内联进来的也算），停在调用它的地方
    pub fn step_out(self: *Debugger) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        if (self.tid != self.event_tid) return error.bad_state;
        if (try self.leave_inlined()) |ev| return ev;
        const frames = try self.backtrace(self.a, 2);
        defer mem.free(self.a, frames);
        if (frames.len < 2 or frames[1] == 0) return error.not_found;
        return self.arrived(try self.run_to(frames[1]));
    }

    pub fn step_line(self: *Debugger) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        return self.source_step(false, "");
    }

    /// 这一行里有几个调用时挑着步入：只进叫 name 的那个（draw(size(), color()) 里直接进 draw），别的跑完；
    /// 这一行走完了也没碰到就停在下一行
    pub fn step_into(self: *Debugger, name: []const u8) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        return self.source_step(false, name);
    }

    pub fn next_line(self: *Debugger) !Event {
        self.fiber = null; // 走的总是停住的那个线程
        return self.source_step(true, "");
    }

    // x86_64 的近调用把返回地址压栈。单步后从栈顶核对返回地址，直接、间接调用都不需要自己解码指令长度。
    fn call_return(self: *Debugger, pc_before: u64, sp_before: u64, pc_after: u64) ?u64 {
        if (builtin.arch == "aarch64") {
            // BL / BLR 把下一条指令的地址放进 x30，不在栈上压返回地址。
            return if (self.is_call(pc_before)) pc_before +% 4 else null;
        }
        const sp = self.reg(.rsp) catch return null;
        if (sp +% 8 != sp_before) return null;
        var buf: [8]u8 = undefined;
        if (!os_mem_read(self, sp, &buf)) return null;
        const ret = mem.read(u64, &buf, .little);
        if (ret <= pc_before or ret - pc_before > 15 or ret == pc_after) return null;
        return ret;
    }

    // 走一条指令；是调用的话：步入（enters）进到叫 only 的函数的序言之后就停（done），别的跑到它返回
    const Stride = union(enum) { done: Event, within };

    fn stride(self: *Debugger, t: mem.Allocator, enters: bool, only: []const u8) !Stride {
        const before = try self.pc();
        const sp = try self.reg(.rsp);
        const ev = try self.step();
        if (ev != .stepped) return .{ .done = ev };
        const pc_after = try self.pc();
        const ret = self.call_return(before, sp, pc_after) ?? return .within;
        if (enters) if (try self.enter(t, pc_after, only)) |got| return .{ .done = got };
        if (enters) if (self.locate(t, pc_after)) |entry| if (is_thunk(entry.func, entry.line)) { // 转接函数：穿过去，不停在它里面
            for _ in [0..200) {
                switch (try self.stride(t, true, only)) { .done => |got| return .{ .done = got }, .within => {} }
                const at = try self.pc();
                if (at == ret) return .within; // 它转给的那个不要进，已经跑完了
                const now = self.locate(t, at) ?? continue;
                if (now.func == entry.func) continue;
                if (try self.enter(t, at, only)) |got| return .{ .done = got }; // 跳过去的（优化过的是 jmp）
                break;
            }
        };
        const back = try self.run_to(ret);
        return if (back != .stepped) .{ .done = back } else .within;
    }

    // 刚进到 at 那个函数：是要停的（有源码、叫 only）跑到它的序言之后；不要停的是 null
    fn enter(self: *Debugger, t: mem.Allocator, at: u64, only: []const u8) !?Event {
        const entry = self.locate(t, at) ?? return null;
        if (entry.file.len == 0 or is_thunk(entry.func, entry.line)) return null;
        if (only.len != 0 and name_match(entry.func, only) == .none) return null;
        const body = (try os_body_addr(self.symbols(at), at)) ?? return .stepped;
        const loc = self.locate(t, body) ?? return .stepped;
        if (body <= at or loc.func != entry.func) return .stepped;
        return try self.arrived(try self.run_to(body));
    }

    // only：只进叫它的函数（空的是碰到的头一个）
    fn source_step(self: *Debugger, over: bool, only: []const u8) !Event {
        var kept = mem.Arena.init(self.a);
        defer kept.deinit();
        var scratch = mem.Arena.init(mem.c_allocator());
        defer scratch.deinit();
        const t = scratch.allocator();
        const from = try self.pc();
        @allow(.deinit) // 在区里
        var first: RawList(Frame) = .{};
        self.frames_of(kept.allocator(), from, &first);
        const skip = self.outside(from, first.items.len);
        // 从外往里数，起点在第几层、那一层在哪一行
        const depth = first.items.len - skip;
        const start = if (depth != 0) &first.items[skip] else null;
        if (!over) { // 正站在门口：进门，不走指令
            for k in [0..skip) {
                const f = &first.items[skip - 1 - k];
                if (only.len == 0 or name_match(f.func, only) != .none) return self.go_in(t, from, f, skip - 1 - k);
            }
        }
        for _ in [0..1000000) {
            scratch.reset();
            switch (try self.stride(t, !over, only)) { .done => |ev| return ev, .within => {} }
            const at = try self.pc();
            @allow(.deinit) // 在区里
            var chain: RawList(Frame) = .{};
            self.frames_of(t, at, &chain);
            if (chain.items.len == 0) continue;
            // 外面几层和起点一样：在那个函数里，或者它内联进来的函数里
            var shared: usize = 0;
            while (shared < depth and shared < chain.items.len
                and same_level(&chain.items[^(shared + 1)], &first.items[^(shared + 1)])) shared += 1;
            const deeper = if (shared == 0) 0 else chain.items.len - shared;
            const here = &chain.items[deeper];
            const doors = if (deeper == 0) 0 else self.doors(t, at, chain.items);
            const moved = start == null or shared < depth or here.line != start.line or here.file != start.file;
            if (here.line != 0 and moved and doors >= deeper) {
                self.stand_at_door(at, deeper);
                return .stepped;
            }
            if (over or deeper == 0 or doors < deeper) continue;
            const f = &chain.items[deeper - 1]; // 这一行里内联进来的一个调用
            if (only.len == 0 or name_match(f.func, only) != .none) return self.go_in(t, at, f, deeper - 1);
        }
        return error.bad_state;
    }

    // 从门口进到内联函数 f 里：走过它放参数的那几条（还在声明那一行的），这时参数才读得对；碰到调用、走出去了就停。
    // LLVM 自己内联的没有那几条，门口就是体里的头一句。
    // hidden：它里面还有几层也在门口
    fn go_in(self: *Debugger, t: mem.Allocator, from: u64, f: *const Frame, hidden: usize) !Event {
        var at = from;
        if (hidden == 0 and f.line == f.declared) for _ in [0..64) {
            if (self.is_call(at)) break;
            const ev = try self.step();
            if (ev != .stepped) return ev;
            at = try self.pc();
            @allow(.deinit) // 在区里
            var chain: RawList(Frame) = .{};
            self.frames_of(t, at, &chain);
            var line: ?u32 = null;
            for x in chain.items { if (same_level(&x, f)) line = x.line; }
            const l = line ?? break; // 出了这个函数：整个就一行
            if (l == 0 or l == f.line) continue;
            const inner = self.doors(t, at, chain.items); // 头一句又是一个内联的调用：停在它门口
            for k in [0..chain.items.len) {
                if (same_level(&chain.items[k], f)) self.stand_at_door(at, #min(inner, k));
            }
            return .stepped;
        };
        self.stand_at_door(at, hidden);
        return .stepped;
    }

    // at 那条指令是不是调用
    fn is_call(self: *Debugger, at: u64) bool {
        var b: [4]u8 = undefined;
        if (!os_mem_read(self, at, &b)) return false;
        if (builtin.arch == "aarch64") {
            const word = mem.read(u32, &b, .little);
            return (word & 0xfc000000) == 0x94000000 or (word & 0xfffffc1f) == 0xd63f0000;
        }
        const op = if (b[0] & 0xf0 == 0x40) b[1..] else b[0..]; // REX 前缀
        return op[0] == 0xe8 or (op[0] == 0xff and (op[1] >> 3 & 7) == 2);
    }

    // 停在内联进来的函数里：步出是走到它外头。不在里面的是 null
    fn leave_inlined(self: *Debugger) !?Event {
        var kept = mem.Arena.init(self.a);
        defer kept.deinit();
        var scratch = mem.Arena.init(mem.c_allocator());
        defer scratch.deinit();
        const t = scratch.allocator();
        const from = try self.pc();
        @allow(.deinit) // 在区里
        var first: RawList(Frame) = .{};
        self.frames_of(kept.allocator(), from, &first);
        if (first.items.len == 0) return null;
        const inner = &first.items[self.outside(from, first.items.len)];
        if (!inner.inlined) return null;
        for _ in [0..1000000) {
            scratch.reset();
            switch (try self.stride(t, false, "")) { .done => |ev| return ev, .within => {} }
            const at = try self.pc();
            @allow(.deinit) // 在区里
            var chain: RawList(Frame) = .{};
            self.frames_of(t, at, &chain);
            var inside = chain.items.len == 0;
            for f in chain.items { inside = inside or same_level(&f, inner); }
            if (!inside) return try self.arrived(.stepped);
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
        return if (self.fiber) |at| fibers.frames_of(self, a, at, max) else os_stack(self, a, max);
    }

    // 当前停下的函数里此刻有效的局部变量和形参：名字、类型名、值的文字（基本类型按值、指针是地址、[]u8 是字符串、结构体按字段展开）
    pub fn locals(self: *Debugger, out: mem.Allocator) ![]LocalValue {
        const frame = if (self.fiber != null) (try self.stack(out, 1))[0] else try os_frame(self);
        const site = if (self.visible(out, frame.pc)) |loc| loc.site else 0;
        self.looked_from = frame.pc;
        return os_locals(self, self.symbols(frame.pc), out, frame.pc, &frame, site);
    }

    pub fn locals_at(
        self: *Debugger, out: mem.Allocator, frame: StackFrame, index: usize, site: usize = 0
    ) ![]LocalValue {
        const pc = frame.source_pc(index);
        self.looked_from = pc;
        return os_locals(self, self.symbols(pc), out, pc, &frame, site);
    }

    /// 往被调进程的标准输入写（launch_captured 起的才有；macOS 还没接）。它停着也能写：先存在管道里（64 KB），
    /// 它接着跑时读到；管道满了、它又没在读时这里会等
    pub fn send_input(self: *Debugger, bytes: []const u8) !void {
        const f = self.input ?? return error.not_supported;
        f.write_all(io.blocking(), bytes) catch return error.system_error;
    }

    /// 关掉它的标准输入：它那边读到结尾
    pub fn end_input(self: *Debugger) void {
        if (self.input) |f| f.close(io.blocking());
        self.input = null;
    }

    /// frames 是现在的调用栈（source_stack）：是运行时停进来的就给出事的那层和 panic 的话，别的停法是 null
    pub fn fault(self: *Debugger, out: mem.Allocator, frames: []const SourceFrame) ?Fault {
        if (frames.len == 0) return null;
        const top = frames[0].loc ?? return null;
        if (top.func != "bs_stop_in_debugger") return null;
        var message: []const u8 = "";
        for f, i in frames, [0..) {
            const loc = f.loc ?? continue;
            // 断言没过也停在这里（栈里没有 bs_panic）：那时不读，免得拿到上一次 panic 的话
            if (loc.func == "bs_panic" and message.len == 0) message = self.panic_text(out, f); // 转接的那层也叫这个名字、读不到
            const inside = loc.func.starts_with("bs_")
                or loc.func.starts_with("std.diag.runtime.")
                or loc.func.starts_with("std.diag.testing.");
            if (inside or loc.line == 0) continue;
            return .{ .frame = i, .message };
        }
        return .{ .frame = 0, .message };
    }

    // 这次 panic 的话：运行时记在 bs_panic_message 里（优化过的构建里参数常常读不到）；
    // 老的运行时没有它，读 bs_panic(msg, file, line) 那一层的 msg
    fn panic_text(self: *Debugger, out: mem.Allocator, f: SourceFrame) []const u8 {
        if (self.find_global("bs_panic_message") ?? self.find_global("std.diag.runtime.panic_message")) |g| {
            const word = os_read(self, out, g.at.address, 8) catch "";
            if (word.len == 8) {
                if (values.c_text(self, out, mem.read(u64, word.ptr, .little), 1024)) |got| return got.text;
            }
        }
        const vars = self.locals_at(out, f.state, f.physical, f.site()) catch return "";
        for v in vars {
            if (v.name != "msg") continue;
            const p = v.number ?? return "";
            const got = values.c_text(self, out, #bit_cast(u64, p), 1024) ?? return "";
            return got.text;
        }
        return "";
    }

    // 值的展开和求值在 values.bsl，这几个是挂在调试器上的入口
    pub fn children(self: *Debugger, out: mem.Allocator, parent: ValueRef) ![]LocalValue {
        return value_children(self, out, parent);
    }

    pub fn elements(self: *Debugger, out: mem.Allocator, parent: ValueRef, start: usize, count: usize) ![]LocalValue {
        return value_elements(self, out, parent, start, count);
    }

    pub fn evaluate(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, expression: []const u8) !LocalValue {
        return value_at(self, out, vars, expression);
    }

    /// 日志断点的那句话（到了不停、打一句接着跑的断点；调试适配器和界面库的 IDE 都用）：{式子} 换成它现在的值——照 expression 算，
    /// 局部变量、字段、算式都行，能带格式（{x:.2}、{n:04x}），算不出来的原样留着——末尾加换行。字从 out 分配
    pub fn log_text(self: *Debugger, out: mem.Allocator, message: []const u8) []const u8 {
        const vars: []const LocalValue = self.locals(out) catch &.{};
        return fmt.alloc_print(out, $"{interpolate(self, out, vars, message, true) catch message}\n");
    }

    /// 人自己敲的式子（命令行的 p、编辑器调试控制台）：多认一种——调用被调试程序里的函数（call.bsl）。
    /// 自动算的地方（条件断点、监视、悬停）用 expression，不会去调函数
    pub fn typed(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !Evaluation {
        self.kept = 0;
        self.why = "";
        const c = try call.unchain(self, out, vars, input, true); // p self.peek(0).name、p make(3).x、p a.first().next()
        if (call.call_text(self, out, c.vars, c.text)) |found| {
            if (found) |v| return v;
        } else |e| {
            // 程序里没有这个函数：容器的 .len() 这些调试器自己答（call.bsl 的 known_call）
            if (e == error.not_found or e == error.ambiguous) {
                if (call.known_call(self, out, c.vars, c.text)) |v| return v;
            }
            self.why = ""; // 找函数时试过当变量看：那几句不是给人看的
            return e;
        }
        if (call.known_call(self, out, c.vars, c.text)) |v| return v; // #tag_name(…)：# 开头的不算函数调用的写法
        return evaluate(self, out, c.vars, c.text, true); // 式子里夹着调用：p total(xs) + 1、p xs[xs.len() - 1]
    }

    /// typed / expression 没成：给人看的一句
    pub fn problem(self: *const Debugger, out: mem.Allocator, input: []const u8, e: anyerror) []const u8 {
        if (self.why.len != 0) return self.why;
        const s = input.trim();
        if (s.starts_with("*") and s.len > 1) // C 的写法
            return fmt.alloc_print(out, $"what a pointer points at is written after it: '{s[1..].trim()}.*'");
        if (s.contains("->"))
            return fmt.alloc_print(
                out, $"a field is reached with '.', through a pointer too: '{s.replace(out, "->", ".")}'"
            );
        return if (call.is_call(out, input)) call.call_problem(e) else "unknown value or invalid expression";
    }

    pub fn expression(self: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !Evaluation {
        return evaluate_text(self, out, vars, input);
    }

    /// 打了一半的式子能接成什么（complete.bsl）：监视、调试控制台、断点的条件用
    pub fn complete(
        self: *Debugger, out: mem.Allocator, vars: []const LocalValue, text: []const u8, at: usize
    ) Completion {
        return complete.complete(self, out, vars, text, at);
    }

    /// 改一个值（变量、字段、元素；values.bsl 的 assign_value 说了能改什么），返回改完读出来的
    pub fn assign(
        self: *Debugger, out: mem.Allocator, vars: []const LocalValue, v: LocalValue, text: []const u8
    ) !LocalValue {
        return assign_value(self, out, vars, v, text);
    }

    // 现在停在哪（函数、文件、行）
    pub fn location(self: *Debugger, out: mem.Allocator) ?Frame {
        return self.visible(out, self.pc() catch return null);
    }

    // 同 locate，门口还没进去的几层不算
    pub fn visible(self: *Debugger, out: mem.Allocator, addr: u64) ?Frame {
        var frames: RawList(Frame) = .{};
        defer frames.deinit(out);
        self.locations(out, addr, &frames);
        return if (frames.items.len == 0) null else frames.items[self.outside(addr, frames.items.len)];
    }
};

fn same_level(x: *const Frame, y: *const Frame) bool {
    return x.site == y.site and x.func == y.func;
}

// 调试信息里的全路径 full 是不是人写的那个文件：一段段从后面对得上，斜杠、大小写（Windows）不分
fn same_file(full: []const u8, file: []const u8) bool {
    if (file.len > full.len) return false;
    const at = full.len - file.len;
    for c, i in file, [0..) {
        const x = if (full[at + i] == '\\') '/' else ascii.to_lower(full[at + i]);
        const y = if (c == '\\') '/' else ascii.to_lower(c);
        if (x != y) return false;
    }
    return at == 0 or full[at - 1] in .{ '/', '\\' };
}

/// Debugger.jump 没成时给人看的话
pub fn jump_problem(e: anyerror) []const u8 {
    return switch (e) {
        error.other_function => "that line is in another function: the next statement can only move inside the function it stopped in",
        error.not_found => "no code at that line or after it",
        error.unsupported, error.read_only => "can't move the next statement here",
        else => "can't move the next statement now (the program isn't stopped here)",
    };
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

pub const Reg = enum { rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, rip, eflags };

/// 怎么起被调试的程序
pub const Launch = struct {
    args: []const []const u8 = &.{}, // 已经分开的参数：空参数、空格、引号、末尾的反斜杠都照原样到
    cwd: []const u8 = "", // 它的当前文件夹；空的跟着这个进程
    env: []const io.process.EnvVar = &.{}, // 在这个进程的环境上改这几个；null 是不给它
    // 它的标准输出、错误接到 output（继续之前要有人读走），标准输入也是管道（send_input 写、end_input 关）；管道随调试器一起关
    capture: bool = false,
};

pub fn launch_with(a: mem.Allocator, exe: []const u8, how: Launch) !Debugger {
    var line: RawList(u8) = .{};
    defer line.deinit(a);
    io.process.append_command_line(a, how.args, &line) catch return error.launch_failed;
    return start_session(a, exe, line.items, &how);
}

pub fn launch_argv(a: mem.Allocator, exe: []const u8, args: []const []const u8) !Debugger {
    return launch_with(a, exe, .{ .args });
}

pub fn launch_captured(a: mem.Allocator, exe: []const u8, args: []const []const u8) !Debugger {
    return launch_with(a, exe, .{ .args, .capture = true });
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

/// 附加到一个正在跑的进程，停在这一刻：之后和 launch 起的一样——断点、单步、看变量、改变量；它的输出不归我们。
/// deinit 时放手（断点都拿掉），它接着跑。没有这个进程是 error.not_found；不让附加（别的用户的、已经有调试器了、
/// Linux 的 ptrace_scope、macOS 的开发者工具授权管着）是 error.access_denied；别的系统、架构是 error.unsupported
pub fn attach(a: mem.Allocator, pid: u32) !Debugger {
    if (pid == io.process.id()) return error.access_denied;
    var d = Debugger{ .a, .primary = .{ .a }, .attached = true, .loader_pending = false };
    errdefer d.deinit();
    try os_attach(&d, pid);
    d.event_tid = d.tid;
    return d;
}

/// attach 没成时给人看的一句
pub fn attach_problem(e: anyerror) []const u8 {
    return switch (e) {
        error.not_found => "there's no such process",
        error.unsupported => "attaching isn't done for this system yet",
        error.access_denied => if (builtin.os == .linux)
            "not allowed: it's another user's, something else is tracing it, or the system forbids it ('echo 0 | sudo tee /proc/sys/kernel/yama/ptrace_scope' allows it until the next boot)"
            else "not allowed: it's another user's or runs elevated, or it already has a debugger",
        else => #error_name(e)
    };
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
pub fn thread_stacks(d: *Debugger, @arena out: mem.Allocator, max: usize) ![]ThreadStack {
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

// 起一个程序，停在它第一次事件（进程建好）之后、还没跑到 main：符号已经读好，可以下断点
pub fn launch(a: mem.Allocator, exe: []const u8, args: []const u8) !Debugger {
    return start_session(a, exe, args, &.{});
}

// args：写成一行的参数（how.args 不看）
fn start_session(a: mem.Allocator, exe: []const u8, args: []const u8, how: *const Launch) !Debugger {
    var d = Debugger{ .a, .primary = .{ .a }, .capture = how.capture };
    errdefer d.deinit();
    // 只有文件名的（当前文件夹里的 main.exe）系统不在当前文件夹找：换成完整的路径
    const full = io.path.absolute(a, exe) catch return error.launch_failed;
    defer mem.free(a, full);
    try os_load_symbols(&d.primary, full);
    try os_launch(&d, full, args, how);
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
    _ = try d.step_line();
    const l1 = d.location(a).!.line;
    try #expect(l1 != l0);
    // 不同优化档的行表可能合并或拆分初始化。跨过调用，直到 y 的值在当前帧可读。
    for _ in [0..10) {
        _ = try d.next_line();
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
            // 日志断点的那句话：{式子} 换成值，算不出来的原样留着
            try #expect(d.log_text(a, "pair is {pair.a} and {pair.b}, {nope}") == "pair is 7 and true, {nope}\n");
        }
    }
    // 行断点：解析到的地址回头查，就是这一行（不靠“后面会不会执行到”，各台机器上编出来的指令顺序不同）
    const rid = try d.break_line("debugger/index.bsl", l2);
    try #expect(d.locate(a, d.break_addr(rid).!).!.line == l2);
    d.clear_break(rid);
    // 继续：先拿掉第一个断点（已经过了），再跑到第二个函数开头
    d.clear_break(id);
    const ev2 = try d.run_to_function("debuggee_two"); // 临时的断点：停下就撤
    try #expect(ev2 == .breakpoint);
    try #expect(d.location(a).!.func.contains("debuggee_two"));
    try #expect(d.bps.items.len == 0);
    // 跑到某一行也一样；那一行后面没有代码的下不了
    try #expect_error(error.not_found, d.run_to_line("debugger/index.bsl", 4_000_000));
    try #expect(d.bps.items.len == 0);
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

test "调试器：同一处的两个断点各有各的编号和条件——停在条件成立的那个上；撤掉它另一个还在、照它自己的条件（Windows、Linux）" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer d.deinit();
    const never = try d.break_function_body("debuggee_two");
    const yes = try d.break_function_body("debuggee_two");
    try #expect(never != yes);
    try #expect(d.points.items.len == 2 and d.bps.items.len == d.break_places(never)); // 断点指令一个地址还是一份
    try d.set_condition(never, "x == 99");
    try d.set_condition(yes, "x >= 2");
    const ev = try d.resume();
    try #expect(ev == .breakpoint and ev.breakpoint == yes);
    try #expect(d.passed.items.len == 1 and d.passed.items[0] == yes);
    d.clear_break(yes);
    try #expect(d.break_addr(never) != null and d.points.items.len == 1 and d.bps.items.len == d.break_places(never));
    try #expect((try d.resume()) == .exited);
}

test "调试器：跑到某处——那里已有的断点不该停（还在忽略的次数里）也照样停下；临时的那个撤掉、原来的还在（Windows、Linux）" {
    if (posix.darwin) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer d.deinit();
    const quiet = try d.break_function("debuggee_two");
    d.set_ignore(quiet, 5); // 这个函数只调一次：它自己不会停
    const ev = try d.run_to_function("debuggee_two");
    try #expect(ev == .breakpoint and ev.breakpoint != quiet);
    try #expect(d.points.items.len == 1 and d.points.items[0].id == quiet and d.points.items[0].hits == 1);
    try #expect((try d.resume()) == .exited);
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
    _ = try d.next_line();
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
    try #expect(d.thread_info(a, d.current_thread()).name == "debuggee"); // thread.spawn 起的名字
    try #expect(d.current_thread() != d.main_tid and d.thread_info(a, d.main_tid).name != "debuggee");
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

test const doomed_name = "要 panic 的目标 doomed marker fixture";

@inline(.never)
test fn doomed(label: [*:0]const u8, n: usize) u8 {
    const xs = [_]u8{ 1, 2, 3 };
    if (n >= xs.len) #panic("doomed went past the end"); // 自己 panic：release 不查下标，越界了也接着跑
    return xs[n] + label[0];
}

test "要 panic 的目标 doomed marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list {
        if (x == doomed_name) _ = doomed("see \"you\"\n", opaque_input(7)); // 只有下面那个测试单独起它时才 panic
    }
}

test "调试器：panic 停进来时给出事的那一层和 panic 的话；C 字符串的指针带着字（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没做
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch_captured(a, (try io.process.exe_path(a)).!, &.{doomed_name});
    defer d.deinit();
    const ev = try d.resume();
    if (ev == .exited) io.eprintln($"the target exited with code {ev.exited} instead of stopping at its panic");
    try #expect(ev == .exception);
    const frames = try d.source_stack(a, 64);
    const f = d.fault(a, frames) ?? return error.not_found;
    try #expect(f.message == "doomed went past the end");
    try #expect(f.frame > 0 and frames[f.frame].loc.!.func.ends_with("doomed"));
    const at = frames[f.frame];
    const vars = try d.locals_at(a, at.state, at.physical, at.site());
    var seen = false;
    for v in vars {
        if (v.name != "label") continue;
        seen = true;
        // 优化过的构建里 panic 以后用不到 label 了，值可以已经没有（<optimized out>）
        // 指针的类型名：DWARF 里记着源码的写法，CodeView 的指针没有名字、照所指的类型拼
        try #expect(v.type_name == (if (builtin.os == .windows) "*u8" else "[*:0]const u8"));
        try #expect(v.lost or v.text.ends_with(" \"see \\\"you\\\"\\n\""));
    }
    try #expect(seen);
    // 停在断点上的不是
    var plain = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer plain.deinit();
    _ = try plain.break_function("debuggee_marker");
    try #expect((try plain.resume()) == .breakpoint);
    try #expect(plain.fault(a, try plain.source_stack(a, 64)) == null);
}

test const fed_name = "读输入的目标 fed marker fixture";

// 把标准输入读到结尾，读到的字节加起来
@inline(.never)
test fn fed(total: u32) u32 {
    return #black_box(total) + 1;
}

test "读输入的目标 fed marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list {
        if (x != fed_name) continue; // 只有下面那个测试单独起它时才读
        var total: u32 = 0;
        var b: [64]u8 = undefined;
        while (true) {
            const n = io.stdin().read(&b) catch 0;
            if (n == 0) break;
            for c in b[0..n] { total += c; }
        }
        _ = fed(total);
    }
}

test "调试器：给被调进程的标准输入写东西、关掉；它停着时写的接着跑能读到（Windows、Linux）" {
    if (posix.darwin) return; // macOS 的调试接口还没接标准输入
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch_captured(a, (try io.process.exe_path(a)).!, &.{fed_name});
    defer d.deinit();
    const id = try d.break_function_body("fed");
    try d.send_input("ab"); // 它还停在入口：先存在管道里
    try d.send_input("c\n");
    d.end_input();
    var refused = false; // 关了以后不能再写
    d.send_input("x") catch |e| { refused = e == error.not_supported; };
    try #expect(d.input == null and refused);
    const ev = try d.resume();
    try #expect(ev == .breakpoint and ev.breakpoint == id);
    const frames = try d.source_stack(a, 8);
    const vars = try d.locals_at(a, frames[0].state, frames[0].physical, frames[0].site());
    var seen = false;
    for v in vars {
        if (v.name != "total") continue;
        seen = true;
        try #expect(v.number.! == 'a' + 'b' + 'c' + '\n');
    }
    try #expect(seen);
    // 没用 capture 起的没有这条管道
    var plain = try launch(a, (try io.process.exe_path(a)).!, "debuggee target");
    defer plain.deinit();
    refused = false;
    plain.send_input("x") catch |e| { refused = e == error.not_supported; };
    try #expect(refused);
}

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

const attach_name = "attach marker fixture";
var attach_stop: u32 = 0; // 调试器把它改成 1，那边就走到头
var attach_ticks: u32 = 0;

@inline(.never)
fn tick_here(n: u32) u32 {
    const twice = observed_value(&n) * 2;
    attach_ticks = twice;
    return twice;
}

test "附加的目标 attach marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    var wanted = false;
    for x in args.list { wanted = wanted or x == attach_name; }
    if (!wanted) return; // 只有下面那个测试单独起它时才跑
    try io.write_file(io.blocking(), args.list[^1], "ready"); // 打出来的字测试跑完才看得到：放个文件说好了
    const begun = time.Instant.now();
    var n: u32 = 1;
    while (observed_value(&attach_stop) == 0 and begun.elapsed().secs() < 60) : (n += 1) {
        _ = tick_here(n);
        thread.sleep(time.Duration.from_ms(1));
    }
    try #expect(attach_stop == 1); // 到时间还没人改：没附加上
}

// 附加上去、走两步、改它一个变量，然后放手：断点还在、停在单步以后，放手要把它们收拾干净
fn visit(@arena a: mem.Allocator, pid: u32) !void {
    var d = try attach(testing.allocator(), pid);
    defer d.deinit();
    try #expect(d.current_thread() == d.main_tid and d.tids.items.len >= 1);
    const id = try d.break_function_body("tick_here");
    const ev = try d.resume();
    try #expect(ev == .breakpoint and ev.breakpoint == id);
    const vars = try d.locals(a);
    const n = vars.find(|v| => v.name == "n") ?? return error.not_found;
    try #expect(n.text != "0");
    try #expect(try d.step() is .stepped);
    _ = try d.assign(a, vars, try d.evaluate(a, vars, "attach_stop"), "1");
}

test "调试器：附加到正在跑的进程，断点、变量、单步都行，放手以后它自己跑完" {
    if (builtin.arch != (if (posix.darwin) "aarch64" else "x86_64")) return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const me = (try io.process.exe_path(a)).!;
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-attach");
    defer tmp.deinit();
    const ready = tmp.file(a, "ready");
    var child = try io.process.spawn(io.blocking(), .{
        .argv = &.{ me, attach_name, ready }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore
    });
    var over = false;
    defer if (!over) { child.kill(io.blocking()); _ = child.wait(io.blocking()); };
    while (!io.exists(io.blocking(), ready)) { // 它说好了才附加
        try #expect(child.try_wait() == null);
        thread.sleep(time.Duration.from_ms(5));
    }
    try visit(a, child.id());
    const code = child.wait(io.blocking());
    over = true;
    try #expect(code == 0);
    try #expect_error(error.not_found, attach(testing.allocator(), 0x7fff_fff0));
    // 刚起来、加载器还没走完就附加：它自己撞的初始断点不算停下（2026-12-31：IDE 里当成了程序的异常）
    var early = try io.process.spawn(io.blocking(), .{
        .argv = &.{ me, attach_name, ready }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore
    });
    defer { early.kill(io.blocking()); _ = early.wait(io.blocking()); }
    var d = try attach(testing.allocator(), early.id());
    defer d.deinit();
    const id = try d.break_function_body("tick_here");
    const ev = try d.resume();
    try #expect(ev == .breakpoint and ev.breakpoint == id);
}

test "调试器：刚起来就要暂停：停下的是暂停，不是系统的初始断点，之后的断点照样（Windows、Linux）" {
    if (posix.darwin or builtin.arch != "x86_64") return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-early-pause");
    defer tmp.deinit();
    const me = (try io.process.exe_path(a)).!;
    var d = try launch(testing.allocator(), me, fmt.alloc_print(a, $"\"{attach_name}\" \"{tmp.file(a, "ready")}\""));
    defer d.deinit();
    try d.interrupt();
    try #expect(try d.resume() is .paused);
    const id = try d.break_function_body("tick_here");
    const ev = try d.resume();
    try #expect(ev == .breakpoint and ev.breakpoint == id);
}

const busy_name = "busy marker fixture";

test "采样的目标 busy marker fixture" {
    var args = try io.process.args(testing.allocator());
    defer args.deinit(testing.allocator());
    for x in args.list { if (x == busy_name) watched_total = #trunc(u32, spin_here(5000)); }
}

// 看时间的（采到几个、落在哪看机器忙不忙：CI 上只采到十几个，WSL 里别的测试同时跑时只有六成落在那个函数里）：--slow 才跑
@tag(.slow)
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
    // 采到多少看机器忙不忙（CI 上 0.4 秒只有十几个），这里只看采到了、绝大多数落在那个函数里
    try #expect(p.stacks.items.len >= 4);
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
            try (try HeapWatch.open(&d)).record(1); // 从外面打开内存的记录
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
