// 自己的后端出的一个模块的目标文件：函数的机器码都接在 .text 里，字符串常量在 .rodata，数据（常量数组、表、全局变量）在
// 各自的数据节（DataSection：只读的、可写的、全 0 的、线程局部的，按 COMDAT 去重的各占一节），符号、重定位，
// 写成 ELF（Linux：带 .eh_frame、DWARF 5 的行号）或 COFF（Windows：带 .pdata / .xdata、CodeView 的行号）。
// 函数的帧都是同一个样子（select.bsl）：push rbp；mov rbp, rsp；sub rsp, N …… 尾声 leave；ret（Windows 是 lea rsp, [rbp]；pop rbp；ret），
// 展开信息照它写。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap, RawList};
import std.diag.sym.dwarf_write as dw;
import .encode.{Asm, Reloc};
import .debug.{Types};
import .codeview;
import basalt.platform.target as platform;

pub const Symbol = struct {
    name: []const u8,
    defined: bool = false,
    section: u32 = text_section, // 节号：text_section、rodata_section，2 起是 datas 里的
    value: u64 = 0, // 节里的偏移
    size: u64 = 0,
    global: bool = true, // 本地的：字符串常量
    func: bool = true,
    weak: bool = false, // 按 COMDAT 去重的（几个模块各有一份，链接时留一份）
    tls: bool = false, // 线程局部变量（ELF 的 STT_TLS）
    exported: bool = false, // export 的：默认可见性（别的定义的全局符号是 hidden）
};

// 全局变量的调试信息（DWARF 的单元级变量、CodeView 的 S_GDATA32 这些）：符号、名字、类型（Module.types 的下标）、声明的位置
pub const GlobalDebug = struct { symbol: u32, name: []const u8, type_index: u32, tls: bool, global: bool, file: []const u8, line: u32 };

pub const text_section: u32 = 0;
pub const rodata_section: u32 = 1; // 字符串常量

// 数据节的种类：只读的、只读但带地址的（ELF 的 .data.rel.ro：PIE 里装载时要填地址，填完再设成只读；COFF 照样是 .rdata）、
// 可写的、全 0 的（不占文件）、线程局部的（有初值的、全 0 的）
pub const DataKind = enum { rodata, relro, data, bss, tdata, tbss };

// 一个数据节：同种类、同名字的放在一起；comdat 的一组一节（组名就是里面那个符号的名字）
pub const DataSection = struct {
    kind: DataKind,
    name: []const u8, // ELF 的节名（COFF 照种类换：.rdata、.data、.bss、.tls$；@section 写的照用）
    comdat: ?[]const u8 = null,
    bytes: ArenaList(u8),
    size: u64 = 0, // 全 0 的节只记大小
    alignment: u32 = 1,
    relocs: ArenaList(DataReloc),

    fn zero(self: *const DataSection) bool {
        return self.kind == .bss or self.kind == .tbss;
    }

    fn length(self: *const DataSection) u64 {
        return if (self.zero()) self.size else self.bytes.len() as u64;
    }
};

// 数据里要填的地址（ELF 的 R_X86_64_64、COFF 的 ADDR64）：offset 相对节的开头
pub const DataReloc = struct { offset: u32, symbol: u32, addend: i64 = 0 };

// 一个函数在 .text 里的位置和帧（展开信息用）、源码的位置和行号
// pinned：一定是全局的（export 的转接函数：外面按名字找它，不在 finish 的 roots 里）；naked：@naked 的函数（没有序言，展开信息照伪指令写）
const Fn = struct { symbol: u32, start: u32, size: u32, prologue: Prologue, epilogue: u32, debug: Debug, pinned: bool = false, naked: ?NakedUnwind = null };

// @naked 的函数的展开信息（assembler.Whole 记下的）：.seh_stackalloc（在哪条指令后面、多少）、.seh_endprologue、.seh_handler 的处理函数（符号号）；
// .cfi_undefined %rip（展开到这里停）
pub const SehAlloc = struct { at: u32, size: u32 };
pub const NakedUnwind = struct { seh: bool = false, allocs: []const SehAlloc = &.{}, prolog_end: u32 = 0, handler: ?u32 = null, cfi_undefined_rip: bool = false };

// 行号：从函数开头 offset 起的机器码是 file 的 line 行
pub const Line = struct { offset: u32, file: []const u8, line: u32 };
// body：函数体从哪开始（序言、收参数以后；调试器按函数名下断点停在这里，这时形参已经在它的家里了）
// ret、params：函数的签名（类型表的下标，ret 是 null 时返回 void）
pub const Debug = struct { file: []const u8, line: u32, rows: []const Line, vars: []const Var = &.{}, body: u32 = 0, ret: ?u32 = null, params: []const u32 = &.{} };
// 变量：在帧里的位置（相对 rbp）、类型（Module.types 的下标）；deref：那里放的是变量的地址（lambda 抓到的外层变量）
// live_begin、live_end：在函数里哪段看得到（相对函数开头，左闭右开；都是 0 是整个函数）
pub const Var = struct { name: []const u8, type_index: u32, offset: i32, param: bool, deref: bool = false, live_begin: u32 = 0, live_end: u32 = 0 };

// 序言里几条指令结束的位置（相对函数开头）：push rbp、mov rbp, rsp、sub rsp, N（Windows 的展开码要）；epilogue 是尾声的开头，
// restore 是尾声里弹回 rbp 的那条（leave / pop rbp）结束的位置（CFA 从这里起按 rsp 算）。
// realign 不是 0：帧重新对齐过（select.realigned_prologue）：存的寄存器是 push 的，Windows 上 rbp 是帧寄存器，变量按 rsp 算
pub const Prologue = struct { push_end: u8, frame_end: u8, alloc_end: u8, stack: u32, saves: []const Save = &.{}, realign: u32 = 0, restore: u32 = 0 };

// 序言里存的被调用方保存的寄存器（寄存器分配用到的）：存在 rbp - off（Windows 上重新对齐的帧在 push 的位置），那条指令在 end 结束
pub const Save = struct { reg: Reg, off: u32, end: u8 };

