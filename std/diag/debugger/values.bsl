//*
被调试程序里的值：照调试信息读出来、写成给人看的文字、展开成字段和元素、按路径取（p.items[2].name）。
PDB 和 DWARF 给的类型描述是一样的（sym/frame.bsl 的 TypeInfo、Field），这里不分平台。

编译器把语言里的几种类型写成结构体（selfhost/llvm/debug.bsl 的 di_type），这里按名字的开头和字段认回来：

    []T、[:0]T   { ptr, len }      切片；[]u8 当字符串
    ?*T          { ptr }           可以为空的指针
    ?T           { value, has }    可空
    !T           { value, err }    错误联合（!void 只有 err；err 的类型是成员叫 error.名字 的枚举）
    union(enum)  { tag, payload }  带标签的联合（payload 是各个变体叠在一起的 union；都不带值的只有 tag）

显示的是语言里的样子（null、error.too_big、里面的值、枚举成员的名字、.rect = { w = 2, h = 3 }）；展开和取字段时
自动穿过指针和这几层（p.name、maybe.x、list.items[0]、shape.w），要这一层自己的字段照样写得到（maybe.has、s.len、shape.tag）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.{first_invalid};
import std.core.collections.{List, RawList};
import ..sym.frame.{TypeInfo, TypeKind, Field, Frame};

// 只有地址和类型号可以跨请求保存；名字、格式化后的文字都在这一次请求的分配器里。
// element 非零表示固定数组；切片保留 ptr 和 len 两个具名字段，count 为可按下标读取的长度。
pub const ValueRef = struct {
    symbols: *Symbols,
    address: u64,
    type_index: u32,
    size: u32,
    element: u32 = 0,
    count: u32 = 0,
    pointee: u64 = 0, // 指针指着哪（读的时候记下：放在寄存器里的指针没有地址可以再读一遍）
};

pub const LocalValue = struct {
    name: []const u8,
    type_name: []const u8,
    is_param: bool,
    address: u64,
    text: []const u8,
    ref: ValueRef,
    expandable: bool,
    number: ?i64 = null, // 整数、布尔、枚举、指针的值：条件断点和表达式拿它算（text 是给人看的，枚举写的是名字）
    in_register: bool = false, // 没有能盯的内存地址（在寄存器里、是位域）
    reg: ?RegPlace = null, // 在一个现在就能写的寄存器里：改值写回它
    bits: ?BitPlace = null, // 位域在哪几位：改值是把那几个字节读出来、换掉这几位、写回去
    lost: bool = false, // 优化掉了：调试信息里有这个变量，此刻哪里都没有它的值
};

/// 选中的线程最里面那一帧的通用寄存器（index 是 StackFrame.regs 的下标，whole 是整个寄存器列出来时的值）。
/// 外层帧的寄存器是展开栈时从栈上还原的，写回去要找到存它的那个槽，没做
pub const RegPlace = struct { tid: u32, index: u8, whole: u64 };

/// addr 这个字节的第 shift 位起的 count 位
pub const BitPlace = struct { addr: u64, shift: u8, count: u8 };

// 调试表达式只读，整数用带溢出检查的 i64。设置断点时先验语法，停下时才按当前帧查变量。
pub const Evaluation = struct { text: []const u8, type_name: []const u8, local: ?LocalValue = null };

// ---------------------------------------------------------------- 读

pub fn read_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, addr: u64, ti: TypeInfo,
    index: u32
) LocalValue {
    const bytes = os_read(d, out, addr, #min(ti.size, 4096) as usize) catch "";
    return make_value(d, symbols, out, name, param, addr, ti, index, bytes);
}

// 优化过的程序里常见：变量还在作用域里，值已经没有了（用完就被覆盖、算进别的式子里）。列出名字、说明白，不能当它不存在
pub fn lost_value(symbols: *Symbols, name: []const u8, param: bool, ti: TypeInfo, index: u32) LocalValue {
    return .{ .name, .type_name = ti.name, .is_param = param, .address = 0, .in_register = true, .lost = true,
        .text = "<optimized out>",
        .expandable = false, .ref = .{ .symbols, .address = 0, .type_index = index, .size = ti.size } };
}

// 拆成两半放在两个寄存器里的 16 字节的值（切片的 ptr、len）
pub fn register_pair(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32,
    lo: u64, hi: u64
) LocalValue {
    if (ti.size != 16) return lost_value(symbols, name, param, ti, index);
    var storage: [16]u8 = undefined;
    mem.write(u64, &storage, lo, .little);
    mem.write(u64, storage[8..].ptr, hi, .little);
    return loose_value(d, symbols, out, name, param, ti, index, &storage);
}

/// 不在被调试程序的内存里、手上有它全部字节的值（拼起来的两个寄存器、调用的返回值）：看得见，展不开、改不了
pub fn loose_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32,
    bytes: []const u8
) LocalValue {
    var v = lost_value(symbols, name, param, ti, index);
    v.lost = false;
    v.text = format_value(d, symbols, out, ti, index, bytes, 0);
    v.type_name = type_name(symbols, out, ti);
    return v;
}

// 只使用通用寄存器里有完整表示的标量。没有可观察的内存地址；指针照样展开得开（指着的在内存里）。
// reg：这个寄存器现在能写的话是它的下标（最里面那一帧的；常量、外层帧的给 null）
pub fn register_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, ti: TypeInfo, index: u32,
    bits: u64, reg: ?u8 = null
) LocalValue {
    if (ti.size == 0 or ti.size > 8 or ti.kind == .aggregate or ti.kind == .array)
        return lost_value(symbols, name, param, ti, index);
    var storage: [8]u8 = undefined;
    mem.write(u64, &storage, bits, .little);
    var v = make_value(d, symbols, out, name, param, 0, ti, index, storage[0..ti.size]);
    v.in_register = true;
    if (reg) |i| v.reg = .{ .tid = d.tid, .index = i, .whole = bits };
    return v;
}

fn make_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, name: []const u8, param: bool, addr: u64, ti: TypeInfo,
    index: u32, bytes: []const u8
) LocalValue {
    var ref = ValueRef{ .symbols, .address = addr, .type_index = index, .size = ti.size };
    if (array_info(symbols, out, ti)) |array| {
        ref.element = ti.target;
        ref.count = array.count;
    } else if (slice_info(symbols, out, ti, index, bytes) != null) {
        ref.count = le_u64(bytes[8..]) as u32;
    } else if (ti.kind == .pointer and bytes.len == 8) {
        ref.pointee = le_u64(bytes);
    }
    return .{ .name, .type_name = type_name(symbols, out, ti), .is_param = param, .address = addr,
        .text = format_value(d, symbols, out, ti, index, bytes, 0), .number = number_of(ti, bytes),
        .ref, .expandable = opens(symbols, out, ti, index, bytes, 0) };
}

