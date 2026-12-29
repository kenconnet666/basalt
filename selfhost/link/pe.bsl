// 自己的链接器的 Windows 部分（toolchain.md 第 3 节的 ⑥）：x86_64 Windows 上的程序——几个 COFF 目标文件（LLVM 出的、
// clang 编的 C / C++）加库（系统 DLL 的导入库、mingw 的 C 运行时这些静态库；或者 DLL 本身的导出表），链成 PE32+ 的可执行文件
// （参考 lld/COFF 的 Writer、DLL、Chunks、MinGW）。
// 做的事：读目标文件；COMDAT 按 COMDAT 符号只留第一个（ASSOCIATIVE 的跟着它的主节）；目标文件里没定义的到库里找（同 lld 的懒符号）：
// 导入库的短导入记录（archive.bsl）是哪个 DLL 的，静态库里的目标文件读进来；再到系统 DLL 的导出表里找；弱外部符号没有强定义时用它的默认，
// COMMON 没有定义的放进 .bss；生成导入表（IDT、ILT / IAT、名字表）和直接调用要的跳转（jmp [IAT]）；按 lld 的样子合并节（.text、.rdata（含 .xdata
// 和导入表）、.data、.bss、.pdata、.tls、.reloc），名字带 $ 的按名字排；做重定位；.pdata 按函数的起始地址排；ADDR64 记进 .reloc（保留 ASLR）；
// 填导入、异常、TLS、重定位、IAT 的数据目录。
// 给了 pdb 的路径时写 PDB（pdb/：每个目标文件一个模块，.debug$T 合并进 TPI / IPI，.debug$S 按重定位改好变成模块流）、
// 在 .rdata 里放调试目录和 RSDS（GUID、age、PDB 的路径：调试器、栈回溯按它找 PDB）。
// 链 mingw 的 C 运行时（Options.mingw）时补上 lld 在 MinGW 下给的：.ctors / .dtors 两头的 -1 和 0、空的运行时伪重定位表。
// 不认的（大目标文件、别的重定位、要运行时伪重定位的数据导入）报 error.unsupported，构建退回 lld；真的错（找不到符号、重复定义）是 error.link_failed。
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap, HashMap, RawList};
import std.io;
import std.io.process;
import std.core.time;
import std.core.hash;
import .archive.{read_input};
import .archive;
import .pdb;

/// 主线程的栈保留多少：8 MB，同 std.thread 的线程、Linux 的主线程（Windows 的惯例是 1 MB，编译器套十几层泛型就爆了）；
/// 只是保留地址空间，用到哪才提交到哪。lld 那条路也传它（driver/build/link.bsl）
pub const main_stack: u64 = 8 << 20;

pub const Options = struct {
    entry: []const u8 = "mainCRTStartup",
    base: u64 = 0x140000000, // 同 lld 的 x64 可执行文件
    libs: []const []const u8 = &.{}, // 库（导入库 libkernel32.a、静态库 libmingwex.a 这些）的路径，按先后找
    dlls: []const []const u8 = &.{}, // 导入库里没有的再到这些 DLL 的导出表里找（System32 的 kernel32.dll 这些），按先后、用到才读
    subsystem: u16 = 3, // 3 控制台、2 图形界面
    stack_reserve: u64 = main_stack,
    stack_commit: u64 = 0x1000,
    pdb: []const u8 = "", // 写 PDB 的路径；空的不写调试信息
    inputs: ?*Inputs = null, // 上几次读进来的目标文件（常驻时）；null 是都从头读
    mingw: bool = false, // 链 mingw 的 C 运行时（crt2.o、libmingw32.a 这些；入口是 crt2.o 的 mainCRTStartup）
};

const none: u32 = 0xffffffff;
const file_align: u64 = 0x200;
const sect_align: u64 = 0x1000;

// 节的标记（IMAGE_SCN_*）
const scn_code: u32 = 0x20;
const scn_idata: u32 = 0x40;
const scn_udata: u32 = 0x80;
const scn_lnk_info: u32 = 0x200;
const scn_lnk_remove: u32 = 0x800;
const scn_lnk_comdat: u32 = 0x1000;
const scn_nreloc_ovfl: u32 = 0x01000000;
const scn_discardable: u32 = 0x02000000;
const scn_exec: u32 = 0x20000000;
const scn_read: u32 = 0x40000000;
const scn_write: u32 = 0x80000000;
const scn_kinds: u32 = scn_code | scn_idata | scn_udata | scn_exec | scn_read | scn_write;

// 符号的存储类
const cls_external: u8 = 2;
const cls_static: u8 = 3;
const cls_weak: u8 = 105;

// COMDAT 的选择方式
const sel_nodup: u8 = 1;
const sel_assoc: u8 = 5;

const Sec = struct {
    name: []const u8,
    chars: u32,
    alignment: u64,
    data: []const u8, // 未初始化的（.bss）是空的
    size: u64,
    relocs: []const u8 = "", // 10 字节一项
    out: u32 = none, // 放进哪个输出节
    off: u64 = 0, // 在输出节里的偏移
    discarded: bool = false,
    assoc: u32 = 0, // ASSOCIATIVE 的 COMDAT：跟着第几节（从 1 数）；0 是没有
    sel: u8 = 0, // COMDAT 的选择方式（节符号的附加记录里）
    leader: u32 = none, // COMDAT 的主符号：节符号后面第一个在这一节里的符号（第几个）
};

// 符号表的一格；附加记录的格 aux 为真
// 弱外部符号的 alias 是它的默认（附加记录里的 TagIndex）
const Sym = struct {
    name: []const u8 = "",
    value: u32 = 0,
    sec: i32 = 0,
    cls: u8 = 0,
    aux: bool = false,
    alias: u32 = none
};

const Obj = struct { path: []const u8, secs: []Sec, syms: []Sym };

const Out = struct {
    name: []const u8,
    chars: u32,
    alignment: u64 = 1,
    size: u64 = 0,
    rva: u64 = 0,
    offset: u64 = 0,
    raw: u64 = 0, // 文件里占多大（按 file_align 取整；未初始化的是 0）
    inputs: ArenaList(Ref),
};

const Ref = struct { obj: u32, sec: u32, name: []const u8 }; // name：输入节的名字（按它排）
const Def = struct { obj: u32, sym: u32 };
const Common = struct { name: []const u8, size: u64 }; // COMMON 符号：各处给的大小取最大的

// 从 DLL 导入的一个函数或者数据
const Imp = struct {
    dll: u32, // 第几个 DLL
    name: []const u8,
    hint: u16,
    by_ordinal: bool,
    code: bool,
    thunk: bool = false, // 有直接调它的（不经 __imp_）：.text 里给一个 jmp [IAT]
    iat: u64 = 0, // IAT 那格的 RVA
    entry: u64 = 0, // 跳转的 RVA
    hint_name: u64 = 0, // 名字表那项的 RVA
};

const Dll = struct { name: []const u8, imps: ArenaList(u32), ilt: u64 = 0, iat: u64 = 0, name_rva: u64 = 0 };