pub const Module = struct {
    arena: *mem.Arena,
    windows: bool,
    symbols: ArenaList(Symbol),
    by_name: ArenaMap([]const u8, u32),
    strings: ArenaMap([]const u8, u32),
    text: ArenaList(u8),
    rodata: ArenaList(u8),
    relocs: ArenaList(Reloc), // .text 的（偏移已经是节里的）
    fns: ArenaList(Fn),
    datas: ArenaList(DataSection),
    consts: ArenaMap(usize, u32), // 放进来的常量数组（按 HIR 表达式的地址，data.const_array）
    globals_debug: ArenaList(GlobalDebug),
    types: ?Types = null, // 变量的类型（调试信息；第一次要时建）
    // release 档：函数（符号）内联以前的 BIR 直接调的、取地址的函数（符号）。别的模块抄进去的是没内联过的 BIR，
    // 会调到这些：finish 算谁要留着时也顺着它们走（add_refs）
    refs: ArenaMap(u32, []const u32),

    pub fn init(arena: *mem.Arena, windows: bool) Module {
        return .{
            .arena,
            .windows,
            .symbols = arena.list(Symbol),
            .by_name = arena.map([]const u8, u32),
            .strings = arena.map([]const u8, u32),
            .text = arena.list(u8),
            .rodata = arena.list(u8),
            .relocs = arena.list(Reloc),
            .fns = arena.list(Fn),
            .datas = arena.list(DataSection),
            .consts = arena.map(usize, u32),
            .globals_debug = arena.list(GlobalDebug),
            .refs = arena.map(u32, []const u32),
        };
    }

    // 函数 symbol 内联以前直接用到的函数（finish 顺着走）
    pub fn add_refs(self: *Module, symbol: u32, refs: []const u32) void {
        if (refs.len != 0) self.refs.put(symbol, mem.dupe(self.arena.allocator(), u32, refs));
    }

    // 调试信息的类型表
    pub fn debug_types(self: *Module, layout: *const platform.Layout, errors: []const []const u8) *Types {
        if (self.types == null) self.types = Types.init(self.arena, layout, errors);
        return &self.types.!;
    }

    pub fn empty(self: *const Module) bool {
        return self.fns.len() == 0 and self.datas.len() == 0;
    }

    // 按名字的符号（没定义的是外部的：链接时找）
    pub fn symbol(self: *Module, name: []const u8) u32 {
        if (self.by_name.get(name)) |id| return id;
        const id = self.symbols.len() as u32;
        self.symbols.push(.{ .name = mem.dupe(self.arena.allocator(), u8, name) });
        self.by_name.put(self.symbols.items()[id].name, id);
        return id;
    }

    // 只读的 C 字符串（末尾补 0），同样的内容共用一个
    pub fn string(self: *Module, bytes: []const u8) u32 {
        if (self.strings.get(bytes)) |id| return id;
        const id = self.symbols.len() as u32;
        const at = self.rodata.len();
        self.rodata.append_slice(bytes);
        self.rodata.push(0);
        const name = mem.dupe(self.arena.allocator(), u8, bytes);
        self.symbols.push(.{ .name = "", .defined = true, .section = rodata_section, .value = at as u64, .size = (bytes.len + 1) as u64, .global = false, .func = false });
        self.strings.put(name, id);
        return id;
    }

    // 数据节：同种类、同名字（不是 COMDAT）的共用一节；COMDAT 的一组一节。给出节号（2 起）
    pub fn data_section(self: *Module, kind: DataKind, name: []const u8, comdat: ?[]const u8) u32 {
        if (comdat == null) {
            for d, i in self.datas.items(), [0..) {
                if (d.kind == kind and d.comdat == null and d.name == name) return (i + 2) as u32;
            }
        }
        self.datas.push(.{ .kind, .name = mem.dupe(self.arena.allocator(), u8, name), .comdat = if (comdat) |c| mem.dupe(self.arena.allocator(), u8, c) else null, .bytes = self.arena.list(u8), .relocs = self.arena.list(DataReloc) });
        return (self.datas.len() + 1) as u32;
    }

    // 在数据节 sec 里放一块（按 alignment 对齐；全 0 的节只加大小）：relocs 的偏移相对这块的开头。
    // name 是符号名（已经被引用过的就定义那个符号）；给出符号号
    pub fn define_data(self: *Module, name: []const u8, global: bool, sec: u32, bytes: []const u8, size: u64, alignment: u32, relocs: []const DataReloc) u32 {
        const d = &self.datas.items()[sec - 2];
        d.alignment = #max(d.alignment, alignment);
        var at: u64 = 0;
        if (d.zero()) {
            d.size = mem.align_forward(d.size as usize, alignment) as u64; // 32 位的编译器上 usize 是 32 位：全 0 的节不会那么大
            at = d.size;
            d.size += size;
        } else {
            while (d.bytes.len() % alignment != 0) d.bytes.push(0);
            at = d.bytes.len() as u64;
            d.bytes.append_slice(bytes);
            var k = bytes.len as u64;
            while (k < size) : (k += 1) d.bytes.push(0);
            for r in relocs { d.relocs.push(.{ .offset = r.offset + (at as u32), .symbol = r.symbol, .addend = r.addend }); }
        }
        const id = self.symbol(name);
        const s = &self.symbols.items()[id];
        s.defined = true;
        s.section = sec;
        s.value = at;
        s.size = size;
        s.global = global;
        s.func = false;
        s.weak = d.comdat != null;
        return id;
    }

    // 加一个函数：机器码接到 .text 后面（16 字节对齐），重定位挪到节里的偏移
    pub fn add(self: *Module, name: []const u8, global: bool, code: *const Asm, prologue: Prologue, epilogue: u32, debug: Debug) void {
        while (self.text.len() % 16 != 0) self.text.push(0xCC);
        const start = self.text.len() as u32;
        self.text.append_slice(code.bytes());
        for r in code.relocs.items() {
            self.relocs.push(.{ .offset = r.offset + start, .symbol = r.symbol, .kind = r.kind, .addend = r.addend });
        }
        const id = self.symbol(name);
        const s = &self.symbols.items()[id];
        s.defined = true;
        s.section = text_section;
        s.value = start as u64;
        s.size = code.pos() as u64;
        s.global = global;
        // 行号表跟着模块的 arena 走（Asm 的那份随函数的 arena 放掉）
        const rows = mem.dupe(self.arena.allocator(), Line, debug.rows);
        const vars = mem.dupe(self.arena.allocator(), Var, debug.vars);
        const params = mem.dupe(self.arena.allocator(), u32, debug.params);
        var kept = prologue;
        kept.saves = mem.dupe(self.arena.allocator(), Save, prologue.saves); // 存的寄存器表也跟着模块的 arena 走（展开信息在模块写完时才生成）
        self.fns.push(.{ .symbol = id, .start, .size = code.pos(), .prologue = kept, .epilogue, .debug = .{ .file = debug.file, .line = debug.line, .rows, .vars, .body = debug.body, .ret = debug.ret, .params } });
    }

    // 定下哪些函数要（emit.finish_x64）：roots 是外面要的函数的符号号（导出、别的模块用、LLVM 那边的函数调的），沿着函数之间的调用找全；
    // 要的里面 roots 是全局符号、别的是本地的；不要的（只在别的平台的分支里调的这些）也是本地的，指向外部符号的重定位去掉——
    // 那段机器码没人调，链接时不该因为它找不到 Windows 的函数（同 LLVM 删掉没用的内部函数）
    // shared：这些函数要的话也是全局符号（release 档：这个模块自己的函数，别的模块内联进去的代码会直接调它们；
    // 每个模块各有一份的转接、取地址用的函数不在里面，照旧是本地的）
    pub fn finish(self: *Module, roots: []const u32, shared: []const u32) void {
        const a = self.arena.allocator();
        const n = self.fns.len();
        const live = mem.alloc(a, bool, n);
        const root = mem.alloc(a, bool, n);
        var is_root = self.arena.map(u32, bool);
        for s in roots { is_root.put(s, true); }
        var is_shared = self.arena.map(u32, bool);
        for s in shared { is_shared.put(s, true); }
        var todo = self.arena.list(u32);
        for f, i in self.fns.items(), [0..) { // 按符号认（转接函数夹在中间，按位置对不上）；export 的转接函数看 pinned
            root[i] = is_root.get(f.symbol) != null or f.pinned;
            live[i] = root[i];
            if (live[i]) todo.push(i as u32);
        }
        var by_symbol = self.arena.map(u32, u32);
        for f, i in self.fns.items(), [0..) { by_symbol.put(f.symbol, i as u32); }
        // 数据里指着的函数（接口的函数表、函数指针的常量）也要：只经它们调的函数不在调用图里（2026-12-18：CAllocator.alloc
        // 只在函数表里，被当成死的，它调 malloc 的重定位去掉了）
        for d in self.datas.items() {
            for r in d.relocs.items() {
                const j = by_symbol.get(r.symbol) ?? continue;
                if (!live[j]) {
                    live[j] = true;
                    todo.push(j);
                }
            }
        }
        while (todo.pop()) |i| {
            const f = self.fns.items()[i];
            for r in self.relocs.items() {
                if (r.offset < f.start or r.offset >= f.start + f.size) continue;
                const j = by_symbol.get(r.symbol) ?? continue;
                if (!live[j]) {
                    live[j] = true;
                    todo.push(j);
                }
            }
            if (self.refs.get(f.symbol)) |rs| for s in rs {
                const j = by_symbol.get(s) ?? continue;
                if (!live[j]) {
                    live[j] = true;
                    todo.push(j);
                }
            };
        }
        for f, i in self.fns.items(), [0..) { self.symbols.items()[f.symbol].global = root[i] or (live[i] and is_shared.get(f.symbol) != null); }
        var kept = self.arena.list(Reloc);
        for r in self.relocs.items() {
            const sym = self.symbols.items()[r.symbol];
            var dead = false;
            if (!sym.defined) {
                for f, i in self.fns.items(), [0..) {
                    if (!live[i] and r.offset >= f.start and r.offset < f.start + f.size) dead = true;
                }
            }
            if (!dead) kept.push(r);
        }
        self.relocs = kept;
    }

    // @naked 的函数：机器码就是汇编出来的，没有序言尾声；展开信息照 unwind
    pub fn add_naked(self: *Module, name: []const u8, global: bool, code: *const Asm, unwind: NakedUnwind, file: []const u8, line: u32) void {
        self.add(name, global, code, .{ .push_end = 0, .frame_end = 0, .alloc_end = 0, .stack = 0 }, 0, .{ .file, .line, .rows = &.{} });
        const fs = self.fns.items();
        var u = unwind;
        u.allocs = mem.dupe(self.arena.allocator(), SehAlloc, unwind.allocs);
        fs[fs.len - 1].naked = u;
        fs[fs.len - 1].pinned = global;
    }

    // 数据节里 value 处的一个符号（整段汇编的数据块里的标签）
    pub fn define_label(self: *Module, name: []const u8, global: bool, sec: u32, value: u64) u32 {
        const id = self.symbol(name);
        const s = &self.symbols.items()[id];
        s.defined = true;
        s.section = sec;
        s.value = value;
        s.global = global;
        s.func = false;
        return id;
    }

    // 最后加的那个函数一定是全局的（export 的转接函数）
    pub fn pin_last(self: *Module) void {
        const fs = self.fns.items();
        fs[fs.len - 1].pinned = true;
    }

    // 自己定义的函数的符号号（emit 记下，finish 的 roots 按它的顺序）
    pub fn function_count(self: *const Module) usize {
        return self.fns.len();
    }

    // 引用了、自己没定义的符号的名字（LLVM 那边内部的函数要改成外部可见）
    pub fn undefined_names(self: *Module) []const []const u8 {
        var out = self.arena.list([]const u8);
        for s in self.symbols.items() {
            if (!s.defined and s.name.len != 0) out.push(s.name);
        }
        return out.items();
    }

    // 要写进符号表的：定义了的，和有重定位引用的外部符号（finish 去掉了死函数的重定位，它们引用的外部符号也不留：
    // lld-link 对符号表里每个找不到的外部符号都报错，不管有没有人引用）
    fn kept(self: *Module) []bool {
        const out = mem.alloc(self.arena.allocator(), bool, self.symbols.len());
        for sym, i in self.symbols.items(), [0..) { out[i] = sym.defined; }
        for r in self.relocs.items() { out[r.symbol] = true; }
        for d in self.datas.items() {
            for r in d.relocs.items() { out[r.symbol] = true; }
        }
        for f in self.fns.items() { // 裸函数的 .seh_handler：.xdata 里引用它
            if (f.naked) |n| if (n.handler) |h| { out[h] = true; }
        }
        return out;
    }

    pub fn write(self: *Module) []u8 {
        return if (self.windows) self.write_coff() else self.write_elf();
    }

    // ------------------------------------------------------------ ELF（ET_REL、EM_X86_64、RELA）

    fn write_elf(self: *Module) []u8 {
        const a = self.arena.allocator();
        var secs = self.arena.list(ElfSection);
        secs.push(.{ .name = "" }); // 0 号是空的
        const text = add_section(&secs, .{ .name = ".text", .body = self.text.items(), .kind = 1, .flags = 6, .alignment = 16 });
        const rodata = add_section(&secs, .{ .name = ".rodata", .body = self.rodata.items(), .kind = 1, .flags = 2, .alignment = 1 });
        // 数据节（COMDAT 的前面先放组：组的节头要在成员前面；组的签名符号号、成员的节号后面再填）
        const data_index = mem.alloc(a, u32, self.datas.len());
        const group_index = mem.alloc(a, u32, self.datas.len());
        for d, k in self.datas.items(), [0..) {
            group_index[k] = 0;
            if (d.comdat != null) group_index[k] = add_section(&secs, .{ .name = ".group", .kind = 17, .alignment = 4, .link = symtab_marker, .entry = 4 });
            const flags: u64 = switch (d.kind) {
                .rodata => 2,
                .relro, .data, .bss => 3,
                .tdata, .tbss => 0x403,
            } | (if (d.comdat != null) 0x200 else 0);
            data_index[k] = add_section(&secs, .{ .name = d.name, .body = d.bytes.items(), .kind = section_kind(d.name, d.zero()), .flags, .alignment = d.alignment, .size = d.size });
        }
        // 调试信息（DWARF 5：行号表、函数）：dw 记下要重定位的字段
        var dwarf: ?dw.Sections = null;
        var refs: RawList(dw.Fixup) = .{};
        defer refs.deinit(a);
        if (self.has_lines()) dwarf = self.dwarf(&refs);
        var abbrev: u32 = 0;
        var info: u32 = 0;
        var line: u32 = 0;
        var loclists: u32 = 0;
        if (dwarf) |d| {
            abbrev = add_section(&secs, .{ .name = ".debug_abbrev", .body = d.abbrev, .kind = 1 });
            info = add_section(&secs, .{ .name = ".debug_info", .body = d.info, .kind = 1 });
            line = add_section(&secs, .{ .name = ".debug_line", .body = d.line, .kind = 1 });
            if (d.loclists.len != 0) loclists = add_section(&secs, .{ .name = ".debug_loclists", .body = d.loclists, .kind = 1 }); // 变量活着的那段
        }
        // 符号表：0 是空的；节符号（重定位按节写的那些：调试信息指 .text、.debug_abbrev、.debug_line）；本地的（字符串）；全局的
        const n = self.symbols.len();
        const index = mem.alloc(a, u32, n);
        var strtab = Buf.init(self.arena);
        strtab.byte(0);
        var symtab = Buf.init(self.arena);
        symtab.zeros(24);
        var next: u32 = 1;
        const section_syms = [_]u32{ text, abbrev, line, loclists };
        // 全局的从哪个下标开始（.symtab 的 sh_info）：空的、节符号、本地的以后
        var first_global: u32 = 1;
        for sec in section_syms { first_global += if (sec != 0) 1 else 0; }
        const keep = self.kept();
        for s, i in self.symbols.items(), [0..) { first_global += if (s.global or !keep[i]) 0 else 1; }
        const section_index = mem.alloc(a, u32, 4);
        for sec, k in section_syms, [0..) {
            section_index[k] = 0;
            if (sec == 0) continue;
            section_index[k] = next;
            next += 1;
            symtab.dword(0);
            symtab.byte(3); // STB_LOCAL、STT_SECTION
            symtab.byte(0);
            symtab.word(#trunc(u16, sec));
            symtab.qword(0);
            symtab.qword(0);
        }
        for pass in [0..2) {
            for s, i in self.symbols.items(), [0..) {
                if (s.global != (pass == 1) or !keep[i]) continue;
                index[i] = next;
                next += 1;
                var name: u32 = 0;
                if (s.name.len != 0) {
                    name = strtab.pos();
                    strtab.add(s.name);
                    strtab.byte(0);
                }
                const kind: u8 = if (s.tls) 6 else if (!s.defined) 0 else if (s.func) 2 else 1; // STT_TLS / NOTYPE / FUNC / OBJECT
                const bind: u8 = if (s.weak) 2 else if (s.global) 1 else 0;
                symtab.dword(name);
                symtab.byte((bind << 4) | kind);
                symtab.byte(if (s.global and s.defined and !s.exported) 2 else 0); // 定义的全局符号：STV_HIDDEN（同 LLVM 那边的 own_symbol；export 的不是）
                symtab.word(if (!s.defined) 0 else if (s.section == text_section) #trunc(u16, text) else if (s.section == rodata_section) #trunc(u16, rodata) else #trunc(u16, data_index[s.section - 2]));
                symtab.qword(s.value);
                symtab.qword(s.size);
            }
        }
        // .rela.text
        var rela = Buf.init(self.arena);
        for r in self.relocs.items() {
            const kind: u32 = switch (r.kind) {
                .abs64 => 1,
                .pc32 => 2,
                .plt32 => 4,
                .tpoff32 => 23,
                .secrel32 => 0,
            };
            rela_entry(&rela, r.offset as u64, index[r.symbol], kind, r.addend);
        }
        var eh = Buf.init(self.arena);
        var eh_rela = Buf.init(self.arena);
        self.eh_frame(&eh, &eh_rela, index);
        // 重定位节的 sh_link 指符号表：先写 symtab_marker，符号表放好以后填
        _ = add_section(&secs, .{ .name = ".rela.text", .body = rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_marker, .info = text, .entry = 24 });
        const eh_at = add_section(&secs, .{ .name = ".eh_frame", .body = eh.data(), .kind = 0x70000001, .flags = 2, .alignment = 8 }); // SHT_X86_64_UNWIND
        _ = add_section(&secs, .{ .name = ".rela.eh_frame", .body = eh_rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_marker, .info = eh_at, .entry = 24 });
        // 数据节的重定位（R_X86_64_64）；COMDAT 的组：GRP_COMDAT、成员（数据节和它的重定位节）、签名是里面那个符号
        for d, k in self.datas.items(), [0..) {
            var rel_at: u32 = 0;
            if (d.relocs.len() != 0) {
                var dr = Buf.init(self.arena);
                for r in d.relocs.items() { rela_entry(&dr, r.offset as u64, index[r.symbol], 1, r.addend); }
                const rel_name = fmt.alloc_print(a, $".rela{d.name}");
                rel_at = add_section(&secs, .{ .name = rel_name, .body = dr.data(), .kind = 4, .flags = 0x40 | (if (d.comdat != null) 0x200 else 0), .alignment = 8, .link = symtab_marker, .info = data_index[k], .entry = 24 });
            }
            if (d.comdat) |c| {
                var g = Buf.init(self.arena);
                g.dword(1); // GRP_COMDAT
                g.dword(data_index[k]);
                if (rel_at != 0) g.dword(rel_at);
                const gs = &secs.items()[group_index[k]];
                gs.body = g.data();
                gs.info = index[self.by_name.get(c).!];
            }
        }
        if (dwarf != null) {
            // 调试信息的重定位：地址（R_X86_64_64，对 .text 的节符号）、别的调试节里的偏移（R_X86_64_32）
            var info_rel = Buf.init(self.arena);
            var line_rel = Buf.init(self.arena);
            for r in refs.items {
                const sym = switch (r.target) {
                    .text => section_index[0],
                    .abbrev => section_index[1],
                    .line => section_index[2],
                    .loclists => section_index[3],
                    .symbol, .tls_symbol => index[r.symbol], // 全局变量的地址 / 线程局部变量的 DTPOFF
                };
                const kind: u32 = switch (r.target) {
                    .text, .symbol => 1, // R_X86_64_64
                    .tls_symbol => 17, // R_X86_64_DTPOFF64
                    else => 10, // R_X86_64_32
                };
                rela_entry(if (r.section == .info) &info_rel else &line_rel, r.offset as u64, sym, kind, r.addend as i64);
            }
            _ = add_section(&secs, .{ .name = ".rela.debug_info", .body = info_rel.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_marker, .info = info, .entry = 24 });
            _ = add_section(&secs, .{ .name = ".rela.debug_line", .body = line_rel.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_marker, .info = line, .entry = 24 });
        }
        _ = add_section(&secs, .{ .name = ".note.GNU-stack", .body = "", .kind = 1 });
        const st = add_section(&secs, .{ .name = ".symtab", .body = symtab.data(), .kind = 2, .alignment = 8, .info = first_global, .entry = 24 });
        const str_at = add_section(&secs, .{ .name = ".strtab", .body = strtab.data(), .kind = 3 }); // 先加完再填：add_section 会让列表搬家
        secs.items()[st].link = str_at;
        for *sec in secs.items() {
            if (sec.link == symtab_marker) sec.link = st;
        }
        // 节名
        var shstr = Buf.init(self.arena);
        shstr.byte(0);
        const all = secs.items();
        const names = mem.alloc(a, u32, all.len + 1);
        for sec, i in all, [0..) {
            names[i] = shstr.pos();
            if (sec.name.len != 0) {
                shstr.add(sec.name);
                shstr.byte(0);
            }
        }
        names[all.len] = shstr.pos();
        shstr.add(".shstrtab");
        shstr.byte(0);
        var out = Buf.init(self.arena);
        out.zeros(64); // ELF 头最后填
        const offsets = mem.alloc(a, u64, all.len + 1);
        for sec, i in all, [0..) {
            if (i == 0) continue;
            out.pad(#max(sec.alignment, 1) as u32);
            offsets[i] = out.pos() as u64;
            if (sec.kind != 8) out.add(sec.body); // SHT_NOBITS 不占文件
        }
        offsets[all.len] = out.pos() as u64;
        out.add(shstr.data());
        out.pad(8);
        const shoff = out.pos();
        for sec, i in all, [0..) {
            if (i == 0) {
                out.zeros(64);
                continue;
            }
            out.dword(names[i]);
            out.dword(sec.kind);
            out.qword(sec.flags);
            out.qword(0);
            out.qword(offsets[i]);
            out.qword(if (sec.kind == 8) sec.size else sec.body.len as u64);
            out.dword(sec.link);
            out.dword(sec.info);
            out.qword(sec.alignment);
            out.qword(sec.entry);
        }
        out.dword(names[all.len]); // .shstrtab
        out.dword(3);
        out.qword(0);
        out.qword(0);
        out.qword(offsets[all.len]);
        out.qword(shstr.pos() as u64);
        out.dword(0);
        out.dword(0);
        out.qword(1);
        out.qword(0);
        const h = out.data();
        const ident = [_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 };
        for b, i in ident, [0..) { h[i] = b; }
        mem.write(u16, h.ptr + 16, 1, .little); // ET_REL
        mem.write(u16, h.ptr + 18, 62, .little); // EM_X86_64
        mem.write(u32, h.ptr + 20, 1, .little);
        mem.write(u64, h.ptr + 40, shoff as u64, .little);
        mem.write(u16, h.ptr + 52, 64, .little);
        mem.write(u16, h.ptr + 58, 64, .little);
        mem.write(u16, h.ptr + 60, (all.len + 1) as u16, .little);
        mem.write(u16, h.ptr + 62, all.len as u16, .little);
        return h;
    }

    fn has_lines(self: *const Module) bool {
        for f in self.fns.items() {
            if (f.debug.rows.len != 0) return true;
        }
        return false;
    }

    // 一个编译单元：文件表（各函数用到的源文件）、函数（名字、地址、大小、声明的行）、行号表（每个函数一段序列）
    fn dwarf(self: *Module, refs: *RawList(dw.Fixup)) ?dw.Sections {
        const a = self.arena.allocator();
        var files = self.arena.list(dw.File);
        var file_ids = self.arena.map([]const u8, u32);
        var funcs = self.arena.list(dw.Func);
        var rows = self.arena.list(dw.Row);
        for f in self.fns.items() {
            const file = file_id(&files, &file_ids, f.debug.file);
            // 变量相对 CFA（= rbp + 16）；重新对齐的帧相对 rsp（DW_OP_breg7）
            var vars = self.arena.list(dw.Var);
            const by_rsp = f.prologue.realign != 0;
            for v in f.debug.vars {
                const live: ?dw.Lifetime = if (v.live_end != 0) .{ .begin = v.live_begin, .end = v.live_end } else null;
                vars.push(.{ .name = v.name, .type_index = v.type_index, .frame_offset = (if (by_rsp) v.offset else v.offset - 16) as i64, .reg = if (by_rsp) 7 else null, .is_param = v.param, .indirect = if (v.deref) 0 else null, .live });
            }
            funcs.push(.{ .name = self.symbols.items()[f.symbol].name, .low = f.start as u64, .size = f.size as u64, .file = file, .line = f.debug.line, .result_type = f.debug.ret, .vars = vars.items() });
            rows.push(.{ .addr = f.start as u64, .file = file, .line = f.debug.line });
            for r in f.debug.rows {
                rows.push(.{ .addr = (f.start + r.offset) as u64, .file = file_id(&files, &file_ids, r.file), .line = r.line });
            }
            rows.push(.{ .addr = (f.start + f.size) as u64, .line = 0, .end_sequence = true });
        }
        const types: []const dw.Type = if (self.types) |*t| t.items() else &.{};
        // 全局变量（data.define_global 记下的）：地址按符号重定位（线程局部的是 DTPOFF）
        var globals = self.arena.list(dw.Global);
        for gd in self.globals_debug.items() { globals.push(.{ .name = gd.name, .type_index = gd.type_index, .external = gd.global, .tls = gd.tls, .symbol = gd.symbol, .file = file_id(&files, &file_ids, gd.file), .line = gd.line }); }
        const unit = dw.Unit{ .name = if (files.len() != 0) files.items()[0].name else "?", .files = files.items(), .types, .funcs = funcs.items(), .rows = rows.items(), .globals = globals.items() };
        return dw.encode_relocatable(a, &unit, refs) catch null;
    }

    // 一个 CIE（zR、pcrel|sdata4，CFA = rsp + 8、返回地址在 CFA - 8），每个函数一个 FDE：
    // push rbp 以后 CFA = rsp + 16、rbp 在 CFA - 16；mov rbp, rsp 以后 CFA 按 rbp 算；尾声的 leave 以后回到 rsp + 8
    fn eh_frame(self: *Module, eh: *Buf, rela: *Buf, index: []const u32) void {
        eh.dword(0); // 长度，填
        eh.dword(0); // CIE
        eh.byte(1);
        eh.add("zR");
        eh.byte(0);
        eh.byte(1); // 代码对齐
        eh.byte(0x78); // 数据对齐 -8（sleb）
        eh.byte(16); // 返回地址是 16 号（rip）
        eh.byte(1); // 增强数据的长度
        eh.byte(0x1b); // FDE 的地址：pcrel | sdata4
        eh.add(&.{ 0x0c, 7, 8 }); // DW_CFA_def_cfa rsp, 8
        eh.add(&.{ 0x90, 1 }); // DW_CFA_offset rip, 1 * -8
        eh.pad(8);
        eh.set32(0, eh.pos() - 4);
        for f in self.fns.items() {
            const at = eh.pos();
            eh.dword(0);
            eh.dword(at + 4); // 回到 CIE 的距离
            rela.qword((eh.pos()) as u64); // pc_begin：R_X86_64_PC32 指向函数符号
            rela.dword(2);
            rela.dword(index[f.symbol]);
            rela.qword(0);
            eh.dword(0);
            eh.dword(f.size);
            eh.byte(0); // 增强数据的长度
            if (f.naked) |n| { // 裸函数：CFA 一直是 rsp + 8（同 clang 给 naked 的）；.cfi_undefined %rip 的展开到这里停
                if (n.cfi_undefined_rip) eh.add(&.{ 0x07, 16 }); // DW_CFA_undefined rip
                eh.pad(8);
                eh.set32(at, eh.pos() - at - 4);
                continue;
            }
            eh.byte(0x40 | f.prologue.push_end); // DW_CFA_advance_loc
            eh.add(&.{ 0x0e, 16 }); // def_cfa_offset 16
            eh.add(&.{ 0x86, 2 }); // offset rbp, 2 * -8
            eh.byte(0x40 | (f.prologue.frame_end - f.prologue.push_end));
            eh.add(&.{ 0x0d, 6 }); // def_cfa_register rbp
            var at_pos: u32 = f.prologue.frame_end;
            if (f.prologue.saves.len != 0) { // 存的寄存器：在 CFA - (16 + off)（rbx、r12～r15 的 DWARF 编号和硬件编号一样）
                const last = f.prologue.saves[f.prologue.saves.len - 1].end;
                advance(eh, last - at_pos);
                at_pos = last;
                for s in f.prologue.saves {
                    eh.byte(0x80 | (s.reg as u8)); // DW_CFA_offset
                    var v = (16 + s.off) / 8; // ULEB128（大帧里离 rbp 超过 1 KB 的要几个字节：以前只写一个，后面的 CFI 全乱，libgcc 的展开崩）
                    while (v >= 0x80) {
                        eh.byte(#trunc(u8, v) | 0x80);
                        v >>= 7;
                    }
                    eh.byte(#trunc(u8, v));
                }
            }
            // 尾声：弹回 rbp（leave / pop rbp）以后 CFA = rsp + 8
            advance(eh, f.prologue.restore - at_pos);
            eh.add(&.{ 0x0c, 7, 8 });
            eh.pad(8);
            eh.set32(at, eh.pos() - at - 4);
        }
        eh.dword(0); // 结尾
    }

    // ------------------------------------------------------------ COFF（AMD64；同 LLVM 的 x86_64-windows 目标文件）
    // 节：.text、.rdata（字符串）、.xdata（展开信息）、.pdata（每个函数一条：起止、展开信息）、.debug$S（CodeView：函数和行号）。
    // COFF 的重定位不带加数，加数写在要改的位置上：REL32 是相对字段后面的（ELF 的 pc32 相对字段本身，差 4）。

    fn write_coff(self: *Module) []u8 {
        const a = self.arena.allocator();
        const fns = self.fns.items();
        var text = mem.dupe(a, u8, self.text.items());
        // 节号（从 1 起）和节的内容
        var secs = self.arena.list(CoffSection);
        secs.push(.{ .name = ".text", .body = text, .flags = 0x60500020 }); // 代码、可执行、可读、16 对齐
        secs.push(.{ .name = ".rdata", .body = self.rodata.items(), .flags = 0x40100040 }); // 初始化的数据、可读、1 对齐
        // 符号表：每个节一个节符号（带一条辅助记录），再是函数和外部的符号；字符串常量按 .rdata 的节符号加偏移引用
        const n = self.symbols.len();
        const index = mem.alloc(a, u32, n);
        // .text 的重定位
        var text_rel = Buf.init(self.arena);
        var text_rel_n: u32 = 0;
        // .xdata、.pdata
        var xdata = Buf.init(self.arena);
        var pdata = Buf.init(self.arena);
        var pdata_rel = Buf.init(self.arena);
        var pdata_rel_n: u32 = 0;
        const xdata_at = 2 as u32; // 下标（0 起）：.text、.rdata、.xdata、.pdata
        // 先排好符号的下标：节符号各占两格（本身和辅助记录）
        const lines = self.has_lines();
        // 变量的类型（.debug$T）：先转好，.debug$S 里的变量要它的类型号
        var sigs = self.arena.list(codeview.Sig);
        for f in fns { sigs.push(.{ .ret = f.debug.ret, .params = f.debug.params }); }
        const cv_types: ?codeview.Table = if (lines and self.types != null) codeview.records(self.arena, self.types.!.items(), sigs.items(), self.deref_types()) else null;
        const fixed_count: u32 = 4 + (if (lines) 1 else 0) + (if (cv_types != null) 1 else 0);
        const section_count: u32 = fixed_count + self.datas.len() as u32; // 数据节放在最后：第 k 个的节号是 fixed_count + k + 1
        var next: u32 = section_count * 2;
        const keep = self.kept();
        for sym, i in self.symbols.items(), [0..) {
            if (!keep[i]) continue;
            if (sym.section == rodata_section and sym.defined) {
                index[i] = 1 * 2; // .rdata 的节符号，偏移写进要改的位置
                continue;
            }
            index[i] = next;
            next += 1;
        }
        for r in self.relocs.items() {
            const sym = self.symbols.items()[r.symbol];
            var addend = r.addend;
            if (sym.section == rodata_section and sym.defined) addend += sym.value as i64;
            const kind: u16 = switch (r.kind) {
                .abs64 => 1, // ADDR64
                .pc32, .plt32 => 4, // REL32
                .secrel32 => 0xB, // SECREL
                .tpoff32 => 0xB, // Windows 上不会有（线程局部变量走 tls_windows）
            };
            switch (r.kind) {
                .abs64 => mem.write(u64, text.ptr + r.offset, #bit_cast(u64, addend), .little),
                .pc32, .plt32 => mem.write(u32, text.ptr + r.offset, #trunc(u32, #bit_cast(u64, addend + 4)), .little),
                else => mem.write(u32, text.ptr + r.offset, #trunc(u32, #bit_cast(u64, addend)), .little),
            }
            coff_reloc(&text_rel, r.offset, index[r.symbol], kind);
            text_rel_n += 1;
        }
        var xdata_rel = Buf.init(self.arena);
        var xdata_rel_n: u32 = 0;
        for f in fns {
            const at = xdata.pos();
            if (f.naked) |nu| { // 裸函数：没有 .seh_proc 的当叶子函数（不进 .pdata）
                if (!nu.seh) continue;
                naked_unwind(&xdata, &xdata_rel, &xdata_rel_n, nu, index);
            } else self.unwind_info(&xdata, f);
            // RUNTIME_FUNCTION：起点、终点（函数符号 + 大小）、展开信息（.xdata 的节符号 + 偏移）都是 RVA（ADDR32NB）
            coff_reloc(&pdata_rel, pdata.pos(), index[f.symbol], 3);
            pdata.dword(0);
            coff_reloc(&pdata_rel, pdata.pos(), index[f.symbol], 3);
            pdata.dword(f.size);
            coff_reloc(&pdata_rel, pdata.pos(), xdata_at * 2, 3);
            pdata.dword(at);
            pdata_rel_n += 3;
        }
        secs.push(.{ .name = ".xdata", .body = xdata.data(), .flags = 0x40300040, .relocs = xdata_rel.data(), .reloc_count = xdata_rel_n }); // 4 对齐；裸函数的处理函数（ADDR32NB）
        secs.push(.{ .name = ".pdata", .body = pdata.data(), .flags = 0x40300040, .relocs = pdata_rel.data(), .reloc_count = pdata_rel_n });
        secs.items()[0].relocs = text_rel.data();
        secs.items()[0].reloc_count = text_rel_n;
        if (lines) {
            var dbg_rel = Buf.init(self.arena);
            var dbg_rel_n: u32 = 0;
            var refs = self.arena.map(u32, u32);
            if (cv_types) |t| refs = t.refs;
            const dbg = self.codeview(index, if (cv_types) |t| t.index else &.{}, if (cv_types) |t| t.procs else &.{}, &refs, &dbg_rel, &dbg_rel_n);
            secs.push(.{ .name = ".debug$S", .body = dbg, .flags = 0x42100040, .relocs = dbg_rel.data(), .reloc_count = dbg_rel_n }); // 可丢弃、1 对齐
            if (cv_types) |t| secs.push(.{ .name = ".debug$T", .body = t.bytes, .flags = 0x42100040 });
        }
        // 数据节：地址（ADDR64）的加数写在原处；字符串常量按 .rdata 的节符号加偏移
        for d in self.datas.items() {
            // COFF 没有未初始化的线程局部数据：全 0 的也写成 .tls$ 里的 0（未初始化的节 lld 排在 _tls_end 之后，线程的模板里就没有它们）
            const tls_zero = d.kind == .tbss;
            const body = if (tls_zero) mem.alloc(a, u8, d.size as usize) else mem.dupe(a, u8, d.bytes.items());
            if (tls_zero) mem.set(body, 0);
            var dr = Buf.init(self.arena);
            var dr_n: u32 = 0;
            for r in d.relocs.items() {
                const sym = self.symbols.items()[r.symbol];
                var addend = r.addend;
                if (sym.section == rodata_section and sym.defined) addend += sym.value as i64;
                mem.write(u64, body.ptr + r.offset, #bit_cast(u64, addend), .little);
                coff_reloc(&dr, r.offset, index[r.symbol], 1);
                dr_n += 1;
            }
            const base: u32 = switch (d.kind) {
                .rodata, .relro => 0x40000040, // 初始化的数据、可读
                .data, .tdata, .tbss => 0xC0000040, // 初始化的数据、可读写
                .bss => 0xC0000080, // 未初始化的数据、可读写
            };
            var log: u32 = 0;
            while (((1 as u32) << (log as u5)) < d.alignment) log += 1;
            const name = if (d.name.len != 0 and !d.name.starts_with(".rodata") and !d.name.starts_with(".data.rel.ro") and d.name != ".data" and d.name != ".bss" and d.name != ".tdata" and d.name != ".tbss") d.name else switch (d.kind) {
                .rodata, .relro => ".rdata",
                .data => ".data",
                .bss => ".bss",
                .tdata, .tbss => ".tls$",
            };
            secs.push(.{ .name, .body = if (d.zero() and !tls_zero) "" else body, .size = d.length(), .flags = base | ((log + 1) << 20) | (if (d.comdat != null) 0x1000 else 0), .relocs = dr.data(), .reloc_count = dr_n, .comdat = d.comdat != null });
        }
        // 符号表和字符串表
        var symtab = Buf.init(self.arena);
        var strtab = Buf.init(self.arena);
        strtab.dword(0); // 长度，最后填
        for sec, k in secs.items(), [0..) {
            coff_name(&symtab, &strtab, sec.name);
            symtab.dword(0);
            symtab.word((k + 1) as u16);
            symtab.word(0);
            symtab.byte(3); // IMAGE_SYM_CLASS_STATIC
            symtab.byte(1);
            // 节定义的辅助记录：长度、重定位数、行号数、校验和、（COMDAT 的）节号、选择
            symtab.dword(sec.size_of());
            symtab.word(#trunc(u16, sec.reloc_count));
            symtab.word(0);
            symtab.dword(0);
            symtab.word(0);
            symtab.byte(if (sec.comdat) 2 else 0); // IMAGE_COMDAT_SELECT_ANY：同名的只留一份
            symtab.zeros(3);
        }
        for sym, i in self.symbols.items(), [0..) {
            if ((sym.section == rodata_section and sym.defined) or !keep[i]) continue;
            coff_name(&symtab, &strtab, sym.name);
            symtab.dword(if (sym.defined) sym.value as u32 else 0);
            symtab.word(if (!sym.defined) 0 else if (sym.section == text_section) 1 else if (sym.section == rodata_section) 2 else #trunc(u16, fixed_count + sym.section - 2 + 1));
            symtab.word(if (sym.func and sym.defined) 0x20 else 0); // 函数
            symtab.byte(if (sym.global or !sym.defined) 2 else 3); // EXTERNAL / STATIC
            symtab.byte(0);
        }
        // 长的节名（.data$_tls_index 这些）也放进字符串表：长度最后一起填
        const long_names = mem.alloc(a, u32, secs.len());
        for sec, k in secs.items(), [0..) {
            long_names[k] = 0;
            if (sec.name.len <= 8) continue;
            long_names[k] = strtab.pos();
            strtab.add(sec.name);
            strtab.byte(0);
        }
        strtab.set32(0, strtab.pos());
        // 文件：头（20）、节头（每个 40）、各节的内容和重定位、符号表、字符串表
        var out = Buf.init(self.arena);
        out.word(0x8664);
        out.word(secs.len() as u16);
        out.dword(0); // 时间戳：不写（可重复构建）
        out.dword(0); // 符号表的位置，填
        out.dword(next);
        out.word(0);
        out.word(0);
        const headers = out.pos();
        out.zeros(40 * secs.len());
        for sec, k in secs.items(), [0..) {
            out.pad(4);
            const body_at = out.pos();
            out.add(sec.body);
            out.pad(2);
            const rel_at = out.pos();
            out.add(sec.relocs);
            const h = headers + (k as u32) * 40;
            if (sec.name.len <= 8) { // 节名最多 8 个字节（不够的补 0，节头已经清零）；长的写 /字符串表里的偏移
                for c, i in sec.name, [0..) { out.data()[h + i] = c; }
            } else {
                const at = fmt.alloc_print(a, $"/{long_names[k]}");
                for c, i in at, [0..) { out.data()[h + i] = c; }
            }
            out.set32(h + 16, sec.size_of()); // SizeOfRawData
            out.set32(h + 20, if (sec.body.len == 0) 0 else body_at);
            out.set32(h + 24, if (sec.reloc_count == 0) 0 else rel_at);
            mem.write(u16, out.data().ptr + h + 32, #trunc(u16, sec.reloc_count), .little);
            out.set32(h + 36, sec.flags);
        }
        out.pad(4);
        out.set32(8, out.pos());
        out.add(symtab.data());
        out.add(strtab.data());
        return out.data();
    }

    // 放的是地址的变量的类型（CodeView 里记成引用：老的调试器对栈上的变量只认一层 deref 或偏移，引用谁都认，同 LLVM 那边）
    fn deref_types(self: *Module) []const u32 {
        var out = self.arena.list(u32);
        for f in self.fns.items() {
            for v in f.debug.vars {
                if (v.deref) out.push(v.type_index);
            }
        }
        return out.items();
    }

    // UNWIND_INFO（版本 1）：序言的长度、展开码（倒着：sub rsp、push rbp）。不记帧寄存器：体里 rsp 不动，按 rsp 算就对；
    // lldb 的展开（PECallFrameInfo）当帧寄存器是在所有分配以后才设的（MSVC、LLVM 的序言），我们先 mov rbp, rsp 再 sub rsp，
    // 记了帧寄存器它会把 CFA 算错
    fn unwind_info(self: *Module, x: *Buf, f: Fn) void {
        _ = self;
        const p = f.prologue;
        if (p.realign != 0) return realigned_unwind(x, p);
        var codes: [24]u16 = undefined; // 存 7 个寄存器（Windows 上 rbx、r12～r15、rsi、rdi，各至多 3 格）+ 分配（至多 3 格）
        var count: usize = 0;
        // 展开码按在序言里的位置从后往前：先是存寄存器的 mov（UWOP_SAVE_NONVOL：下一格是相对分配以后的 rsp 的偏移 / 8），再分配、push rbp
        var k = p.saves.len;
        while (k > 0) {
            k -= 1;
            const s = p.saves[k];
            const off = p.stack - s.off; // 相对分配以后的 rsp
            if (off / 8 <= 0xffff) { // UWOP_SAVE_NONVOL：下一格是偏移 / 8
                codes[count] = (s.end as u16) | ((4 | (((s.reg as u8) as u16) << 4)) << 8);
                codes[count + 1] = (off / 8) as u16;
                count += 2;
            } else { // UWOP_SAVE_NONVOL_FAR：后两格是不缩放的 32 位偏移（512 KB 以上的帧）
                codes[count] = (s.end as u16) | ((5 | (((s.reg as u8) as u16) << 4)) << 8);
                codes[count + 1] = #trunc(u16, off);
                codes[count + 2] = #trunc(u16, off >> 16);
                count += 3;
            }
        }
        if (p.stack != 0) {
            if (p.stack <= 128) {
                codes[count] = (p.alloc_end as u16) | (((2 | (((p.stack / 8 - 1) as u16) << 4))) << 8); // UWOP_ALLOC_SMALL
                count += 1;
            } else if (p.stack <= 512 * 1024 - 8) {
                codes[count] = (p.alloc_end as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
                codes[count + 1] = (p.stack / 8) as u16;
                // 下一格在数组里排在操作码后面：先记操作码再记大小（倒着写出时按这个顺序）
                count += 2;
            } else {
                codes[count] = (p.alloc_end as u16) | ((1 | (1 << 4)) << 8); // 大小占两格
                codes[count + 1] = #trunc(u16, p.stack);
                codes[count + 2] = #trunc(u16, p.stack >> 16);
                count += 3;
            }
        }
        x.byte(1); // 版本 1、没有处理函数
        x.byte(if (p.saves.len != 0) p.saves[p.saves.len - 1].end else p.alloc_end); // 序言多长
        const slots = count + 1;
        x.byte(slots as u8);
        x.byte(0); // 没有帧寄存器
        for c in codes[0..count] { x.word(c); }
        x.word((p.push_end as u16) | ((0 | (5 << 4)) << 8)); // UWOP_PUSH_NONVOL rbp
        if (slots % 2 != 0) x.word(0); // 展开码的格数补成偶数
    }

    // 裸函数的 UNWIND_INFO（照 .seh_* 伪指令）：分配（倒着），带 @except 的处理函数时 UNW_FLAG_EHANDLER，码后面是处理函数的 RVA
    fn naked_unwind(x: *Buf, rel: *Buf, rel_n: *u32, n: NakedUnwind, index: []const u32) void {
        var codes: [16]u16 = undefined;
        var count: usize = 0;
        var k = n.allocs.len;
        while (k > 0) {
            k -= 1;
            const al = n.allocs[k];
            if (al.size <= 128) {
                codes[count] = (al.at as u16) | ((2 | (((al.size / 8 - 1) as u16) << 4)) << 8); // UWOP_ALLOC_SMALL
                count += 1;
            } else {
                codes[count] = (al.at as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
                codes[count + 1] = (al.size / 8) as u16;
                count += 2;
            }
        }
        x.byte(1 | (if (n.handler != null) (1 << 3) else 0)); // 版本 1；UNW_FLAG_EHANDLER
        x.byte(#trunc(u8, n.prolog_end));
        x.byte(count as u8);
        x.byte(0); // 没有帧寄存器
        for c in codes[0..count] { x.word(c); }
        if (count % 2 != 0) x.word(0);
        if (n.handler) |h| {
            coff_reloc(rel, x.pos(), index[h], 3); // ADDR32NB：处理函数的 RVA
            rel_n.* += 1;
            x.dword(0);
        }
    }

    // 重新对齐的帧（select.realigned_prologue）：push rbp；push 存的；sub rsp, N；mov rbp, rsp。展开码倒着：UWOP_SET_FPREG（帧寄存器 rbp、
    // 偏移 0：体里展开时 rsp = rbp，后面的 and 不用管）、分配、push 存的、push rbp
    fn realigned_unwind(x: *Buf, p: Prologue) void {
        var codes: [16]u16 = undefined;
        var count: usize = 0;
        codes[count] = (p.frame_end as u16) | (3 << 8); // UWOP_SET_FPREG
        count += 1;
        if (p.stack <= 128) {
            codes[count] = (p.alloc_end as u16) | ((2 | (((p.stack / 8 - 1) as u16) << 4)) << 8); // UWOP_ALLOC_SMALL
            count += 1;
        } else if (p.stack <= 512 * 1024 - 8) {
            codes[count] = (p.alloc_end as u16) | (1 << 8); // UWOP_ALLOC_LARGE，下一格是大小 / 8
            codes[count + 1] = (p.stack / 8) as u16;
            count += 2;
        } else {
            codes[count] = (p.alloc_end as u16) | ((1 | (1 << 4)) << 8);
            codes[count + 1] = #trunc(u16, p.stack);
            codes[count + 2] = #trunc(u16, p.stack >> 16);
            count += 3;
        }
        var k = p.saves.len;
        while (k > 0) {
            k -= 1;
            codes[count] = (p.saves[k].end as u16) | ((0 | (((p.saves[k].reg as u8) as u16) << 4)) << 8); // UWOP_PUSH_NONVOL
            count += 1;
        }
        codes[count] = (p.push_end as u16) | ((0 | (5 << 4)) << 8); // UWOP_PUSH_NONVOL rbp
        count += 1;
        x.byte(1); // 版本 1、没有处理函数
        x.byte(p.frame_end); // 序言到设好帧寄存器为止
        x.byte(count as u8);
        x.byte(5); // 帧寄存器 rbp，偏移 0
        for c in codes[0..count] { x.word(c); }
        if (count % 2 != 0) x.word(0);
    }

    // .debug$S（CodeView C13）：每个函数一个 S_GPROC32（类型 0）和 S_END；每个函数一段行号（按文件分块）；文件的校验和表（不带校验和）、字符串表。
    // 函数的地址是 SECREL + SECTION 两个重定位
    fn codeview(self: *Module, index: []const u32, type_index: []const u32, procs: []const u32, refs: *const ArenaMap(u32, u32), rel: *Buf, rel_n: *u32) []u8 {
        var o = Buf.init(self.arena);
        o.dword(4); // CV_SIGNATURE_C13
        // 字符串表和文件表
        var strings = Buf.init(self.arena);
        strings.byte(0);
        var files = Buf.init(self.arena);
        var file_at = self.arena.map([]const u8, u32);
        for f in self.fns.items() {
            _ = cv_file(&files, &strings, &file_at, f.debug.file);
            for r in f.debug.rows { _ = cv_file(&files, &strings, &file_at, r.file); }
        }
        // 函数
        const syms_at = cv_begin(&o, 0xF1);
        for f, fi in self.fns.items(), [0..) {
            const name = self.symbols.items()[f.symbol].name;
            const start = o.pos();
            o.word(0); // 长度，填
            o.word(0x1110); // S_GPROC32
            o.dword(0); // parent
            o.dword(0); // end（链接器重算）
            o.dword(0); // next
            o.dword(f.size);
            o.dword(#max(f.debug.body, f.prologue.alloc_end)); // DbgStart
            o.dword(f.epilogue);
            o.dword(if (fi < procs.len) procs[fi] else 0); // 函数的类型（LF_PROCEDURE）
            cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xB);
            o.dword(0);
            cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xA);
            o.word(0);
            o.byte(0); // flags
            o.add(name);
            o.byte(0);
            o.pad(4);
            mem.write(u16, o.data().ptr + start, #trunc(u16, o.pos() - start - 2), .little);
            // 变量：S_LOCAL（类型、是不是形参、名字）+ S_DEFRANGE_REGISTER_REL（rbp + 偏移，整个函数里都在；
            // 一段的长度是 u16，长的函数分几段，同 LLVM 一段最多 0xF000）
            for v in f.debug.vars {
                if (v.type_index >= type_index.len) continue;
                const cv_type = if (v.deref) (refs.get(v.type_index) ?? continue) else type_index[v.type_index];
                const ls = o.pos();
                o.word(0);
                o.word(0x113e);
                o.dword(cv_type);
                o.word(if (v.param) 1 else 0);
                o.add(v.name);
                o.byte(0);
                o.pad(4);
                mem.write(u16, o.data().ptr + ls, #trunc(u16, o.pos() - ls - 2), .little);
                var from: u32 = if (v.live_end != 0) v.live_begin else 0;
                const until: u32 = if (v.live_end != 0) v.live_end else f.size;
                while (from < until) {
                    const n = #min(until - from, 0xF000);
                    o.word(18); // 长度：种类和后面的 16 个字节
                    o.word(0x1145);
                    o.word(if (f.prologue.realign != 0) 335 else 334); // CV_AMD64_RSP（重新对齐的帧）、CV_AMD64_RBP
                    o.word(0);
                    o.dword(#bit_cast(u32, v.offset));
                    cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xB);
                    o.dword(from); // 相对函数符号（加数写在原处）
                    cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xA);
                    o.word(0);
                    o.word(#trunc(u16, n));
                    from += n;
                }
            }
            o.word(2);
            o.word(0x0006); // S_END
        }
        // 全局变量：S_GDATA32 / S_LDATA32（线程局部的 S_GTHREAD32 / S_LTHREAD32）：类型、偏移（SECREL）、节（SECTION）、名字
        for gd in self.globals_debug.items() {
            const start = o.pos();
            o.word(0);
            o.word(if (gd.tls) (if (gd.global) 0x1113 else 0x1112) else if (gd.global) 0x110D else 0x110C);
            o.dword(if (gd.type_index < type_index.len) type_index[gd.type_index] else 0);
            cv_reloc(rel, rel_n, o.pos(), index[gd.symbol], 0xB);
            o.dword(0);
            cv_reloc(rel, rel_n, o.pos(), index[gd.symbol], 0xA);
            o.word(0);
            o.add(gd.name);
            o.byte(0);
            o.pad(4);
            mem.write(u16, o.data().ptr + start, #trunc(u16, o.pos() - start - 2), .little);
        }
        cv_end(&o, syms_at);
        // 行号：每个函数一段
        for f in self.fns.items() {
            const at = cv_begin(&o, 0xF2);
            cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xB);
            o.dword(0);
            cv_reloc(rel, rel_n, o.pos(), index[f.symbol], 0xA);
            o.word(0);
            o.word(0); // flags
            o.dword(f.size);
            // 行（函数开头那行在前），按文件连续的分块
            var rows = self.arena.list(Line);
            rows.push(.{ .offset = 0, .file = f.debug.file, .line = f.debug.line });
            for r in f.debug.rows {
                if (r.offset == 0 and rows.len() == 1) {
                    rows.items()[0] = r;
                    continue;
                }
                rows.push(r);
            }
            var i: usize = 0;
            const all = rows.items();
            while (i < all.len) {
                var j = i;
                while (j < all.len and all[j].file.eql(all[i].file)) j += 1;
                o.dword(file_at.get(all[i].file).!);
                o.dword((j - i) as u32);
                o.dword((12 + 8 * (j - i)) as u32);
                for r in all[i..j] {
                    o.dword(r.offset);
                    o.dword(r.line | 0x80000000); // 是语句
                }
                i = j;
            }
            cv_end(&o, at);
        }
        const fa = cv_begin(&o, 0xF4);
        o.add(files.data());
        cv_end(&o, fa);
        const sa = cv_begin(&o, 0xF3);
        o.add(strings.data());
        cv_end(&o, sa);
        return o.data();
    }
};

const CoffSection = struct {
    name: []const u8,
    body: []const u8,
    flags: u32,
    relocs: []const u8 = "",
    reloc_count: u32 = 0,
    size: u64 = 0, // 全 0 的节（.bss）：没有内容，只有大小
    comdat: bool = false,

    fn size_of(self: *const CoffSection) u32 {
        return if (self.body.len == 0) #trunc(u32, self.size) else self.body.len as u32;
    }
};

// ELF 数据节的类型：全 0 的 NOBITS；构造、析构函数表（@section(".init_array") 这些）照 LLVM 给 INIT_ARRAY / FINI_ARRAY（链接器按类型认，类型不一样不合并）
fn section_kind(name: []const u8, zero: bool) u32 {
    if (name == ".init_array" or name.starts_with(".init_array.")) return 14;
    if (name == ".fini_array" or name.starts_with(".fini_array.")) return 15;
    return if (zero) 8 else 1;
}

fn coff_reloc(o: *Buf, at: u32, sym: u32, kind: u16) void {
    o.dword(at);
    o.dword(sym);
    o.word(kind);
}

// 符号名：8 个字节以内的直接放，长的放字符串表、前 4 个字节是 0
fn coff_name(symtab: *Buf, strtab: *Buf, name: []const u8) void {
    if (name.len <= 8) {
        symtab.add(name);
        symtab.zeros(8 - name.len);
        return;
    }
    symtab.dword(0);
    symtab.dword(strtab.pos());
    strtab.add(name);
    strtab.byte(0);
}

// 一个 CodeView 子节：种类、长度（填），内容 4 对齐
fn cv_begin(o: *Buf, kind: u32) u32 {
    o.dword(kind);
    o.dword(0);
    return o.pos();
}

fn cv_end(o: *Buf, at: u32) void {
    o.set32(at - 4, o.pos() - at);
    o.pad(4);
}

fn cv_reloc(rel: *Buf, n: *u32, at: u32, sym: u32, kind: u16) void {
    coff_reloc(rel, at, sym, kind);
    n.* += 1;
}

// 文件表里的一项（字符串表里的名字、不带校验和、8 字节）；返回它在文件表里的偏移
fn cv_file(files: *Buf, strings: *Buf, at: *ArenaMap([]const u8, u32), path: []const u8) u32 {
    if (at.get(path)) |o| return o;
    const o = files.pos();
    files.dword(strings.pos());
    files.byte(0);
    files.byte(0);
    files.word(0);
    strings.add(path);
    strings.byte(0);
    at.put(path, o);
    return o;
}

fn add_section(secs: *ArenaList(ElfSection), s: ElfSection) u32 {
    secs.push(s);
    return (secs.len() - 1) as u32;
}

fn rela_entry(o: *Buf, at: u64, sym: u32, kind: u32, addend: i64) void {
    o.qword(at);
    o.dword(kind);
    o.dword(sym);
    o.qword(#bit_cast(u64, addend));
}

fn file_id(files: *ArenaList(dw.File), ids: *ArenaMap([]const u8, u32), path: []const u8) u32 {
    if (ids.get(path)) |id| return id;
    const id = files.len() as u32;
    files.push(.{ .name = path });
    ids.put(path, id);
    return id;
}

fn advance(eh: *Buf, delta: u32) void {
    if (delta < 64) {
        eh.byte(0x40 | #trunc(u8, delta));
    } else if (delta < 256) {
        eh.add(&.{ 0x02, #trunc(u8, delta) }); // advance_loc1
    } else if (delta < 65536) {
        eh.byte(0x03); // advance_loc2
        eh.word(#trunc(u16, delta));
    } else {
        eh.byte(0x04);
        eh.dword(delta);
    }
}

const ElfSection = struct {
    name: []const u8,
    body: []const u8 = "",
    kind: u32 = 0,
    flags: u64 = 0,
    alignment: u64 = 1,
    link: u32 = 0,
    info: u32 = 0,
    entry: u64 = 0,
    size: u64 = 0, // SHT_NOBITS（全 0 的数据节）的大小
};

// 节头里先占着的“符号表的节号”（符号表最后才放）
const symtab_marker: u32 = 0xffffffff;

// 小端的字节缓冲
const Buf = struct {
    list: ArenaList(u8),

    fn init(arena: *mem.Arena) Buf {
        return .{ .list = arena.list(u8) };
    }

    fn data(self: *const Buf) []u8 {
        return self.list.items();
    }

    fn pos(self: *const Buf) u32 {
        return self.list.len() as u32;
    }

    fn byte(self: *Buf, v: u8) void {
        self.list.push(v);
    }

    fn add(self: *Buf, s: []const u8) void {
        self.list.append_slice(s);
    }

    fn zeros(self: *Buf, n: usize) void {
        for _ in [0..n) { self.list.push(0); }
    }

    fn pad(self: *Buf, alignment: u32) void {
        while (self.pos() % alignment != 0) self.list.push(0);
    }

    fn word(self: *Buf, v: u16) void {
        self.list.append_int(u16, v, .little);
    }

    fn dword(self: *Buf, v: u32) void {
        self.list.append_int(u32, v, .little);
    }

    fn qword(self: *Buf, v: u64) void {
        self.list.append_int(u64, v, .little);
    }

    fn set32(self: *Buf, at: u32, v: u32) void {
        mem.write(u32, self.list.items().ptr + at, v, .little);
    }
};