// 位域：值是从几个字节里抠出来的，没有自己的地址
fn bit_field(d: *Debugger, symbols: *Symbols, out: mem.Allocator, base: u64, f: Field, ti: TypeInfo) ?LocalValue {
    const shift = f.bit_offset % 8;
    const n = (shift as usize + f.bit_size as usize + 7) / 8;
    var raw: [9]u8 = undefined;
    if (n > raw.len or !os_mem_read(d, base +% f.offset +% (f.bit_offset / 8), raw[0..n])) return null;
    const bits = bit_value(raw[0..n], .{ .name = "", .type_index = 0, .offset = 0, .bit_size = f.bit_size,
        .bit_offset = shift }, ti.kind == .signed) ?? return null;
    var storage: [8]u8 = undefined;
    mem.write(u64, &storage, bits, .little);
    var v = make_value(
        d, symbols, out, f.name, false, 0, ti, f.type_index, storage[0 .. #min(#max(ti.size, 1), 8) as usize]
    );
    v.in_register = true;
    v.expandable = false;
    v.bits = .{ .addr = base +% f.offset +% (f.bit_offset / 8), .shift = #trunc(u8, shift), .count = f.bit_size };
    return v;
}

// 父值的字节里这个位域的值（带符号的扩展到 64 位）；出了界是 null
fn bit_value(b: []const u8, f: Field, signed: bool) ?u64 {
    const start = f.offset as usize + (f.bit_offset / 8) as usize;
    const shift = f.bit_offset % 8;
    const n = (shift as usize + f.bit_size as usize + 7) / 8;
    if (f.bit_size == 0 or f.bit_size > 64 or start > b.len or n > b.len - start) return null;
    var v = le_u64(b[start .. start + #min(n, 8)]) >> #trunc(u6, shift);
    if (n == 9) v |= (b[start + 8] as u64) << #trunc(u6, 64 - shift);
    if (f.bit_size < 64) {
        const mask = ((1 as u64) << #trunc(u6, f.bit_size)) - 1;
        v &= mask;
        if (signed and (v >> #trunc(u6, f.bit_size - 1)) & 1 == 1) v |= ~mask;
    }
    return v;
}

// ---------------------------------------------------------------- 类型的样子

// 语言里的类型在调试信息里是哪种结构体（文件头的表）
pub const Shape = enum { plain, slice, optional, optional_ptr, error_union, tagged };

pub fn shape_of(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, fs: []const Field) Shape {
    if (ti.kind != .aggregate or ti.name.len == 0) return .plain;
    // 联合的名字是用户起的，只能按字段认（和 runtime/basalt_lldb.py 的 is_union 一样）
    if (fs.len != 0 and fs[0].name == "tag" and (fs.len == 1 or (fs.len == 2 and fs[1].name == "payload"))) {
        const tag = os_type_info(symbols, out, fs[0].type_index) catch return .plain;
        return if (tag.kind == .enumeration) .tagged else .plain;
    }
    switch (ti.name[0]) {
        '[' => {
            if (fs.len == 2 and fs[0].name == "ptr" and fs[1].name == "len") return .slice;
        },
        '?' => {
            if (fs.len == 1 and fs[0].name == "ptr") return .optional_ptr;
            if (fs.len == 2 and fs[0].name == "value" and fs[1].name == "has") return .optional;
        },
        '!' => {
            if (fs.len == 1 and fs[0].name == "err") return .error_union;
            if (fs.len == 2 and fs[0].name == "value" and fs[1].name == "err") return .error_union;
        },
        else => {},
    }
    return .plain;
}

// 可空里有值、错误联合没出错：里面那个值看得
fn holds(shape: Shape, fs: []const Field, b: []const u8) bool {
    const flag = fs[fs.len - 1]; // has、err
    const at = flag.offset as usize;
    if (shape == .optional) return at < b.len and b[at] != 0;
    return fs.len == 2 and at + 2 <= b.len and le_u64(b[at .. at + 2]) == 0;
}

// 带标签的联合：b 里的标签是哪个变体、它在 payload 里的那个成员（不带值的变体没有）
const Active = struct { name: []const u8, member: ?Field };

fn active(symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?Active {
    const tag = os_type_info(symbols, out, fs[0].type_index) catch return null;
    const bits = part(b, fs[0], tag);
    if (bits.len == 0) return null;
    const name = os_enum_name(symbols, fs[0].type_index, le_u64(bits)) ?? return null;
    if (fs.len == 2) {
        const members = os_fields(symbols, out, fs[1].type_index) catch &.{};
        for m in members { if (m.name == name) return .{ .name, .member = m }; }
    }
    return .{ .name, .member = null };
}

// 父值的字节里这个字段的那一段
fn part(b: []const u8, f: Field, ti: TypeInfo) []const u8 {
    const lo = f.offset as usize;
    if (lo > b.len) return "";
    return b[lo..#min(lo + ti.size as usize, b.len)];
}

fn sized(symbols: *Symbols, out: mem.Allocator, index: u32) bool {
    if (index == 0) return false;
    const ti = os_type_info(symbols, out, index) catch return false;
    return ti.size != 0; // anyopaque、函数：指着不知道多大的东西
}

// 展开以后有没有东西可看
fn opens(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, index: u32, b: []const u8, depth: u32) bool {
    if (depth > 4) return false;
    switch (ti.kind) {
        .pointer => return b.len == 8 and le_u64(b) != 0 and sized(symbols, out, ti.target),
        .array => return array_info(symbols, out, ti) != null,
        .aggregate => {},
        else => return false,
    }
    const fs = os_fields(symbols, out, index) catch return true;
    const shape = shape_of(symbols, out, ti, fs);
    switch (shape) {
        .plain, .slice => return true,
        .tagged => {
            const now = active(symbols, out, fs, b) ?? return true; // 标签认不出：照普通结构体看
            return now.member != null;
        },
        .optional_ptr => {
            const pt = os_type_info(symbols, out, fs[0].type_index) catch return false;
            return b.len >= 8 and le_u64(b[0..8]) != 0 and sized(symbols, out, pt.target);
        },
        .optional, .error_union => {
            if (!holds(shape, fs, b)) return false;
            const vt = os_type_info(symbols, out, fs[0].type_index) catch return false;
            return opens(symbols, out, vt, fs[0].type_index, part(b, fs[0], vt), depth + 1);
        },
    }
}

const Indexed = struct {
    address: u64,
    element: u32,
    ty: TypeInfo,

    fn read(self: Indexed, d: *Debugger, out: mem.Allocator, symbols: *Symbols, index: usize) !LocalValue {
        const offset = #checked_mul(index as u64, self.ty.size as u64) ?? return error.bad_state;
        const addr = #checked_add(self.address, offset) ?? return error.bad_state;
        const name = fmt.alloc_print(out, $"[{index}]");
        return read_value(d, symbols, out, name, false, addr, self.ty, self.element);
    }
};

// 仅识别调试信息已给出完整元素类型的 Basalt 切片，不能把普通双字段结构或裸指针当成数组。
fn slice_info(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, index: u32, bytes: []const u8) ?Indexed {
    if (ti.kind != .aggregate or ti.size != 16 or bytes.len != 16) return null;
    if (!ti.name.starts_with("[]") and !ti.name.starts_with("[:0]")) return null;
    const address = le_u64(bytes[0..8]);
    const count = le_u64(bytes[8..]);
    if (address == 0 or count == 0 or count > 0xffffffff) return null;
    const fs = os_fields(symbols, out, index) catch return null;
    if (fs.len != 2 or fs[0].name != "ptr" or fs[0].offset != 0 or fs[1].name != "len" or fs[1].offset != 8)
        return null;
    const ptr = os_type_info(symbols, out, fs[0].type_index) catch return null;
    const len = os_type_info(symbols, out, fs[1].type_index) catch return null;
    if (ptr.kind != .pointer or ptr.size != 8 or ptr.target == 0 or len.kind != .unsigned or len.size != 8) return null;
    const elem = os_type_info(symbols, out, ptr.target) catch return null;
    if (elem.size == 0) return null;
    const width = #checked_mul(count, elem.size as u64) ?? return null;
    _ = #checked_add(address, width - 1) ?? return null;
    return .{ .address, .element = ptr.target, .ty = elem };
}

const ArrayInfo = struct { element: TypeInfo, count: u32 };

fn array_info(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo) ?ArrayInfo {
    if (ti.kind != .array or ti.target == 0 or ti.size == 0) return null;
    const element = os_type_info(symbols, out, ti.target) catch return null;
    if (element.size == 0 or ti.size % element.size != 0) return null;
    return .{ .element, .count = ti.size / element.size };
}

// 数组在调试信息里没有名字：照语言的写法拼（[2][3]u8）
fn type_name(symbols: *Symbols, out: mem.Allocator, ti: TypeInfo) []const u8 {
    if (ti.kind != .array) return ti.name;
    var text = List(u8).init(out);
    var cur = ti;
    for _ in [0..8) {
        const array = array_info(symbols, out, cur) ?? break;
        text.append_slice(fmt.alloc_print(out, $"[{array.count}]"));
        cur = array.element;
    }
    text.append_slice(cur.name);
    return text.to_owned_slice();
}

// ---------------------------------------------------------------- 写成文字

fn le_u64(b: []const u8) u64 {
    var v: u64 = 0;
    for x, i in b, [0..) {
        if (i >= 8) break;
        v |= (x as u64) << #trunc(u6, i * 8);
    }
    return v;
}

fn signed_bits(b: []const u8) i64 {
    const bits: u7 = #trunc(u7, b.len * 8);
    var v = le_u64(b);
    if (bits < 64 and bits > 0 and (v >> #trunc(u6, bits - 1)) & 1 == 1) v |= ~((1 as u64 << #trunc(u6, bits)) - 1);
    return #bit_cast(i64, v);
}

fn number_of(ti: TypeInfo, b: []const u8) ?i64 {
    if (b.len == 0 or b.len > 8) return null;
    return switch (ti.kind) {
        .signed => signed_bits(b),
        .unsigned, .enumeration, .boolean, .pointer => #bit_cast(i64, le_u64(b)),
        else => null,
    };
}

fn is_scalar(kind: TypeKind) bool {
    return kind != .aggregate and kind != .array and kind != .other;
}

// 错误的名字：err 的类型是枚举、成员就叫 error.名字；认不出的写编号
fn error_name(symbols: *Symbols, out: mem.Allocator, enum_index: u32, code: u64) []const u8 {
    if (os_enum_name(symbols, enum_index, code)) |name| return mem.dupe(out, u8, name);
    return fmt.alloc_print(out, $"error #{code}");
}

// 指针显示成地址；指着一个函数的入口时（*fn、Fn 里的函数、接口值的表项）后面带上函数名：0x7ff6… (fn app.on_click)；
// 指着一个有名字的全局变量、表的开头时带上它的名字（不写 fn）。
// 是不是入口：这个地址查得到函数，前一个字节查不到或者是别的函数（指着数据的指针不在代码段里，第一步就查不到）
fn pointer_text(d: *Debugger, out: mem.Allocator, p: u64) []const u8 {
    const hex = fmt.alloc_print(out, $"0x{p:x}");
    if (p < 0x10000) return hex;
    var here: RawList(Frame) = .{};
    defer here.deinit(out);
    d.frames_of(out, p, &here);
    if (here.items.len == 0) return hex;
    const name = here.items[here.items.len - 1].func; // 最外面的那层：实际的函数
    if (name.len == 0) return hex;
    var before: RawList(Frame) = .{};
    defer before.deinit(out);
    d.frames_of(out, p - 1, &before);
    if (before.items.len != 0 and before.items[before.items.len - 1].func == name) return hex; // 函数中间的地址
    // 有行号的是函数；没有行号的是数据（全局变量、接口的表：符号表里也有名字）或者没带调试信息的函数——只写名字
    if (here.items[here.items.len - 1].line == 0) return fmt.alloc_print(out, $"{hex} ({name})");
    return fmt.alloc_print(out, $"{hex} (fn {name})");
}

/// p 那里到 0 为止的字节（最多 most 个；没读到 0 的 whole 是 false）；读不了是 null
pub const CText = struct { text: []const u8, whole: bool };

pub fn c_text(d: *Debugger, out: mem.Allocator, p: u64, most: usize) ?CText {
    if (p < 0x10000) return null;
    const in_page = (0x1000 - (p & 0xfff)) as usize; // 跨到下一页可能读不了：读不了就只读这一页里的
    var bytes: []const u8 = os_read(d, out, p, most) catch "";
    if (bytes.len == 0) bytes = os_read(d, out, p, #min(most, in_page)) catch return null;
    var n: usize = 0;
    while (n < bytes.len and bytes[n] != 0) n += 1;
    return .{ .text = bytes[0..n], .whole = n < bytes.len };
}

// 指着 1 字节整数的指针（[*:0]const u8、C 的 char*）：那里到 0 为止是看得懂的文字时，把字写在地址后面（同 gdb、lldb
// 对 char* 的做法）。调试信息里的指针没有“以 0 结尾”这一条，所以按内容认：有控制字符、不是 UTF-8 的不写
fn c_string(d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, p: u64) ?[]const u8 {
    if (ti.target == 0) return null;
    const to = os_type_info(symbols, out, ti.target) catch return null;
    if (to.size != 1 or (to.kind != .unsigned and to.kind != .signed)) return null;
    const got = c_text(d, out, p, 256) ?? return null;
    var shown = got.text;
    var more = !got.whole;
    if (shown.len > 64) {
        var cut: usize = 64;
        while (cut > 0 and shown[cut] & 0xC0 == 0x80) cut -= 1;
        shown = shown[0..cut];
        more = true;
    } else if (!got.whole) {
        var cut = shown.len;
        while (cut > 0 and shown[cut - 1] & 0x80 != 0) cut -= 1; // 末尾可能是半个字
        shown = shown[0..cut];
    }
    if (first_invalid(shown) != null) return null;
    for ch in shown { if (ch < 0x20 and ch != '\n' and ch != '\t' and ch != '\r' or ch == 0x7f) return null; }
    return fmt.alloc_print(out, $"{in_quotes(out, shown)}{if (more) "..." else ""}");
}

// 加上引号；换行、制表符、引号、反斜杠写成转义（一个变量占一行）
fn in_quotes(out: mem.Allocator, s: []const u8) []const u8 {
    var txt = List(u8).init(out);
    txt.push('"');
    for ch in s {
        switch (ch) {
            '\n' => txt.append_slice("\\n"),
            '\t' => txt.append_slice("\\t"),
            '\r' => txt.append_slice("\\r"),
            '"' => txt.append_slice("\\\""),
            '\\' => txt.append_slice("\\\\"),
            else => txt.push(ch),
        }
    }
    txt.push('"');
    return txt.to_owned_slice();
}

fn format_value(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, type_index: u32, b: []const u8, depth: u32
) []const u8 {
    if (b.len == 0 and ti.size != 0) return "<unreadable>";
    const empty = "?";
    switch (ti.kind) {
        .signed => return fmt.alloc_print(out, $"{signed_bits(b)}"),
        .unsigned => return fmt.alloc_print(out, $"{le_u64(b)}"),
        .enumeration => {
            const v = le_u64(b);
            const name = os_enum_name(symbols, type_index, v) ?? return fmt.alloc_print(out, $"{v}");
            // 错误集的成员已经叫 error.名字；别的照语言里的写法 .名字
            return if (name.starts_with("error.")) mem.dupe(out, u8, name) else fmt.alloc_print(out, $".{name}");
        },
        .boolean => return if (le_u64(b) != 0) "true" else "false",
        .float => {
            if (b.len == 4) return fmt.alloc_print(out, $"{#bit_cast(f32, #trunc(u32, le_u64(b)))}");
            if (b.len == 8) return fmt.alloc_print(out, $"{#bit_cast(f64, le_u64(b))}");
            return empty;
        },
        .pointer => {
            const p = le_u64(b);
            if (c_string(d, symbols, out, ti, p)) |s| return fmt.alloc_print(out, $"0x{p:x} {s}");
            return pointer_text(d, out, p);
        },
        .aggregate, .array, .other => {},
    }
    // 固定数组直接从父值的字节里预览，展开或取单个下标时再读取对应地址。
    if (depth <= 3) {
        if (array_info(symbols, out, ti)) |array| {
            const width = array.element.size as usize;
            const count = #min(#min(array.count as usize, 8), b.len / width);
            var text = List(u8).init(out);
            text.push('[');
            for i in [0..count) {
                if (i != 0) text.append_slice(", ");
                text.append_slice(format_value(
                    d, symbols, out, array.element, ti.target, b[i * width .. (i + 1) * width], depth + 1
                ));
            }
            if (count < array.count) text.append_slice(if (count == 0) "..." else ", ...");
            text.push(']');
            return text.to_owned_slice();
        }
    }
    if (ti.kind == .aggregate) {
        const fs = os_fields(symbols, out, type_index) catch &.{};
        const shape = shape_of(symbols, out, ti, fs);
        switch (shape) {
            .plain => {},
            .tagged => {
                if (active(symbols, out, fs, b)) |now| {
                    const m = now.member ?? return fmt.alloc_print(out, $".{now.name}");
                    const mt = os_type_info(symbols, out, m.type_index)
                        catch return fmt.alloc_print(out, $".{now.name}");
                    const at = fs[1].offset as usize + m.offset as usize;
                    const bytes = if (at <= b.len) b[at..#min(at + mt.size as usize, b.len)] else "";
                    const shown = format_value(d, symbols, out, mt, m.type_index, bytes, depth + 1);
                    return fmt.alloc_print(out, $".{now.name} = {shown}");
                }
            },
            .slice => {
                if (b.len == 16) return format_slice(d, symbols, out, ti, fs, b, depth);
            },
            .optional_ptr => {
                if (b.len >= 8) {
                    const p = le_u64(b[0..8]);
                    return if (p == 0) "null" else pointer_text(d, out, p);
                }
            },
            .optional, .error_union => {
                const at = fs[fs.len - 1].offset as usize; // has、err
                if (shape == .error_union and at + 2 <= b.len) {
                    const code = le_u64(b[at .. at + 2]);
                    if (code != 0) return error_name(symbols, out, fs[fs.len - 1].type_index, code);
                    if (fs.len == 1) return "ok"; // !void
                }
                if (!holds(shape, fs, b)) return "null";
                if (os_type_info(symbols, out, fs[0].type_index)) |vt| {
                    return format_value(d, symbols, out, vt, fs[0].type_index, part(b, fs[0], vt), depth);
                } else |_| {}
            },
        }
        if (depth == 0) { // std 的容器：最外面这一层照装着的东西显示
            if (container_text(d, symbols, out, ti, fs, b)) |shown| return shown;
        }
        if (depth < 3 and fs.len != 0) return format_fields(d, symbols, out, fs, b, depth);
    }
    var hex = List(u8).init(out);
    defer hex.deinit();
    const shown = #min(b.len, 16);
    for x in b[0..shown] {
        const digits = "0123456789abcdef";
        hex.push(digits[x >> 4]);
        hex.push(digits[x & 15]);
    }
    const dots = if (b.len > 16) "..." else "";
    return fmt.alloc_print(out, $"{b.len} bytes: {hex.items}{dots}");
}

fn format_fields(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8, depth: u32
) []const u8 {
    var txt = List(u8).init(out);
    txt.append_slice("{ ");
    for f, i in fs, [0..) {
        const fti = os_type_info(symbols, out, f.type_index) catch continue;
        var shown: []const u8 = "?";
        if (f.bit_size != 0) {
            if (bit_value(b, f, fti.kind == .signed)) |bits| {
                var storage: [8]u8 = undefined;
                mem.write(u64, &storage, bits, .little);
                const n = #min(#max(fti.size, 1), 8) as usize;
                shown = format_value(d, symbols, out, fti, f.type_index, storage[0..n], depth + 1);
            }
        } else if (f.offset as usize <= b.len) {
            shown = format_value(d, symbols, out, fti, f.type_index, part(b, f, fti), depth + 1);
        }
        if (i != 0) txt.append_slice(", ");
        txt.append_slice(f.name);
        txt.append_slice(" = ");
        txt.append_slice(shown);
    }
    txt.append_slice(" }");
    return txt.to_owned_slice();
}

// ---------------------------------------------------------------- std 的容器
// 按类型的全名认（同 runtime/basalt_lldb.py 给 LLDB 的格式化器）：List / RawList 显示成里面装着的（items 那个切片的样子），
// Deque 从头到尾按顺序列，HashMap 显示成 len=3 { 键: 值, … }，Set 显示成 len=3 { 键, … }（头 4 个）。只在最外面一层（一个变量、p 出来的值）这样显示：
// 展开、取字段（p m.count）看到的还是它自己的字段。认不出、读不到是 null（照普通结构体显示）

fn field_named(fs: []const Field, name: []const u8) ?Field {
    for f in fs { if (f.name == name) return f; }
    return null;
}

fn container_text(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, fs: []const Field, b: []const u8
) ?[]const u8 {
    const home = "std.core.collections.";
    if (!ti.name.starts_with(home)) return null;
    const name = ti.name[home.len..];
    if (name.starts_with("list.List(") or name.starts_with("list.RawList(")) {
        const items = field_named(fs, "items") ?? return null;
        const it = os_type_info(symbols, out, items.type_index) catch return null;
        const bytes = part(b, items, it);
        if (bytes.len != 16) return null;
        if (le_u64(bytes[8..16]) == 0) return "len=0";
        return format_slice(d, symbols, out, it, os_fields(symbols, out, items.type_index) catch return null, bytes, 0);
    }
    if (name.starts_with("deque.Deque(")) return deque_text(d, symbols, out, fs, b);
    if (name.starts_with("hash_map.HashMap(")) return map_text(d, symbols, out, fs, b, false);
    if (name.starts_with("hash_map.Set(")) {
        const m = field_named(fs, "map") ?? return null;
        const mt = os_type_info(symbols, out, m.type_index) catch return null;
        return map_text(d, symbols, out, os_fields(symbols, out, m.type_index) catch return null, part(b, m, mt), true);
    }
    return null;
}

// Deque：从头到尾按顺序（不是缓冲区里的样子）。容量是 2 的幂，下标按位与回绕（deque.bsl）
fn deque_text(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const buf = field_named(fs, "buf") ?? return null;
    const head = field_named(fs, "head") ?? return null;
    const count = field_named(fs, "count") ?? return null;
    if (buf.offset as usize + 16 > b.len or head.offset as usize + 8 > b.len or count.offset as usize + 8 > b.len)
        return null;
    const total = le_u64(b[count.offset as usize ..][0..8]);
    if (total == 0) return "len=0";
    const cap = le_u64(b[buf.offset as usize + 8 ..][0..8]);
    const at = le_u64(b[buf.offset as usize ..][0..8]);
    const first = le_u64(b[head.offset as usize ..][0..8]);
    if (cap == 0 or cap & (cap - 1) != 0 or total > cap) return null;
    const st = os_fields(symbols, out, buf.type_index) catch return null;
    if (st.len == 0) return null;
    const pt = os_type_info(symbols, out, st[0].type_index) catch return null;
    const et = os_type_info(symbols, out, pt.target) catch return null;
    if (et.size == 0 or et.size > 1024) return null;
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={total} ["));
    var shown: u64 = 0;
    while (shown < #min(total, 8) and text.items.len < 200) {
        const slot = (first + shown) & (cap - 1);
        const item = os_read(d, out, at + slot * et.size as u64, et.size as usize) catch break;
        if (item.len != et.size as usize) break;
        if (shown != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, et, pt.target, item, 1));
        shown += 1;
    }
    if (shown == 0) return null;
    text.append_slice(if (shown < total) ", ...]" else "]");
    return text.to_owned_slice();
}

// HashMap 的格子：ctrl 里每个字节管一个格子，最高位是 0 的有东西（空 0x80、删过 0xfe；hash_map.bsl）
fn map_text(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8, keys_only: bool
) ?[]const u8 {
    const ctrl = field_named(fs, "ctrl") ?? return null;
    const slots = field_named(fs, "slots") ?? return null;
    const count = field_named(fs, "count") ?? return null;
    if (ctrl.offset as usize + 16 > b.len or slots.offset as usize + 16 > b.len or count.offset as usize + 8 > b.len)
        return null;
    const total = le_u64(b[count.offset as usize ..][0..8]);
    if (total == 0) return "len=0";
    const groups = le_u64(b[ctrl.offset as usize + 8 ..][0..8]);
    const cells = le_u64(b[slots.offset as usize + 8 ..][0..8]);
    const at = le_u64(b[slots.offset as usize ..][0..8]);
    if (cells == 0 or cells > 0xffff_ffff or groups > 0x1fff_ffff) return null;
    // 格子的类型：slots 是切片，它的 ptr 指着 Entry(K, V)
    const st = os_fields(symbols, out, slots.type_index) catch return null;
    if (st.len == 0) return null;
    const pt = os_type_info(symbols, out, st[0].type_index) catch return null;
    const et = os_type_info(symbols, out, pt.target) catch return null;
    const efs = os_fields(symbols, out, pt.target) catch return null;
    const key = field_named(efs, "key") ?? return null;
    const kt = os_type_info(symbols, out, key.type_index) catch return null;
    if (et.size == 0 or et.size > 1024) return null;
    const look = #min(#min(cells, groups * 8), 4096) as usize; // 头这么多个格子里找
    const marks = os_read(d, out, le_u64(b[ctrl.offset as usize ..][0..8]), look) catch return null;
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={total} {{ "));
    var shown: u64 = 0;
    for mark, i in marks, [0..) {
        if (mark & 0x80 != 0) continue;
        if (shown == 4 or text.items.len > 200) break;
        const cell = os_read(d, out, at + i as u64 * et.size as u64, et.size as usize) catch break;
        if (cell.len != et.size as usize) break;
        if (shown != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, kt, key.type_index, part(cell, key, kt), 1));
        if (!keys_only) {
            if (field_named(efs, "value")) |value| {
                const vt = os_type_info(symbols, out, value.type_index) catch break;
                text.append_slice(": ");
                text.append_slice(format_value(d, symbols, out, vt, value.type_index, part(cell, value, vt), 1));
            }
        }
        shown += 1;
    }
    if (shown == 0) return null;
    text.append_slice(if (shown < total) ", ... }" else " }");
    return text.to_owned_slice();
}

// 切片 []T：[]u8 当字符串读出来；元素是数的列出头几个；别的只写长度和地址
fn format_slice(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, fs: []const Field, b: []const u8, depth: u32
) []const u8 {
    const p = le_u64(b[0..8]);
    const n = le_u64(b[8..16]);
    const one = !ti.name[1..].contains("["); // [][]u8 是一串切片，不是字符串
    if (one and (ti.name.ends_with("]u8") or ti.name.ends_with("]const u8"))) {
        const want = #min(n, 64) as usize;
        const more = if (n > 64) "..." else "";
        const s = os_read(d, out, p, want) catch "";
        if (s.len != 0 or n == 0) return fmt.alloc_print(out, $"{in_quotes(out, s)}{more} len={n}");
    }
    if (depth <= 1 and n != 0 and p != 0) {
        if (scalar_items(d, symbols, out, fs, p, n, depth)) |items| return fmt.alloc_print(out, $"len={n} {items}");
    }
    if (depth == 0 and n != 0 and p != 0) { // 最外面这一层的（一个变量、p 出来的值）：别的元素也列头几个
        if (other_items(d, symbols, out, fs, p, n)) |items| return fmt.alloc_print(out, $"len={n} {items}");
    }
    return fmt.alloc_print(out, $"len={n} ptr=0x{p:x}");
}

// 元素是结构体、联合、切片……的切片：头几个照各自的样子写出来（最多 4 个，写到两百来个字就停）；读不到是 null
fn other_items(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, p: u64, n: u64) ?[]const u8 {
    const pt = os_type_info(symbols, out, fs[0].type_index) catch return null;
    if (pt.target == 0) return null;
    const et = os_type_info(symbols, out, pt.target) catch return null;
    if (et.size == 0 or et.size > 1024 or n > 0xffff_ffff) return null; // 长得不像话的多半是还没赋值的变量
    const width = et.size as usize;
    var text = List(u8).init(out);
    text.push('[');
    var shown: u64 = 0;
    while (shown < #min(n, 4) and text.items.len < 200) {
        const item = os_read(d, out, p + shown * width as u64, width) catch break;
        if (item.len != width) break;
        if (shown != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, et, pt.target, item, 1));
        shown += 1;
    }
    if (shown == 0) return null;
    text.append_slice(if (shown < n) ", ...]" else "]");
    return text.to_owned_slice();
}

// 元素是数（整数、小数、布尔、枚举、指针）的切片：头几个写成 [1, 2, 3]；不是、读不到是 null
fn scalar_items(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, p: u64, n: u64, depth: u32
) ?[]const u8 {
    const pt = os_type_info(symbols, out, fs[0].type_index) catch return null;
    if (pt.target == 0) return null;
    const et = os_type_info(symbols, out, pt.target) catch return null;
    if (!is_scalar(et.kind) or et.size == 0 or et.size > 8) return null;
    const count = #min(n, 8) as usize;
    const width = et.size as usize;
    const items = os_read(d, out, p, count * width) catch return null;
    if (items.len != count * width) return null;
    var text = List(u8).init(out);
    text.push('[');
    for i in [0..count) {
        if (i != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, et, pt.target, items[i * width .. (i + 1) * width], depth + 1));
    }
    text.append_slice(if (count as u64 < n) ", ...]" else "]");
    return text.to_owned_slice();
}

// ---------------------------------------------------------------- 展开

// 这个值里面包着的那个：指针指着的、可空里有的、没出错时的值。没有（空的、出错了、读不到）是 null
fn inner(d: *Debugger, out: mem.Allocator, name: []const u8, v: ValueRef) ?LocalValue {
    if (v.element != 0) return null;
    const ti = os_type_info(v.symbols, out, v.type_index) catch return null;
    if (ti.kind == .pointer) {
        var p = v.pointee;
        if (v.address != 0) {
            var raw: [8]u8 = undefined;
            if (!os_mem_read(d, v.address, &raw)) return null;
            p = le_u64(&raw);
        }
        return pointee(d, out, name, v.symbols, ti, p);
    }
    if (ti.kind != .aggregate or v.address == 0) return null;
    const fs = os_fields(v.symbols, out, v.type_index) catch return null;
    const shape = shape_of(v.symbols, out, ti, fs);
    if (shape == .plain or shape == .slice) return null;
    if (shape == .tagged) return variant(d, out, v, fs);
    var raw: [16]u8 = undefined;
    const flag = fs[fs.len - 1];
    const at = flag.offset as usize;
    if (shape == .optional_ptr) {
        if (!os_mem_read(d, v.address, raw[0..8])) return null;
        const pt = os_type_info(v.symbols, out, fs[0].type_index) catch return null;
        return pointee(d, out, name, v.symbols, pt, le_u64(raw[0..8]));
    }
    // has、err 在值的后面：只读它（值可能很大）
    const width: usize = if (shape == .optional) 1 else 2;
    if (fs.len != 2 or at + width > v.size or !os_mem_read(d, v.address +% flag.offset, raw[0..width])) return null;
    if ((le_u64(raw[0..width]) != 0) != (shape == .optional)) return null;
    const vt = os_type_info(v.symbols, out, fs[0].type_index) catch return null;
    return read_value(d, v.symbols, out, name, false, v.address +% fs[0].offset, vt, fs[0].type_index);
}

// 带标签的联合此刻的变体带的值（名字是变体的名字）；不带值的变体是 null
fn variant(d: *Debugger, out: mem.Allocator, v: ValueRef, fs: []const Field) ?LocalValue {
    var raw: [8]u8 = undefined; // 标签在最前面，最多 8 个字节
    const n = #min(v.size, 8) as usize;
    if (!os_mem_read(d, v.address, raw[0..n])) return null;
    const now = active(v.symbols, out, fs, raw[0..n]) ?? return null;
    const m = now.member ?? return null;
    const ti = os_type_info(v.symbols, out, m.type_index) catch return null;
    return read_value(d, v.symbols, out, m.name, false, v.address +% fs[1].offset +% m.offset, ti, m.type_index);
}

fn pointee(d: *Debugger, out: mem.Allocator, name: []const u8, symbols: *Symbols, ptr: TypeInfo, p: u64) ?LocalValue {
    if (p == 0 or ptr.target == 0) return null;
    const ti = os_type_info(symbols, out, ptr.target) catch return null;
    if (ti.size == 0) return null;
    return read_value(d, symbols, out, name, false, p, ti, ptr.target);
}

// 按调试信息里的偏移和类型读这一层自己的字段，不解析展示给人的字符串。
fn fields_of(d: *Debugger, out: mem.Allocator, parent: ValueRef) ![]LocalValue {
    const fields = try os_fields(parent.symbols, out, parent.type_index);
    var values = List(LocalValue).init(out);
    for field in fields {
        const ti = os_type_info(parent.symbols, out, field.type_index) catch continue;
        if (field.bit_size != 0) {
            if (parent.address != 0) {
                if (bit_field(d, parent.symbols, out, parent.address, field, ti)) |v| values.push(v);
            }
            continue;
        }
        if (field.offset > parent.size or ti.size > parent.size - field.offset) continue;
        const addr = parent.address +% field.offset;
        if (addr < parent.address) continue;
        values.push(read_value(d, parent.symbols, out, field.name, false, addr, ti, field.type_index));
    }
    return values.to_owned_slice();
}

// 编辑器里点开一个值看到的：数组是元素，结构体是字段；指针、可空、错误联合直接给里面那个结构体的字段，
// 里面不是结构体（数、切片、又一层指针）时给一个叫 * 的孩子
pub fn value_children(d: *Debugger, out: mem.Allocator, parent: ValueRef) ![]LocalValue {
    if (parent.element != 0) return value_elements(d, out, parent, 0, 0);
    if (inner(d, out, "*", parent)) |x| {
        const ti = try os_type_info(x.ref.symbols, out, x.ref.type_index);
        const fs = os_fields(x.ref.symbols, out, x.ref.type_index) catch &.{};
        const plain = ti.kind == .aggregate and x.ref.count == 0 and shape_of(x.ref.symbols, out, ti, fs) == .plain;
        if (plain) return fields_of(d, out, x.ref);
        const one = mem.alloc(out, LocalValue, 1);
        one[0] = x;
        return one;
    }
    return fields_of(d, out, parent);
}

// 数组的地址和元素类型在引用中固定。切片保存的是头部地址，请求一页时重新读取一次。
fn indexed(d: *Debugger, out: mem.Allocator, parent: ValueRef) !Indexed {
    if (parent.count == 0) return error.not_found;
    if (parent.element != 0) {
        const ty = try os_type_info(parent.symbols, out, parent.element);
        if (ty.size == 0 or parent.size % ty.size != 0 or parent.size / ty.size != parent.count)
            return error.no_symbols;
        return .{ .address = parent.address, .element = parent.element, .ty };
    }
    const ti = try os_type_info(parent.symbols, out, parent.type_index);
    var header: [16]u8 = undefined;
    if (!os_mem_read(d, parent.address, &header)) return error.bad_state;
    if (le_u64(header[8..]) != parent.count) return error.bad_state;
    return slice_info(parent.symbols, out, ti, parent.type_index, &header) ?? return error.no_symbols;
}

// 只读取编辑器请求的页，单次最多 4096 项。
pub fn value_elements(
    d: *Debugger, out: mem.Allocator, parent: ValueRef, start: usize, count: usize
) ![]LocalValue {
    const available = (parent.count as usize) -| start;
    const n = if (count == 0) available else #min(count, available);
    if (n == 0) return &.{};
    if (n > 4096) return error.bad_state;
    const view = try indexed(d, out, parent);
    const values = mem.alloc(out, LocalValue, n);
    errdefer mem.free(out, values);
    for *v, i in values, [0..) { v.* = try view.read(d, out, parent.symbols, start + i); }
    return values;
}

// ---------------------------------------------------------------- 按路径取

const CondOp = enum { eq, ne, lt, le, gt, ge };

const ValuePath = struct {
    rest: []const u8,
    depth: u32 = 0,
    const Part = union(enum) { name: []const u8, index: usize };

    fn next(self: *ValuePath) !?Part {
        if (self.rest.len == 0) return null;
        if (self.depth >= 64) return error.bad_state;
        self.depth += 1;
        if (self.depth > 1) {
            if (self.rest[0] == '[') {
                const close = self.rest.index_of_byte(']') ?? return error.bad_state;
                const digits = self.rest[1..close];
                if (digits.len == 0) return error.bad_state;
                for c in digits { if (c < '0' or c > '9') return error.bad_state; }
                const index = fmt.parse_int(usize, digits, 10) catch return error.bad_state;
                self.rest = trim(self.rest[close + 1 ..]);
                return .{ .index = index };
            }
            if (self.rest[0] != '.') return error.bad_state;
            self.rest = trim(self.rest[1..]);
        }
        var end: usize = 0;
        for ch in self.rest {
            if (ch == '.' or ch == '[') break;
            if (ch == ']') return error.bad_state;
            end += 1;
        }
        const name = trim(self.rest[0..end]);
        if (name.len == 0) return error.bad_state;
        self.rest = self.rest[end..];
        return .{ .name = name };
    }
};

pub fn trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and s[a] == ' ') a += 1;
    while (b > a and s[b - 1] == ' ') b -= 1;
    return s[a..b];
}

// v.name：先在这一层自己的字段里找（s.len、maybe.has、shape.tag），没有就往里走一层再找（p.name、maybe.x、shape.w）；
// v.* v.? v.! 就是往里走一层
fn member(d: *Debugger, out: mem.Allocator, parent: LocalValue, name: []const u8) !LocalValue {
    if (name == "*" or name == "?" or name == "!") return inner(d, out, name, parent.ref) ?? return error.not_found;
    var cur = parent;
    for _ in [0..8) {
        if (cur.ref.element == 0) {
            const own = fields_of(d, out, cur.ref) catch &.{};
            for f in own { if (f.name == name) return f; }
        }
        const next = inner(d, out, cur.name, cur.ref) ?? return error.not_found;
        // 联合里的值叫变体的名字：shape.rect.w 和 shape.w 都行（别的几层往里走时名字不变）
        if (next.name == name and next.name != cur.name) return next;
        cur = next;
    }
    return error.not_found;
}

// v[i]：数组、切片的元素；指针照 C 的算法（指着数组、切片的先进去）
fn at_index(d: *Debugger, out: mem.Allocator, parent: LocalValue, index: usize) !LocalValue {
    var cur = parent;
    for _ in [0..8) {
        if (cur.ref.count != 0) {
            if (index >= cur.ref.count) return error.not_found;
            return (try indexed(d, out, cur.ref)).read(d, out, cur.ref.symbols, index);
        }
        const ti = try os_type_info(cur.ref.symbols, out, cur.ref.type_index);
        const next = inner(d, out, cur.name, cur.ref) ?? return error.not_found;
        if (ti.kind == .pointer and next.ref.count == 0) {
            const one = Indexed{
                .address = next.address, .element = next.ref.type_index,
                .ty = try os_type_info(next.ref.symbols, out, next.ref.type_index)
            };
            return one.read(d, out, next.ref.symbols, index);
        }
        cur = next;
    }
    return error.not_found;
}

// 命令行、条件断点和 DAP 共用只读求值。数组和切片只接受非负十进制常量下标。
pub fn value_at(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, expression: []const u8) !LocalValue {
    var path = ValuePath{ .rest = trim(expression) };
    var current: ?LocalValue = null;
    while (try path.next()) |step| {
        switch (step) {
            .index => |i| current = try at_index(d, out, current ?? return error.not_found, i),
            .name => |name| {
                if (current) |parent| {
                    current = try member(d, out, parent, name);
                    continue;
                }
                for v in vars {
                    if (v.name == name) {
                        current = v;
                        break;
                    }
                }
                if (current == null) { // 不是局部的：全局变量（名字本身可以带点：app.counter.x）
                    const g = d.global(out, trim(expression)) ?? return error.not_found;
                    current = g.value;
                    path.rest = trim(g.rest);
                }
            },
        }
    }
    return current ?? return error.not_found;
}

// ---------------------------------------------------------------- 算式和条件

// 算式里的一个数。枚举、指针当整数用
const Num = union(enum) {
    int: i64,
    float: f64,
    bool_: bool,

    fn whole(self: Num) ?i64 {
        return switch (self) {
            .int => |n| n,
            .bool_ => |yes| if (yes) 1 else 0,
            .float => null,
        };
    }

    fn real(self: Num) f64 {
        return switch (self) {
            .int => |n| n as f64,
            .bool_ => |yes| if (yes) 1.0 else 0.0,
            .float => |x| x,
        };
    }

    fn truthy(self: Num) bool {
        return switch (self) {
            .int => |n| n != 0,
            .bool_ => |yes| yes,
            .float => |x| x != 0,
        };
    }
};

fn name_char(ch: u8) bool {
    return ch >= '0' and ch <= '9' or ch >= 'a' and ch <= 'z' or ch >= 'A' and ch <= 'Z' or ch == '_' or ch >= 128;
}

// 算式：+ - * / %、括号、比较、! and or、as 数的类型、?? 和 catch（左边是空的 / 是个错误时用右边）。
// 整数带溢出检查；有一边是小数就按小数算
const Expression = struct {
    d: *Debugger,
    a: mem.Allocator,
    vars: ?[]const LocalValue, // null：只查写法（下断点时还没停在那一帧）
    rest: []const u8,

    fn take(self: *Expression, token: []const u8) bool {
        self.rest = trim(self.rest);
        if (!self.rest.starts_with(token)) return false;
        self.rest = self.rest[token.len..];
        return true;
    }

    // 一个词（and、or、as、catch）：后面不能紧跟着名字的字符
    fn take_word(self: *Expression, word: []const u8) bool {
        self.rest = trim(self.rest);
        if (!self.rest.starts_with(word)) return false;
        if (self.rest.len > word.len and name_char(self.rest[word.len])) return false;
        self.rest = self.rest[word.len..];
        return true;
    }

    // 开头的一串名字、点、下标（一个值的路径，或者一个数）
    fn word(self: *Expression) []const u8 {
        self.rest = trim(self.rest);
        var i: usize = 0;
        for ch in self.rest {
            if (!(name_char(ch) or ch == '.' or ch == '[' or ch == ']')) break;
            i += 1;
        }
        return self.rest[0..i];
    }

    fn atom(self: *Expression, depth: u32) !Num {
        if (depth >= 48) return error.bad_state;
        if (self.take("(")) {
            const n = try self.either(depth + 1);
            if (!self.take(")")) return error.bad_state;
            return n;
        }
        const w = self.word();
        if (w.len == 0) return error.bad_state;
        self.rest = self.rest[w.len..];
        if (w[0] >= '0' and w[0] <= '9') {
            if (fmt.parse_int(i64, w, 0)) |n| return .{ .int = n } else |_| {}
            return .{ .float = fmt.parse_float(f64, w) catch return error.bad_state };
        }
        if (w == "true") return .{ .bool_ = true };
        if (w == "false") return .{ .bool_ = false };
        if (w == "null") return .{ .int = 0 };
        if (self.vars == null) {
            var path = ValuePath{ .rest = w };
            while (try path.next()) |_| {}
            if (self.take("??") or self.take_word("catch")) _ = try self.unary(depth + 1);
            return .{ .int = 0 };
        }
        // 可空、指针、没出错的错误联合后面的数自己穿过去（maybe == 3）；空的是 0（p != null）
        var v = try value_at(self.d, self.a, self.vars.!, w);
        var got: ?Num = null;
        var failed = false; // 是个错误（!T 里装的是 error.x）
        for _ in [0..8) {
            if (float_of(self.d, v)) |x| {
                got = .{ .float = x };
                break;
            }
            if (v.number) |n| {
                got = if (v.type_name == "bool") Num{ .bool_ = n != 0 } else Num{ .int = n };
                break;
            }
            if (v.text == "null") break;
            if (v.text.starts_with("error.")) {
                failed = true;
                break;
            }
            v = inner(self.d, self.a, v.name, v.ref) ?? return error.bad_state;
        }
        if (self.take("??") or self.take_word("catch")) {
            const other = try self.unary(depth + 1);
            return got ?? other;
        }
        if (failed) return error.bad_state;
        return got ?? Num{ .int = 0 };
    }

    fn unary(self: *Expression, depth: u32) !Num {
        if (depth >= 48) return error.bad_state;
        self.rest = trim(self.rest);
        if (self.rest.starts_with("!") and !self.rest.starts_with("!=")) {
            self.rest = self.rest[1..];
            return .{ .bool_ = !(try self.unary(depth + 1)).truthy() };
        }
        if (self.take("-")) {
            const x = try self.unary(depth + 1);
            if (x == .float) return .{ .float = -x.float };
            return .{ .int = #checked_sub(0 as i64, x.whole().!) ?? return error.bad_state };
        }
        if (self.take("+")) return self.unary(depth + 1);
        var x = try self.atom(depth);
        while (self.take_word("as")) {
            const name = self.word();
            if (name.len == 0) return error.bad_state;
            self.rest = self.rest[name.len..];
            x = try cast(x, name);
        }
        return x;
    }

    fn product(self: *Expression, depth: u32) !Num {
        var x = try self.unary(depth);
        while (true) {
            const op: u8 = if (self.take("*")) '*'
                else if (self.take("/")) '/'
                else if (self.take("%")) '%'
                else return x;
            const y = try self.unary(depth);
            if (self.vars != null) x = try arith(op, x, y);
        }
    }

    fn sum(self: *Expression, depth: u32) !Num {
        var x = try self.product(depth);
        while (true) {
            const op: u8 = if (self.take("+")) '+' else if (self.take("-")) '-' else return x;
            const y = try self.product(depth);
            if (self.vars != null) x = try arith(op, x, y);
        }
    }

    // 值 == "文字" / .成员 / error.名字 / null：按名字和内容比（compare_named）。不是这种写法是 null，什么都没读走
    fn named(self: *Expression) !?bool {
        const left = self.word();
        if (left.len == 0 or (left[0] >= '0' and left[0] <= '9')) return null;
        var after = trim(self.rest[left.len..]);
        if (!after.starts_with("==") and !after.starts_with("!=")) return null;
        const op = after[0..2];
        after = trim(after[2..]);
        var n: usize = 0;
        if (after.starts_with("\"")) {
            n = (after[1..].index_of_byte('"') ?? return error.bad_state) + 2;
        } else if (after.starts_with("null") and (after.len == 4 or !name_char(after[4]))) {
            n = 4;
        } else if (after.starts_with("error.")
                or (after.len >= 2 and after[0] == '.' and !(after[1] >= '0' and after[1] <= '9'))) {
            n = if (after[0] == '.') 1 else 6;
            while (n < after.len and name_char(after[n])) n += 1;
        } else {
            return null;
        }
        const text = fmt.alloc_print(self.a, $"{left} {op} {after[0..n]}");
        const result = try compare_named(self.d, self.a, self.vars, text);
        if (result == .other) return null;
        self.rest = after[n..];
        return result == .yes;
    }

    fn compared(self: *Expression, depth: u32) !Num {
        if (try self.named()) |yes| return .{ .bool_ = yes };
        const x = try self.sum(depth);
        const op = if (self.take("==")) CondOp.eq
            else if (self.take("!=")) CondOp.ne
            else if (self.take("<=")) CondOp.le
            else if (self.take(">=")) CondOp.ge
            else if (self.take("<")) CondOp.lt
            else if (self.take(">")) CondOp.gt
            else return x;
        const y = try self.sum(depth);
        if (x == .float or y == .float) {
            const l = x.real();
            const r = y.real();
            return .{ .bool_ = switch (op) {
                .eq => l == r,
                .ne => l != r,
                .lt => l < r,
                .le => l <= r,
                .gt => l > r,
                .ge => l >= r,
            } };
        }
        const l = x.whole().!;
        const r = y.whole().!;
        return .{ .bool_ = switch (op) {
            .eq => l == r,
            .ne => l != r,
            .lt => l < r,
            .le => l <= r,
            .gt => l > r,
            .ge => l >= r,
        } };
    }

    fn both(self: *Expression, depth: u32) !Num {
        var x = try self.compared(depth);
        while (self.take_word("and")) {
            const y = try self.compared(depth);
            x = .{ .bool_ = x.truthy() and y.truthy() };
        }
        return x;
    }

    fn either(self: *Expression, depth: u32) !Num {
        var x = try self.both(depth);
        while (self.take_word("or")) {
            const y = try self.both(depth);
            x = .{ .bool_ = x.truthy() or y.truthy() };
        }
        return x;
    }

    // 整条算式：后面不能剩东西
    fn all(self: *Expression) !Num {
        const x = try self.either(0);
        if (trim(self.rest).len != 0) return error.bad_state;
        return x;
    }
};

fn arith(op: u8, x: Num, y: Num) !Num {
    if (x == .float or y == .float) {
        const l = x.real();
        const r = y.real();
        return .{ .float = switch (op) {
            '+' => l + r,
            '-' => l - r,
            '*' => l * r,
            '/' => l / r,
            else => l - #trunc(l / r) * r,
        } };
    }
    const l = x.whole().!;
    const r = y.whole().!;
    if ((op == '/' or op == '%') and (r == 0 or (l == -9223372036854775808 and r == -1))) return error.bad_state;
    return .{ .int = switch (op) {
        '+' => #checked_add(l, r) ?? return error.bad_state,
        '-' => #checked_sub(l, r) ?? return error.bad_state,
        '*' => #checked_mul(l, r) ?? return error.bad_state,
        '/' => l / r,
        else => l % r,
    } };
}

// x as 类型：小数的两种、各种宽度的整数（照那个宽度截、带不带符号）、bool
fn cast(x: Num, name: []const u8) !Num {
    if (name == "f64") return .{ .float = x.real() };
    if (name == "f32") return .{ .float = (x.real() as f32) as f64 };
    if (name == "bool") return .{ .bool_ = x.truthy() };
    var n: i64 = 0;
    switch (x) {
        .float => |f| {
            if (!(f > -9.2e18 and f < 9.2e18)) return error.bad_state; // 装不下、不是数
            n = #trunc(f) as i64;
        },
        else => n = x.whole().!,
    }
    if (name == "usize" or name == "isize" or name == "u64" or name == "i64") return .{ .int = n };
    if (name.len < 2 or (name[0] != 'i' and name[0] != 'u')) return error.bad_state;
    const bits = fmt.parse_int(u32, name[1..], 10) catch return error.bad_state;
    if (bits == 0 or bits > 64) return error.bad_state;
    if (bits == 64) return .{ .int = n };
    const low = #bit_cast(u64, n) & (((1 as u64) << (bits as u64)) - 1);
    if (name[0] == 'i' and (low >> ((bits - 1) as u64)) & 1 != 0)
        return .{ .int = #bit_cast(i64, low | ~(((1 as u64) << (bits as u64)) - 1)) };
    return .{ .int = #bit_cast(i64, low) };
}

// 小数的值：在内存里的照字节读（显示的文字不够准），在寄存器里的照显示的文字解析；不是小数是 null
fn float_of(d: *Debugger, v: LocalValue) ?f64 {
    if (v.type_name != "f64" and v.type_name != "f32") return null;
    if (v.address != 0 and !v.in_register) {
        var raw: [8]u8 = undefined;
        const n: usize = if (v.type_name == "f32") 4 else 8;
        if (os_mem_read(d, v.address, raw[0..n])) {
            if (n == 4) return #bit_cast(f32, mem.read(u32, &raw, .little)) as f64;
            return #bit_cast(f64, mem.read(u64, &raw, .little));
        }
    }
    return fmt.parse_float(f64, v.text) catch null;
}

// 值 == "文字"、值 == .成员、值 == error.名字、值 == null（!= 一样）：按名字和内容比，不是整数的算式。
// other：不是这种写法；unknown：vars 是 null，只查了写法
const Named = enum { other, unknown, yes, no };

fn compare_named(d: *Debugger, a: mem.Allocator, vars: ?[]const LocalValue, text: []const u8) !Named {
    var at: ?usize = null;
    for i in [0 .. text.len -| 1) {
        if (text[i + 1] == '=' and (text[i] == '=' or text[i] == '!')) {
            at = i;
            break;
        }
    }
    const op = at ?? return .other;
    const right = trim(text[op + 2 ..]);
    const quoted = right.len >= 2 and right[0] == '"' and right[right.len - 1] == '"';
    const dotted = right.len >= 2 and right[0] == '.' and !(right[1] >= '0' and right[1] <= '9');
    if (!quoted and !dotted and right != "null" and !right.starts_with("error.")) return .other;
    const left = trim(text[0..op]);
    var path = ValuePath{ .rest = left };
    while (try path.next()) |_| {}
    var v = try value_at(d, a, vars ?? return .unknown, left);
    var same = false;
    for _ in [0..8) {
        if (quoted) {
            if (v.type_name.starts_with("[") and v.type_name.ends_with("u8")) {
                same = try text_equals(d, a, v, right[1 .. right.len - 1]);
                break;
            }
        } else if (right == "null") {
            same = v.text == "null" or v.text == "0x0";
            break;
        } else if (v.text == right or (v.text.starts_with(right) and v.text[right.len..].starts_with(" = "))) {
            same = true; // 联合写成 .rect = { … }：只比变体的名字
            break;
        }
        v = inner(d, a, v.name, v.ref) ?? break;
    }
    return if (same == (text[op] == '=')) .yes else .no;
}

// 被调试程序里的 []u8 和一段文字一样不一样（整段读出来比：显示的文字只有头 64 个字节）
fn text_equals(d: *Debugger, a: mem.Allocator, v: LocalValue, want: []const u8) !bool {
    if (v.address == 0) return v.text == fmt.alloc_print(a, $"\"{want}\" len={want.len}"); // 在寄存器里：只有显示的文字
    var header: [16]u8 = undefined;
    if (!os_mem_read(d, v.address, &header)) return error.bad_state;
    if (le_u64(header[8..]) != want.len) return false;
    if (want.len == 0) return true;
    const got = try os_read(d, a, le_u64(header[0..8]), want.len);
    return got == want;
}

/// 断点的条件成立不成立：一条算式（n % 2 == 0、p != null、i > 3 and !done、x * 0.5 < limit），里面可以拿值和文字、枚举成员、
/// 错误的名字比（field == "mail"、color != .blue、r == error.too_big）。不是 0 / false 就是成立。
/// vars 是 null 时只查写法（下断点时还没停在那一帧），结果是 null
pub fn condition(d: *Debugger, a: mem.Allocator, vars: ?[]const LocalValue, text: []const u8) !?bool {
    var expr = Expression{ .d, .a, .vars, .rest = text };
    const result = try expr.all();
    return if (vars == null) null else result.truthy();
}

// 先当成一个值的路径（p.name）；再看是不是切出一段（xs[1..3]）；都不是就当算式（name == "x"、n + 1、i >= 3、w * 0.5）
pub fn evaluate_text(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !Evaluation {
    if (value_at(d, out, vars, input)) |v| {
        return .{ .text = v.text, .type_name = v.type_name, .local = v };
    } else |_| {}
    if (try part_of(d, out, vars, trim(input))) |shown| return shown;
    var expr = Expression{ .d, .a = out, .vars, .rest = input };
    return switch (try expr.all()) {
        .int => |n| .{ .text = fmt.alloc_print(out, $"{n}"), .type_name = "i64" },
        .float => |x| .{ .text = fmt.alloc_print(out, $"{x}"), .type_name = "f64" },
        .bool_ => |yes| .{ .text = if (yes) "true" else "false", .type_name = "bool" },
    };
}

// xs[a..b]、xs[a..]、xs[..b]：数组、切片里的一段，元素一个个列出来（一次最多 64 个）；不是这种写法是 null
fn part_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Evaluation {
    if (!input.ends_with("]")) return null;
    var open: ?usize = null;
    for ch, i in input, [0..) { if (ch == '[') open = i; }
    const at = open ?? return null;
    const inside = input[at + 1 .. input.len - 1];
    const dots = inside.index_of("..") ?? return null;
    var whole = try value_at(d, out, vars, input[0..at]);
    for _ in [0..8) { // 指针、可空里面的数组、切片
        if (whole.ref.count != 0) break;
        whole = inner(d, out, whole.name, whole.ref) ?? return error.not_found;
    }
    const total = whole.ref.count as usize;
    const from_text = trim(inside[0..dots]);
    const to_text = trim(inside[dots + 2 ..]);
    const from = if (from_text.len == 0) 0 else fmt.parse_int(usize, from_text, 10) catch return error.bad_state;
    const to = if (to_text.len == 0) total else fmt.parse_int(usize, to_text, 10) catch return error.bad_state;
    if (from > to or to > total) return error.not_found;
    const shown = #min(to - from, 64);
    var text = List(u8).init(out);
    text.push('[');
    if (shown != 0) {
        const items = try value_elements(d, out, whole.ref, from, shown);
        for v, i in items, [0..) {
            if (i != 0) text.append_slice(", ");
            text.append_slice(v.text);
        }
    }
    text.append_slice(if (shown < to - from) ", ...]" else "]");
    return .{ .text = text.to_owned_slice(), .type_name = whole.type_name };
}

// ---------------------------------------------------------------- 改值

/// 把被调试程序里的一个值改掉，返回改完以后重新读出来的。能改的是整数、布尔、枚举、指针、浮点，和装着它们的可空
/// （?T 写 null 就是没有值，写别的就是有值）。text 是算式（n + 1、别的变量）、true / false、.成员、null、小数。
/// 值在内存里、在最里面那一帧的寄存器里、是位域的都能改；优化掉的、外层帧的寄存器里的、拆在两个寄存器里的改不了
/// （error.read_only）；装不下是 error.out_of_range；结构体、切片、联合整个改不了（error.unsupported），一个字段一个字段地改
pub fn assign_value(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, v: LocalValue, text: []const u8
) !LocalValue {
    const r = v.ref;
    if (v.lost) return error.read_only;
    const want = trim(text);
    const ti = try os_type_info(r.symbols, out, r.type_index);
    if (v.reg) |place| {
        // 列出来以后换了线程、走过了：那个寄存器里已经是别的东西
        if (place.tid != d.tid) return error.read_only;
        const n = ti.size as usize;
        if (n == 0 or n > 8) return error.unsupported;
        const whole = widened(
            place.whole, try encode(d, out, vars, r.symbols, ti, r.type_index, want), n, ti.kind == .signed
        );
        try os_set_reg(d, place.index, whole);
        return register_value(d, r.symbols, out, v.name, v.is_param, ti, r.type_index, whole, place.index);
    }
    if (v.bits) |place| {
        const value = try encode(d, out, vars, r.symbols, ti, r.type_index, want);
        if (!fits_bits(value, place.count, ti)) return error.out_of_range;
        var raw: [9]u8 = undefined;
        const n = (place.shift as usize + place.count as usize + 7) / 8;
        if (n > raw.len or !os_mem_read(d, place.addr, raw[0..n])) return error.read_only;
        for i in [0 .. place.count as usize) {
            const at = place.shift as usize + i;
            const one: u8 = (1 as u8) << #trunc(u3, at % 8);
            if (value >> #trunc(u6, i) & 1 != 0) raw[at / 8] |= one else raw[at / 8] &= ~one;
        }
        try os_poke(d, place.addr, raw[0..n]);
        const f = Field{ .name = v.name, .type_index = r.type_index, .offset = 0, .bit_size = place.count,
            .bit_offset = place.shift };
        return bit_field(d, r.symbols, out, place.addr, f, ti) ?? return error.read_only;
    }
    if (v.address == 0 or v.in_register) return error.read_only;
    var at = v.address;
    var scalar = ti;
    var scalar_index = r.type_index;
    var has: ?u64 = null; // 可空的 has 在哪
    if (ti.kind == .aggregate) {
        const fs = try os_fields(r.symbols, out, r.type_index);
        const shape = shape_of(r.symbols, out, ti, fs);
        if (shape != .optional and shape != .optional_ptr) return error.unsupported;
        scalar_index = fs[0].type_index;
        scalar = try os_type_info(r.symbols, out, scalar_index);
        at +%= fs[0].offset;
        if (shape == .optional) has = v.address +% fs[1].offset;
    }
    const empty = has != null and want == "null";
    if (!empty) {
        const n = scalar.size as usize;
        if (n == 0 or n > 8) return error.unsupported;
        var bytes: [8]u8 = undefined;
        mem.write(u64, &bytes, try encode(d, out, vars, r.symbols, scalar, scalar_index, want), .little);
        try os_poke(d, at, bytes[0..n]);
    }
    if (has) |flag| try os_poke(d, flag, &.{if (empty) 0 else 1});
    return read_value(d, r.symbols, out, v.name, v.is_param, v.address, ti, r.type_index);
}

// 寄存器比值宽时高位怎么补：照原来的样子——带符号的、原来就是符号扩展的照新值的符号补，原来高位是零的补零，
// 都不是就不动高位。优化过的代码会直接拿整个寄存器当下标用，补错了程序就跑偏
fn widened(old: u64, new: u64, n: usize, signed: bool) u64 {
    if (n >= 8) return new;
    const mask = ((1 as u64) << #trunc(u6, n * 8)) - 1;
    const top = (1 as u64) << #trunc(u6, n * 8 - 1);
    const low = new & mask;
    const was = old & mask;
    const extended = old == (if (was & top != 0) was | ~mask else was);
    if (signed and extended) return if (low & top != 0) low | ~mask else low;
    if (old == was) return low;
    if (extended) return if (low & top != 0) low | ~mask else low;
    return old & ~mask | low;
}

// encode 出来的值（按 ti 的大小截过）放不放得进 count 位的位域
fn fits_bits(value: u64, count: u8, ti: TypeInfo) bool {
    if (count >= 64) return true;
    const mask = ((1 as u64) << #trunc(u6, count)) - 1;
    const low = value & mask;
    if (ti.kind != .signed or low >> #trunc(u6, count - 1) & 1 == 0) return value == low;
    const width: u64 = if (ti.size >= 8) ~(0 as u64) else ((1 as u64) << #trunc(u6, ti.size * 8)) - 1;
    return value == (low | ~mask) & width;
}

/// assign_value 出的错给人看的说法
pub fn assign_problem(e: anyerror) []const u8 {
    if (e == error.read_only)
        return "can't change it here: it was optimized out, or it lives in a register of an outer frame";
    if (e == error.out_of_range) return "the value doesn't fit in this type";
    if (e == error.unsupported)
        return "only numbers, booleans, enum members and pointers can be set; set the fields one by one";
    if (e == error.not_found) return "no such enum member or variable";
    return "invalid value (write a number, an expression, true / false, .member or null)";
}

// 写的值按类型变成那几个字节（小端，放在 u64 的低位）
pub fn encode(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, symbols: *Symbols, ti: TypeInfo, index: u32,
    text: []const u8
) !u64 {
    switch (ti.kind) {
        .float => {
            var fx = Expression{ .d, .a = out, .vars, .rest = text }; // 小数也能写算式（w * 2、别的变量）
            const x = (try fx.all()).real();
            if (ti.size == 8) return #bit_cast(u64, x);
            if (ti.size == 4) return #bit_cast(u32, x as f32) as u64;
            return error.unsupported; // f16 / f80 / f128
        },
        .boolean => {
            if (text == "true") return 1;
            if (text == "false") return 0;
        },
        .enumeration => {
            if (text.len > 1 and text[0] == '.')
                return os_enum_value(symbols, index, text[1..]) ?? return error.not_found;
        },
        .pointer => {
            if (text == "null") return 0;
        },
        .signed, .unsigned => {},
        else => return error.unsupported,
    }
    var expr = Expression{ .d, .a = out, .vars, .rest = text };
    const n = (try expr.all()).whole() ?? return error.bad_state; // 小数不往整数里放：先写 as
    if (ti.kind == .boolean) return if (n != 0) 1 else 0;
    if (ti.size >= 8) return #bit_cast(u64, n);
    const bits: u6 = #trunc(u6, ti.size * 8);
    const top: i64 = (1 as i64) << bits; // 2 的 bits 次方
    const lo: i64 = if (ti.kind == .signed) -(top >> 1) else 0;
    const hi: i64 = if (ti.kind == .signed) (top >> 1) - 1 else top - 1;
    if (n < lo or n > hi) return error.out_of_range;
    return #bit_cast(u64, n) & #bit_cast(u64, top - 1);
}

// ---------------------------------------------------------------- 测试

test "调试器：改寄存器里的值时高位照原来的样子补，位域装不下的认得出" {
    try #expect(widened(4, 0xffff_fffe, 4, true) == 0xffff_ffff_ffff_fffe); // i32 的 4 改成 -2：符号扩展
    try #expect(widened(4, 0xffff_fffe, 4, false) == 0xffff_fffe); // u32：高位是零
    try #expect(widened(0xffff_ffff_ffff_fffc, 5, 4, false) == 5); // 原来是符号扩展出来的，照新值的符号
    try #expect(widened(0x1234_5678_0000_0004, 9, 4, true) == 0x1234_5678_0000_0009); // 高位是别的东西：不动
    try #expect(widened(0xff, 0x100, 8, false) == 0x100);
    const byte = TypeInfo{ .name = "u8", .size = 1, .kind = .unsigned };
    const small = TypeInfo{ .name = "i8", .size = 1, .kind = .signed };
    try #expect(fits_bits(63, 6, byte) and !fits_bits(64, 6, byte));
    try #expect(fits_bits(0xfc, 3, small) and fits_bits(3, 3, small)); // -4、3
    try #expect(!fits_bits(4, 3, small) and !fits_bits(0xfb, 3, small)); // 4、-5
}

test "调试器：字段和定长数组下标只接受非负十进制整数" {
    var path = ValuePath{ .rest = "table[12][0].id" };
    try #expect((try path.next()).!.name == "table");
    try #expect((try path.next()).!.index == 12);
    try #expect((try path.next()).!.index == 0);
    try #expect((try path.next()).!.name == "id");
    try #expect((try path.next()) == null);
    for text in ([_][]const u8{ "x[-1]", "x[]", "x[3", "x.[1]", "x..y", "x[18446744073709551616]" }) {
        var invalid = ValuePath{ .rest = text };
        _ = try invalid.next();
        try #expect_error(error.bad_state, invalid.next());
    }
}

test "调试器：位域从几个字节里抠出来，带符号的扩展" {
    const bytes = [_]u8{ 0b1010_0110, 0xff, 0x01 };
    const at = |offset: u16, size: u8| => Field{
        .name = "",
        .type_index = 0,
        .offset = 0,
        .bit_size = size,
        .bit_offset = offset
    };
    try #expect(bit_value(&bytes, at(0, 1), false).! == 0 and bit_value(&bytes, at(1, 2), false).! == 3);
    try #expect(bit_value(&bytes, at(2, 6), false).! == 0b101001
        and bit_value(&bytes, at(5, 3), true).! == ~(2 as u64));
    try #expect(bit_value(&bytes, at(4, 13), false).! == 0x1ffa and bit_value(&bytes, at(20, 8), false) == null);
}
