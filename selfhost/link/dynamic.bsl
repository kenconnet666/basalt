// 动态链接（toolchain.md 第 3 节的 ⑥）：x86_64 Linux 上链 glibc 这些共享库的程序，出非 PIE 的动态可执行文件（同 lld 的 `-no-pie -z now`；
// 参考 lld/ELF 的 SyntheticSections、mold）。自己定的做法：
// - 读共享库的动态符号表（.dynsym、.gnu.version / .gnu.version_d、DT_SONAME）；目标文件里没定义、共享库里有的全局符号成了导入。
// - 函数经 PLT：一格 16 字节，`jmp *GOT(%rip)`，GOT 的那格由加载器按 GLOB_DAT 填（BIND_NOW，不做懒绑定，不要 PLT0）；非 PIE，
//   代码里引用导入的函数一律用它的 PLT 地址（取函数的地址也是：同 lld 的 canonical PLT）。经 GOTPCREL 的也是 GLOB_DAT 填的那格。
// - 数据经 COPY 重定位拷进 .dynbss，可执行文件导出它（共享库里的引用也落到这份）。
// - 不要 glibc 的开发包（crt1.o、libc.so 那个链接脚本、libc_nonshared.a）：入口 _start 自己合成（同 glibc 的 sysdeps/x86_64/start.S：
//   调 __libc_start_main(main, argc, argv, 0, 0, rtld_fini, stack_end)），干净的机器上只有运行时的 libc.so.6 也链得了。
// - 导入按共享库的默认版本（.gnu.version_r，同 lld），加载器按版本找（memcpy 这些有好几个版本）。
// 生成：.interp、.dynsym / .dynstr、.hash（SysV）、.gnu.version / .gnu.version_r、.rela.dyn、.plt、.dynamic、.dynbss；
// 程序头加 PT_INTERP、PT_DYNAMIC。线程局部的导入、文本里的绝对地址重定位这些报 error.unsupported（构建退回 lld）。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap};

// 共享库导出的一个符号（默认版本的那个）
const Export = struct { kind: u8, size: u64, version: []const u8, value: u64 }; // version 是 "" 时没带版本；value 是在库里的地址（认别名）

const Dso = struct { path: []const u8, soname: []const u8, exports: ArenaMap([]const u8, Export) };

// 一个导入
const Import = struct {
    name: []const u8,
    dso: u32,
    kind: u8,
    size: u64,
    version: []const u8,
    plt: u32 = none, // 第几个 PLT 格
    copy: bool = false, // 经 COPY 重定位拷进 .dynbss
    copy_off: u64 = 0, // 在 .dynbss 里的偏移
    alias_of: u32 = none, // 拷过来的数据在库里的别名（同一个地址的另一个名字）：和 alias_of 那个共用一份，不另发 COPY
    dynsym: u32 = 0, // 在 .dynsym 里的下标
};

pub const Dyn = struct {
    interp: []const u8,
    dsos: ArenaList(Dso),
    imports: ArenaList(Import),
    by_name: ArenaMap([]const u8, u32),
    plts: u32 = 0,
    // size 算好的
    dynstr: ArenaList(u8),
    needed: ArenaList(u32), // DT_NEEDED：各共享库的 soname 在 .dynstr 里的偏移
    versions: ArenaList(Version), // .gnu.version_r 里的版本（按共享库分组）
    glob_dat: u32 = 0, // GOT 里要 GLOB_DAT 的格数
    dynamic_count: u32 = 0,
};

const Version = struct { dso: u32, name: []const u8, index: u16 };

const stt_object: u8 = 1;
const stt_func: u8 = 2;
const stt_tls: u8 = 6;
const stt_gnu_ifunc: u8 = 10;
const sht_dynsym: u32 = 11;
const sht_dynamic: u32 = 6;
const sht_hash: u32 = 5;
const sht_gnu_verdef: u32 = 0x6ffffffd;
const sht_gnu_verneed: u32 = 0x6ffffffe;
const sht_gnu_versym: u32 = 0x6fffffff;

// ------------------------------------------------------------ 读共享库