// 目标文件里写着的：节表、符号表（名字、内容都指着 data）；认不了的给 null，why 是说明。只看内容，常驻时留着接着用（Inputs）
fn parse(al: mem.Allocator, path: []const u8, data: []const u8, why: *[]const u8) ?Obj {
    if (data.len < 20) {
        why.* = fmt.alloc_print(al, $"{path}: not a COFF object");
        return null;
    }
    const machine = mem.int_at(u16, data, 0, .little);
    const nsec = mem.int_at(u16, data, 2, .little) as usize;
    if (machine == 0 and nsec == 0xffff) {
        why.* = fmt.alloc_print(al, $"{path}: big object file");
        return null;
    }
    if (machine != 0x8664) {
        why.* = fmt.alloc_print(al, $"{path}: not an x86_64 COFF object");
        return null;
    }
    const symptr = mem.int_at(u32, data, 8, .little) as usize;
    const nsym = mem.int_at(u32, data, 12, .little) as usize;
    const opt = mem.int_at(u16, data, 16, .little) as usize;
    const strtab = symptr + nsym * 18;
    if (20 + opt + nsec * 40 > data.len or strtab > data.len) {
        why.* = fmt.alloc_print(al, $"{path}: bad headers");
        return null;
    }
    const strings = data[strtab..];
    const secs = mem.alloc(al, Sec, nsec);
    for i in [0..nsec) {
        const h = 20 + opt + i * 40;
        const chars = mem.int_at(u32, data, h + 36, .little);
        const size = mem.int_at(u32, data, h + 16, .little) as usize;
        const at = mem.int_at(u32, data, h + 20, .little) as usize;
        const relptr = mem.int_at(u32, data, h + 24, .little) as usize;
        const nrel = mem.int_at(u16, data, h + 32, .little) as usize;
        if (chars & scn_nreloc_ovfl != 0) {
            why.* = fmt.alloc_print(al, $"{path}: more than 65535 relocations in a section");
            return null;
        }
        const udata = chars & scn_udata != 0;
        if ((!udata and at + size > data.len) or relptr + nrel * 10 > data.len) {
            why.* = fmt.alloc_print(al, $"{path}: section {i + 1} is outside the file");
            return null;
        }
        const align_bits = (chars >> 20) & 0xf;
        secs[i] = .{
            .name = section_name(data[h .. h + 8], strings),
            .chars,
            .alignment = if (align_bits == 0) 1 else (1 as u64) << (align_bits - 1),
            .data = if (udata) "" else data[at .. at + size],
            .size = size as u64,
            .relocs = data[relptr .. relptr + nrel * 10],
        };
    }
    // 符号表：附加记录的格留着（重定位按下标找符号）
    const syms = mem.alloc(al, Sym, nsym);
    const defined = mem.alloc(al, bool, nsec); // 节符号见过了（后面同一节的第一个符号是 COMDAT 的主符号）
    for *d in defined { d.* = false; }
    var i: usize = 0;
    while (i < nsym) {
        const s = symptr + i * 18;
        const cls = data[s + 16];
        const naux = data[s + 17] as usize;
        syms[i] = .{
            .name = symbol_name(data[s .. s + 8], strings),
            .value = mem.int_at(u32, data, s + 8, .little),
            .sec = mem.int_at(i16, data, s + 12, .little) as i32,
            .cls
        };
        for k in [1 .. naux + 1) {
            if (i + k < nsym) syms[i + k] = .{ .aux = true };
        }
        if (cls == cls_weak and naux >= 1 and i + 1 < nsym)
            syms[i].alias = mem.int_at(u32, data, symptr + (i + 1) * 18, .little);
        // COMDAT：节的符号（这一节的第一个符号：静态、值 0、带一个附加记录）的附加记录里是选择方式和 ASSOCIATIVE 跟着的节；
        // 它后面第一个在这一节里的符号是主符号
        if (syms[i].sec > 0 and syms[i].sec as usize <= nsec) {
            const x = (syms[i].sec - 1) as usize;
            const sec = &secs[x];
            if (!defined[x]) {
                defined[x] = true;
                if (sec.chars & scn_lnk_comdat != 0 and cls == cls_static and naux >= 1 and i + 1 < nsym) {
                    const aux = symptr + (i + 1) * 18;
                    sec.sel = data[aux + 14];
                    if (sec.sel == sel_assoc) sec.assoc = mem.int_at(u16, data, aux + 12, .little) as u32;
                }
            } else if (sec.leader == none) sec.leader = i as u32;
        }
        i += 1 + naux;
    }
    return .{ .path, .secs, .syms };
}

// 各目标文件的类型记录（.debug$T）合并好的：只改函数体时它们多半一个字节不变，这时整份接着用
const Types = struct {
    a: mem.Allocator,
    key: u64, // 所有 .debug$T 的内容，按目标文件的先后
    merger: pdb.types.Merger,
    maps: RawList([]u32) = .{}, // 每个目标文件自己的下标 → 合并以后的；没有类型的是空的

    fn deinit(self: *Types) void {
        for m in self.maps.items { mem.free(self.a, m); }
        self.maps.deinit(self.a);
        self.merger.deinit();
    }
};

/// 解析好的目标文件：常驻进程里一次次链同一个程序时留着，只重读变了的（按路径认，大小或者修改时间不一样就重来）；
/// 这一次没用到的链完放掉
pub const Inputs = struct {
    a: mem.Allocator,
    files: HashMap([]const u8, *Input) = .{},
    round: u32 = 0,
    types: ?*Types = null, // 上一次合并好的类型
    settled: []const u8 = "", // 这个文件夹底下的按内容起名（目标文件的缓存）：读过就不会变，不再问文件系统（一个 0.2 ms，几百个）

    const Input = struct { arena: mem.Arena, size: u64, modified_ns: i64, hash: u64, obj: Obj, round: u32 };

    pub fn deinit(self: *Inputs) void {
        self.round += 1;
        self.sweep();
        self.files.deinit(self.a);
        self.drop_types();
    }

    fn drop(self: *Inputs, x: *Input) void {
        x.arena.deinit();
        mem.destroy(self.a, x);
    }

    fn drop_types(self: *Inputs) void {
        const t = self.types ?? return;
        t.deinit();
        mem.destroy(self.a, t);
        self.types = null;
    }

    /// path 读过、而且不会变：不用再看盘上那个在不在
    pub fn holds(self: *const Inputs, path: []const u8) bool {
        return self.settled.len != 0 and path.starts_with(self.settled) and self.files.contains(path);
    }

    // 放掉这一次没用到的
    fn sweep(self: *Inputs) void {
        var old: RawList([]const u8) = .{};
        defer old.deinit(self.a);
        var it = self.files.iter();
        while (it.next()) |e| {
            if (e.value.round != self.round) old.push(self.a, e.key);
        }
        for path in old.items {
            const x = self.files.get(path).!;
            self.files.remove(path); // 名字也在它的 arena 里：先从表里拿掉
            self.drop(x);
        }
    }

    // 读不了、认不了的给 null（why 从 al 分配；空的是读不了）
    fn get(self: *Inputs, al: mem.Allocator, path: []const u8, why: *[]const u8) ?*Input {
        if (self.holds(path)) {
            const x = self.files.get(path).!;
            x.round = self.round;
            return x;
        }
        const st = io.blocking().stat(path) catch io.Stat{ .size = 0, .is_dir = false, .modified_ns = 0 }; // 读的时候再说为什么
        if (self.files.get(path)) |x| {
            if (x.size == st.size and x.modified_ns == st.modified_ns) {
                x.round = self.round;
                return x;
            }
            self.files.remove(path);
            self.drop(x);
        }
        const x = mem.create(self.a, Input);
        x.* = .{
            .arena = mem.Arena.init(self.a),
            .size = st.size,
            .modified_ns = st.modified_ns,
            .hash = 0,
            .obj = undefined,
            .round = self.round
        };
        const xa = x.arena.allocator();
        const own = mem.dupe(xa, u8, path);
        const data = read_input(xa, own, why) ?? {
            why.* = mem.dupe(al, u8, why.*);
            self.drop(x);
            return null;
        };
        x.hash = hash.rapidhash(data, 0);
        x.obj = parse(xa, own, data, why) ?? {
            why.* = mem.dupe(al, u8, why.*);
            self.drop(x);
            return null;
        };
        self.files.put(self.a, own, x);
        return x;
    }
};

