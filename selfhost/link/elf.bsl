// 自己的链接器（toolchain.md 第 3 节的 ⑥）：x86_64 Linux 上的程序——几个 ELF 的可重定位目标文件（LLVM 出的、
// clang 编的 C / C++）链成可执行文件，同 lld 的 `-no-pie --eh-frame-hdr`（参考 lld/ELF、mold）。
// 做的事：读目标文件；静态库（.a）按符号表按需取成员（pull_archives）；COMDAT 组按名字只留第一个；全局符号强的优先、
// 重复的强定义报错、没定义的弱符号是 0；按 lld 的样子排段（只读：.rodata、.eh_frame_hdr、.eh_frame；可执行：.text；
// RELRO：.tdata / .tbss、.data.rel.ro、.got；可写：.data、.bss），调试信息的节接在后面、不进内存；做重定位（GOT 是静态的一张表；
// C / C++ 的 TLS 的 general-dynamic、local-dynamic、initial-exec 改写成 local-exec，同 lld 的 relaxTls*ToLe）；
// 生成 .eh_frame_hdr；写节表和符号表（调试器、栈回溯用）。
// 给了共享库（Options.libs）时出动态的可执行文件（dynamic.bsl：导入、PLT、COPY、合成的 _start、.init_array / .fini_array）。
// 不认的（别的重定位、共享库里的线程局部变量、静态链接时的 .init_array 这些）报 error.unsupported，构建退回 lld；
// 真的错（找不到符号、重复定义、放不下）是 error.link_failed，说明在 why 里。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap};
import std.io;
import std.io.process;
import std.core.time;
import .eh_frame;
import .dynamic;
import std.core.io.{BytesWriter};

// libs：链的共享库（非空时出动态的可执行文件，interp 是加载器）；libc_start：合成调 __libc_start_main 的 _start（dynamic.start_obj）
// libs：动态链的共享库；archives：静态库（.a），按需取成员（pull_archives）
pub const Options = struct {
    entry: []const u8 = "_start",
    base: u64 = 0x200000,
    libs: []const []const u8 = &.{},
    archives: []const []const u8 = &.{},
    interp: []const u8 = "/lib64/ld-linux-x86-64.so.2",
    libc_start: bool = false
};

const page: u64 = 0x1000;
pub const none: u32 = 0xffffffff;

// ELF 的常数
pub const sht_progbits: u32 = 1;
const sht_symtab: u32 = 2;
pub const sht_strtab: u32 = 3;
pub const sht_rela: u32 = 4;
const sht_note: u32 = 7;
pub const sht_nobits: u32 = 8;
const sht_rel: u32 = 9;
const sht_group: u32 = 17;
const sht_x86_64_unwind: u32 = 0x70000001;
pub const shf_write: u64 = 1;
pub const shf_alloc: u64 = 2;
pub const shf_exec: u64 = 4;
const shf_tls: u64 = 0x400;
pub const shn_undef: u32 = 0;
const shn_abs: u32 = 0xfff1;
const shn_common: u32 = 0xfff2;
pub const stb_local: u8 = 0;
pub const stb_weak: u8 = 2;
const stt_section: u8 = 3;
const stt_file: u8 = 4;

pub const Sec = struct {
    name: []const u8,
    kind: u32,
    flags: u64,
    alignment: u64,
    data: []const u8, // NOBITS 的是空的
    size: u64,
    rela: []const u8 = "", // 它的重定位（.rela.名字）
    out: u32 = none, // 放进哪个输出节
    off: u64 = 0, // 在输出节里的偏移
    discarded: bool = false, // COMDAT 组的重复
};

pub const Sym = struct { name: []const u8, value: u64, size: u64, shndx: u32, bind: u8, kind: u8 };

pub const Obj = struct { path: []const u8, secs: []Sec, syms: []Sym };

pub const Seg = enum { r, x, relro, rw, debug };

pub const Out = struct {
    name: []const u8,
    kind: u32,
    flags: u64,
    seg: Seg,
    alignment: u64 = 1,
    size: u64 = 0,
    addr: u64 = 0,
    offset: u64 = 0,
    inputs: ArenaList(Ref),
    link: []const u8 = "", // 节表里 sh_link 指的节（名字）、sh_info、sh_entsize（动态链接的节：dynamic.size 给）
    info: u32 = 0,
    entsize: u64 = 0,
};

const Ref = struct { obj: u32, sec: u32 };
const Def = struct { obj: u32, sym: u32 };