// 读进来的共享库、合成的 _start（libc_start：入口交给 __libc_start_main）
pub fn start(
    l: *Linker, libs: []const []const u8, datas: []const []const u8, interp: []const u8, libc_start: bool
) !*Dyn {
    const al = l.arena.allocator();
    const d = mem.create(al, Dyn);
    d.* = .{
        .interp,
        .dsos = l.arena.list(Dso),
        .imports = l.arena.list(Import),
        .by_name = l.arena.map([]const u8, u32),
        .dynstr = l.arena.list(u8),
        .needed = l.arena.list(u32),
        .versions = l.arena.list(Version)
    };
    for path, i in libs, [0..) { d.dsos.push(try read_dso(l, al, path, datas[i])); }
    if (libc_start) l.objs.push(start_obj(al));
    return d;
}

fn read_dso(l: *Linker, al: mem.Allocator, path: []const u8, data: []const u8) !Dso {
    if (data.len < 64
            or data[0] != 0x7f
            or data[1] != 'E'
            or data[2] != 'L'
            or data[3] != 'F'
            or data[4] != 2
            or data[5] != 1)
        return l.unsupported(fmt.alloc_print(al, $"{path}: not a 64-bit ELF file"));
    if (mem.read(u16, data.ptr + 16, .little) != 3 or mem.read(u16, data.ptr + 18, .little) != 62)
        return l.unsupported(fmt.alloc_print(al, $"{path}: not an x86_64 shared object"));
    const shoff = mem.read(u64, data.ptr + 0x28, .little) as usize;
    const shnum = mem.read(u16, data.ptr + 0x3c, .little) as usize;
    if (shnum == 0 or shoff + shnum * 64 > data.len)
        return l.unsupported(fmt.alloc_print(al, $"{path}: no section table"));
    var dynsym: ?usize = null;
    var versym: ?usize = null;
    var verdef: ?usize = null;
    var dynamic: ?usize = null;
    for i in [0..shnum) {
        switch (mem.read(u32, data.ptr + shoff + i * 64 + 4, .little)) {
            sht_dynsym => dynsym = i,
            sht_gnu_versym => versym = i,
            sht_gnu_verdef => verdef = i,
            sht_dynamic => dynamic = i,
            else => {},
        }
    }
    const ds = dynsym ?? return l.unsupported(fmt.alloc_print(al, $"{path}: no .dynsym"));
    const sec: Fn(usize) []const u8 = |i| => body(data, shoff, i);
    const strs = sec(mem.read(u32, data.ptr + shoff + ds * 64 + 40, .little) as usize);
    // 版本的名字：.gnu.version_d 里第 ndx 个的第一个名字（1 是库本身，不算版本）
    var vnames = l.arena.map(u16, []const u8);
    if (verdef) |vd| {
        const v = sec(vd);
        var at: usize = 0;
        while (at + 20 <= v.len) {
            const flags = mem.read(u16, v.ptr + at + 2, .little);
            const ndx = mem.read(u16, v.ptr + at + 4, .little);
            const aux = mem.read(u32, v.ptr + at + 12, .little) as usize;
            if (flags & 1 == 0 and at + aux + 8 <= v.len)
                vnames.put(ndx, mem.cstr_at(strs, mem.read(u32, v.ptr + at + aux, .little) as usize));
            const next = mem.read(u32, v.ptr + at + 16, .little) as usize;
            if (next == 0) break;
            at += next;
        }
    }
    var soname = io_base(path);
    if (dynamic) |dy| {
        const v = sec(dy);
        var at: usize = 0;
        while (at + 16 <= v.len) : (at += 16) {
            const tag = mem.read(i64, v.ptr + at, .little);
            if (tag == 0) break;
            if (tag == 14) soname = mem.cstr_at(strs, mem.read(u64, v.ptr + at + 8, .little) as usize); // DT_SONAME
        }
    }
    var exports = l.arena.map([]const u8, Export);
    const syms = sec(ds);
    const vs = if (versym) |x| sec(x) else "";
    const n = syms.len / 24;
    for i in [1..n) {
        const p = syms.ptr + i * 24;
        const bind = p[4] >> 4;
        const kind = p[4] & 0xf;
        if (mem.read(u16, p + 6, .little) == 0 or (bind != 1 and bind != 2)) continue; // 没定义的、本地的
        var version: []const u8 = "";
        if (vs.len >= (i + 1) * 2) {
            const v = mem.read(u16, vs.ptr + i * 2, .little);
            if (v & 0x8000 != 0) continue; // 隐藏的旧版本（memcpy@GLIBC_2.2.5 这种）：只认默认的
            if (vnames.get(v & 0x7fff)) |name| version = name;
        }
        const name = mem.cstr_at(strs, mem.read(u32, p, .little) as usize);
        if (!exports.contains(name))
            exports.put(name, .{
                .kind,
                .size = mem.read(u64, p + 16, .little),
                .version,
                .value = mem.read(u64, p + 8, .little)
            });
    }
    return .{ .path, .soname, .exports };
}

