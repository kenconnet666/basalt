// 自己的后端出的一个模块的目标文件：函数的机器码都接在 .text 里，字符串常量在 .rodata，符号、重定位，
// 写成 ELF（Linux：带 .eh_frame）或 COFF（Windows：带 .pdata / .xdata）。没有调试信息（以后接 selfhost/object 的 DWARF / CodeView）。
// 函数的帧都是同一个样子（select.bsl）：push rbp；mov rbp, rsp；sub rsp, N …… 尾声 leave；ret，展开信息照它写。
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap, RawList};
import std.diag.sym.dwarf_write as dw;
import .encode.{Asm, Reloc};

pub const Symbol = struct {
    name: []const u8,
    defined: bool = false,
    section: Section = .text,
    value: u64 = 0, // 节里的偏移
    size: u64 = 0,
    global: bool = true, // 本地的：字符串常量
    func: bool = true,
};

pub const Section = enum { text, rodata };

// 一个函数在 .text 里的位置和帧（展开信息用）、源码的位置和行号
const Fn = struct { symbol: u32, start: u32, size: u32, prologue: Prologue, epilogue: u32, debug: Debug };

// 行号：从函数开头 offset 起的机器码是 file 的 line 行
pub const Line = struct { offset: u32, file: []const u8, line: u32 };
pub const Debug = struct { file: []const u8, line: u32, rows: []const Line };

