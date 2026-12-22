//*
类型记录的合并（参考 lld 的 DebugTypes.cpp、LLVM 的 TypeIndexDiscovery.cpp、microsoft-pdb 的 cvinfo.h）：每个目标文件的 .debug$T 是一串
CodeView 的类型记录，下标从 0x1000 起、只在这个文件里有效。合并时一条条照先后读：按种类分到 TPI（类型）或 IPI（函数的 ID、字符串、
构建信息这些），记录里引用别的类型的下标（小于 0x1000 的是内建的简单类型，不动）按这个文件的对照表换成合并以后的下标，
换完一样的记录只留一份。对照表给符号流用（符号里引用的类型也照它换）。
认的种类是我们的编译器和 LLVM 出的那些；别的报 unsupported，链接退回 lld。
*//
import std.core.mem;
import std.core.collections.{List, RawList, HashMap};
import std.core.hash;
import .strings.{hash_v1};

pub const first_index: u32 = 0x1000;

// 一个流（TPI 或者 IPI）：合并以后的记录（每条带 2 字节的长度和 2 字节的种类，按 4 对齐），去重的表
pub const Stream = struct {
    records: RawList(u8) = .{},
    offsets: RawList(u32) = .{}, // 第 i 条从 records 的哪里开始
    seen: HashMap([]const u8, u32) = .{}, // 记录的内容 → 下标（键另存一份）

    pub fn deinit(self: *Stream, a: mem.Allocator) void {
        var it = self.seen.iter();
        while (it.next()) |e| mem.free(a, e.key);
        self.seen.deinit(a);
        self.records.deinit(a);
        self.offsets.deinit(a);
    }

    pub fn count(self: *const Stream) u32 {
        return self.offsets.items.len as u32;
    }

    // 加一条（长度、种类、内容都在 rec 里）；一样的已经有了就给原来的下标
    fn add(self: *Stream, a: mem.Allocator, rec: []const u8) u32 {
        if (self.seen.get(rec)) |i| return i;
        const i = first_index + self.count();
        self.offsets.push(a, self.records.items.len as u32);
        self.records.append_slice(a, rec);
        self.seen.put(a, mem.dupe(a, u8, rec), i);
        return i;
    }
};

pub const Merger = struct {
    a: mem.Allocator,
    tpi: Stream = .{},
    ipi: Stream = .{},
    tpi_hashes: RawList(u8) = .{}, // 各自的哈希流：第一次写的时候算
    ipi_hashes: RawList(u8) = .{},

    pub fn init(a: mem.Allocator) Merger {
        return .{ .a };
    }

    pub fn deinit(self: *Merger) void {
        self.tpi.deinit(self.a);
        self.ipi.deinit(self.a);
        self.tpi_hashes.deinit(self.a);
        self.ipi_hashes.deinit(self.a);
    }

    // 两个流的哈希流（合并完以后才能要）
    pub fn hashes(self: *Merger, ids: bool) []const u8 {
        const out = if (ids) &self.ipi_hashes else &self.tpi_hashes;
        const from = if (ids) &self.ipi else &self.tpi;
        if (out.items.len == 0) write_hashes(from, self.a, out);
        return out.items;
    }

    // 合并一个目标文件的 .debug$T（开头 4 字节的签名是 4）；给出这个文件的对照表（第 i 条 → 合并以后的下标，从 a 分配）。
    // 不认的种类、坏的记录给 null，why 里是说明
    pub fn merge(self: *Merger, a: mem.Allocator, debug_t: []const u8, why: *[]const u8) ?[]u32 {
        if (debug_t.len < 4 or mem.int_at(u32, debug_t, 0, .little) != 4) {
            why.* = "bad .debug$T signature";
            return null;
        }
        var map = List(u32).init(a);
        var rec = List(u8).init(self.a);
        defer rec.deinit();
        var at: usize = 4;
        while (at + 4 <= debug_t.len) {
            const len = mem.int_at(u16, debug_t, at, .little) as usize;
            if (len < 2 or at + 2 + len > debug_t.len) {
                why.* = "bad type record length";
                map.deinit();
                return null;
            }
            rec.clear();
            rec.append_slice(debug_t[at .. at + 2 + len]);
            const kind = mem.int_at(u16, rec.items, 2, .little);
            if (!remap_record(rec.items, map.items)) {
                why.* = "a type record kind the linker doesn't know";
                map.deinit();
                return null;
            }
            const global = if (is_id(kind)) self.ipi.add(self.a, rec.items) else self.tpi.add(self.a, rec.items);
            map.push(global);
            at += 2 + len;
        }
        return map.to_owned_slice();
    }
};