// 第 i 节的内容
fn body(data: []const u8, shoff: usize, i: usize) []const u8 {
    const h = data.ptr + shoff + i * 64;
    const off = mem.read(u64, h + 24, .little) as usize;
    const len = mem.read(u64, h + 32, .little) as usize;
    if (off + len > data.len) return "";
    return data[off .. off + len];
}

fn io_base(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0 and path[i - 1] != '/') i -= 1;
    return path[i..];
}

// 合成的入口（同 glibc 的 sysdeps/x86_64/start.S）：rdx 是加载器给的 rtld_fini；栈上是 argc、argv……；
// __libc_start_main(main, argc, argv, init = 0, fini = 0, rtld_fini, stack_end)。还给一个 __dso_handle（__cxa_atexit 认它；弱定义）
fn start_obj(al: mem.Allocator) Obj {
    const code = [_]u8{
        0x31, 0xed, // xor %ebp, %ebp
        0x49, 0x89, 0xd1, // mov %rdx, %r9
        0x5e, // pop %rsi
        0x48, 0x89, 0xe2, // mov %rsp, %rdx
        0x48, 0x83, 0xe4, 0xf0, // and $-16, %rsp
        0x50, // push %rax
        0x54, // push %rsp
        0x45, 0x31, 0xc0, // xor %r8d, %r8d
        0x31, 0xc9, // xor %ecx, %ecx
        0x48, 0x8d, 0x3d, 0, 0, 0, 0, // lea main(%rip), %rdi
        0xff, 0x15, 0, 0, 0, 0, // call *__libc_start_main@GOTPCREL(%rip)
        0xf4, // hlt
    };
    var rela = #zero([48]u8);
    const r: []u8 = &rela;
    mem.write(u64, r.ptr, 23, .little); // lea 的位移
    mem.write(u64, r.ptr + 8, (2 << 32) | 2, .little); // 符号 2（main），R_X86_64_PC32
    mem.write(i64, r.ptr + 16, -4, .little);
    mem.write(u64, r.ptr + 24, 29, .little); // call 的位移
    mem.write(u64, r.ptr + 32, (3 << 32) | 41, .little); // 符号 3（__libc_start_main），R_X86_64_GOTPCRELX
    mem.write(i64, r.ptr + 40, -4, .little);
    const handle = mem.alloc(al, u8, 8); // __dso_handle 的 8 个字节
    mem.set(handle, 0);
    const secs = mem.alloc(al, Sec, 3);
    secs[0] = .{ .name = "", .kind = 0, .flags = 0, .alignment = 1, .data = "", .size = 0 };
    secs[1] = .{
        .name = ".text",
        .kind = sht_progbits,
        .flags = shf_alloc | shf_exec,
        .alignment = 16,
        .data = mem.dupe(al, u8, &code),
        .size = code.len,
        .rela = mem.dupe(al, u8, r)
    };
    secs[2] = .{
        .name = ".data",
        .kind = sht_progbits,
        .flags = shf_alloc | shf_write,
        .alignment = 8,
        .data = handle,
        .size = 8
    };
    const syms = mem.alloc(al, Sym, 5);
    syms[0] = .{ .name = "", .value = 0, .size = 0, .shndx = 0, .bind = 0, .kind = 0 };
    syms[1] = .{ .name = "_start", .value = 0, .size = code.len, .shndx = 1, .bind = 1, .kind = stt_func };
    syms[2] = .{ .name = "main", .value = 0, .size = 0, .shndx = shn_undef, .bind = 1, .kind = 0 };
    syms[3] = .{ .name = "__libc_start_main", .value = 0, .size = 0, .shndx = shn_undef, .bind = 1, .kind = 0 };
    syms[4] = .{ .name = "__dso_handle", .value = 0, .size = 8, .shndx = 2, .bind = stb_weak, .kind = stt_object };
    return .{ .path = "<_start>", .secs, .syms };
}

