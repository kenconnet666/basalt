//*
一个目标文件的调试信息变成 PDB 里这个模块的流（参考 lld 的 PDB.cpp 的 mergeSymbolRecords / handleDebugS，microsoft-pdb 的 cvinfo.h）：
- .debug$S 里一串子节：符号（0xf1）照抄进模块流，记录里引用类型的下标按这个文件的对照表（types.bsl）换掉，作用域（过程、块、
  内联点）的 parent / end 填成在模块流里的位置；行号（0xf2）、内联的行号（0xf6）照抄；文件校验和（0xf4）里的名字从这个文件的
  字符串表（0xf3）换成 “/names” 里的偏移（每项大小不变，行号表按位置引用它的照样对）；字符串表本身不要了。
- 节、段、偏移这些地址由链接器先按重定位填好（交进来的 .debug$S 是改过的拷贝）。
模块流：签名 4、符号、C13 的子节、全局引用（0 个）。
*//
import std.core.mem;
import std.core.collections.{RawList};
import .strings.{Names};
import .types.{first_index, Stream};

pub const Module = struct {
    symbols: RawList(u8) = .{}, // 开头的签名 4 也算在里面
    c13: RawList(u8) = .{},
    files: RawList([]const u8) = .{}, // 校验和表里的文件（DBI 的文件表要）
    procs: RawList(Proc) = .{}, // 过程在模块流里的位置（给全局符号的 S_PROCREF）
    data: RawList(Data) = .{}, // 全局变量的记录在模块流里的位置：全局符号里也放一份（调试器按名字找全局变量看的是那里）

    pub fn deinit(self: *Module, a: mem.Allocator) void {
        self.symbols.deinit(a);
        self.c13.deinit(a);
        self.files.deinit(a);
        self.procs.deinit(a);
        self.data.deinit(a);
    }
};

pub const Data = struct { offset: u32, len: u32, name: []const u8 };
pub const Proc = struct { offset: u32, name: []const u8, global: bool };

const s_end: u16 = 0x0006;
const s_proc_id_end: u16 = 0x114f;
const s_inlinesite_end: u16 = 0x114e;

// 加一节 .debug$S（已经按重定位改好）；map 是这个文件的类型对照表，ipi 是合并好的 IPI（过程的函数 ID 换成函数的类型要查它）。
// 坏的给 false，why 里是说明
pub fn add_debug_s(
    m: *Module, a: mem.Allocator, data: []const u8, map: []const u32, ipi: *const Stream, names: *Names,
    why: *[]const u8
) bool {
    if (data.len < 4 or mem.int_at(u32, data, 0, .little) != 4) {
        why.* = "bad .debug$S signature";
        return false;
    }
    if (m.symbols.items.len == 0) m.symbols.append_int(a, u32, 4, .little);
    // 先找这一节的字符串表（校验和表按它的偏移引用文件名）
    var strings: []const u8 = "";
    var at: usize = 4;
    while (at + 8 <= data.len) {
        const kind = mem.int_at(u32, data, at, .little);
        const len = mem.int_at(u32, data, at + 4, .little) as usize;
        if (at + 8 + len > data.len) {
            why.* = "bad .debug$S subsection";
            return false;
        }
        if (kind == 0xf3) strings = data[at + 8 .. at + 8 + len];
        at = mem.align_to(usize, at + 8 + len, 4);
    }
    at = 4;
    while (at + 8 <= data.len) {
        const kind = mem.int_at(u32, data, at, .little);
        const len = mem.int_at(u32, data, at + 4, .little) as usize;
        const body = data[at + 8 .. at + 8 + len];
        switch (kind) {
            0xf1 => if (!add_symbols(m, a, body, map, ipi, why)) return false,
            0xf2 => append_sub(&m.c13, a, kind, body),
            0xf6 => { // 内联的行号：每项开头是被内联的函数的 ID（IPI），也按对照表换
                const start = m.c13.items.len + 8;
                append_sub(&m.c13, a, kind, body);
                if (!remap_inlinees(m.c13.items[start .. start + body.len], map)) {
                    why.* = "bad inlinee lines";
                    return false;
                }
            },
            0xf4 => { // 文件校验和：名字换成 /names 里的偏移
                const start = m.c13.items.len + 8;
                append_sub(&m.c13, a, kind, body);
                var e: usize = 0;
                while (e + 6 <= body.len) {
                    const name = mem.cstr_at(strings, mem.int_at(u32, body, e, .little) as usize);
                    m.files.push(a, name);
                    mem.write(u32, m.c13.items[start + e ..].ptr, names.offset(name), .little);
                    e = mem.align_to(usize, e + 6 + body[e + 4] as usize, 4);
                }
            },
            else => {}, // 字符串表（换进 /names 了）、帧数据这些不要
        }
        at = mem.align_to(usize, at + 8 + len, 4);
    }
    return true;
}

fn append_sub(out: *RawList(u8), a: mem.Allocator, kind: u32, body: []const u8) void {
    out.append_int(a, u32, kind, .little);
    out.append_int(a, u32, body.len as u32, .little);
    out.append_slice(a, body);
    while (out.items.len % 4 != 0) out.push(a, 0);
}