// IPI 里的种类：函数的 ID、字符串、构建信息、子串表、结构体在哪定义的
fn is_id(kind: u16) bool {
    return kind == lf_func_id
        or kind == lf_mfunc_id
        or kind == lf_string_id
        or kind == lf_buildinfo
        or kind == lf_substr_list
        or kind == lf_udt_src_line;
}

const lf_modifier: u16 = 0x1001;
const lf_pointer: u16 = 0x1002;
const lf_procedure: u16 = 0x1008;
const lf_mfunction: u16 = 0x1009;
const lf_arglist: u16 = 0x1201;
const lf_fieldlist: u16 = 0x1203;
const lf_bitfield: u16 = 0x1205;
const lf_methodlist: u16 = 0x1206;
const lf_array: u16 = 0x1503;
const lf_class: u16 = 0x1504;
const lf_structure: u16 = 0x1505;
const lf_union: u16 = 0x1506;
const lf_enum: u16 = 0x1507;
const lf_vtshape: u16 = 0x000a;
const lf_func_id: u16 = 0x1601;
const lf_mfunc_id: u16 = 0x1602;
const lf_buildinfo: u16 = 0x1603;
const lf_substr_list: u16 = 0x1604;
const lf_string_id: u16 = 0x1605;
const lf_udt_src_line: u16 = 0x1606;

// 字段表里的成员
const lf_bclass: u16 = 0x1400;
const lf_index: u16 = 0x1404;
const lf_vfunctab: u16 = 0x1409;
const lf_enumerate: u16 = 0x1502;
const lf_member: u16 = 0x150d;
const lf_stmember: u16 = 0x150e;
const lf_method: u16 = 0x150f;
const lf_nesttype: u16 = 0x1510;
const lf_onemethod: u16 = 0x1511;

// 换一个下标（rec 里 at 处的 4 字节）：内建的不动，引用这个文件里第 i 条的换成 map[i]；引用还没读到的（不该有）当坏的（module.bsl 也用）
pub fn fix(rec: []u8, at: usize, map: []const u32) bool {
    if (at + 4 > rec.len) return false;
    const t = mem.int_at(u32, rec, at, .little);
    if (t < first_index) return true;
    const i = (t - first_index) as usize;
    if (i >= map.len) return false;
    mem.write(u32, rec[at..].ptr, map[i], .little);
    return true;
}

// 记录里引用别的类型的下标按 map 换掉（rec 从长度开始；内容从 4 开始）；不认的种类给 false
pub fn remap_record(rec: []u8, map: []const u32) bool {
    const kind = mem.int_at(u16, rec, 2, .little);
    const b: usize = 4; // 内容的开头
    switch (kind) {
        lf_modifier, lf_pointer, lf_bitfield => return fix(rec, b, map),
        lf_procedure => return fix(rec, b, map) and fix(rec, b + 8, map),
        lf_mfunction => return fix(rec, b, map)
            and fix(rec, b + 4, map)
            and fix(rec, b + 8, map)
            and fix(rec, b + 16, map),
        lf_arglist, lf_substr_list => {
            if (rec.len < b + 4) return false;
            const n = mem.int_at(u32, rec, b, .little) as usize;
            for i in [0..n) {
                if (!fix(rec, b + 4 + 4 * i, map)) return false;
            }
            return true;
        },
        lf_buildinfo => {
            if (rec.len < b + 2) return false;
            const n = mem.int_at(u16, rec, b, .little) as usize;
            for i in [0..n) {
                if (!fix(rec, b + 2 + 4 * i, map)) return false;
            }
            return true;
        },
        lf_array => return fix(rec, b, map) and fix(rec, b + 4, map),
        lf_class, lf_structure => return fix(rec, b + 4, map) and fix(rec, b + 8, map) and fix(rec, b + 12, map),
        lf_union => return fix(rec, b + 4, map),
        lf_enum => return fix(rec, b + 4, map) and fix(rec, b + 8, map),
        lf_vtshape => return true,
        lf_func_id => return fix(rec, b, map) and fix(rec, b + 4, map),
        lf_mfunc_id => return fix(rec, b, map) and fix(rec, b + 4, map),
        lf_string_id => return fix(rec, b, map),
        lf_udt_src_line => return fix(rec, b, map) and fix(rec, b + 4, map),
        lf_fieldlist => return remap_fields(rec, b, map),
        lf_methodlist => {
            // 每项：属性 u16、填充 u16、类型、（虚函数再带 4 字节的偏移）
            var at = b;
            while (at + 8 <= rec.len) {
                const attr = mem.int_at(u16, rec, at, .little);
                if (!fix(rec, at + 4, map)) return false;
                const kind_bits = (attr >> 2) & 7;
                at += if (kind_bits == 4 or kind_bits == 6) 12 else 8; // introducing virtual 带 vbaseoff
            }
            return true;
        },
        else => return false,
    }
}