// ------------------------------------------------------------ 导入

// 目标文件里没定义的全局符号到共享库里找：引用它的重定位定下走 PLT、COPY 还是只要 GOT 的格
pub fn resolve(l: *Linker, d: *Dyn) !void {
    const al = l.arena.allocator();
    for o, oi in l.objs.items(), [0..) {
        for s in o.secs {
            if (s.discarded or s.flags & shf_alloc == 0 or s.rela.len == 0) continue;
            var k: usize = 0;
            while (k + 24 <= s.rela.len) : (k += 24) {
                const info = mem.read(u64, s.rela.ptr + k + 8, .little);
                const t = #trunc(u32, info);
                const si = #trunc(u32, info >> 32);
                if (si >= o.syms.len) continue;
                const sym = o.syms[si];
                if (sym.bind == stb_local or sym.shndx != shn_undef or l.globals.contains(sym.name)) continue;
                const ii = d.by_name.get(sym.name) ?? add_import(l, d, sym.name) ?? continue;
                const imp = &d.imports.items()[ii];
                if (imp.kind == stt_tls)
                    return l.unsupported(fmt.alloc_print(
                        al, $"thread-local {sym.name} from {d.dsos.items()[imp.dso].path}"
                    ));
                switch (t) {
                    9, 41, 42 => {}, // GOTPCREL 这几种：GOT 的格（collect_got 给），GLOB_DAT 填
                    1, 2, 4, 10, 11, 24 => {
                        if (imp.kind == stt_object) {
                            imp.copy = true;
                        } else if (imp.plt == none) {
                            imp.plt = d.plts;
                            d.plts += 1;
                            if (!l.got.contains(sym.name)) { // PLT 的那一格
                                l.got.put(sym.name, l.got_keys.len() as u32);
                                l.got_keys.push(.{ .obj = oi as u32, .sym = si });
                            }
                        }
                    },
                    else => return l.unsupported(fmt.alloc_print(
                        al, $"{o.path}: relocation type {t} against {sym.name} from a shared library"
                    )),
                }
            }
        }
    }
    copy_aliases(l, d);
}

// 拷过来的数据在库里的别名（environ 和 __environ、_environ 是同一个地址）也由可执行文件导出、指着同一份（同 ld、lld）：
// 库自己经 GOT 用的是别名（glibc 启动时写 __environ），不导出的话库写的是它自己那份，可执行文件拷来的那份一直是空的
fn copy_aliases(l: *Linker, d: *Dyn) void {
    const n = d.imports.len();
    for i in [0..n) {
        const imp = d.imports.items()[i];
        if (!imp.copy or imp.alias_of != none) continue;
        const dso = d.dsos.items()[imp.dso];
        const at = (dso.exports.get(imp.name) ?? continue).value;
        // 按名字排好再加（表按哈希走，先后每个进程不一样：.dynsym 的顺序要定，第三级和第四级才一样）
        var names = l.arena.list([]const u8);
        var it = dso.exports.iter();
        while (it.next()) |e| {
            if (e.key != imp.name and e.value.kind == stt_object and e.value.value == at) names.push(e.key);
        }
        const sorted = names.items();
        sorted.sort_by(|x, y| => mem.less(x.*, y.*));
        for name in sorted {
            const e = dso.exports.get(name).!;
            if (d.by_name.get(name)) |j| { // 也用到了的别名：并进这一份
                const x = &d.imports.items()[j];
                if (x.dso == imp.dso) {
                    x.copy = true;
                    x.alias_of = i as u32;
                }
                continue;
            }
            d.by_name.put(name, d.imports.len() as u32);
            d.imports.push(.{
                .name,
                .dso = imp.dso,
                .kind = stt_object,
                .size = e.size,
                .version = e.version,
                .copy = true,
                .alias_of = i as u32
            });
        }
    }
}