// 一串符号记录：类型的下标换掉，作用域的 parent / end 填上，按 4 对齐（模块流里的符号要 4 对齐）
fn add_symbols(
    m: *Module, a: mem.Allocator, body: []const u8, map: []const u32, ipi: *const Stream, why: *[]const u8
) bool {
    var scopes: RawList(u32) = .{}; // 开着的作用域：开头的记录在模块流里的位置
    defer scopes.deinit(a);
    var at: usize = 0;
    while (at + 4 <= body.len) {
        const len = mem.int_at(u16, body, at, .little) as usize;
        if (len < 2 or at + 2 + len > body.len) {
            why.* = "bad symbol record";
            return false;
        }
        const kind = mem.int_at(u16, body, at + 2, .little);
        const here = m.symbols.items.len as u32;
        // 记录补到 4 对齐（长度跟着改）
        const padded = mem.align_to(usize, 2 + len, 4);
        m.symbols.append_int(a, u16, (padded - 2) as u16, .little);
        m.symbols.append_slice(a, body[at + 2 .. at + 2 + len]);
        while (m.symbols.items.len - here < padded) m.symbols.push(a, 0);
        const rec = m.symbols.items[here .. here + padded];
        if (!remap_symbol(rec, kind, map)) {
            why.* = "a symbol record with a type index the linker can't place";
            return false;
        }
        // 不在函数里的变量（S_LDATA32、S_GDATA32、线程局部的那两种）；函数里的静态变量不算
        if ((kind == 0x110c or kind == 0x110d or kind == 0x1112 or kind == 0x1113) and scopes.items.len == 0)
            m.data.push(a, .{
                .offset = here,
                .len = padded as u32,
                .name = mem.cstr_at(body[at .. at + 2 + len], 4 + 10)
            });
        // 同 lld：模块流里的过程不带 _ID（S_GPROC32_ID → S_GPROC32，函数 ID 换成它的类型），结束的 S_PROC_ID_END → S_END；lldb 只认这样的
        if (kind == 0x1147 or kind == 0x1146) {
            mem.write(u16, rec[2..].ptr, if (kind == 0x1147) 0x1110 else 0x110f, .little);
            mem.write(u32, rec[4 + 24 ..].ptr, func_type(ipi, mem.int_at(u32, rec, 4 + 24, .little)), .little);
        } else if (kind == s_proc_id_end) {
            mem.write(u16, rec[2..].ptr, s_end, .little);
        }
        const parent: u32 = if (scopes.items.len == 0) 0 else scopes.items[scopes.items.len - 1];
        if (opens_scope(kind)) {
            mem.write(u32, rec[4..].ptr, parent, .little); // pParent
            if (kind == 0x1110 or kind == 0x110f or kind == 0x1147 or kind == 0x1146) {
                const name_at: usize = 4 + 35;
                m.procs.push(a, .{
                    .offset = here,
                    .name = mem.cstr_at(rec, name_at),
                    .global = kind == 0x1110 or kind == 0x1147
                });
            }
            scopes.push(a, here);
        } else if (kind == s_end or kind == s_proc_id_end or kind == s_inlinesite_end) {
            const open = scopes.pop() ?? {
                why.* = "unbalanced symbol scopes";
                return false;
            };
            mem.write(u32, m.symbols.items[open + 8 ..].ptr, here, .little); // 开头那条的 pEnd
        }
        at += 2 + len;
    }
    return true;
}

// 内联的行号表：签名（0 普通、1 带额外的文件），每项：函数的 ID、文件、行号（带额外文件的再跟个数和那么多个文件）
fn remap_inlinees(body: []u8, map: []const u32) bool {
    if (body.len < 4) return false;
    const ex = mem.int_at(u32, body, 0, .little) == 1;
    var at: usize = 4;
    while (at + 12 <= body.len) {
        if (!fix(body, at, map)) return false;
        at += 12;
        if (ex) {
            if (at + 4 > body.len) return false;
            at += 4 + 4 * mem.int_at(u32, body, at, .little) as usize;
        }
    }
    return true;
}

// 函数 ID（IPI 里的 LF_FUNC_ID / LF_MFUNC_ID）的函数类型（TPI）；不是这两种的给 0（没有类型）
fn func_type(ipi: *const Stream, id: u32) u32 {
    if (id < first_index) return 0;
    const i = (id - first_index) as usize;
    if (i >= ipi.offsets.items.len) return 0;
    const at = ipi.offsets.items[i] as usize;
    const kind = mem.int_at(u16, ipi.records.items, at + 2, .little);
    if (kind != 0x1601 and kind != 0x1602) return 0;
    return mem.int_at(u32, ipi.records.items, at + 8, .little); // 范围 / 所属的类，再是类型
}