// 字段表：一串成员，每个按 4 对齐（中间用 LF_PAD：0xf0 起的字节填）
fn remap_fields(rec: []u8, start: usize, map: []const u32) bool {
    var at = start;
    while (at + 2 <= rec.len) {
        if (rec[at] >= 0xf0) { // 填充：0xf0 + n 是跳过 n 个字节（连它自己）
            const n = (rec[at] & 0x0f) as usize;
            if (n == 0) return false;
            at += n;
            continue;
        }
        const kind = mem.int_at(u16, rec, at, .little);
        const p = at + 2;
        switch (kind) {
            lf_member, lf_stmember, lf_nesttype => {
                if (!fix(rec, p + 2, map)) return false;
                var q = p + 6;
                if (kind == lf_member) q = skip_numeric(rec, q) ?? return false;
                at = skip_name(rec, q) ?? return false;
            },
            lf_enumerate => {
                const q = skip_numeric(rec, p + 2) ?? return false;
                at = skip_name(rec, q) ?? return false;
            },
            lf_index => {
                if (!fix(rec, p + 2, map)) return false;
                at = p + 6;
            },
            lf_bclass => {
                if (!fix(rec, p + 2, map)) return false;
                at = skip_numeric(rec, p + 6) ?? return false;
            },
            lf_vfunctab => {
                if (!fix(rec, p + 2, map)) return false;
                at = p + 6;
            },
            lf_onemethod => {
                const attr = mem.int_at(u16, rec, p, .little);
                if (!fix(rec, p + 2, map)) return false;
                var q = p + 6;
                const kind_bits = (attr >> 2) & 7;
                if (kind_bits == 4 or kind_bits == 6) q += 4;
                at = skip_name(rec, q) ?? return false;
            },
            lf_method => {
                if (!fix(rec, p + 2, map)) return false;
                at = skip_name(rec, p + 6) ?? return false;
            },
            else => return false,
        }
    }
    return true;
}

// 数值叶子：小于 0x8000 的就是值本身（2 字节）；不然是种类，后面跟几个字节
fn skip_numeric(rec: []const u8, at: usize) ?usize {
    if (at + 2 > rec.len) return null;
    const v = mem.int_at(u16, rec, at, .little);
    if (v < 0x8000) return at + 2;
    const extra: usize = switch (v) {
        0x8000 => 1, // LF_CHAR
        0x8001, 0x8002 => 2, // LF_SHORT、LF_USHORT
        0x8003, 0x8004, 0x8005 => 4, // LF_LONG、LF_ULONG、LF_REAL32
        0x8006, 0x8009, 0x800a => 8, // LF_REAL64、LF_QUADWORD、LF_UQUADWORD
        0x8019, 0x801a => 16, // LF_OCTWORD、LF_UOCTWORD
        else => return null,
    };
    return if (at + 2 + extra <= rec.len) at + 2 + extra else null;
}

// 以 0 结尾的名字
fn skip_name(rec: []const u8, at: usize) ?usize {
    var e = at;
    while (e < rec.len and rec[e] != 0) e += 1;
    return if (e < rec.len) e + 1 else null;
}

// ---------------------------------------------------------------- 哈希流（TPI / IPI 的头指向它；lldb 按名字找类型、从前向声明找完整定义都靠它）

// 一条记录的哈希（同 LLVM 的 hashTypeRecord / microsoft-pdb 的 hashTypeRecord）：结构体、联合、枚举不是前向声明、不在作用域里、
// 不是匿名的按名字（hash_v1），带唯一名的按唯一名，不然按整条记录；UDT_SRC_LINE 按它指的类型下标的 4 个字节；别的按整条记录的 CRC32
pub fn hash_record(rec: []const u8) u32 {
    const kind = mem.int_at(u16, rec, 2, .little);
    const b: usize = 4;
    switch (kind) {
        lf_class, lf_structure, lf_union, lf_enum => {
            const props = mem.int_at(u16, rec, b + 2, .little);
            const name_at: ?usize = switch (kind) {
                lf_class, lf_structure => skip_numeric(rec, b + 16),
                lf_union => skip_numeric(rec, b + 8),
                else => b + 12, // 枚举：个数、属性、底层的类型、字段表，再是名字
            };
            const at = name_at ?? return crc32(rec);
            const name = mem.cstr_at(rec, at);
            const unique = if (props & 0x200 != 0) mem.cstr_at(rec, at + name.len + 1) else "";
            const forward = props & 0x80 != 0;
            const scoped = props & 0x100 != 0;
            const anon = is_anonymous(name);
            if (!forward and !scoped and !anon) return hash_v1(name);
            if (!forward and unique.len != 0 and !anon) return hash_v1(unique);
            return crc32(rec);
        },
        lf_udt_src_line => return hash_v1(rec[b .. b + 4]),
        else => return crc32(rec),
    }
}