fn add_import(l: *Linker, d: *Dyn, name: []const u8) ?u32 {
    for dso, di in d.dsos.items(), [0..) {
        const e = dso.exports.get(name) ?? continue;
        const i = d.imports.len() as u32;
        d.imports.push(.{
            .name,
            .dso = di as u32,
            .kind = if (e.kind == stt_gnu_ifunc) stt_func else e.kind,
            .size = e.size,
            .version = e.version
        });
        d.by_name.put(name, i);
        return i;
    }
    _ = l;
    return null;
}

// 哪个共享库导出了 name（静态库按需取成员时：共享库给了的不从静态库取）
pub fn exported(d: *const Dyn, name: []const u8) bool {
    for dso in d.dsos.items() {
        if (dso.exports.contains(name)) return true;
    }
    return false;
}

// 导入的地址（elf.Linker.addr_of 找不到定义时问它）：函数是 PLT 的那格，数据是拷进 .dynbss 的那份；只经 GOT 用的是 0（加载器填 GOT）
pub fn import_addr(l: *Linker, d: *Dyn, name: []const u8) ?u64 {
    const i = d.by_name.get(name) ?? return null;
    const imp = d.imports.items()[i];
    if (imp.plt != none) return out(l, ".plt").addr + 16 * (imp.plt as u64);
    if (imp.copy) return out(l, ".dynbss").addr + imp.copy_off;
    return 0;
}

// ------------------------------------------------------------ 输出节

fn out(l: *Linker, name: []const u8) *Out {
    return &l.outs.items()[l.out_by_name.get(name).!];
}

// 动态链接的节（collect 一开头建：.interp 排在只读段的最前面，.plt 在 .text 前，.dynamic 在 RELRO 的开头）
pub fn add_outs(l: *Linker) void {
    _ = l.out_of(".interp", sht_progbits, shf_alloc, .r);
    _ = l.out_of(".dynsym", sht_dynsym, shf_alloc, .r);
    _ = l.out_of(".dynstr", sht_strtab, shf_alloc, .r);
    _ = l.out_of(".hash", sht_hash, shf_alloc, .r);
    _ = l.out_of(".gnu.version", sht_gnu_versym, shf_alloc, .r);
    _ = l.out_of(".gnu.version_r", sht_gnu_verneed, shf_alloc, .r);
    _ = l.out_of(".rela.dyn", sht_rela, shf_alloc, .r);
    _ = l.out_of(".plt", sht_progbits, shf_alloc | shf_exec, .x);
    _ = l.out_of(".dynamic", sht_dynamic, shf_alloc | shf_write, .relro);
    _ = l.out_of(".init_array", 14, shf_alloc | shf_write, .relro); // 构造函数表（DT_INIT_ARRAY）
    _ = l.out_of(".fini_array", 15, shf_alloc | shf_write, .relro); // 析构函数表（DT_FINI_ARRAY：C++ 的静态对象）
    _ = l.out_of(".dynbss", sht_nobits, shf_alloc | shf_write, .rw);
}