// 开作用域的：过程、块、内联点、thunk、分开的代码
fn opens_scope(kind: u16) bool {
    return switch (kind) {
        0x1110, 0x110f, 0x1147, 0x1146, 0x1103, 0x114d, 0x115d, 0x1102, 0x1132 => true,
        else => false,
    };
}

// 符号记录里引用类型（或者 IPI 的 ID）的下标；rec 从长度开始，内容从 4 开始
fn remap_symbol(rec: []u8, kind: u16, map: []const u32) bool {
    const b: usize = 4;
    return switch (kind) {
        0x113e, 0x1108, 0x110c, 0x110d, 0x1112, 0x1113, 0x1107, 0x1153, 0x1106, 0x114c => fix(rec, b, map), // S_LOCAL、S_UDT、数据、线程局部、常量、文件内静态、寄存器、构建信息
        0x1110, 0x110f, 0x1147, 0x1146 => fix(rec, b + 24, map), // 过程的类型（_ID 的是 IPI 的函数 ID）
        0x114d, 0x115d => fix(rec, b + 8, map), // 内联点：被内联的函数的 ID
        0x1111 => fix(rec, b + 4, map), // S_REGREL32
        0x1139 => fix(rec, b + 8, map), // S_CALLSITEINFO
        0x115e => fix(rec, b + 8, map), // S_HEAPALLOCSITE
        0x1168 => { // S_INLINEES：个数 + 一串函数 ID
            if (rec.len < b + 4) return false;
            const n = mem.int_at(u32, rec, b, .little) as usize;
            for i in [0..n) {
                if (!fix(rec, b + 4 + 4 * i, map)) return false;
            }
            return true;
        },
        else => true, // 别的不带类型的下标（帧、变量的位置区间、标签、编译信息、结束……）
    };
}

// ---------------------------------------------------------------- 测试

test "模块流：符号的作用域填上 parent / end、类型下标换掉，校验和表的文件名换成 /names 的偏移" {
    const a = mem.c_allocator();
    var names = Names.init(a);
    defer names.deinit();
    var m = Module{};
    defer m.deinit(a);
    var s: RawList(u8) = .{};
    defer s.deinit(a);
    s.append_int(a, u32, 4, .little);
    // 符号子节：S_GPROC32_ID（类型 0x1000）、S_LOCAL（类型 0x1001）、S_PROC_ID_END
    var syms: RawList(u8) = .{};
    defer syms.deinit(a);
    var proc: [2 + 35 + 2]u8 = undefined;
    mem.set(&proc, 0);
    mem.write(u16, proc[0..].ptr, 0x1147, .little);
    mem.write(u32, proc[2 + 24 ..].ptr, 0x1000, .little);
    proc[2 + 35] = 'f';
    syms.append_int(a, u16, proc.len as u16, .little);
    syms.append_slice(a, &proc);
    var local: [2 + 4 + 2 + 2]u8 = undefined;
    mem.set(&local, 0);
    mem.write(u16, local[0..].ptr, 0x113e, .little);
    mem.write(u32, local[2..].ptr, 0x1001, .little);
    local[8] = 'x';
    syms.append_int(a, u16, local.len as u16, .little);
    syms.append_slice(a, &local);
    syms.append_int(a, u16, 2, .little);
    syms.append_int(a, u16, s_proc_id_end, .little);
    append_sub(&s, a, 0xf1, syms.items);
    // 字符串表和校验和表：一个文件
    append_sub(&s, a, 0xf3, "\x00main.bsl\x00");
    var sums: [8]u8 = undefined;
    mem.set(&sums, 0);
    mem.write(u32, sums[0..].ptr, 1, .little); // 名字在字符串表的 1
    append_sub(&s, a, 0xf4, &sums);
    var why: []const u8 = "";
    const map = [_]u32{ 0x1234, 0x1555 };
    var ipi = Stream{};
    defer ipi.deinit(a);
    try #expect(add_debug_s(&m, a, s.items, &map, &ipi, &names, &why));
    const st = m.symbols.items;
    try #expect(mem.int_at(u32, st, 0, .little) == 4);
    try #expect(mem.int_at(u16, st, 4 + 2, .little) == 0x1110); // S_GPROC32_ID 换成 S_GPROC32
    try #expect(mem.int_at(u32, st, 4 + 4 + 24, .little) == 0); // 函数 ID 0x1234 在 IPI 里查不到：没有类型
    try #expect(m.procs.items.len == 1 and m.procs.items[0].name == "f" and m.procs.items[0].global);
    const end_at = mem.int_at(u32, st, 4 + 8, .little); // 过程的 pEnd 指向结束的那条
    try #expect(mem.int_at(u16, st, end_at as usize + 2, .little) == s_end); // S_PROC_ID_END 换成 S_END
    try #expect(m.files.items.len == 1 and m.files.items[0] == "main.bsl");
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    names.write(a, &out);
    const sums_at = m.c13.items.len - 8; // 校验和那节是 C13 的最后一节，8 字节的内容
    try #expect(mem.cstr_at(out.items, 12 + mem.int_at(u32, m.c13.items, sums_at, .little) as usize) == "main.bsl");
}
