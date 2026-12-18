// 自己的后端在 COFF 里的类型记录（.debug$T，CodeView）：把 debug.Types 的类型表（dwarf_write 的样子）转成 LF_* 记录。
// 基本类型用 CodeView 的简单类型号（按编码和字节数，同 LLVM 的 CodeViewDebug：名字不记）；结构体、联合在指针里引用时用前向声明
// （同 LLVM：调试器按名字找完整的定义），按值引用时用完整的；记录只引用排在前面的，所以按依赖先后写。
// 记录：u16 长度（不含自己）、u16 种类、内容，补到 4 字节（补的字节是 0xF0 + 还剩几个，同 LF_PAD）。
import std.core.mem;
import std.core.testing;
import std.core.collections.{ArenaList, ArenaMap};
import std.diag.sym.dwarf_write as dw;

// index：类型表的下标 → CodeView 的类型号；procs：各函数的 LF_PROCEDURE；refs：类型表的下标 → 引用它的类型（LF_POINTER 的引用模式）
pub const Table = struct { bytes: []u8, index: []u32, procs: []u32, refs: ArenaMap(u32, u32) };
// 函数的签名（类型表的下标；ret 是 null 时返回 void）：S_GPROC32 要它（lldb 读 PDB 时没有函数类型的过程不认）
pub const Sig = struct { ret: ?u32, params: []const u32 };

const lf_pointer: u16 = 0x1002;
const lf_fieldlist: u16 = 0x1203;
const lf_array: u16 = 0x1503;
const lf_structure: u16 = 0x1505;
const lf_union: u16 = 0x1506;
const lf_enum: u16 = 0x1507;
const lf_member: u16 = 0x150d;
const lf_enumerate: u16 = 0x1502;
const t_uquad: u32 = 0x23; // 数组的下标类型（同 LLVM）
const t_uchar: u32 = 0x20;

pub fn records(arena: *mem.Arena, list: []const dw.Type, sigs: []const Sig, refs: []const u32) Table {
    var w = Writer{ .arena, .list, .out = arena.list(u8), .done = mem.alloc(arena.allocator(), u32, list.len), .fwd = mem.alloc(arena.allocator(), u32, list.len) };
    for *d in w.done { d.* = 0; }
    for *d in w.fwd { d.* = 0; }
    w.u32_(4); // CV_SIGNATURE_C13
    for i in [0..list.len) { _ = w.emit(i as u32); }
    const procs = mem.alloc(arena.allocator(), u32, sigs.len);
    for s, i in sigs, [0..) { procs[i] = w.procedure(s); }
    var ref_of = arena.map(u32, u32);
    for r in refs {
        if (ref_of.contains(r)) continue;
        const to = w.emit(r);
        const at = w.begin(lf_pointer);
        w.u32_(to);
        w.u32_(0x0c | (1 << 5) | (8 << 13)); // CV_PTR_64、左值引用、8 字节
        ref_of.put(r, w.end(at));
    }
    return .{ .bytes = w.out.items(), .index = w.done, .procs, .refs = ref_of };
}