// 各节的大小（collect_got 以后：GOT 的格都定了）
pub fn size(l: *Linker, d: *Dyn) void {
    const str = &d.dynstr;
    str.push(0);
    for dso in d.dsos.items() {
        d.needed.push(str.len() as u32);
        str.append_slice(dso.soname);
        str.push(0);
    }
    // .dynsym：0 号空着，导入按先后
    var dynbss: u64 = 0;
    var dynbss_align: u64 = 1;
    for *imp, i in d.imports.items(), [0..) {
        imp.dynsym = (i + 1) as u32;
        if (imp.copy and imp.alias_of == none) {
            const al = copy_align(imp.size);
            dynbss = mem.align_to(u64, dynbss, al);
            imp.copy_off = dynbss;
            dynbss += #max(imp.size, 1);
            dynbss_align = #max(dynbss_align, al);
        }
        if (imp.version.len != 0 and find_version(d, imp.dso, imp.version) == null) {
            d.versions.push(.{ .dso = imp.dso, .name = imp.version, .index = (d.versions.len() + 2) as u16 });
        }
    }
    for *imp in d.imports.items() { // 别名和本名同一个地址
        if (imp.alias_of != none) imp.copy_off = d.imports.items()[imp.alias_of].copy_off;
    }
    const nsyms = (d.imports.len() + 1) as u64;
    for g in l.got_keys.items() {
        if (is_import(l, d, g)) d.glob_dat += 1;
    }
    var copies: u64 = 0;
    for imp in d.imports.items() { if (imp.copy and imp.alias_of == none) copies += 1; }
    // DT_NEEDED……，再是 HASH、STRTAB、SYMTAB、STRSZ、SYMENT、RELA、RELASZ、RELAENT、DEBUG、FLAGS、FLAGS_1（11 项）、INIT_ARRAY、INIT_ARRAYSZ、
    // FINI_ARRAY、FINI_ARRAYSZ、VERSYM、VERNEED、VERNEEDNUM、NULL（8 项）：同 emit 写的（少算了会盖到后面的 .init_array）
    d.dynamic_count = (d.dsos.len() + 19) as u32;
    // 名字（导入、版本）要在算 .dynstr 的大小以前放好：emit 照同样的先后找
    for imp in d.imports.items() {
        str.append_slice(imp.name);
        str.push(0);
    }
    for v in d.versions.items() {
        str.append_slice(v.name);
        str.push(0);
    }
    set(out(l, ".interp"), d.interp.len + 1, 1);
    set(out(l, ".dynsym"), (24 * nsyms) as usize, 8);
    // 节表的 sh_link / sh_info / sh_entsize（readelf、调试器按它们读；加载器只看 .dynamic）
    link(out(l, ".dynsym"), ".dynstr", 1, 24);
    link(out(l, ".hash"), ".dynsym", 0, 4);
    link(out(l, ".gnu.version"), ".dynsym", 0, 2);
    link(out(l, ".gnu.version_r"), ".dynstr", verneed_count(d) as u32, 0);
    link(out(l, ".rela.dyn"), ".dynsym", 0, 24);
    link(out(l, ".dynamic"), ".dynstr", 0, 16);
    link(out(l, ".init_array"), "", 0, 8);
    link(out(l, ".fini_array"), "", 0, 8);
    set(out(l, ".dynstr"), str.len(), 1);
    set(out(l, ".hash"), (4 * (2 + 2 * nsyms)) as usize, 4);
    set(out(l, ".gnu.version"), (2 * nsyms) as usize, 2);
    set(out(l, ".gnu.version_r"), 16 * verneed_count(d) + 16 * d.versions.len(), 4);
    set(out(l, ".rela.dyn"), (24 * (d.glob_dat as u64 + copies)) as usize, 8);
    set(out(l, ".plt"), 16 * d.plts as usize, 16);
    set(out(l, ".dynamic"), 16 * d.dynamic_count as usize, 8);
    set(out(l, ".dynbss"), dynbss as usize, dynbss_align);
}

fn link(o: *Out, to: []const u8, info: u32, entsize: u64) void {
    o.link = to;
    o.info = info;
    o.entsize = entsize;
}

fn set(o: *Out, n: usize, alignment: u64) void {
    o.size = n as u64;
    o.alignment = #max(o.alignment, alignment);
}

fn copy_align(n: u64) u64 {
    return if (n >= 16) 16 else if (n >= 8) 8 else if (n >= 4) 4 else if (n >= 2) 2 else 1;
}

fn find_version(d: *Dyn, dso: u32, name: []const u8) ?u16 {
    for v in d.versions.items() { if (v.dso == dso and v.name == name) return v.index; }
    return null;
}

// .gnu.version_r 里要几项（有版本要求的共享库）
fn verneed_count(d: *Dyn) usize {
    var n: usize = 0;
    for _, di in d.dsos.items(), [0..) {
        for v in d.versions.items() {
            if (v.dso == di as u32) {
                n += 1;
                break;
            }
        }
    }
    return n;
}