fn is_anonymous(name: []const u8) bool {
    for x in ([_][]const u8{ "<unnamed-tag>", "__unnamed", "<anonymous-tag>" }) {
        if (name == x
                or (name.ends_with(x)
                    and name.len > x.len + 1
                    and name[name.len - x.len - 2 .. name.len - x.len] == "::"))
            return true;
    }
    return false;
}

// JamCRC：反射的 CRC32（多项式 0xedb88320），初值 0、结束不取反（同 LLVM 的 JamCRC(0)、microsoft-pdb 的 hashBufv8）
fn crc32(data: []const u8) u32 {
    return ~hash.crc32_update(0xffffffff, data);
}

// 一个流的哈希流：每条记录一个 u32（哈希 % 桶数 0x3ffff）
pub fn write_hashes(t: *const Stream, a: mem.Allocator, out: *RawList(u8)) void {
    for off, i in t.offsets.items, [0..) {
        const end = if (i + 1 < t.offsets.items.len) t.offsets.items[i + 1] as usize else t.records.items.len;
        out.append_int(a, u32, hash_record(t.records.items[off as usize .. end]) % 0x3ffff, .little);
    }
}

// ---------------------------------------------------------------- 测试

fn record(a: mem.Allocator, out: *RawList(u8), kind: u16, body: []const u8) void {
    var len = 2 + body.len;
    const pad = (4 - (2 + len) % 4) % 4;
    len += pad;
    out.append_int(a, u16, len as u16, .little);
    out.append_int(a, u16, kind, .little);
    out.append_slice(a, body);
    for k in [0..pad) { out.push(a, #trunc(u8, 0xf0 + pad - k)); }
}

test "类型记录的哈希：CRC32（JamCRC）、按名字、匿名的不按名字" {
    try #expect(crc32("123456789") == 0x2dfd2d88); // 初值 0、不取反（zlib 算的：~crc32(data, 0xffffffff)）
    try #expect(is_anonymous("<unnamed-tag>") and is_anonymous("ns::<unnamed-tag>") and !is_anonymous("Point"));
}

test "类型合并：下标按文件换成合并以后的，一样的只留一份，函数的 ID 进 IPI" {
    const a = mem.c_allocator();
    var m = Merger.init(a);
    defer m.deinit();
    // 文件 1：0x1000 指向 i32 的指针、0x1001 参数表（0x1000）、0x1002 函数（返回 i32，参数表 0x1001）、0x1003 它的 FUNC_ID
    var t1: RawList(u8) = .{};
    defer t1.deinit(a);
    t1.append_int(a, u32, 4, .little);
    var body: RawList(u8) = .{};
    defer body.deinit(a);
    body.append_int(a, u32, 0x74, .little); // T_INT4
    body.append_int(a, u32, 0x1000c, .little); // 指针的属性：64 位
    record(a, &t1, lf_pointer, body.items);
    body.clear();
    body.append_int(a, u32, 1, .little);
    body.append_int(a, u32, 0x1000, .little);
    record(a, &t1, lf_arglist, body.items);
    body.clear();
    body.append_int(a, u32, 0x74, .little);
    body.append_int(a, u32, 0, .little); // 调用约定、属性、参数个数（1）
    body.items[4 + 2] = 1;
    body.append_int(a, u32, 0x1001, .little);
    record(a, &t1, lf_procedure, body.items);
    body.clear();
    body.append_int(a, u32, 0, .little);
    body.append_int(a, u32, 0x1002, .little);
    body.append_slice(a, "f\x00");
    record(a, &t1, lf_func_id, body.items);
    var why: []const u8 = "";
    const map1 = m.merge(a, t1.items, &why) ?? return error.merge_failed;
    defer mem.free(a, map1);
    try #expect(map1.len == 4 and map1[0] == 0x1000 and map1[2] == 0x1002 and map1[3] == 0x1000); // FUNC_ID 是 IPI 的第一条
    try #expect(m.tpi.count() == 3 and m.ipi.count() == 1);
    // 文件 2：一样的四条再来一遍——都去重
    const map2 = m.merge(a, t1.items, &why) ?? return error.merge_failed;
    defer mem.free(a, map2);
    try #expect(map2[2] == 0x1002 and m.tpi.count() == 3 and m.ipi.count() == 1);
}

test "记录的 CRC32 和一位一位算的一样" {
    var data: [67]u8 = undefined;
    for *x, i in &data, [0..) { x.* = #trunc(u8, i *% 37 +% 11); }
    for n in [0..data.len] {
        var c: u32 = 0;
        for byte in data[0..n] {
            c ^= byte as u32;
            for _ in [0..8) { c = if (c & 1 != 0) (c >> 1) ^ 0xedb88320 else c >> 1; }
        }
        try #expect(crc32(data[0..n]) == c);
    }
}