// 序言里几条指令结束的位置（相对函数开头）：push rbp、mov rbp, rsp、sub rsp, N（Windows 的展开码要）；epilogue 是尾声 leave 的位置
pub const Prologue = struct { push_end: u8, frame_end: u8, alloc_end: u8, stack: u32 };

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
        };
    }

    pub fn empty(self: *const Module) bool {
        return self.fns.len() == 0;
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
        self.symbols.push(.{ .name = "", .defined = true, .section = .rodata, .value = at as u64, .size = (bytes.len + 1) as u64, .global = false, .func = false });
        self.strings.put(name, id);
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
        s.section = .text;
        s.value = start as u64;
        s.size = code.pos() as u64;
        s.global = global;
        // 行号表跟着模块的 arena 走（Asm 的那份随函数的 arena 放掉）
        const rows = mem.dupe(self.arena.allocator(), Line, debug.rows);
        self.fns.push(.{ .symbol = id, .start, .size = code.pos(), .prologue, .epilogue, .debug = .{ .file = debug.file, .line = debug.line, .rows } });
    }

    // 定下哪些函数要（emit.finish_x64）：roots 是外面要的（导出、别的模块用、LLVM 那边的函数调的），沿着函数之间的调用找全；
    // 要的里面 roots 是全局符号、别的是本地的；不要的（只在别的平台的分支里调的这些）也是本地的，指向外部符号的重定位去掉——
    // 那段机器码没人调，链接时不该因为它找不到 Windows 的函数（同 LLVM 删掉没用的内部函数）
    pub fn finish(self: *Module, roots: []const bool) void {
        const a = self.arena.allocator();
        const n = self.fns.len();
        const live = mem.alloc(a, bool, n);
        var todo = self.arena.list(u32);
        for r, i in roots, [0..) {
            live[i] = r;
            if (r) todo.push(i as u32);
        }
        var by_symbol = self.arena.map(u32, u32);
        for f, i in self.fns.items(), [0..) { by_symbol.put(f.symbol, i as u32); }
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
        }
        for f, i in self.fns.items(), [0..) { self.symbols.items()[f.symbol].global = roots[i]; }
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
        // 调试信息（DWARF 5：行号表、函数）：dw 记下要重定位的字段
        var dwarf: ?dw.Sections = null;
        var refs: RawList(dw.Fixup) = .{};
        defer refs.deinit(a);
        if (self.has_lines()) dwarf = self.dwarf(&refs);
        var abbrev: u32 = 0;
        var info: u32 = 0;
        var line: u32 = 0;
        if (dwarf) |d| {
            abbrev = add_section(&secs, .{ .name = ".debug_abbrev", .body = d.abbrev, .kind = 1 });
            info = add_section(&secs, .{ .name = ".debug_info", .body = d.info, .kind = 1 });
            line = add_section(&secs, .{ .name = ".debug_line", .body = d.line, .kind = 1 });
        }
        // 符号表：0 是空的；节符号（重定位按节写的那些：调试信息指 .text、.debug_abbrev、.debug_line）；本地的（字符串）；全局的
        const n = self.symbols.len();
        const index = mem.alloc(a, u32, n);
        var strtab = Buf.init(self.arena);
        strtab.byte(0);
        var symtab = Buf.init(self.arena);
        symtab.zeros(24);
        var next: u32 = 1;
        const section_syms = [_]u32{ text, abbrev, line };
        // 全局的从哪个下标开始（.symtab 的 sh_info）：空的、节符号、本地的以后
        var first_global: u32 = 1;
        for sec in section_syms { first_global += if (sec != 0) 1 else 0; }
        for s in self.symbols.items() { first_global += if (s.global) 0 else 1; }
        const section_index = mem.alloc(a, u32, 3);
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
                if (s.global != (pass == 1)) continue;
                index[i] = next;
                next += 1;
                var name: u32 = 0;
                if (s.name.len != 0) {
                    name = strtab.pos();
                    strtab.add(s.name);
                    strtab.byte(0);
                }
                const kind: u8 = if (!s.defined) 0 else if (s.func) 2 else 1; // STT_NOTYPE / FUNC / OBJECT
                const bind: u8 = if (s.global) 1 else 0;
                symtab.dword(name);
                symtab.byte((bind << 4) | kind);
                symtab.byte(if (s.global and s.defined) 2 else 0); // 定义的全局符号：STV_HIDDEN（同 LLVM 那边的 own_symbol）
                symtab.word(if (!s.defined) 0 else if (s.section == .text) #trunc(u16, text) else #trunc(u16, rodata));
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
        // 符号表、字符串表的节号先定下来（重定位节的 sh_link 指符号表）
        const symtab_at = secs.len() as u32 + 3 + (if (dwarf != null) 2 else 0) + 1;
        _ = add_section(&secs, .{ .name = ".rela.text", .body = rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_at, .info = text, .entry = 24 });
        const eh_at = add_section(&secs, .{ .name = ".eh_frame", .body = eh.data(), .kind = 0x70000001, .flags = 2, .alignment = 8 }); // SHT_X86_64_UNWIND
        _ = add_section(&secs, .{ .name = ".rela.eh_frame", .body = eh_rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_at, .info = eh_at, .entry = 24 });
        if (dwarf != null) {
            // 调试信息的重定位：地址（R_X86_64_64，对 .text 的节符号）、别的调试节里的偏移（R_X86_64_32）
            var info_rel = Buf.init(self.arena);
            var line_rel = Buf.init(self.arena);
            for r in refs.items {
                const sym = switch (r.target) {
                    .text => section_index[0],
                    .abbrev => section_index[1],
                    .line => section_index[2],
                    .loclists => section_index[2], // 没有变量的位置表
                };
                rela_entry(if (r.section == .info) &info_rel else &line_rel, r.offset as u64, sym, if (r.target == .text) 1 else 10, r.addend as i64);
            }
            _ = add_section(&secs, .{ .name = ".rela.debug_info", .body = info_rel.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_at, .info = info, .entry = 24 });
            _ = add_section(&secs, .{ .name = ".rela.debug_line", .body = line_rel.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = symtab_at, .info = line, .entry = 24 });
        }
        _ = add_section(&secs, .{ .name = ".note.GNU-stack", .body = "", .kind = 1 });
        const st = add_section(&secs, .{ .name = ".symtab", .body = symtab.data(), .kind = 2, .alignment = 8, .link = symtab_at + 1, .info = first_global, .entry = 24 });
        if (st != symtab_at) unreachable; // 上面数的节数对不上
        _ = add_section(&secs, .{ .name = ".strtab", .body = strtab.data(), .kind = 3 });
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
            out.add(sec.body);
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
            out.qword(sec.body.len as u64);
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
            funcs.push(.{ .name = self.symbols.items()[f.symbol].name, .low = f.start as u64, .size = f.size as u64, .file = file, .line = f.debug.line });
            rows.push(.{ .addr = f.start as u64, .file = file, .line = f.debug.line });
            for r in f.debug.rows {
                rows.push(.{ .addr = (f.start + r.offset) as u64, .file = file_id(&files, &file_ids, r.file), .line = r.line });
            }
            rows.push(.{ .addr = (f.start + f.size) as u64, .line = 0, .end_sequence = true });
        }
        const unit = dw.Unit{ .name = if (files.len() != 0) files.items()[0].name else "?", .files = files.items(), .funcs = funcs.items(), .rows = rows.items() };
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
            eh.byte(0x40 | f.prologue.push_end); // DW_CFA_advance_loc
            eh.add(&.{ 0x0e, 16 }); // def_cfa_offset 16
            eh.add(&.{ 0x86, 2 }); // offset rbp, 2 * -8
            eh.byte(0x40 | (f.prologue.frame_end - f.prologue.push_end));
            eh.add(&.{ 0x0d, 6 }); // def_cfa_register rbp
            // 尾声：leave（1 字节）以后 CFA = rsp + 8
            advance(eh, f.epilogue + 1 - f.prologue.frame_end);
            eh.add(&.{ 0x0c, 7, 8 });
            eh.pad(8);
            eh.set32(at, eh.pos() - at - 4);
        }
        eh.dword(0); // 结尾
    }

    // ------------------------------------------------------------ COFF（AMD64）：还没做（Windows 的函数先都走 LLVM）

    fn write_coff(self: *Module) []u8 {
        _ = self;
        return &.{};
    }
};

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
};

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
        self.list.push(#trunc(u8, v));
        self.list.push(#trunc(u8, v >> 8));
    }

    fn dword(self: *Buf, v: u32) void {
        var b: [4]u8 = undefined;
        mem.write(u32, &b, v, .little);
        self.list.append_slice(&b);
    }

    fn qword(self: *Buf, v: u64) void {
        var b: [8]u8 = undefined;
        mem.write(u64, &b, v, .little);
        self.list.append_slice(&b);
    }

    fn set32(self: *Buf, at: u32, v: u32) void {
        mem.write(u32, self.list.items().ptr + at, v, .little);
    }
};