const Linker = struct {
    arena: *mem.Arena,
    a: mem.Allocator, // 说明（why）从它分配
    why: *[]const u8,
    base: u64,
    objs: ArenaList(Obj),
    outs: ArenaList(Out),
    out_by_name: ArenaMap([]const u8, u32),
    globals: ArenaMap([]const u8, Def),
    comdats: ArenaMap([]const u8, u32), // COMDAT 符号 → 第一个定义它的目标文件
    libs: ArenaList(archive.Archive),
    lib_paths: []const []const u8 = &.{},
    pulled: ArenaMap(u64, bool), // 静态库里读进来了的成员（第几个库 << 32 | 成员的位置）
    weak: ArenaMap([]const u8, Def), // 弱外部符号（同名的认第一个）
    commons: ArenaList(Common),
    common_by_name: ArenaMap([]const u8, u32),
    dll_paths: []const []const u8 = &.{},
    dlls_read: ArenaList(archive.Dll), // dll_paths 前面读过了的
    imps: ArenaList(Imp),
    imp_by_name: ArenaMap([]const u8, u32), // 导入的符号（不带 __imp_）→ 第几个
    dlls: ArenaList(Dll),
    dll_by_name: ArenaMap([]const u8, u32),
    thunks: u32 = 0,
    thunk_off: u64 = 0, // 跳转在 .text 里从哪开始
    idata_off: u64 = 0, // 导入表在 .rdata 里从哪开始
    idata_size: u64 = 0,
    reloc_rvas: ArenaList(u32), // ADDR64 改过的地方（基址重定位）
    pdb_path: []const u8 = "",
    guid: [16]u8 = #zero([16]u8),
    debug_dir_off: u64 = 0, // 调试目录和 RSDS 在 .rdata 里从哪开始（写 PDB 时）

    fn fail(self: *Linker, msg: []const u8) anyerror {
        self.why.* = mem.dupe(self.a, u8, msg);
        return error.link_failed;
    }

    fn unsupported(self: *Linker, msg: []const u8) anyerror {
        self.why.* = mem.dupe(self.a, u8, msg);
        return error.unsupported;
    }

    @arena
    fn al(self: *Linker) mem.Allocator {
        return self.arena.allocator();
    }

    // ------------------------------------------------------------ 读目标文件

    // 一个目标文件（库的成员、现成的内容）
    fn read(self: *Linker, path: []const u8, data: []const u8) !void {
        var what: []const u8 = "";
        try self.admit(parse(self.al(), path, data, &what) ?? return self.unsupported(what));
    }

    // 登记：这一次链接里才定得下来的——COMDAT 留哪一份、COMMON 多大
    fn admit(self: *Linker, o: Obj) !void {
        const al = self.al();
        const path = o.path;
        const secs = o.secs;
        const syms = o.syms;
        for s in syms {
            if (!s.aux and s.cls == cls_external and s.sec == 0 and s.value != 0)
                self.note_common(s.name, s.value as u64);
        }
        const id = self.objs.len() as u32;
        self.objs.push(.{ .path, .secs, .syms });
        // COMDAT 的主节：节里第一个不是节符号的符号是它的名字；同名的只留第一个
        for *sec in secs {
            if (sec.chars & scn_lnk_comdat == 0 or sec.assoc != 0) continue;
            const key = comdat_symbol(syms, sec.*) ?? continue;
            if (self.comdats.get(key)) |first| {
                if (sec.sel == sel_nodup)
                    return self.fail(fmt.alloc_print(
                        al, $"duplicate COMDAT {key} in {self.objs.items()[first].path} and {path}"
                    ));
                sec.discarded = true;
            } else self.comdats.put(key, id);
        }
        // 没有主符号的 COMDAT（mingw 的 .pdata$foo、.xdata$foo）：跟着这个目标文件里主符号是 foo 的那节；
        // 找不到的丢掉（同 lld 的 maybeAssociateSEHForMingw、“comdat section without leader and unassociated”）
        var by_leader: ?ArenaMap([]const u8, u32) = null; // 主符号 → 第几节（从 1 数）：有没主符号的才建
        for *sec in secs {
            if (sec.chars & scn_lnk_comdat == 0 or sec.assoc != 0 or sec.leader != none) continue;
            if (by_leader == null) {
                var m = self.arena.map([]const u8, u32);
                for other, oi in secs, [0..) {
                    if (other.chars & scn_lnk_comdat != 0 and other.assoc == 0) {
                        if (comdat_symbol(syms, other)) |name| m.put(name, (oi + 1) as u32);
                    }
                }
                by_leader = m;
            }
            var parent: u32 = 0;
            for prefix in ([_][]const u8{ ".pdata$", ".xdata$", ".eh_frame$" }) {
                if (sec.name.starts_with(prefix)) parent = by_leader.!.get(sec.name[prefix.len..]) ?? 0;
            }
            if (parent == 0) sec.discarded = true else sec.assoc = parent;
        }
        // 跟着丢掉的主节的（.pdata、.xdata 这些）一起丢
        for *sec in secs {
            if (sec.assoc != 0 and sec.assoc <= secs.len and secs[sec.assoc - 1].discarded) sec.discarded = true;
        }
    }

    // ------------------------------------------------------------ 符号

    fn note_common(self: *Linker, name: []const u8, size: u64) void {
        if (self.common_by_name.get(name)) |k| {
            const c = &self.commons.items()[k];
            c.size = #max(c.size, size);
            return;
        }
        self.common_by_name.put(name, self.commons.len() as u32);
        self.commons.push(.{ .name, .size });
    }

    // 第 from 个起的目标文件的全局定义记进 globals、弱外部符号记进 weak
    fn resolve_globals(self: *Linker, from: usize) !void {
        const objs = self.objs.items();
        for oi in [from..objs.len) {
            const o = objs[oi];
            for s, si in o.syms, [0..) {
                if (s.aux) continue;
                if (s.cls == cls_weak) {
                    if (!self.weak.contains(s.name)) self.weak.put(s.name, .{ .obj = oi as u32, .sym = si as u32 });
                    continue;
                }
                if (s.cls != cls_external or s.sec == 0) continue;
                if (s.sec > 0 and o.secs[(s.sec - 1) as usize].discarded) continue;
                if (self.globals.get(s.name)) |old| {
                    // 同一个 COMDAT 的另一份（丢掉的那份上面已经跳过）不算重复
                    return self.fail(fmt.alloc_print(
                        self.al(), $"duplicate symbol {s.name} in {self.objs.items()[old.obj].path} and {o.path}"
                    ));
                }
                self.globals.put(s.name, .{ .obj = oi as u32, .sym = si as u32 });
            }
        }
    }

    // 目标文件里没定义的到库里找（同 lld 的懒符号）：读进来的目标文件没定义的接着找（next 往后走到头）。
    // 弱外部符号不去库里找（同 lld）；最后没有定义的 COMMON 放进 .bss
    fn resolve(self: *Linker) !void {
        try self.resolve_globals(0);
        var next: usize = 0;
        while (next < self.objs.len()) : (next += 1) {
            const o = self.objs.items()[next];
            for s in o.syms {
                if (s.aux or s.cls != cls_external or s.sec != 0 or s.value != 0) continue; // value 不是 0 的是 COMMON
                try self.need(s.name, o.path);
            }
        }
        try self.add_commons();
    }

    fn need(self: *Linker, name: []const u8, from: []const u8) !void {
        if (self.globals.contains(name)
                or self.weak.contains(name)
                or self.common_by_name.contains(name)
                or name == "__ImageBase")
            return;
        const direct = !name.starts_with("__imp_");
        const base = if (direct) name else name["__imp_".len..];
        const ix = self.imp_by_name.get(base) ?? (try self.from_libs(name, base, from)) ?? return;
        const imp = &self.imps.items()[ix];
        if (direct and !imp.thunk) {
            // 直接引用 DLL 的数据要运行时的伪重定位（lld 的 MinGW 自动导入），不做
            if (!imp.code)
                return self.unsupported(fmt.alloc_print(
                    self.al(),
                    $"{from}: {base} is data in {self.dlls.items()[imp.dll].name} (needs a runtime pseudo relocation)"
                ));
            imp.thunk = true;
            self.thunks += 1;
        }
    }

    // 库里按先后找 name：短导入记录是 DLL 的（返回第几个导入）；静态库里定义它的目标文件读进来（null：定义进了 globals / weak）。
    // 导入库的符号表里可能只有另一种名字（foo / __imp_foo）；库里都没有的到 DLL 的导出表里找
    fn from_libs(self: *Linker, name: []const u8, base: []const u8, from: []const u8) !?u32 {
        const al = self.al();
        const other = if (name.len == base.len) fmt.alloc_print(al, $"__imp_{base}") else base;
        for lib, li in self.libs.items(), [0..) {
            // 直接引用的 foo 也认定义 __imp_foo 的成员：llvm-dlltool 给别名（__set_app_type = _set_app_type）出的目标文件里
            // foo 是弱外部符号，归档的符号表只列 __imp_foo（同 lld 的 MinGW 按 __imp_ 找）
            const at = lib.offset(name) ?? lib.offset(other) ?? continue;
            const m = lib.body_at(at) ?? continue;
            if (archive.short_import(m)) |si| return self.add_import(base, si);
            if (name.len != base.len and lib.offset(name) == null) continue; // __imp_foo 不读只定义 foo 的目标文件
            const key = (li as u64) << 32 | at as u64;
            if (self.pulled.contains(key)) continue; // 读过了还是没定义它（符号表说有）：接着找
            self.pulled.put(key, true);
            const first = self.objs.len();
            try self.read(fmt.alloc_print(al, $"{self.lib_paths[li]}@{at}"), m);
            try self.resolve_globals(first);
            return null;
        }
        return try self.find_import(base, from);
    }

    // COMMON（C 的没初始化的全局变量）：没有别的定义的放进 .bss，大小取各处最大的、按大小对齐（最多 32，同 lld 的 CommonChunk）
    fn add_commons(self: *Linker) !void {
        var n: usize = 0;
        for c in self.commons.items() {
            if (!self.globals.contains(c.name)) n += 1;
        }
        if (n == 0) return;
        const al = self.al();
        const secs = mem.alloc(al, Sec, n);
        const syms = mem.alloc(al, Sym, n);
        var k: usize = 0;
        for c in self.commons.items() {
            if (self.globals.contains(c.name)) continue;
            var alignment: u64 = 1;
            while (alignment < c.size and alignment < 32) alignment *= 2;
            secs[k] = .{
                .name = ".bss",
                .chars = scn_udata | scn_read | scn_write,
                .alignment,
                .data = "",
                .size = c.size
            };
            syms[k] = .{ .name = c.name, .sec = (k + 1) as i32, .cls = cls_external };
            k += 1;
        }
        const first = self.objs.len();
        self.objs.push(.{ .path = "<common>", .secs, .syms });
        try self.resolve_globals(first);
    }

    // 同 lld 在 MinGW 下给的：.ctors / .dtors 开头的 -1、结尾的 0（__CTOR_LIST__、__DTOR_LIST__ 指着开头，crt 的 __do_global_ctors
    // 从它往后调；输入节按名字排，开头这节和别的 .ctors 同名、排在最前（第一个目标文件），结尾的 .ctors.~ 排在 .ctors.<优先级> 后面）；
    // 运行时的伪重定位表自己不出：开头、结尾是 .rdata 末尾的同一处（空表）
    fn add_mingw(self: *Linker) void {
        const al = self.al();
        const ones = mem.alloc(al, u8, 8);
        mem.set(ones, 0xff);
        const zeros = mem.alloc(al, u8, 8);
        mem.set(zeros, 0);
        const rw = scn_idata | scn_read | scn_write;
        const secs = mem.alloc(al, Sec, 5);
        secs[0] = .{ .name = ".ctors", .chars = rw, .alignment = 8, .data = ones, .size = 8 };
        secs[1] = .{ .name = ".ctors.~", .chars = rw, .alignment = 8, .data = zeros, .size = 8 };
        secs[2] = .{ .name = ".dtors", .chars = rw, .alignment = 8, .data = ones, .size = 8 };
        secs[3] = .{ .name = ".dtors.~", .chars = rw, .alignment = 8, .data = zeros, .size = 8 };
        secs[4] = .{ .name = ".rdata$~", .chars = scn_idata | scn_read, .alignment = 4, .data = "", .size = 0 };
        const syms = mem.alloc(al, Sym, 4);
        syms[0] = .{ .name = "__CTOR_LIST__", .sec = 1, .cls = cls_external };
        syms[1] = .{ .name = "__DTOR_LIST__", .sec = 3, .cls = cls_external };
        syms[2] = .{ .name = "__RUNTIME_PSEUDO_RELOC_LIST__", .sec = 5, .cls = cls_external };
        syms[3] = .{ .name = "__RUNTIME_PSEUDO_RELOC_LIST_END__", .sec = 5, .cls = cls_external };
        self.objs.push(.{ .path = "<mingw>", .secs, .syms });
    }

    // DLL 的导出表里找（库里没有的）
    fn find_import(self: *Linker, name: []const u8, from: []const u8) !u32 {
        const al = self.al();
        var k: usize = 0;
        while (k < self.dll_paths.len) : (k += 1) {
            if (k == self.dlls_read.len()) { // 用到才读：多数程序只要前面几个
                const path = self.dll_paths[k];
                var trouble: []const u8 = "";
                const data = read_input(al, path, &trouble) ?? return self.unsupported(trouble);
                self.dlls_read.push(archive.Dll.parse(self.arena, io.path.file_name(path).to_lower_ascii(al), data)
                    ?? return self.unsupported(fmt.alloc_print(al, $"{path}: no export table")));
            }
            if (self.dlls_read.items()[k].find(name)) |si| return self.add_import(name, si);
        }
        return self.fail(fmt.alloc_print(al, $"undefined symbol {name} (referenced from {from})"));
    }

    fn add_import(self: *Linker, name: []const u8, si: archive.ShortImport) u32 {
        const dll = self.dll_index(si.dll);
        const ix = self.imps.len() as u32;
        self.imps.push(.{ .dll, .name = si.name, .hint = si.hint, .by_ordinal = si.by_ordinal, .code = si.code });
        self.dlls.items()[dll].imps.push(ix);
        self.imp_by_name.put(name, ix);
        return ix;
    }

    fn dll_index(self: *Linker, name: []const u8) u32 {
        if (self.dll_by_name.get(name)) |d| return d;
        const d = self.dlls.len() as u32;
        self.dlls.push(.{ .name, .imps = self.arena.list(u32) });
        self.dll_by_name.put(name, d);
        return d;
    }

    // 符号的地址（VA）；没定义的、在丢掉的节里的是 null
    fn va_of(self: *Linker, o: u32, si: u32) ?u64 {
        const obj = self.objs.items()[o];
        const s = obj.syms[si];
        if (by_name(obj, s)) return self.global_va(s.name);
        return self.local_va(o, s);
    }

    // 名字落到的定义：强定义；没有时弱外部符号的默认
    fn named(self: *Linker, name: []const u8) ?Def {
        if (self.globals.get(name)) |d| return d;
        const w = self.weak.get(name) ?? return null;
        const obj = self.objs.items()[w.obj];
        const alias = obj.syms[w.sym].alias;
        if (alias == none or alias as usize >= obj.syms.len or alias == w.sym) return null;
        const t = obj.syms[alias];
        if (!by_name(obj, t)) return .{ .obj = w.obj, .sym = alias };
        return if (t.name == name) null else self.named(t.name);
    }

    fn local_va(self: *Linker, o: u32, s: Sym) ?u64 {
        if (s.sec == -1) return s.value as u64; // 绝对的
        if (s.sec <= 0) return null;
        const sec = self.objs.items()[o].secs[(s.sec - 1) as usize];
        if (sec.discarded or sec.out == none) return null;
        return self.base + self.outs.items()[sec.out].rva + sec.off + s.value as u64;
    }

    fn global_va(self: *Linker, name: []const u8) ?u64 {
        if (self.globals.get(name)) |d| return self.local_va(d.obj, self.objs.items()[d.obj].syms[d.sym]);
        if (self.weak.get(name)) |w| { // 弱外部符号的默认：可能又是按名字找的（导入的函数这些）
            const obj = self.objs.items()[w.obj];
            const alias = obj.syms[w.sym].alias;
            if (alias == none or alias as usize >= obj.syms.len or alias == w.sym or obj.syms[alias].name == name)
                return null;
            return self.va_of(w.obj, alias);
        }
        if (name == "__ImageBase") return self.base;
        if (name.starts_with("__imp_")) {
            const ix = self.imp_by_name.get(name["__imp_".len..]) ?? return null;
            return self.base + self.imps.items()[ix].iat;
        }
        const ix = self.imp_by_name.get(name) ?? return null;
        return self.base + self.imps.items()[ix].entry;
    }

    // ------------------------------------------------------------ 输出节

    fn out_of(self: *Linker, name: []const u8, chars: u32) u32 {
        if (self.out_by_name.get(name)) |i| return i;
        const i = self.outs.len() as u32;
        self.outs.push(.{ .name, .chars, .inputs = self.arena.list(Ref) });
        self.out_by_name.put(name, i);
        return i;
    }

    // 输入节放进哪个输出节；不要的（调试信息、链接器的指令、.llvm_addrsig 这些）是 null
    fn place(self: *Linker, path: []const u8, s: Sec) !?[]const u8 {
        if (s.chars & (scn_lnk_info | scn_lnk_remove) != 0) return null;
        // mingw 的构造、析构函数表（.ctors.<优先级> 按名字排）；C++ 的异常表（LSDA）放进只读数据
        if (s.name == ".ctors" or s.name.starts_with(".ctors.")) return ".ctors";
        if (s.name == ".dtors" or s.name.starts_with(".dtors.")) return ".dtors";
        if (s.name.starts_with(".gcc_except_table")) return ".rdata";
        const dollar = s.name.index_of("$") ?? s.name.len;
        const group = s.name[0..dollar];
        if (group == ".idata")
            return self.unsupported(fmt.alloc_print(
                self.al(), $"{path}: import section {s.name} (long-form import library)"
            ));
        if (group == ".debug" or s.name.starts_with(".debug_")) return null; // PDB 还没做：调试信息先丢掉
        if (group == ".text") return ".text";
        if (group == ".rdata" or group == ".xdata" or group == ".CRT" or group == ".rodata") return ".rdata";
        if (group == ".data") return ".data";
        if (group == ".bss") return ".bss";
        if (group == ".pdata") return ".pdata";
        if (group == ".tls") return ".tls";
        // 别的（@section 写的名字）：映像里的节名最长 8 个字节
        if (group.len > 8)
            return self.unsupported(fmt.alloc_print(
                self.al(), $"{path}: section {s.name} (image section names are at most 8 bytes)"
            ));
        return group;
    }

    fn collect(self: *Linker) !void {
        // 固定的先后（同 lld）：代码、只读、可写、未初始化、展开表、线程局部；.reloc 最后另加
        _ = self.out_of(".text", scn_code | scn_exec | scn_read);
        _ = self.out_of(".rdata", scn_idata | scn_read);
        _ = self.out_of(".data", scn_idata | scn_read | scn_write);
        _ = self.out_of(".bss", scn_udata | scn_read | scn_write);
        _ = self.out_of(".pdata", scn_idata | scn_read);
        _ = self.out_of(".tls", scn_idata | scn_read | scn_write);
        for o, oi in self.objs.items(), [0..) {
            for s, si in o.secs, [0..) {
                if (s.discarded) continue;
                const name = (try self.place(o.path, s)) ?? continue;
                const oid = self.out_of(name, s.chars & scn_kinds);
                self.outs.items()[oid].inputs.push(.{ .obj = oi as u32, .sec = si as u32, .name = s.name });
            }
        }
        // 名字带 $ 的按名字排（.tls 在 .tls$ 前面、.tls$ZZZ 在最后；同名的照读进来的先后）
        for *out in self.outs.items() {
            out.inputs.items().sort_stable(self.al(), |x, y| => mem.less(x.name, y.name));
            for r in out.inputs.items() {
                const s = &self.objs.items()[r.obj].secs[r.sec];
                out.alignment = #max(out.alignment, s.alignment);
                out.size = mem.align_to(u64, out.size, s.alignment);
                s.out = self.out_by_name.get(out.name).!;
                s.off = out.size;
                out.size += s.size;
            }
        }
        // 导入函数的跳转接在 .text 后面，导入表接在 .rdata 后面
        const text = &self.outs.items()[self.out_by_name.get(".text").!];
        self.thunk_off = mem.align_to(u64, text.size, 8);
        text.size = self.thunk_off + 8 * (self.thunks as u64);
        const rdata = &self.outs.items()[self.out_by_name.get(".rdata").!];
        self.idata_off = mem.align_to(u64, rdata.size, 8);
        self.idata_size = self.idata_bytes();
        rdata.size = self.idata_off + self.idata_size;
        if (self.pdb_path.len != 0) { // 调试目录（28 字节）和 RSDS（签名、GUID、age、路径）
            self.debug_dir_off = mem.align_to(u64, rdata.size, 4);
            rdata.size = self.debug_dir_off + 28 + 24 + self.pdb_path.len as u64 + 1;
        }
        rdata.alignment = #max(rdata.alignment, 8);
    }

    // 导入表多大：IDT（每个 DLL 一项加结尾的空项）、每个 DLL 的 ILT 和 IAT（每个函数一格加结尾的 0）、名字表、DLL 的名字
    fn idata_bytes(self: *Linker) u64 {
        if (self.dlls.len() == 0) return 0;
        var n: u64 = 20 * (self.dlls.len() as u64 + 1);
        for d in self.dlls.items() { n += 2 * 8 * (d.imps.len() as u64 + 1); }
        for imp in self.imps.items() {
            if (!imp.by_ordinal) n += mem.align_to(u64, 2 + imp.name.len as u64 + 1, 2);
        }
        for d in self.dlls.items() { n += d.name.len as u64 + 1; }
        return n;
    }

    // ------------------------------------------------------------ 排地址

    fn headers_size(self: *Linker) u64 {
        return mem.align_to(u64, 0x40 + 4 + 20 + 240 + 40 * (self.outs.len() as u64 + 1), file_align); // + 1：.reloc
    }

    // 有内容的节排地址；空的不进映像
    fn layout(self: *Linker) void {
        var rva = mem.align_to(u64, self.headers_size(), sect_align);
        var off = self.headers_size();
        for *out in self.outs.items() {
            if (out.size == 0) continue;
            out.rva = rva;
            out.offset = off;
            out.raw = if (out.chars & scn_udata != 0) 0 else mem.align_to(u64, out.size, file_align);
            rva = mem.align_to(u64, rva + out.size, sect_align);
            off += out.raw;
        }
        // 导入表、跳转的 RVA
        const text = self.outs.items()[self.out_by_name.get(".text").!];
        const rdata = self.outs.items()[self.out_by_name.get(".rdata").!];
        var t = text.rva + self.thunk_off;
        var at = rdata.rva + self.idata_off + 20 * (self.dlls.len() as u64 + 1);
        for *d in self.dlls.items() {
            d.ilt = at;
            at += 8 * (d.imps.len() as u64 + 1);
        }
        for *d in self.dlls.items() {
            d.iat = at;
            for ix, k in d.imps.items(), [0..) {
                const imp = &self.imps.items()[ix];
                imp.iat = at + 8 * (k as u64);
                if (imp.thunk) {
                    imp.entry = t;
                    t += 8;
                }
            }
            at += 8 * (d.imps.len() as u64 + 1);
        }
        for *imp in self.imps.items() {
            if (imp.by_ordinal) continue;
            imp.hint_name = at;
            at += mem.align_to(u64, 2 + imp.name.len as u64 + 1, 2);
        }
        for *d in self.dlls.items() {
            d.name_rva = at;
            at += d.name.len as u64 + 1;
        }
    }

    // ------------------------------------------------------------ 内容

    fn fill(self: *Linker, buf: []u8) void {
        for out in self.outs.items() {
            if (out.raw == 0) continue;
            const region = buf[out.offset as usize .. (out.offset + out.raw) as usize];
            if (out.chars & scn_exec != 0) mem.set(region, 0xcc); // 代码的空隙填 int3（同 lld）
            for r in out.inputs.items() {
                const s = self.objs.items()[r.obj].secs[r.sec];
                if (s.data.len != 0) mem.copy(region[s.off as usize ..], s.data);
            }
        }
        // 跳转：jmp qword ptr [rip + IAT 那格]
        const text = self.outs.items()[self.out_by_name.get(".text").!];
        for imp in self.imps.items() {
            if (!imp.thunk) continue;
            const at = (text.offset + imp.entry - text.rva) as usize;
            buf[at] = 0xff;
            buf[at + 1] = 0x25;
            mem.write(u32, buf[at + 2 ..].ptr, #trunc(u32, imp.iat -% (imp.entry + 6)), .little);
            buf[at + 6] = 0xcc;
            buf[at + 7] = 0xcc;
        }
        // 导入表
        if (self.dlls.len() == 0) return;
        const rdata = self.outs.items()[self.out_by_name.get(".rdata").!];
        const file_of: Fn(u64) usize = |rva| => (rdata.offset + rva - rdata.rva) as usize;
        var idt = rdata.rva + self.idata_off;
        for d in self.dlls.items() {
            const p = file_of(idt);
            mem.write(u32, buf[p..].ptr, #trunc(u32, d.ilt), .little);
            mem.write(u32, buf[p + 12 ..].ptr, #trunc(u32, d.name_rva), .little);
            mem.write(u32, buf[p + 16 ..].ptr, #trunc(u32, d.iat), .little);
            idt += 20;
            mem.copy(buf[file_of(d.name_rva)..], d.name);
            for ix, k in d.imps.items(), [0..) {
                const imp = self.imps.items()[ix];
                const v: u64 = if (imp.by_ordinal) (1 << 63) | imp.hint as u64 else imp.hint_name;
                mem.write(u64, buf[file_of(d.ilt + 8 * (k as u64))..].ptr, v, .little);
                mem.write(u64, buf[file_of(d.iat + 8 * (k as u64))..].ptr, v, .little); // 系统装载时换成函数的地址
                if (!imp.by_ordinal) {
                    const h = file_of(imp.hint_name);
                    mem.write(u16, buf[h..].ptr, imp.hint, .little);
                    mem.copy(buf[h + 2 ..], imp.name);
                }
            }
        }
    }

    fn relocate(self: *Linker, buf: []u8) !void {
        for o, oi in self.objs.items(), [0..) {
            for s in o.secs {
                if (s.out == none or s.relocs.len == 0) continue;
                const out = self.outs.items()[s.out];
                try self.apply(oi as u32, s, buf[(out.offset + s.off) as usize ..], out.rva + s.off, false);
            }
        }
    }

    // 一节的重定位改进 bytes（这一节的内容，从开头）；rva 是这一节放在哪（PC 相对的、基址重定位要）。
    // debug：调试信息的节（不进映像、不记基址重定位；指向丢掉的节的写 0，同 lld 的墓碑）
    fn apply(self: *Linker, oi: u32, s: Sec, bytes: []u8, rva: u64, debug: bool) !void {
        const al = self.al();
        const o = self.objs.items()[oi];
        var k: usize = 0;
        while (k + 10 <= s.relocs.len) : (k += 10) {
            const r_off = mem.int_at(u32, s.relocs, k, .little) as u64;
            const si = mem.int_at(u32, s.relocs, k + 4, .little);
            const t = mem.int_at(u16, s.relocs, k + 8, .little);
            if (t == 0) continue; // ABSOLUTE：不做什么
            if (si as usize >= o.syms.len)
                return self.unsupported(fmt.alloc_print(al, $"{o.path}: relocation against symbol {si}"));
            const loc = r_off as usize;
            const found = self.va_of(oi, si);
            if (found == null and debug) continue; // 墓碑：原来的 0 留着
            const sv = found ?? return self.fail(fmt.alloc_print(
                al,
                $"undefined symbol {o.syms[si].name} (referenced from {o.path}, section {s.name}, relocation type {t})"
            ));
            const p = self.base + rva + r_off; // 要改的地方的 VA
            const buf = bytes;
            switch (t) {
                1 => { // ADDR64：绝对地址，记进基址重定位
                    mem.write(u64, buf[loc..].ptr, mem.int_at(u64, buf, loc, .little) +% sv, .little);
                    if (!debug) self.reloc_rvas.push(#trunc(u32, p - self.base));
                },
                3 => mem.write(
                    u32, buf[loc..].ptr, mem.int_at(u32, buf, loc, .little) +% #trunc(u32, sv - self.base), .little
                ), // ADDR32NB：RVA
                4, 5, 6, 7, 8, 9 => { // REL32、REL32_1 … REL32_5：相对下一条指令（再往后 t - 4 个字节）
                    const d = #bit_cast(
                        i64, sv -% (p + 4 + (t - 4) as u64)
                    ) + mem.int_at(i32, buf, loc, .little) as i64;
                    if (d < -0x80000000 or d > 0x7fffffff)
                        return self.fail(fmt.alloc_print(
                            al, $"relocation against {o.syms[si].name} in {o.path} is out of range"
                        ));
                    mem.write(i32, buf[loc..].ptr, #trunc(i32, d), .little);
                },
                10 => { // SECTION：符号所在的输出节是第几个（从 1 数）
                    mem.write(u16, buf[loc..].ptr, self.section_index(oi, si), .little);
                },
                11 => { // SECREL：在它的输出节里的偏移（线程局部变量在 .tls 里的偏移；调试信息里的函数地址）
                    const sec_rva = self.section_rva(oi, si);
                    mem.write(
                        u32, buf[loc..].ptr,
                        mem.int_at(u32, buf, loc, .little) +% #trunc(u32, sv - self.base - sec_rva), .little
                    );
                },
                else => return self.unsupported(fmt.alloc_print(al, $"{o.path}: relocation type {t}")),
            }
        }
    }

    // 符号所在的输出节：第几个（从 1 数，只算进映像的）和 RVA
    fn out_of_sym(self: *Linker, o: u32, si: u32) ?u32 {
        var obj = self.objs.items()[o];
        var s = obj.syms[si];
        if (by_name(obj, s)) {
            const d = self.named(s.name) ?? return null;
            obj = self.objs.items()[d.obj];
            s = obj.syms[d.sym];
        }
        if (s.sec <= 0) return null;
        const out = obj.secs[(s.sec - 1) as usize].out;
        return if (out == none) null else out;
    }

    fn section_index(self: *Linker, o: u32, si: u32) u16 {
        const out = self.out_of_sym(o, si) ?? return 0;
        return self.out_number(out);
    }

    // 输出节在节表里是第几个（从 1 数，只算进映像的）
    fn out_number(self: *Linker, out: u32) u16 {
        var n: u16 = 0;
        for x, i in self.outs.items(), [0..) {
            if (x.size != 0) n += 1;
            if (i == out) return n;
        }
        return 0;
    }

    fn section_rva(self: *Linker, o: u32, si: u32) u64 {
        const out = self.out_of_sym(o, si) ?? return 0;
        return self.outs.items()[out].rva;
    }

    // .pdata 按函数的起始地址排（系统按它二分查找）
    fn sort_pdata(self: *Linker, buf: []u8) void {
        const out = self.outs.items()[self.out_by_name.get(".pdata").!];
        if (out.size == 0) return;
        const n = (out.size / 12) as usize;
        const region = buf[out.offset as usize .. out.offset as usize + n * 12];
        const Entry = struct { begin: u32, end: u32, info: u32 };
        const xs = mem.alloc(self.al(), Entry, n);
        for i in [0..n) {
            xs[i] = .{
                .begin = mem.int_at(u32, region, 12 * i, .little),
                .end = mem.int_at(u32, region, 12 * i + 4, .little),
                .info = mem.int_at(u32, region, 12 * i + 8, .little)
            };
        }
        xs.sort_by(|x, y| => x.begin < y.begin);
        for x, i in xs, [0..) {
            mem.write(u32, region[12 * i ..].ptr, x.begin, .little);
            mem.write(u32, region[12 * i + 4 ..].ptr, x.end, .little);
            mem.write(u32, region[12 * i + 8 ..].ptr, x.info, .little);
        }
    }

    // .reloc：按 4 KB 一页分块，每块一个头（页的 RVA、块多大）加每处一项（类型 10 是 DIR64，低 12 位是页内偏移），块按 4 字节对齐
    fn base_relocs(self: *Linker) []u8 {
        const rvas = self.reloc_rvas.items();
        rvas.sort();
        var out = self.arena.list(u8);
        var i: usize = 0;
        while (i < rvas.len) {
            const page = rvas[i] & ~(0xfff as u32);
            const head = out.len();
            out.append_int(u32, page, .little);
            out.append_int(u32, 0, .little);
            while (i < rvas.len and rvas[i] & ~(0xfff as u32) == page) : (i += 1) {
                out.append_int(u16, (10 << 12) | #trunc(u16, rvas[i] & 0xfff), .little);
            }
            if ((out.len() - head) % 4 != 0) out.append_int(u16, 0, .little);
            mem.write(u32, out.items()[head + 4 ..].ptr, #trunc(u32, out.len() - head), .little);
        }
        return out.items();
    }

    // ------------------------------------------------------------ 写文件

    fn write(self: *Linker, opts: Options) ![]u8 {
        const al = self.al();
        self.layout();
        // .reloc 的内容要等重定位做完才知道：先按别的节排好、做重定位，再接在最后
        var image_end: u64 = 0;
        var file_end = self.headers_size();
        for out in self.outs.items() {
            if (out.size == 0) continue;
            image_end = mem.align_to(u64, out.rva + out.size, sect_align);
            file_end = out.offset + out.raw;
        }
        const body = mem.alloc(al, u8, file_end as usize);
        mem.set(body, 0);
        self.fill(body);
        try self.relocate(body);
        self.sort_pdata(body);
        const relocs = self.base_relocs();
        const reloc = self.out_of(".reloc", scn_idata | scn_read | scn_discardable);
        const rs = &self.outs.items()[reloc];
        rs.size = relocs.len as u64;
        if (rs.size != 0) {
            rs.rva = image_end;
            rs.offset = file_end;
            rs.raw = mem.align_to(u64, rs.size, file_align);
            image_end = mem.align_to(u64, rs.rva + rs.size, sect_align);
            file_end += rs.raw;
        }
        const buf = mem.alloc(al, u8, file_end as usize);
        mem.set(buf, 0);
        mem.copy(buf, body);
        if (relocs.len != 0) mem.copy(buf[self.outs.items()[reloc].offset as usize ..], relocs);
        // DOS 头（只要 MZ 和 PE 头的位置）、PE 头
        buf[0] = 'M';
        buf[1] = 'Z';
        mem.write(u32, buf[0x3c..].ptr, 0x40, .little);
        mem.copy(buf[0x40..], "PE\x00\x00");
        const coff = 0x44;
        var nsec: u16 = 0;
        for out in self.outs.items() {
            if (out.size != 0) nsec += 1;
        }
        mem.write(u16, buf[coff..].ptr, 0x8664, .little);
        mem.write(u16, buf[coff + 2 ..].ptr, nsec, .little);
        mem.write(u16, buf[coff + 16 ..].ptr, 240, .little);
        mem.write(u16, buf[coff + 18 ..].ptr, 0x22, .little); // EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE
        const opt = coff + 20;
        var code_size: u64 = 0;
        var idata_size: u64 = 0;
        var udata_size: u64 = 0;
        var code_rva: u64 = 0;
        for out in self.outs.items() {
            if (out.size == 0) continue;
            if (out.chars & scn_code != 0) {
                code_size += out.raw;
                if (code_rva == 0) code_rva = out.rva;
            } else if (out.chars & scn_udata != 0) {
                udata_size += mem.align_to(u64, out.size, file_align);
            } else idata_size += out.raw;
        }
        const entry = self.global_va(opts.entry)
            ?? return self.fail(fmt.alloc_print(al, $"no entry point {opts.entry}"));
        mem.write(u16, buf[opt..].ptr, 0x20b, .little); // PE32+
        buf[opt + 2] = 14; // 链接器的版本（同 lld）
        mem.write(u32, buf[opt + 4 ..].ptr, #trunc(u32, code_size), .little);
        mem.write(u32, buf[opt + 8 ..].ptr, #trunc(u32, idata_size), .little);
        mem.write(u32, buf[opt + 12 ..].ptr, #trunc(u32, udata_size), .little);
        mem.write(u32, buf[opt + 16 ..].ptr, #trunc(u32, entry - self.base), .little);
        mem.write(u32, buf[opt + 20 ..].ptr, #trunc(u32, code_rva), .little);
        mem.write(u64, buf[opt + 24 ..].ptr, self.base, .little);
        mem.write(u32, buf[opt + 32 ..].ptr, #trunc(u32, sect_align), .little);
        mem.write(u32, buf[opt + 36 ..].ptr, #trunc(u32, file_align), .little);
        mem.write(u16, buf[opt + 40 ..].ptr, 6, .little); // 系统的最低版本 6.0
        mem.write(u16, buf[opt + 48 ..].ptr, 6, .little); // 子系统的版本 6.0
        mem.write(u32, buf[opt + 56 ..].ptr, #trunc(u32, image_end), .little);
        mem.write(u32, buf[opt + 60 ..].ptr, #trunc(u32, self.headers_size()), .little);
        mem.write(u16, buf[opt + 68 ..].ptr, opts.subsystem, .little);
        mem.write(u16, buf[opt + 70 ..].ptr, 0x8160, .little); // 高熵 ASLR、可重定位、NX、终端服务
        mem.write(u64, buf[opt + 72 ..].ptr, opts.stack_reserve, .little);
        mem.write(u64, buf[opt + 80 ..].ptr, opts.stack_commit, .little);
        mem.write(u64, buf[opt + 88 ..].ptr, 0x100000, .little); // 堆
        mem.write(u64, buf[opt + 96 ..].ptr, 0x1000, .little);
        mem.write(u32, buf[opt + 108 ..].ptr, 16, .little);
        // 数据目录：1 导入、3 异常（.pdata）、5 基址重定位、9 TLS、12 IAT
        const dirs = opt + 112;
        const dir: Fn(usize, u64, u64) void = |i, rva, size| => {
            mem.write(u32, buf[dirs + 8 * i ..].ptr, #trunc(u32, rva), .little);
            mem.write(u32, buf[dirs + 8 * i + 4 ..].ptr, #trunc(u32, size), .little);
        };
        if (self.dlls.len() != 0) {
            const rdata = self.outs.items()[self.out_by_name.get(".rdata").!];
            dir(1, rdata.rva + self.idata_off, 20 * (self.dlls.len() as u64 + 1));
            const first = self.dlls.items()[0].iat;
            const last = self.dlls.items()[self.dlls.len() - 1];
            dir(12, first, last.iat + 8 * (last.imps.len() as u64 + 1) - first);
        }
        const pdata = self.outs.items()[self.out_by_name.get(".pdata").!];
        if (pdata.size != 0) dir(3, pdata.rva, pdata.size);
        const r = self.outs.items()[reloc];
        if (r.size != 0) dir(5, r.rva, r.size);
        if (self.global_va("_tls_used")) |tls| dir(9, tls - self.base, 40);
        if (self.pdb_path.len != 0) {
            const rdata = self.outs.items()[self.out_by_name.get(".rdata").!];
            const at = rdata.rva + self.debug_dir_off;
            const file_at = (rdata.offset + self.debug_dir_off) as usize;
            const size: u32 = 24 + self.pdb_path.len as u32 + 1;
            mem.write(u32, buf[file_at + 12 ..].ptr, 2, .little); // IMAGE_DEBUG_TYPE_CODEVIEW
            mem.write(u32, buf[file_at + 16 ..].ptr, size, .little);
            mem.write(u32, buf[file_at + 20 ..].ptr, #trunc(u32, at + 28), .little);
            mem.write(u32, buf[file_at + 24 ..].ptr, #trunc(u32, file_at + 28), .little);
            mem.copy(buf[file_at + 28 ..], "RSDS");
            mem.copy(buf[file_at + 32 ..], &self.guid);
            mem.write(u32, buf[file_at + 48 ..].ptr, 1, .little); // age
            mem.copy(buf[file_at + 52 ..], self.pdb_path);
            dir(6, at, 28);
        }
        // 节表
        var h: usize = opt + 240;
        for out in self.outs.items() {
            if (out.size == 0) continue;
            mem.copy(buf[h..], out.name);
            mem.write(u32, buf[h + 8 ..].ptr, #trunc(u32, out.size), .little);
            mem.write(u32, buf[h + 12 ..].ptr, #trunc(u32, out.rva), .little);
            mem.write(u32, buf[h + 16 ..].ptr, #trunc(u32, out.raw), .little);
            mem.write(u32, buf[h + 20 ..].ptr, if (out.raw == 0) 0 else #trunc(u32, out.offset), .little);
            mem.write(u32, buf[h + 36 ..].ptr, out.chars, .little);
            h += 40;
        }
        return buf;
    }
};

// ---------------------------------------------------------------- PDB

// 合并各目标文件的类型；内容和上一次一样就是上一次的那份。归 inputs 管
fn merged_types(l: *Linker, inputs: *Inputs, why: *[]const u8) !*Types {
    const al = l.al();
    var key: u64 = 0;
    for o in l.objs.items() {
        for s in o.secs {
            if (!s.discarded and s.name == ".debug$T") key = hash.rapidhash(s.data, key);
        }
        key = #rotl(key, 29) *% 0x9e3779b97f4a7c15; // 哪个目标文件的也算进去
    }
    if (inputs.types) |t| {
        if (t.key == key and t.maps.items.len == l.objs.len()) return t;
        inputs.drop_types();
    }
    const a = inputs.a;
    const t = mem.create(a, Types);
    t.* = .{ .a, .key, .merger = pdb.types.Merger.init(a) };
    inputs.types = t; // 半路认不了也归它放
    for o in l.objs.items() {
        var map: []u32 = &.{};
        for s in o.secs {
            if (s.discarded or s.name != ".debug$T") continue;
            map = t.merger.merge(a, s.data, why) ?? {
                inputs.drop_types();
                return l.unsupported(fmt.alloc_print(al, $"{o.path}: .debug$T: {why.*}"));
            };
        }
        t.maps.push(a, map);
    }
    return t;
}

fn write_pdb(l: *Linker, inputs: *Inputs, step: Fn([]const u8) void, why: *[]const u8) !void {
    const al = l.al();
    const types = try merged_types(l, inputs, why);
    step("pdb: types");
    var w = pdb.Writer.init(al, &types.merger);
    defer w.deinit();
    w.guid = l.guid;
    var secs = l.arena.list(pdb.Section);
    for out in l.outs.items() {
        if (out.size == 0) continue;
        secs.push(.{
            .name = out.name,
            .vsize = #trunc(u32, out.size),
            .rva = #trunc(u32, out.rva),
            .raw_size = #trunc(u32, out.raw),
            .raw_ptr = if (out.raw == 0) 0 else #trunc(u32, out.offset),
            .chars = out.chars
        });
    }
    w.sections = secs.items();
    for o, oi in l.objs.items(), [0..) {
        const mi = w.add_module(o.path);
        for s in o.secs {
            if (s.out == none or s.size == 0) continue;
            w.add_contrib(.{
                .isect = l.out_number(s.out),
                .off = #trunc(u32, s.off),
                .size = #trunc(u32, s.size),
                .chars = s.chars,
                .module = mi
            });
        }
        const map = types.maps.items[oi];
        for s in o.secs {
            if (s.discarded or s.name != ".debug$S") continue;
            const copy = mem.dupe(al, u8, s.data);
            try l.apply(oi as u32, s, copy, 0, true);
            if (!pdb.module.add_debug_s(w.module_of(mi), al, copy, map, &w.merger.ipi, &w.names, why))
                return l.unsupported(fmt.alloc_print(al, $"{o.path}: .debug$S: {why.*}"));
        }
    }
    step("pdb: symbols");
    // 公开符号：每个外部定义（按目标文件、符号表的先后：结果稳定）
    for o, oi in l.objs.items(), [0..) {
        for sym, si in o.syms, [0..) {
            if (sym.aux or sym.cls != cls_external or sym.sec <= 0) continue;
            const d = l.globals.get(sym.name) ?? continue;
            if (d.obj != oi as u32 or d.sym != si as u32) continue;
            const sec = o.secs[(sym.sec - 1) as usize];
            if (sec.out == none) continue;
            const out = l.outs.items()[sec.out];
            w.add_public(.{
                .name = sym.name,
                .isect = l.out_number(sec.out),
                .off = #trunc(u32, sec.off + sym.value as u64),
                .function = out.chars & scn_exec != 0
            });
        }
    }
    step("pdb: publics");
    const file = w.finish(al);
    step("pdb: streams");
    io.write_file(io.blocking(), l.pdb_path, file)
        catch return l.fail(fmt.alloc_print(al, $"can't write {l.pdb_path}"));
    step("pdb: write");
}

// 按名字找的符号：外部的没定义的、定义在丢掉的 COMDAT 节里的（重复的那份，落到留下的那份）、弱外部符号（有强定义时用强定义）
fn by_name(obj: Obj, s: Sym) bool {
    if (s.cls == cls_weak) return true;
    return s.cls == cls_external and (s.sec == 0 or (s.sec > 0 and obj.secs[(s.sec - 1) as usize].discarded));
}

// 节名：8 个字节以内的直接写，长的写 "/十进制的偏移"（在名字表里）
fn section_name(raw: []const u8, strings: []const u8) []const u8 {
    if (raw[0] == '/') {
        var off: usize = 0;
        for c in raw[1..] {
            if (c < '0' or c > '9') break;
            off = off * 10 + (c - '0') as usize;
        }
        return mem.cstr_at(strings, off);
    }
    return mem.cstr_at(raw, 0);
}

// 符号名：前 4 个字节是 0 的是名字表里的偏移
fn symbol_name(raw: []const u8, strings: []const u8) []const u8 {
    if (mem.int_at(u32, raw, 0, .little) == 0) return mem.cstr_at(strings, mem.int_at(u32, raw, 4, .little) as usize);
    return mem.cstr_at(raw, 0);
}

// COMDAT 节 sec 的 COMDAT 符号：节符号后面第一个定义在这一节的、不是节符号的
// 主符号是静态的（不对外，C / C++ 的 .str 这些）：各目标文件各自留着，不按名字去重（同 lld）
fn comdat_symbol(syms: []const Sym, sec: Sec) ?[]const u8 {
    if (sec.leader == none) return null;
    const s = syms[sec.leader];
    return if (s.cls == cls_external) s.name else null;
}

// 链：objs 是目标文件的路径，写出 out；why 是给人看的说明（从 a 分配）
pub fn link(a: mem.Allocator, objs: []const []const u8, out: []const u8, opts: Options, why: *[]const u8) !void {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var l = Linker{
        .arena = &arena, .a, .why, .base = opts.base, .objs = arena.list(Obj), .outs = arena.list(Out),
        .out_by_name = arena.map([]const u8, u32),
        .globals = arena.map([]const u8, Def), .comdats = arena.map([]const u8, u32),
        .libs = arena.list(archive.Archive), .lib_paths = opts.libs, .pulled = arena.map(u64, bool),
        .weak = arena.map([]const u8, Def), .commons = arena.list(Common), .common_by_name = arena.map([]const u8, u32),
        .dll_paths = opts.dlls, .dlls_read = arena.list(archive.Dll), .imps = arena.list(Imp),
        .imp_by_name = arena.map([]const u8, u32), .dlls = arena.list(Dll), .dll_by_name = arena.map([]const u8, u32),
        .reloc_rvas = arena.list(u32),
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
    l.pdb_path = opts.pdb;
    var h1: u64 = 0x9e3779b97f4a7c15;
    var h2: u64 = 0x2545f4914f6cdd1d;
    if (opts.mingw) l.add_mingw();
    var fresh = Inputs{ .a };
    defer fresh.deinit();
    const inputs = opts.inputs ?? &fresh;
    inputs.round += 1;
    for path in objs {
        var what: []const u8 = "";
        const x = inputs.get(al, path, &what) ?? return if (what.starts_with("can't read ")) l.fail(what)
            else l.unsupported(what);
        // GUID 按输入的内容算：一样的输入一样的 GUID（可重现的构建：编译器自己编自己，第二级、第三级的字节一样）。
        // 用固定的种子（#hash 的种子每个进程随机，以前每次链出来的 GUID 都不一样）
        h1 = #rotl(h1 ^ x.hash, 29) *% 0x9e3779b97f4a7c15;
        h2 = hash.rapidhash(path, h2 ^ h1);
        try l.admit(.{ .path = x.obj.path, .secs = mem.dupe(al, Sec, x.obj.secs), .syms = x.obj.syms }); // 节表里记这一次放在哪：拷一份
    }
    inputs.sweep();
    mem.write(u64, l.guid[0..].ptr, h1, .little);
    mem.write(u64, l.guid[8..].ptr, h2, .little);
    for path in opts.libs {
        var trouble: []const u8 = "";
        const data = read_input(al, path, &trouble) ?? return l.fail(trouble);
        l.libs.push(archive.Archive.parse(&arena, data) ?? return l.unsupported(fmt.alloc_print(
            al, $"{path}: not an archive"
        )));
    }
    step("read");
    try l.resolve();
    try l.collect();
    step("resolve");
    const buf = try l.write(opts);
    step("layout, relocate");
    io.write_executable(io.blocking(), al, out, buf) catch return l.fail(fmt.alloc_print(al, $"can't write {out}"));
    step("write");
    if (opts.pdb.len != 0) {
        try write_pdb(&l, inputs, step, why);
    }
}