fn is_import(l: *Linker, d: *Dyn, g: SymRef) bool {
    const s = l.objs.items()[g.obj].syms[g.sym];
    return s.bind != stb_local and s.shndx == shn_undef and !l.globals.contains(s.name) and d.by_name.contains(s.name);
}

// 动态链接要的程序头：PT_INTERP、PT_DYNAMIC
pub const extra_phdrs: u32 = 2;

// ------------------------------------------------------------ 写

// 各动态节的内容（relocate 以后）
pub fn emit(l: *Linker, d: *Dyn, buf: []u8) void {
    const interp = out(l, ".interp").*;
    mem.copy(buf[interp.offset as usize ..], d.interp);
    const str = out(l, ".dynstr").*;
    mem.copy(buf[str.offset as usize ..], d.dynstr.items());
    // 名字在 .dynstr 里的偏移：soname 以后按导入、版本的先后（同 size）
    var name_at = 1 as u32;
    for dso in d.dsos.items() { name_at += (dso.soname.len + 1) as u32; }
    const syms = out(l, ".dynsym").*;
    const vers = out(l, ".gnu.version").*;
    const dynbss = out(l, ".dynbss").*;
    for imp in d.imports.items() {
        const p = buf.ptr + syms.offset as usize + 24 * imp.dynsym as usize;
        mem.write(u32, p, name_at, .little);
        p[4] = (1 << 4) | (if (imp.kind == stt_object) stt_object else stt_func);
        if (imp.copy) { // 拷过来的数据：可执行文件定义它（st_shndx 只要不是 0）
            mem.write(u16, p + 6, 1, .little);
            mem.write(u64, p + 8, dynbss.addr + imp.copy_off, .little);
            mem.write(u64, p + 16, imp.size, .little);
        }
        const v: u16 = if (imp.version.len != 0) find_version(d, imp.dso, imp.version).! else 1;
        mem.write(u16, buf.ptr + vers.offset as usize + 2 * imp.dynsym as usize, v, .little);
        name_at += (imp.name.len + 1) as u32;
    }
    // .gnu.version_r：每个共享库一项，后面跟它的版本
    const vr = out(l, ".gnu.version_r").*;
    var at = vr.offset as usize;
    var vname_at = name_at;
    const groups = verneed_count(d);
    var done: usize = 0;
    for dso, di in d.dsos.items(), [0..) {
        var cnt: u16 = 0;
        for v in d.versions.items() { if (v.dso == di as u32) cnt += 1; }
        if (cnt == 0) continue;
        done += 1;
        const head = at;
        mem.write(u16, buf.ptr + head, 1, .little); // vn_version
        mem.write(u16, buf.ptr + head + 2, cnt, .little);
        mem.write(u32, buf.ptr + head + 4, d.needed.items()[di], .little); // vn_file
        mem.write(u32, buf.ptr + head + 8, 16, .little); // vn_aux
        at += 16;
        var k: u16 = 0;
        var vat = name_at;
        for v in d.versions.items() {
            const this_at = vat;
            vat += (v.name.len + 1) as u32;
            if (v.dso != di as u32) continue;
            k += 1;
            mem.write(u32, buf.ptr + at, elf_hash(v.name), .little);
            mem.write(u16, buf.ptr + at + 6, v.index, .little); // vna_other
            mem.write(u32, buf.ptr + at + 8, this_at, .little);
            mem.write(u32, buf.ptr + at + 12, if (k == cnt) 0 else 16, .little);
            at += 16;
        }
        mem.write(u32, buf.ptr + head + 12, if (done == groups) 0 else (at - head) as u32, .little); // vn_next
        _ = dso;
    }
    _ = vname_at;
    // .hash（SysV）：桶数取符号数
    const h = out(l, ".hash").*;
    const nsyms = (d.imports.len() + 1) as u32;
    const hp = buf.ptr + h.offset as usize;
    mem.write(u32, hp, nsyms, .little);
    mem.write(u32, hp + 4, nsyms, .little);
    const bucket = hp + 8;
    const chain = hp + 8 + 4 * nsyms as usize;
    for imp in d.imports.items() {
        const b = elf_hash(imp.name) % nsyms;
        mem.write(u32, chain + 4 * imp.dynsym as usize, mem.read(u32, bucket + 4 * b as usize, .little), .little);
        mem.write(u32, bucket + 4 * b as usize, imp.dynsym, .little);
    }
    // .plt：jmp *GOT(%rip)，后面补 int3
    const plt = out(l, ".plt").*;
    const got = out(l, ".got").*;
    for imp in d.imports.items() {
        if (imp.plt == none) continue;
        const p = buf.ptr + plt.offset as usize + 16 * imp.plt as usize;
        const slot = got.addr + 8 * (l.got.get(imp.name).! as u64);
        const plt_at = plt.addr + 16 * (imp.plt as u64);
        p[0] = 0xff;
        p[1] = 0x25;
        mem.write(i32, p + 2, #bit_cast(i32, #trunc(u32, slot -% (plt_at + 6))), .little);
        for i in [6..16) { p[i] = 0xcc; }
    }
    // .rela.dyn：GOT 里导入的格（GLOB_DAT）、拷过来的数据（COPY）
    const rd = out(l, ".rela.dyn").*;
    var r = rd.offset as usize;
    for g, i in l.got_keys.items(), [0..) {
        if (!is_import(l, d, g)) continue;
        const imp = d.imports.items()[d.by_name.get(l.objs.items()[g.obj].syms[g.sym].name).!];
        mem.write(u64, buf.ptr + r, got.addr + 8 * (i as u64), .little);
        mem.write(u64, buf.ptr + r + 8, ((imp.dynsym as u64) << 32) | 6, .little); // R_X86_64_GLOB_DAT
        r += 24;
    }
    for imp in d.imports.items() {
        if (!imp.copy or imp.alias_of != none) continue; // 别名不另拷
        mem.write(u64, buf.ptr + r, dynbss.addr + imp.copy_off, .little);
        mem.write(u64, buf.ptr + r + 8, ((imp.dynsym as u64) << 32) | 5, .little); // R_X86_64_COPY
        r += 24;
    }
    // .dynamic
    const dy = out(l, ".dynamic").*;
    var e = buf.ptr + dy.offset as usize;
    const put: Fn(i64, u64) void = |tag, val| => {
        mem.write(i64, e, tag, .little);
        mem.write(u64, e + 8, val, .little);
        e += 16;
    };
    for n in d.needed.items() { put(1, n); } // DT_NEEDED
    put(4, h.addr); // DT_HASH
    put(5, str.addr); // DT_STRTAB
    put(6, syms.addr); // DT_SYMTAB
    put(10, str.size); // DT_STRSZ
    put(11, 24); // DT_SYMENT
    put(7, rd.addr); // DT_RELA
    put(8, rd.size); // DT_RELASZ
    put(9, 24); // DT_RELAENT
    put(21, 0); // DT_DEBUG：调试器经它找 r_debug
    put(30, 8); // DT_FLAGS：DF_BIND_NOW
    put(0x6ffffffb, 1); // DT_FLAGS_1：DF_1_NOW
    const ia = out(l, ".init_array").*;
    if (ia.size != 0) {
        put(25, ia.addr); // DT_INIT_ARRAY
        put(27, ia.size); // DT_INIT_ARRAYSZ
    }
    const fa = out(l, ".fini_array").*;
    if (fa.size != 0) {
        put(26, fa.addr); // DT_FINI_ARRAY
        put(28, fa.size); // DT_FINI_ARRAYSZ
    }
    put(0x6ffffff0, vers.addr); // DT_VERSYM
    if (groups != 0) {
        put(0x6ffffffe, vr.addr); // DT_VERNEED
        put(0x6fffffff, groups as u64); // DT_VERNEEDNUM
    }
    put(0, 0); // DT_NULL
}

// SysV 的 ELF 散列（.hash、vna_hash）
fn elf_hash(name: []const u8) u32 {
    var h: u32 = 0;
    for c in name {
        h = (h << 4) +% c as u32;
        const g = h & 0xf0000000;
        if (g != 0) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

test "ELF 的散列：同 glibc 的 _dl_elf_hash" {
    try #expect(elf_hash("") == 0);
    try #expect(elf_hash("printf") == 0x077905a6);
    try #expect(elf_hash("GLIBC_2.2.5") == 0x09691a75);
}
