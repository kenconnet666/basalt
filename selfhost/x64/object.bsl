// 自己的后端出的一个模块的目标文件：函数的机器码都接在 .text 里，字符串常量在 .rodata，符号、重定位，
// 写成 ELF（Linux：带 .eh_frame）或 COFF（Windows：带 .pdata / .xdata）。没有调试信息（以后接 selfhost/object 的 DWARF / CodeView）。
// 函数的帧都是同一个样子（select.bsl）：push rbp；mov rbp, rsp；sub rsp, N …… 尾声 leave；ret，展开信息照它写。
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap};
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

// 一个函数在 .text 里的位置和帧（展开信息用）
const Fn = struct { symbol: u32, start: u32, size: u32, prologue: Prologue, epilogue: u32 };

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
    pub fn add(self: *Module, name: []const u8, global: bool, code: *const Asm, prologue: Prologue, epilogue: u32) void {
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
        self.fns.push(.{ .symbol = id, .start, .size = code.pos(), .prologue, .epilogue });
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
        // 符号表：0 是空的，本地的（字符串）在前，全局的在后（sh_info 是第一个全局的下标）
        const n = self.symbols.len();
        const index = mem.alloc(a, u32, n);
        var next: u32 = 1;
        for s, i in self.symbols.items(), [0..) {
            if (!s.global) {
                index[i] = next;
                next += 1;
            }
        }
        const first_global = next;
        for s, i in self.symbols.items(), [0..) {
            if (s.global) {
                index[i] = next;
                next += 1;
            }
        }
        var strtab = Buf.init(self.arena);
        strtab.byte(0);
        var symtab = Buf.init(self.arena);
        symtab.zeros(24);
        const sec_text: u16 = 1;
        const sec_rodata: u16 = 3;
        // 本地的先写
        for pass in [0..2) {
            for s in self.symbols.items() {
                if (s.global != (pass == 1)) continue;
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
                symtab.word(if (!s.defined) 0 else if (s.section == .text) sec_text else sec_rodata);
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
            rela.qword(r.offset as u64);
            rela.dword(kind);
            rela.dword(index[r.symbol]);
            rela.qword(#bit_cast(u64, r.addend));
        }
        // .eh_frame 和它的重定位（FDE 的起点按 pc 相对指向 .text 的节符号……这里直接指函数符号）
        var eh = Buf.init(self.arena);
        var eh_rela = Buf.init(self.arena);
        self.eh_frame(&eh, &eh_rela, index);
        const sections = [_]ElfSection{
            .{ .name = ".text", .body = self.text.items(), .kind = 1, .flags = 6, .alignment = 16 }, // 1
            .{ .name = ".rela.text", .body = rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = 7, .info = 1, .entry = 24 }, // 2
            .{ .name = ".rodata", .body = self.rodata.items(), .kind = 1, .flags = 2, .alignment = 1 }, // 3
            .{ .name = ".eh_frame", .body = eh.data(), .kind = 0x70000001, .flags = 2, .alignment = 8 }, // 4：SHT_X86_64_UNWIND
            .{ .name = ".rela.eh_frame", .body = eh_rela.data(), .kind = 4, .flags = 0x40, .alignment = 8, .link = 7, .info = 4, .entry = 24 }, // 5
            .{ .name = ".note.GNU-stack", .body = "", .kind = 1, .flags = 0, .alignment = 1 }, // 6
            .{ .name = ".symtab", .body = symtab.data(), .kind = 2, .alignment = 8, .link = 8, .info = first_global, .entry = 24 }, // 7
            .{ .name = ".strtab", .body = strtab.data(), .kind = 3, .alignment = 1 }, // 8
        };
        var shstr = Buf.init(self.arena);
        shstr.byte(0);
        const names = mem.alloc(a, u32, sections.len + 1);
        for s, i in sections, [0..) {
            names[i] = shstr.pos();
            shstr.add(s.name);
            shstr.byte(0);
        }
        names[sections.len] = shstr.pos();
        shstr.add(".shstrtab");
        shstr.byte(0);
        var out = Buf.init(self.arena);
        out.zeros(64); // ELF 头最后填
        const offsets = mem.alloc(a, u64, sections.len + 1);
        for s, i in sections, [0..) {
            out.pad(#max(s.alignment, 1) as u32);
            offsets[i] = out.pos() as u64;
            out.add(s.body);
        }
        offsets[sections.len] = out.pos() as u64;
        out.add(shstr.data());
        out.pad(8);
        const shoff = out.pos();
        out.zeros(64); // 0 号节头
        for s, i in sections, [0..) {
            out.dword(names[i]);
            out.dword(s.kind);
            out.qword(s.flags);
            out.qword(0);
            out.qword(offsets[i]);
            out.qword(s.body.len as u64);
            out.dword(s.link);
            out.dword(s.info);
            out.qword(s.alignment);
            out.qword(s.entry);
        }
        out.dword(names[sections.len]); // .shstrtab
        out.dword(3);
        out.qword(0);
        out.qword(0);
        out.qword(offsets[sections.len]);
        out.qword(shstr.pos() as u64);
        out.dword(0);
        out.dword(0);
        out.qword(1);
        out.qword(0);
        // ELF 头
        const h = out.data();
        const ident = [_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 };
        for b, i in ident, [0..) { h[i] = b; }
        mem.write(u16, h.ptr + 16, 1, .little); // ET_REL
        mem.write(u16, h.ptr + 18, 62, .little); // EM_X86_64
        mem.write(u32, h.ptr + 20, 1, .little);
        mem.write(u64, h.ptr + 40, shoff as u64, .little);
        mem.write(u16, h.ptr + 52, 64, .little);
        mem.write(u16, h.ptr + 58, 64, .little);
        mem.write(u16, h.ptr + 60, (sections.len + 2) as u16, .little);
        mem.write(u16, h.ptr + 62, (sections.len + 1) as u16, .little);
        return h;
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
    body: []const u8,
    kind: u32,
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