const Writer = struct {
    arena: *mem.Arena,
    list: []const dw.Type,
    out: ArenaList(u8),
    next: u32 = 0x1000,
    done: []u32, // 0：还没写
    fwd: []u32,

    fn u8_(self: *Writer, v: u8) void {
        self.out.push(v);
    }

    fn u16_(self: *Writer, v: u16) void {
        self.out.push(#trunc(u8, v));
        self.out.push(#trunc(u8, v >> 8));
    }

    fn u32_(self: *Writer, v: u32) void {
        var b: [4]u8 = undefined;
        mem.write(u32, &b, v, .little);
        self.out.append_slice(&b);
    }

    fn name(self: *Writer, s: []const u8) void {
        self.out.append_slice(s);
        self.out.push(0);
    }

    // 数值叶子：小的直接 u16，大的带种类（LF_ULONG / LF_UQUADWORD / LF_QUADWORD）
    fn numeric(self: *Writer, v: i64) void {
        if (v >= 0 and v < 0x8000) {
            self.u16_(v as u16);
        } else if (v >= 0 and v <= 0xffffffff) {
            self.u16_(0x8004);
            self.u32_(v as u32);
        } else {
            self.u16_(0x8009);
            var b: [8]u8 = undefined;
            mem.write(i64, &b, v, .little);
            self.out.append_slice(&b);
        }
    }

    // 补到 4 字节（0xF3 0xF2 0xF1）
    fn pad(self: *Writer) void {
        while (self.out.len() % 4 != 0) self.out.push(#trunc(u8, 0xF0 + (4 - self.out.len() % 4)));
    }

    // 开始一条记录：返回长度字段的位置
    fn begin(self: *Writer, kind: u16) usize {
        const at = self.out.len();
        self.u16_(0);
        self.u16_(kind);
        return at;
    }

    // 结束记录、给它下一个类型号
    fn end(self: *Writer, at: usize) u32 {
        self.pad();
        mem.write(u16, self.out.items().ptr + at, #trunc(u16, self.out.len() - at - 2), .little);
        self.next += 1;
        return self.next - 1;
    }

    fn emit(self: *Writer, i: u32) u32 {
        if (self.done[i] != 0) return self.done[i];
        const t = self.list[i];
        const r: u32 = switch (t.kind) {
            .base => self.simple(t),
            .pointer => self.pointer(t),
            .structure, .overlay => self.record(i, t),
            .enumeration => self.enumeration(t),
            .array => self.array(t),
        };
        self.done[i] = r;
        return r;
    }

    // 基本类型的简单类型号；没有的（256、512 位的整数）当成字节数组
    fn simple(self: *Writer, t: dw.Type) u32 {
        const s = t.size;
        switch (t.encoding) {
            dw.enc_boolean => switch (s) {
                1 => return 0x30,
                2 => return 0x31,
                4 => return 0x32,
                8 => return 0x33,
                else => {},
            },
            dw.enc_float => switch (s) {
                2 => return 0x46,
                4 => return 0x40,
                8 => return 0x41,
                10 => return 0x42,
                16 => return 0x43,
                else => {},
            },
            dw.enc_signed => switch (s) {
                1 => return 0x68,
                2 => return 0x72,
                4 => return 0x74,
                8 => return 0x76,
                16 => return 0x78,
                else => {},
            },
            else => switch (s) {
                0 => return 0x03, // void
                1 => return 0x69,
                2 => return 0x73,
                4 => return 0x75,
                8 => return 0x77,
                16 => return 0x79,
                else => {},
            },
        }
        const at = self.begin(lf_array);
        self.u32_(t_uchar);
        self.u32_(t_uquad);
        self.numeric(s as i64);
        self.name("");
        return self.end(at);
    }

    fn pointer(self: *Writer, t: dw.Type) u32 {
        const to = self.list[t.target];
        const referent = if (to.kind == .structure or to.kind == .overlay) self.forward(t.target) else self.emit(t.target);
        const at = self.begin(lf_pointer);
        self.u32_(referent);
        self.u32_(0x0c | (8 << 13)); // CV_PTR_64、普通指针、8 字节
        return self.end(at);
    }

    // 结构体、联合的前向声明（属性 0x80）
    fn forward(self: *Writer, i: u32) u32 {
        if (self.fwd[i] != 0) return self.fwd[i];
        const t = self.list[i];
        const union_ = t.kind == .overlay;
        const at = self.begin(if (union_) lf_union else lf_structure);
        self.u16_(0);
        self.u16_(0x80);
        self.u32_(0);
        if (!union_) {
            self.u32_(0);
            self.u32_(0);
        }
        self.numeric(0);
        self.name(t.name);
        self.fwd[i] = self.end(at);
        return self.fwd[i];
    }

    fn record(self: *Writer, i: u32, t: dw.Type) u32 {
        _ = i;
        // 字段的类型先写
        var member_types = self.arena.list(u32);
        for m in t.members { member_types.push(self.emit(m.type_index)); }
        const fl = self.begin(lf_fieldlist);
        for m, k in t.members, [0..) {
            self.u16_(lf_member);
            self.u16_(3); // public
            self.u32_(member_types.items()[k]);
            self.numeric(m.offset as i64);
            self.name(m.name);
            self.pad();
        }
        const field = self.end(fl);
        const union_ = t.kind == .overlay;
        const at = self.begin(if (union_) lf_union else lf_structure);
        self.u16_(t.members.len as u16);
        self.u16_(0);
        self.u32_(field);
        if (!union_) {
            self.u32_(0); // 派生的
            self.u32_(0); // 虚表的形状
        }
        self.numeric(t.size as i64);
        self.name(t.name);
        return self.end(at);
    }

    fn enumeration(self: *Writer, t: dw.Type) u32 {
        const under = self.emit(t.target);
        const fl = self.begin(lf_fieldlist);
        for e in t.enumerators {
            self.u16_(lf_enumerate);
            self.u16_(3);
            self.numeric(e.value);
            self.name(e.name);
            self.pad();
        }
        const field = self.end(fl);
        const at = self.begin(lf_enum);
        self.u16_(t.enumerators.len as u16);
        self.u16_(0);
        self.u32_(under);
        self.u32_(field);
        self.name(t.name);
        return self.end(at);
    }

    // LF_ARGLIST（形参的类型）+ LF_PROCEDURE（返回类型、调用约定 near C、形参个数）
    fn procedure(self: *Writer, s: Sig) u32 {
        const ret = if (s.ret) |r| self.emit(r) else 0x03;
        var params = self.arena.list(u32);
        for p in s.params { params.push(self.emit(p)); }
        const al = self.begin(0x1201);
        self.u32_(params.len() as u32);
        for p in params.items() { self.u32_(p); }
        const args = self.end(al);
        const at = self.begin(0x1008);
        self.u32_(ret);
        self.u8_(0); // CV_CALL_NEAR_C
        self.u8_(0);
        self.u16_(params.len() as u16);
        self.u32_(args);
        return self.end(at);
    }

    fn array(self: *Writer, t: dw.Type) u32 {
        const elem = self.emit(t.target);
        const at = self.begin(lf_array);
        self.u32_(elem);
        self.u32_(t_uquad);
        self.numeric(t.size as i64);
        self.name("");
        return self.end(at);
    }
};

test "CodeView 的类型记录" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const ms = [_]dw.Member{ .{ .name = "x", .type_index = 0, .offset = 0 }, .{ .name = "next", .type_index = 2, .offset = 8 } };
    const es = [_]dw.Enumerator{ .{ .name = "a", .value = 0 }, .{ .name = "b", .value = -1 } };
    const list = [_]dw.Type{
        .{ .name = "i32", .size = 4, .encoding = dw.enc_signed },
        .{ .kind = .structure, .name = "Node", .size = 16, .members = &ms },
        .{ .kind = .pointer, .size = 8, .target = 1 },
        .{ .kind = .array, .size = 12, .target = 0, .count = 3 },
        .{ .kind = .enumeration, .name = "E", .size = 4, .target = 0, .enumerators = &es },
        .{ .name = "u256", .size = 32 },
    };
    const sig = [_]Sig{.{ .ret = 0, .params = &.{ 2, 0 } }};
    const t = records(&arena, &list, &sig, &.{0});
    try #expect(t.refs.get(0) != null);
    try #expect(t.procs.len == 1 and t.procs[0] > t.index[2]);
    try #expect(t.index[0] == 0x74);
    try #expect(t.bytes.len % 4 == 0);
    try #expect(t.index[1] >= 0x1000 and t.index[2] >= 0x1000);
}