pub const Linker = struct {
    arena: *mem.Arena,
    a: mem.Allocator, // 说明（why）从它分配
    why: *[]const u8,
    objs: ArenaList(Obj),
    outs: ArenaList(Out),
    out_by_name: ArenaMap([]const u8, u32),
    globals: ArenaMap([]const u8, Def),
    got: ArenaMap([]const u8, u32), // 符号的键 → GOT 的第几格
    got_keys: ArenaList(SymRef),
    tls_start: u64 = 0,
    tls_size: u64 = 0, // 按 TLS 段的对齐取整以后的大小（TP 在它的末尾）
    tls_align: u64 = 1,
    dyn: ?*dynamic.Dyn = null, // 动态链接的（给了共享库时）

    pub fn fail(self: *Linker, msg: []const u8) anyerror {
        self.why.* = mem.dupe(self.a, u8, msg);
        return error.link_failed;
    }

    pub fn unsupported(self: *Linker, msg: []const u8) anyerror {
        self.why.* = mem.dupe(self.a, u8, msg);
        return error.unsupported;
    }

    // ------------------------------------------------------------ 静态库

    // 静态库（.a，GNU 的 ar）：符号表（第一个成员 "/"：大端的个数、各成员的偏移、一串 NUL 结尾的名字）里找目标文件没定义、
    // 共享库也没给的全局符号（弱的不算，同 ld），把定义它的成员当目标文件读进来；读进来的又有没定义的，接着找，直到不再有新的
    // （几个库之间互相引用也找得到，同 --start-group）
    fn pull_archives(self: *Linker, paths: []const []const u8) !void {
        const al = self.arena.allocator();
        const Arch = struct {
            path: []const u8,
            data: []const u8,
            index: ArenaMap([]const u8, u32),
            loaded: ArenaMap(u32, bool)
        };
        var archs = self.arena.list(Arch);
        for path in paths {
            const data = io.read_file(io.blocking(), al, path)
                catch return self.fail(fmt.alloc_print(al, $"can't read {path}"));
            if (data.len < 8 or data[0..8] != "!<arch>\n")
                return self.unsupported(fmt.alloc_print(al, $"{path}: not an ar archive"));
            var index = self.arena.map([]const u8, u32);
            if (data.len >= 68 and data[8] == '/' and data[9] == ' ') { // 符号表（没有的库没有可取的成员）
                const size = ar_size(data[8..68]) ?? return self.unsupported(fmt.alloc_print(
                    al, $"{path}: bad archive header"
                ));
                if (68 + size > data.len or size < 4)
                    return self.unsupported(fmt.alloc_print(al, $"{path}: bad symbol table"));
                const tab = data[68 .. 68 + size];
                const n = mem.read(u32, tab.ptr, .big) as usize;
                if (4 + 4 * n > tab.len) return self.unsupported(fmt.alloc_print(al, $"{path}: bad symbol table"));
                var at = 4 + 4 * n;
                for i in [0..n) {
                    const name = mem.cstr_at(tab, at);
                    at += name.len + 1;
                    if (!index.contains(name)) index.put(name, mem.read(u32, tab.ptr + 4 + 4 * i, .big));
                }
            }
            archs.push(.{ .path, .data, .index, .loaded = self.arena.map(u32, bool) });
        }
        var changed = true;
        while (changed) {
            changed = false;
            var defined = self.arena.map([]const u8, bool);
            for o in self.objs.items() {
                for s in o.syms {
                    if (s.bind != stb_local and s.shndx != shn_undef) defined.put(s.name, true);
                }
            }
            var wanted = self.arena.list([]const u8);
            for o in self.objs.items() {
                for s in o.syms {
                    if (s.bind != 1 or s.shndx != shn_undef or s.name.len == 0 or defined.contains(s.name)) continue; // 只要强的没定义的
                    if (self.dyn) |d| if (dynamic.exported(d, s.name)) continue;
                    wanted.push(s.name);
                }
            }
            for name in wanted.items() {
                if (defined.contains(name)) continue;
                for *ar in archs.items() {
                    const off = ar.index.get(name) ?? continue;
                    if (ar.loaded.contains(off)) continue;
                    ar.loaded.put(off, true);
                    if (off as usize + 60 > ar.data.len)
                        return self.unsupported(fmt.alloc_print(al, $"{ar.path}: bad member offset"));
                    const size = ar_size(ar.data[off as usize .. off as usize + 60])
                        ?? return self.unsupported(fmt.alloc_print(al, $"{ar.path}: bad member header"));
                    const start = off as usize + 60;
                    if (start + size > ar.data.len)
                        return self.unsupported(fmt.alloc_print(al, $"{ar.path}: member is outside the file"));
                    const before = self.objs.len();
                    try self.read(fmt.alloc_print(al, $"{ar.path}({off})"), ar.data[start .. start + size]);
                    for o in self.objs.items()[before..] {
                        for s in o.syms {
                            if (s.bind != stb_local and s.shndx != shn_undef) defined.put(s.name, true);
                        }
                    }
                    changed = true;
                    break;
                }
            }
        }
    }

    // ------------------------------------------------------------ 读目标文件

    fn read(self: *Linker, path: []const u8, data: []const u8) !void {
        const al = self.arena.allocator();
        if (data.len < 64 or data[0] != 0x7f or data[1] != 'E' or data[2] != 'L' or data[3] != 'F')
            return self.unsupported(fmt.alloc_print(al, $"{path}: not an ELF file"));
        if (data[4] != 2
                or data[5] != 1
                or mem.read(u16, data.ptr + 16, .little) != 1
                or mem.read(u16, data.ptr + 18, .little) != 62)
            return self.unsupported(fmt.alloc_print(al, $"{path}: not an x86_64 relocatable object"));
        const shoff = mem.read(u64, data.ptr + 0x28, .little) as usize;
        const shnum = mem.read(u16, data.ptr + 0x3c, .little) as usize;
        const shstrndx = mem.read(u16, data.ptr + 0x3e, .little) as usize;
        if (shnum == 0 or shoff + shnum * 64 > data.len)
            return self.unsupported(fmt.alloc_print(al, $"{path}: bad section table"));
        const secs = mem.alloc(al, Sec, shnum);
        const str_at = mem.read(u64, sh(data, shoff, shstrndx) + 24, .little) as usize;
        var symtab: usize = 0;
        for i in [0..shnum) {
            const h = sh(data, shoff, i);
            const kind = mem.read(u32, h + 4, .little);
            const off = mem.read(u64, h + 24, .little) as usize;
            const size = mem.read(u64, h + 32, .little);
            if (kind != sht_nobits and off + size as usize > data.len)
                return self.unsupported(fmt.alloc_print(al, $"{path}: section {i} is outside the file"));
            secs[i] = .{
                .name = mem.cstr_at(data, str_at + mem.read(u32, h, .little) as usize),
                .kind,
                .flags = mem.read(u64, h + 8, .little),
                .alignment = #max(mem.read(u64, h + 48, .little), 1),
                .data = if (kind == sht_nobits) "" else data[off .. off + size as usize],
                .size,
            };
            if (kind == sht_symtab) symtab = i;
            if (kind == sht_rel) return self.unsupported(fmt.alloc_print(al, $"{path}: REL relocations"));
        }
        // 重定位挂到它改的那一节上
        for i in [0..shnum) {
            if (secs[i].kind != sht_rela) continue;
            const target = mem.read(u32, sh(data, shoff, i) + 44, .little) as usize;
            if (target < shnum) secs[target].rela = secs[i].data;
        }
        // 符号表
        var syms: []Sym = &.{};
        if (symtab != 0) {
            const st = secs[symtab].data;
            const names = secs[mem.read(u32, sh(data, shoff, symtab) + 40, .little) as usize].data;
            const n = st.len / 24;
            syms = mem.alloc(al, Sym, n);
            for k in [0..n) {
                const p = st.ptr + k * 24;
                const info = p[4];
                syms[k] = .{
                    .name = mem.cstr_at(names, mem.read(u32, p, .little) as usize),
                    .value = mem.read(u64, p + 8, .little),
                    .size = mem.read(u64, p + 16, .little),
                    .shndx = mem.read(u16, p + 6, .little),
                    .bind = info >> 4,
                    .kind = info & 0xf
                };
                if (syms[k].shndx == shn_common)
                    return self.unsupported(fmt.alloc_print(al, $"{path}: common symbol {syms[k].name}"));
                if (syms[k].shndx == 0xffff)
                    return self.unsupported(fmt.alloc_print(al, $"{path}: extended section indices"));
            }
        }
        const id = self.objs.len() as u32;
        self.objs.push(.{ .path, .secs, .syms });
        // COMDAT 组：同名的只留第一个，后来的组里的节都丢掉
        for i in [0..shnum) {
            if (secs[i].kind != sht_group) continue;
            const body = secs[i].data;
            if (body.len < 4 or mem.read(u32, body.ptr, .little) & 1 == 0) continue;
            const sig_sym = mem.read(u32, sh(data, shoff, i) + 44, .little) as usize;
            if (sig_sym >= syms.len) return self.unsupported(fmt.alloc_print(al, $"{path}: bad group signature"));
            const key = fmt.alloc_print(al, $"group:{syms[sig_sym].name}");
            if (self.got.contains(key)) {
                var k: usize = 4;
                while (k + 4 <= body.len) : (k += 4) {
                    secs[mem.read(u32, body.ptr + k, .little) as usize].discarded = true;
                }
            } else self.got.put(key, id); // 借 got 表记组名（键带前缀，不会和符号撞）
        }
    }

    // 第 i 个节头
    fn sh(data: []const u8, shoff: usize, i: usize) [*]const u8 {
        return data.ptr + shoff + i * 64;
    }

    // ------------------------------------------------------------ 符号

    fn resolve_globals(self: *Linker) !void {
        const al = self.arena.allocator();
        for o, oi in self.objs.items(), [0..) {
            for s, si in o.syms, [0..) {
                if (s.bind == stb_local or s.shndx == shn_undef) continue;
                if (s.shndx != shn_abs and (s.shndx >= o.secs.len or o.secs[s.shndx].discarded)) continue;
                if (self.globals.get(s.name)) |old| {
                    const prev = self.objs.items()[old.obj].syms[old.sym];
                    if (prev.bind == stb_weak and s.bind != stb_weak) {
                        self.globals.put(s.name, .{ .obj = oi as u32, .sym = si as u32 });
                    } else if (prev.bind != stb_weak and s.bind != stb_weak) {
                        return self.fail(fmt.alloc_print(
                            al, $"duplicate symbol {s.name} in {self.objs.items()[old.obj].path} and {o.path}"
                        ));
                    }
                } else self.globals.put(s.name, .{ .obj = oi as u32, .sym = si as u32 });
            }
        }
    }

    // 符号的地址；没定义的（没定义的弱符号是 0）、在丢掉的节里的是 null
    fn addr_of(self: *Linker, o: u32, si: u32) ?u64 {
        const obj = self.objs.items()[o];
        const s = obj.syms[si];
        if (s.bind == stb_local) return self.defined_addr(o, s);
        if (self.globals.get(s.name)) |d| return self.defined_addr(d.obj, self.objs.items()[d.obj].syms[d.sym]);
        if (self.dyn) |dy| if (dynamic.import_addr(self, dy, s.name)) |v| return v;
        if (s.bind == stb_weak) return 0;
        return null;
    }

    fn defined_addr(self: *Linker, o: u32, s: Sym) ?u64 {
        if (s.shndx == shn_abs) return s.value;
        if (s.shndx == shn_undef) return null;
        const sec = self.objs.items()[o].secs[s.shndx];
        if (sec.discarded or sec.out == none) return null;
        return self.outs.items()[sec.out].addr + sec.off + s.value;
    }

    fn sym_key(self: *Linker, o: u32, si: u32) []const u8 {
        const s = self.objs.items()[o].syms[si];
        if (s.bind != stb_local) return s.name;
        return fmt.alloc_print(self.arena.allocator(), $"{o}#{si}");
    }

    // ------------------------------------------------------------ 输出节

    pub fn out_of(self: *Linker, name: []const u8, kind: u32, flags: u64, seg: Seg) u32 {
        if (self.out_by_name.get(name)) |i| return i;
        const i = self.outs.len() as u32;
        self.outs.push(.{ .name, .kind, .flags, .seg, .inputs = self.arena.list(Ref) });
        self.out_by_name.put(name, i);
        return i;
    }

    // 输入节放进哪个输出节；不要的（符号表、组、.note.GNU-stack 这些）是 null
    fn place(self: *Linker, path: []const u8, s: Sec) !?[]const u8 {
        if (s.kind == sht_symtab or s.kind == sht_strtab or s.kind == sht_rela or s.kind == sht_group or s.kind == 0)
            return null;
        if (s.flags & shf_alloc == 0) {
            if (s.name.starts_with(".debug_")) return s.name;
            return null; // .comment、.note.GNU-stack、.llvm_addrsig 这些
        }
        if (s.kind == sht_note) return null;
        const n = s.name;
        if (n == ".text" or n.starts_with(".text.")) return ".text";
        if (n == ".rodata" or n.starts_with(".rodata.")) return ".rodata";
        if (n == ".gcc_except_table" or n.starts_with(".gcc_except_table.")) return ".gcc_except_table";
        if (n == ".eh_frame") return ".eh_frame";
        if (n == ".data.rel.ro" or n.starts_with(".data.rel.ro.")) return ".data.rel.ro";
        if (n == ".tdata" or n.starts_with(".tdata.")) return ".tdata";
        if (n == ".tbss" or n.starts_with(".tbss.")) return ".tbss";
        if (n == ".data" or n.starts_with(".data.")) return ".data";
        if (n == ".bss" or n.starts_with(".bss.")) return ".bss";
        // 构造函数表：动态链接时 libc 按 DT_INIT_ARRAY 调（dynamic.bsl）；静态的没有调它的启动代码
        if (s.kind == 14 and self.dyn != null) return ".init_array";
        if (s.kind == 15 and self.dyn != null) return ".fini_array"; // 析构函数表：libc 在 exit 时按 DT_FINI_ARRAY 调
        // 别的（@section 写的名字）：自成一节，按标志放进可执行 / 可写 / 只读的段；线程局部的、要启动代码跑的（.init_array 这些）不认
        if (s.flags & shf_tls != 0 or s.kind == 14 or s.kind == 15 or s.kind == 16)
            return self.unsupported(fmt.alloc_print(self.arena.allocator(), $"{path}: section {n}"));
        return n;
    }

    fn collect(self: *Linker) !void {
        if (self.dyn != null) dynamic.add_outs(self);
        // 固定的先后（同 lld 的非 PIE）：只读、可执行、RELRO、可写
        _ = self.out_of(".rodata", sht_progbits, shf_alloc, .r);
        _ = self.out_of(".gcc_except_table", sht_progbits, shf_alloc, .r);
        _ = self.out_of(".eh_frame_hdr", sht_progbits, shf_alloc, .r);
        _ = self.out_of(".eh_frame", sht_x86_64_unwind, shf_alloc, .r);
        _ = self.out_of(".text", sht_progbits, shf_alloc | shf_exec, .x);
        _ = self.out_of(".tdata", sht_progbits, shf_alloc | shf_write | shf_tls, .relro);
        _ = self.out_of(".tbss", sht_nobits, shf_alloc | shf_write | shf_tls, .relro);
        _ = self.out_of(".data.rel.ro", sht_progbits, shf_alloc | shf_write, .relro);
        _ = self.out_of(".got", sht_progbits, shf_alloc | shf_write, .relro);
        _ = self.out_of(".data", sht_progbits, shf_alloc | shf_write, .rw);
        _ = self.out_of(".bss", sht_nobits, shf_alloc | shf_write, .rw);
        for *o, oi in self.objs.items(), [0..) {
            for *s, si in o.secs, [0..) {
                if (s.discarded) continue;
                const name = (try self.place(o.path, s.*)) ?? continue;
                const seg: Seg = if (s.flags & shf_alloc == 0) .debug
                    else if (s.flags & shf_exec != 0) .x
                    else if (s.flags & shf_write != 0) .rw
                    else .r;
                const oid = self.out_of(
                    name, if (s.kind == sht_nobits) sht_nobits else sht_progbits,
                    s.flags & (shf_alloc | shf_write | shf_exec), seg
                );
                var size = s.size;
                if (name == ".eh_frame")
                    size = (eh_frame.content_size(s.data) ?? return self.unsupported(fmt.alloc_print(
                        self.arena.allocator(), $"{o.path}: .eh_frame"
                    ))) as u64;
                const out = &self.outs.items()[oid];
                out.alignment = #max(out.alignment, s.alignment);
                out.size = mem.align_to(u64, out.size, s.alignment);
                s.out = oid;
                s.off = out.size;
                s.size = size;
                out.size += size;
                out.inputs.push(.{ .obj = oi as u32, .sec = si as u32 });
            }
        }
    }

    // GOT 的格：经 GOTPCREL 这几种重定位引用的符号各一格
    fn collect_got(self: *Linker) void {
        for o, oi in self.objs.items(), [0..) {
            for s in o.secs {
                if (s.out == none or s.flags & shf_alloc == 0) continue;
                var k: usize = 0;
                while (k + 24 <= s.rela.len) : (k += 24) {
                    const info = mem.read(u64, s.rela.ptr + k + 8, .little);
                    const t = #trunc(u32, info);
                    if (t != 9 and t != 41 and t != 42) continue;
                    const key = self.sym_key(oi as u32, #trunc(u32, info >> 32));
                    if (self.got.contains(key)) continue;
                    self.got.put(key, self.got_keys.len() as u32);
                    self.got_keys.push(.{ .obj = oi as u32, .sym = #trunc(u32, info >> 32) });
                }
            }
        }
        const g = &self.outs.items()[self.out_by_name.get(".got").!];
        g.size = 8 * (self.got_keys.len() as u64);
        g.alignment = 8;
    }

    // ------------------------------------------------------------ 排地址

    fn layout(self: *Linker, base: u64, fdes: u32) LayoutResult {
        const hdr = &self.outs.items()[self.out_by_name.get(".eh_frame_hdr").!];
        hdr.size = if (self.outs.items()[self.out_by_name.get(".eh_frame").!].size != 0) eh_frame.hdr_size(fdes) as u64
            else 0;
        hdr.alignment = 4;
        const phnum = self.phdr_count();
        var off: u64 = 64 + 56 * (phnum as u64);
        var segs: [4]SegSpan = undefined;
        for seg, si in ([_]Seg{ .r, .x, .relro, .rw }), [0..) {
            if (si != 0) off = mem.align_to(u64, off, page);
            const start = off;
            var mem_end = off;
            // 第一遍排有内容的（和紧跟 .tdata 的 .tbss），第二遍排 .bss 这类不占文件的：放在段的末尾，和有内容的不重叠
            for pass in [0..2) {
                for *o in self.outs.items() {
                    const late = o.kind == sht_nobits and o.name != ".tbss";
                    if (o.seg != seg or late != (pass == 1)) continue;
                    if (o.kind == sht_nobits) {
                        // .tbss 不占地址（TLS 的初值模板之后，后面的节照常排）
                        const at = mem.align_to(u64, if (o.name == ".tbss") off else mem_end, o.alignment);
                        o.offset = at;
                        o.addr = base + at;
                        if (o.name != ".tbss") mem_end = at + o.size;
                        continue;
                    }
                    off = mem.align_to(u64, off, o.alignment);
                    o.offset = off;
                    o.addr = base + off;
                    off += o.size;
                    mem_end = #max(mem_end, off);
                }
            }
            segs[si] = .{ .start = if (si == 0) 0 else start, .file_end = off, .mem_end = #max(mem_end, off) };
        }
        // 调试信息：不进内存，地址是 0（重定位按节里的偏移算）
        for *o in self.outs.items() {
            if (o.seg != .debug) continue;
            off = mem.align_to(u64, off, o.alignment);
            o.offset = off;
            o.addr = 0;
            off += o.size;
        }
        // TLS：.tdata 和 .tbss（x86_64 是 variant II：线程指针在 TLS 块的末尾）
        const td = self.outs.items()[self.out_by_name.get(".tdata").!];
        const tb = self.outs.items()[self.out_by_name.get(".tbss").!];
        if (td.size + tb.size != 0) {
            self.tls_start = if (td.size != 0) td.addr else tb.addr;
            self.tls_align = #max(td.alignment, tb.alignment);
            const end = if (tb.size != 0) tb.addr + tb.size else td.addr + td.size;
            self.tls_size = mem.align_to(u64, end - self.tls_start, self.tls_align);
        }
        return .{ .segs, .file_end = off, .phnum };
    }

    fn phdr_count(self: *Linker) u32 {
        var n: u32 = 4; // PHDR、只读和可执行的 LOAD、GNU_STACK
        if (self.seg_size(.relro) != 0) n += 1;
        if (self.seg_size(.rw) != 0) n += 1;
        if (self.outs.items()[self.out_by_name.get(".tdata").!].size
                + self.outs.items()[self.out_by_name.get(".tbss").!].size != 0)
            n += 1;
        if (self.outs.items()[self.out_by_name.get(".eh_frame").!].size != 0) n += 1; // GNU_EH_FRAME
        if (self.dyn != null) n += dynamic.extra_phdrs;
        return n;
    }

    fn seg_size(self: *Linker, seg: Seg) u64 {
        var n: u64 = 0;
        for o in self.outs.items() {
            if (o.seg == seg) n += o.size;
        }
        return n;
    }

    // ------------------------------------------------------------ 重定位

    fn relocate(self: *Linker, buf: []u8) !void {
        const al = self.arena.allocator();
        const got = self.outs.items()[self.out_by_name.get(".got").!];
        for o, oi in self.objs.items(), [0..) {
            for s in o.secs {
                if (s.out == none or s.rela.len == 0) continue;
                const out = self.outs.items()[s.out];
                const debug = out.seg == .debug;
                var k: usize = 0;
                var skip_call = false; // 上一条是改写过的 TLSGD / TLSLD：它后面调 __tls_get_addr 的那条不要了
                while (k + 24 <= s.rela.len) : (k += 24) {
                    const r_off = mem.read(u64, s.rela.ptr + k, .little);
                    const info = mem.read(u64, s.rela.ptr + k + 8, .little);
                    const addend = mem.read(i64, s.rela.ptr + k + 16, .little);
                    const t = #trunc(u32, info);
                    const si = #trunc(u32, info >> 32);
                    if (t == 0) continue;
                    if (skip_call) {
                        skip_call = false;
                        if (si < o.syms.len and o.syms[si].name == "__tls_get_addr") {
                            if (t != 4 and t != 2)
                                return self.unsupported(fmt.alloc_print(
                                    al, $"{o.path}: __tls_get_addr called through relocation type {t}"
                                ));
                            continue;
                        }
                    }
                    if (r_off >= s.size) continue; // .eh_frame 去掉的结束记录那段
                    const loc = (out.offset + s.off + r_off) as usize;
                    const p = out.addr + s.off + r_off;
                    if (self.addr_of(oi as u32, si) == null) {
                        if (debug) { // 指向丢掉的节（重复的 COMDAT）的调试信息：写 0（同 lld 的墓碑）
                            write_tomb(buf, loc, t);
                            continue;
                        }
                        // .eh_frame 里丢掉的函数（重复的 COMDAT，C++ 的内联函数常见）的 FDE：起点指到绝对地址 0，永远对不上
                        // 真的函数，展开器、.eh_frame_hdr 都不受影响（lld 是把这样的 FDE 去掉）
                        if (s.name == ".eh_frame" and si < o.syms.len and o.syms[si].kind == 3) {
                            switch (t) {
                                2, 24 => try self.put32s(buf, loc, 0 -% p, o, si),
                                1 => mem.write(u64, buf.ptr + loc, 0, .little),
                                else => return self.unsupported(fmt.alloc_print(
                                    al, $"{o.path}: .eh_frame relocation type {t} against a discarded section"
                                )),
                            }
                            continue;
                        }
                        return self.fail(fmt.alloc_print(
                            al,
                            $"undefined symbol {o.syms[si].name} (referenced from {o.path}, section {s.name}, kind {o.syms[si].kind}, type {t})"
                        ));
                    }
                    const sv = self.addr_of(oi as u32, si) ?? continue;
                    const a = #bit_cast(u64, addend);
                    switch (t) {
                        1 => mem.write(u64, buf.ptr + loc, sv +% a, .little), // R_X86_64_64
                        24 => mem.write(u64, buf.ptr + loc, sv +% a -% p, .little), // PC64
                        2, 4 => try self.put32s(buf, loc, sv +% a -% p, o, si), // PC32、PLT32（静态链接：直接调）
                        10 => { // 32
                            const v = sv +% a;
                            if (v > 0xffffffff) return self.overflow(o, si);
                            mem.write(u32, buf.ptr + loc, #trunc(u32, v), .little);
                        },
                        11 => try self.put32s(buf, loc, sv +% a, o, si), // 32S
                        23 => try self.put32s(buf, loc, (sv -% self.tls_start) -% self.tls_size +% a, o, si), // TPOFF32（local-exec）
                        // DTPOFF32：调试信息里是相对模块 TLS 块的开头；机器码里跟着改写成 local-exec 的 TLSLD（rax 是线程指针），是 TPOFF
                        21 => try self.put32s(
                            buf, loc,
                            if (debug) sv -% self.tls_start +% a else (sv -% self.tls_start) -% self.tls_size +% a, o,
                            si
                        ),
                        // C / C++ 的目标文件（-fPIC 的静态库）里别的 TLS 模型：可执行文件里改写成 local-exec（同 lld 的 relaxTls*ToLe）
                        19 => { // TLSGD：66 48 8d 3d <x@tlsgd>; 66 66 48 e8 <__tls_get_addr> → mov %fs:0,%rax; lea x@tpoff(%rax),%rax
                            if (loc < 4
                                    or loc + 12 > buf.len
                                    or buf[loc - 4] != 0x66
                                    or buf[loc - 3] != 0x48
                                    or buf[loc - 2] != 0x8d
                                    or buf[loc - 1] != 0x3d)
                                return self.unsupported(fmt.alloc_print(al, $"{o.path}: unexpected TLSGD sequence"));
                            const seq = [_]u8{ 0x64, 0x48, 0x8b, 0x04, 0x25, 0, 0, 0, 0, 0x48, 0x8d, 0x80, 0, 0, 0, 0 };
                            mem.copy(buf[loc - 4 .. loc + 12], &seq);
                            try self.put32s(buf, loc + 8, (sv -% self.tls_start) -% self.tls_size +% a +% 4, o, si); // 原来是相对 rip 的：补回加数里的 -4
                            skip_call = true;
                        },
                        20 => { // TLSLD：48 8d 3d <x@tlsld>; e8 <__tls_get_addr> → 66 66 66 mov %fs:0,%rax
                            if (loc < 3
                                    or loc + 9 > buf.len
                                    or buf[loc - 3] != 0x48
                                    or buf[loc - 2] != 0x8d
                                    or buf[loc - 1] != 0x3d)
                                return self.unsupported(fmt.alloc_print(al, $"{o.path}: unexpected TLSLD sequence"));
                            const seq = [_]u8{ 0x66, 0x66, 0x66, 0x64, 0x48, 0x8b, 0x04, 0x25, 0, 0, 0, 0 };
                            mem.copy(buf[loc - 3 .. loc + 9], &seq);
                            skip_call = true;
                        },
                        22 => { // GOTTPOFF：mov / add x@gottpoff(%rip),%reg → mov $tpoff,%reg / lea tpoff(%reg),%reg
                            if (loc < 3)
                                return self.unsupported(fmt.alloc_print(al, $"{o.path}: unexpected GOTTPOFF sequence"));
                            const rex = buf[loc - 3];
                            const opc = buf[loc - 2];
                            const reg = (buf[loc - 1] >> 3) & 7;
                            if ((rex != 0x48 and rex != 0x4c) or buf[loc - 1] & 0xc7 != 0x05)
                                return self.unsupported(fmt.alloc_print(al, $"{o.path}: unexpected GOTTPOFF sequence"));
                            if (opc == 0x8b) { // mov：mov $imm32, %reg（REX.B 跟着原来的 REX.R）
                                buf[loc - 3] = if (rex == 0x4c) 0x49 else 0x48;
                                buf[loc - 2] = 0xc7;
                                buf[loc - 1] = 0xc0 | reg;
                            } else if (opc == 0x03) { // add：lea imm32(%reg),%reg；rsp、r12 要 SIB 装不下，改成 add $imm32
                                if (reg == 4) {
                                    buf[loc - 3] = if (rex == 0x4c) 0x49 else 0x48;
                                    buf[loc - 2] = 0x81;
                                    buf[loc - 1] = 0xc4;
                                } else {
                                    buf[loc - 3] = if (rex == 0x4c) 0x4d else 0x48;
                                    buf[loc - 2] = 0x8d;
                                    buf[loc - 1] = 0x80 | (reg << 3) | reg;
                                }
                            } else return self.unsupported(fmt.alloc_print(
                                al, $"{o.path}: unexpected GOTTPOFF instruction"
                            ));
                            try self.put32s(buf, loc, (sv -% self.tls_start) -% self.tls_size +% a +% 4, o, si);
                        },
                        17 => mem.write(u64, buf.ptr + loc, sv -% self.tls_start +% a, .little), // DTPOFF64（调试信息里的线程局部变量）
                        9, 41, 42 => { // GOTPCREL、GOTPCRELX、REX_GOTPCRELX：静态的 GOT
                            const slot = self.got.get(self.sym_key(oi as u32, si)).!;
                            try self.put32s(buf, loc, got.addr + 8 * (slot as u64) +% a -% p, o, si);
                        },
                        else => return self.unsupported(fmt.alloc_print(al, $"{o.path}: relocation type {t}")),
                    }
                }
            }
        }
        // GOT 的内容：符号的绝对地址
        for g, i in self.got_keys.items(), [0..) {
            const v = self.addr_of(g.obj, g.sym) ?? return self.fail(fmt.alloc_print(
                al, $"undefined symbol {self.objs.items()[g.obj].syms[g.sym].name}"
            ));
            mem.write(u64, buf.ptr + got.offset as usize + 8 * i, v, .little);
        }
    }

    fn put32s(self: *Linker, buf: []u8, loc: usize, v: u64, o: Obj, si: u32) !void {
        const sv = #bit_cast(i64, v);
        if (sv < -0x80000000 or sv > 0x7fffffff) return self.overflow(o, si);
        mem.write(i32, buf.ptr + loc, #trunc(i32, sv), .little);
    }

    fn overflow(self: *Linker, o: Obj, si: u32) anyerror {
        return self.fail(fmt.alloc_print(
            self.arena.allocator(), $"relocation against {o.syms[si].name} in {o.path} is out of range"
        ));
    }

    // ------------------------------------------------------------ 写文件

    fn write(self: *Linker, opts: Options) ![]u8 {
        const al = self.arena.allocator();
        const fdes = self.count_fdes();
        const lay = self.layout(opts.base, fdes);
        // 节表、符号表、名字表接在最后
        var shstr = self.arena.list(u8);
        shstr.push(0);
        var symtab = BytesWriter.init(self.arena.allocator());
        var strtab = BytesWriter.init(self.arena.allocator());
        strtab.byte(0);
        var sec_index = mem.alloc(al, u32, self.outs.len());
        var shown = self.arena.list(u32); // 节表里有的输出节（空的不写）
        for o, i in self.outs.items(), [0..) {
            sec_index[i] = 0;
            if (o.size == 0) continue;
            shown.push(i as u32);
            sec_index[i] = shown.len() as u32;
        }
        self.symbols(&symtab, &strtab, sec_index);
        var off = mem.align_to(u64, lay.file_end, 8);
        const symtab_off = off;
        off += symtab.len() as u64;
        const strtab_off = off;
        off += strtab.len() as u64;
        const shstr_names = mem.alloc(al, u32, shown.len() + 3);
        for oi, k in shown.items(), [0..) {
            shstr_names[k] = shstr.len() as u32;
            shstr.append_slice(self.outs.items()[oi].name);
            shstr.push(0);
        }
        for extra, k in ([_][]const u8{ ".symtab", ".strtab", ".shstrtab" }), [0..) {
            shstr_names[shown.len() + k] = shstr.len() as u32;
            shstr.append_slice(extra);
            shstr.push(0);
        }
        const shstr_off = off;
        off += shstr.len() as u64;
        off = mem.align_to(u64, off, 8);
        const shoff = off;
        const shnum = shown.len() + 4;
        off += 64 * (shnum as u64);
        const buf = mem.alloc(al, u8, off as usize);
        mem.set(buf, 0);
        // 各节的内容
        for o, oi in self.objs.items(), [0..) {
            _ = oi;
            for s in o.secs {
                if (s.out == none or s.kind == sht_nobits) continue;
                const out = self.outs.items()[s.out];
                mem.copy(buf[(out.offset + s.off) as usize ..], s.data[0 .. s.size as usize]);
            }
        }
        try self.relocate(buf);
        if (self.dyn) |d| dynamic.emit(self, d, buf);
        // .eh_frame_hdr
        const fr = self.outs.items()[self.out_by_name.get(".eh_frame").!];
        const hd = self.outs.items()[self.out_by_name.get(".eh_frame_hdr").!];
        if (fr.size != 0) {
            eh_frame.write_hdr(
                self.arena, buf[fr.offset as usize .. (fr.offset + fr.size) as usize], fr.addr, hd.addr,
                buf[hd.offset as usize .. (hd.offset + hd.size) as usize]
            )
                catch return self.unsupported("the .eh_frame records");
        }
        mem.copy(buf[symtab_off as usize ..], symtab.data());
        mem.copy(buf[strtab_off as usize ..], strtab.data());
        mem.copy(buf[shstr_off as usize ..], shstr.items());
        // 节表
        var h = shoff as usize + 64; // 0 号是空的
        for oi, k in shown.items(), [0..) {
            const o = self.outs.items()[oi];
            const link_to = if (o.link.len != 0) (if (self.out_by_name.get(o.link)) |li| sec_index[li] else 0) else 0;
            put_shdr(
                buf, h, shstr_names[k], o.kind, o.flags, o.addr, o.offset, o.size, link_to, o.info, o.alignment,
                o.entsize
            );
            h += 64;
        }
        const first_global = self.first_global;
        put_shdr(
            buf, h, shstr_names[shown.len()], sht_symtab, 0, 0, symtab_off, symtab.len() as u64,
            (shown.len() + 2) as u32, first_global, 8, 24
        );
        put_shdr(
            buf, h + 64, shstr_names[shown.len() + 1], sht_strtab, 0, 0, strtab_off, strtab.len() as u64, 0, 0, 1, 0
        );
        put_shdr(
            buf, h + 128, shstr_names[shown.len() + 2], sht_strtab, 0, 0, shstr_off, shstr.len() as u64, 0, 0, 1, 0
        );
        // 程序头
        const entry = self.entry_addr(opts.entry)
            ?? return self.fail(fmt.alloc_print(al, $"undefined entry symbol {opts.entry}"));
        var ph: usize = 64;
        const phsize = 56 * (lay.phnum as u64);
        put_phdr(buf, &ph, 6, 4, 64, opts.base + 64, phsize, phsize, 8); // PT_PHDR
        if (self.dyn != null) {
            const ip = self.outs.items()[self.out_by_name.get(".interp").!];
            put_phdr(buf, &ph, 3, 4, ip.offset, ip.addr, ip.size, ip.size, 1); // PT_INTERP
        }
        const names = [_]Seg{ .r, .x, .relro, .rw };
        const perms = [_]u32{ 4, 5, 6, 6 };
        for seg, si in names, [0..) {
            const sp = lay.segs[si];
            if (si >= 2 and self.seg_size(seg) == 0) continue;
            put_phdr(
                buf, &ph, 1, perms[si], sp.start, opts.base + sp.start, sp.file_end - sp.start, sp.mem_end - sp.start,
                page
            ); // PT_LOAD
        }
        if (self.tls_size != 0) {
            const td = self.outs.items()[self.out_by_name.get(".tdata").!];
            const tb = self.outs.items()[self.out_by_name.get(".tbss").!];
            const mem_size = (if (tb.size != 0) tb.addr + tb.size else td.addr + td.size) - self.tls_start;
            put_phdr(buf, &ph, 7, 4, self.tls_start - opts.base, self.tls_start, td.size, mem_size, self.tls_align); // PT_TLS
        }
        if (self.dyn != null) {
            const dy = self.outs.items()[self.out_by_name.get(".dynamic").!];
            put_phdr(buf, &ph, 2, 6, dy.offset, dy.addr, dy.size, dy.size, 8); // PT_DYNAMIC
        }
        if (fr.size != 0) put_phdr(buf, &ph, 0x6474e550, 4, hd.offset, hd.addr, hd.size, hd.size, 4); // PT_GNU_EH_FRAME
        put_phdr(buf, &ph, 0x6474e551, 6, 0, 0, 0, 0, 16); // PT_GNU_STACK：栈不能执行
        // ELF 头
        const ident = [_]u8{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 };
        for b, i in ident, [0..) { buf[i] = b; }
        mem.write(u16, buf.ptr + 16, 2, .little); // ET_EXEC
        mem.write(u16, buf.ptr + 18, 62, .little); // EM_X86_64
        mem.write(u32, buf.ptr + 20, 1, .little);
        mem.write(u64, buf.ptr + 24, entry, .little);
        mem.write(u64, buf.ptr + 32, 64, .little); // 程序头的位置
        mem.write(u64, buf.ptr + 40, shoff, .little);
        mem.write(u16, buf.ptr + 52, 64, .little);
        mem.write(u16, buf.ptr + 54, 56, .little);
        mem.write(u16, buf.ptr + 56, #trunc(u16, lay.phnum), .little);
        mem.write(u16, buf.ptr + 58, 64, .little);
        mem.write(u16, buf.ptr + 60, #trunc(u16, shnum), .little);
        mem.write(u16, buf.ptr + 62, #trunc(u16, shnum - 1), .little); // .shstrtab 是最后一个
        return buf;
    }

    fn count_fdes(self: *Linker) u32 {
        var n: u32 = 0;
        for o in self.objs.items() {
            for s in o.secs {
                if (s.out != none and s.name == ".eh_frame") n += eh_frame.count_fdes(s.data[0 .. s.size as usize]);
            }
        }
        return n;
    }

    fn entry_addr(self: *Linker, name: []const u8) ?u64 {
        const d = self.globals.get(name) ?? return null;
        return self.defined_addr(d.obj, self.objs.items()[d.obj].syms[d.sym]);
    }

    first_global: u32 = 0,

    // 符号表：本地的函数、数据（调试器、栈回溯按它认地址），再是全局的
    fn symbols(self: *Linker, symtab: *BytesWriter, strtab: *BytesWriter, sec_index: []const u32) void {
        symtab.zeros(24);
        var count: u32 = 1;
        for pass in [0..2) {
            if (pass == 1) self.first_global = count;
            for o, oi in self.objs.items(), [0..) {
                for s, si in o.syms, [0..) {
                    const global = s.bind != stb_local;
                    if (global != (pass == 1)) continue;
                    if (s.kind == stt_section or s.kind == stt_file or s.name.len == 0 or s.shndx == shn_undef)
                        continue;
                    if (global) {
                        const d = self.globals.get(s.name) ?? continue;
                        if (d.obj != oi as u32 or d.sym != si as u32) continue; // 只写胜出的那个定义
                    }
                    var shndx: u32 = shn_abs;
                    if (s.shndx != shn_abs) {
                        const sec = o.secs[s.shndx];
                        if (sec.discarded or sec.out == none) continue;
                        shndx = sec_index[sec.out];
                        if (shndx == 0) continue;
                    }
                    const addr = self.defined_addr(oi as u32, s) ?? continue;
                    symtab.dword(strtab.pos()); // Elf64_Sym
                    symtab.byte((s.bind << 4) | s.kind);
                    symtab.byte(0);
                    symtab.word(#trunc(u16, shndx));
                    symtab.qword(addr);
                    symtab.qword(s.size);
                    strtab.cstr(s.name);
                    count += 1;
                }
            }
        }
    }
};

pub const SymRef = struct { obj: u32, sym: u32 };
const SegSpan = struct { start: u64, file_end: u64, mem_end: u64 };
const LayoutResult = struct { segs: [4]SegSpan, file_end: u64, phnum: u32 };

fn put_phdr(
    buf: []u8, ph: *usize, kind: u32, flags: u32, file_off: u64, va: u64, filesz: u64, memsz: u64, alignment: u64
) void {
    const at = ph.*;
    mem.write(u32, buf.ptr + at, kind, .little);
    mem.write(u32, buf.ptr + at + 4, flags, .little);
    mem.write(u64, buf.ptr + at + 8, file_off, .little);
    mem.write(u64, buf.ptr + at + 16, va, .little);
    mem.write(u64, buf.ptr + at + 24, va, .little);
    mem.write(u64, buf.ptr + at + 32, filesz, .little);
    mem.write(u64, buf.ptr + at + 40, memsz, .little);
    mem.write(u64, buf.ptr + at + 48, alignment, .little);
    ph.* = at + 56;
}

fn put_shdr(
    buf: []u8, at: usize, name: u32, kind: u32, flags: u64, addr: u64, off: u64, size: u64, link_to: u32, info: u32,
    alignment: u64, entsize: u64
) void {
    mem.write(u32, buf.ptr + at, name, .little);
    mem.write(u32, buf.ptr + at + 4, kind, .little);
    mem.write(u64, buf.ptr + at + 8, flags, .little);
    mem.write(u64, buf.ptr + at + 16, addr, .little);
    mem.write(u64, buf.ptr + at + 24, off, .little);
    mem.write(u64, buf.ptr + at + 32, size, .little);
    mem.write(u32, buf.ptr + at + 40, link_to, .little);
    mem.write(u32, buf.ptr + at + 44, info, .little);
    mem.write(u64, buf.ptr + at + 48, alignment, .little);
    mem.write(u64, buf.ptr + at + 56, entsize, .little);
}

// 写墓碑：调试信息指向丢掉的节时，地址写 0
fn write_tomb(buf: []u8, loc: usize, t: u32) void {
    switch (t) {
        1, 17, 24 => mem.write(u64, buf.ptr + loc, 0, .little),
        else => mem.write(u32, buf.ptr + loc, 0, .little),
    }
}

// 链：objs 是目标文件的路径，写出 out；why 是给人看的说明（从 a 分配）
pub fn link(a: mem.Allocator, objs: []const []const u8, out: []const u8, opts: Options, why: *[]const u8) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var l = Linker{
        .arena = &arena,
        .a,
        .why,
        .objs = arena.list(Obj),
        .outs = arena.list(Out),
        .out_by_name = arena.map([]const u8, u32),
        .globals = arena.map([]const u8, Def),
        .got = arena.map([]const u8, u32),
        .got_keys = arena.list(SymRef)
    };
    // BASALT_LINK_VERBOSE：打出各步用了多久
    const verbose = (process.env_var(al, "BASALT_LINK_VERBOSE") catch null) != null;
    var t = time.Instant.now();
    const step: Fn([]const u8) void = |name| => {
        if (!verbose) return;
        const now = time.Instant.now();
        io.eprintln($"link: {name} {(now.ns - t.ns) / 1000} us");
        t = now;
    };
    for path in objs {
        const data = io.read_file(io.blocking(), al, path)
            catch return l.fail(fmt.alloc_print(al, $"can't read {path}"));
        try l.read(path, data);
    }
    if (opts.libs.len != 0) {
        const datas = mem.alloc(al, []const u8, opts.libs.len);
        for path, i in opts.libs, [0..) {
            datas[i] = io.read_file(io.blocking(), al, path)
                catch return l.fail(fmt.alloc_print(al, $"can't read {path}"));
        }
        l.dyn = try dynamic.start(&l, opts.libs, datas, opts.interp, opts.libc_start);
    }
    if (opts.archives.len != 0) try l.pull_archives(opts.archives);
    step("read");
    try l.resolve_globals();
    if (l.dyn) |d| try dynamic.resolve(&l, d);
    try l.collect();
    l.collect_got();
    if (l.dyn) |d| dynamic.size(&l, d);
    step("resolve");
    const buf = try l.write(opts);
    step("layout, relocate");
    io.write_executable(io.blocking(), al, out, buf) catch return l.fail(fmt.alloc_print(al, $"can't write {out}"));
    step("write");
}

// ar 的成员头（60 个字节）里的大小（第 48～57 个字节，十进制、右边补空格）
fn ar_size(h: []const u8) ?usize {
    if (h.len < 60 or h[58] != '`' or h[59] != '\n') return null;
    var n: usize = 0;
    var digits: usize = 0;
    for c in h[48..58] {
        if (c == ' ') break;
        if (c < '0' or c > '9') return null;
        n = n * 10 + (c - '0');
        digits += 1;
    }
    return if (digits == 0) null else n;
}
