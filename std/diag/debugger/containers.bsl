//*
std 的容器、时间在调试器里照装着的东西、给人看的样子显示（format_value 问这里）。
按类型的全名认（同 runtime/basalt_lldb.py 给 LLDB 的格式化器）：List / RawList 显示成里面装着的（items 那个切片的样子），
Deque 从头到尾按顺序列，EnumArray、EnumSet 写成员的名字，HashMap、SortedMap 显示成 len=3 { 键: 值, … }，Set、SortedSet 显示成 len=3 { 键, … }（头 4 个）；Atomic 是里面的值，
Shared、Locked 是里面的值，Duration、DateTime、Date 是打印出来的样子。指针指着的、结构体的字段里的也这样；展开、取字段（p m.count）看到的还是它自己的字段。
认不出、读不到是 null（照普通结构体显示）
*//

import std.core.mem;
import std.core.fmt;
import std.core.time;
import std.core.collections.{List};
import ..sym.frame.{TypeInfo, Field};

fn field_named(fs: []const Field, name: []const u8) ?Field {
    for f in fs { if (f.name == name) return f; }
    return null;
}

/// 一行就写完的（日期、时长、十进制）：套得再深也照写，不省成 { … }
pub fn one_line(name: []const u8) bool {
    return name in .{ "d64", "d128", "d256", "d512" } or name.starts_with("std.core.time.");
}

pub fn std_text(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, ti: TypeInfo, fs: []const Field, b: []const u8, depth: u32
) ?[]const u8 {
    switch (ti.name) { // 十进制记成按 64 位一段的结构体（selfhost/llvm/debug.bsl 的 decimal_md）
        "d64" => return printed(d64, out, b),
        "d128" => return printed(d128, out, b),
        "d256" => return printed(d256, out, b),
        "d512" => return printed(d512, out, b),
        else => {}
    }
    if (ti.name.starts_with("std.thread.sync.Locked(") or ti.name.starts_with("std.thread.sync.RwLocked(")) { // 锁着的说一声
        const value = field_named(fs, "value") ?? return null;
        const lock = field_named(fs, "l") ?? return null;
        const vt = os_type_info(symbols, out, value.type_index) catch return null;
        const lt = os_type_info(symbols, out, lock.type_index) catch return null;
        const shown = format_value(d, symbols, out, vt, value.type_index, part(b, value, vt), depth);
        return if (part(b, lock, lt).any(|x| => x != 0)) fmt.alloc_print(out, $"{shown} (locked)") else shown;
    }
    if (!ti.name.starts_with("std.core.")) return null;
    if (ti.name.starts_with("std.core.mem.shared.Shared(")) { // 几处一起拿着的：里头的值、现在几份
        const box = field_named(fs, "box") ?? return null;
        const pt = os_type_info(symbols, out, box.type_index) catch return null;
        const at = le_u64(part(b, box, pt));
        const bt = os_type_info(symbols, out, pt.target) catch return null;
        const inside = os_fields(symbols, out, pt.target) catch return null;
        const bytes = os_read(d, out, at, bt.size as usize) catch return null;
        const value = field_named(inside, "value") ?? return null;
        const count = field_named(inside, "count") ?? return null;
        const vt = os_type_info(symbols, out, value.type_index) catch return null;
        if (count.offset as usize + 4 > bytes.len) return null;
        const n = mem.read(u32, bytes[count.offset as usize ..].ptr, .little);
        return fmt.alloc_print(
            out, $"{format_value(d, symbols, out, vt, value.type_index, part(bytes, value, vt), depth)} (shared by {n})"
        );
    }
    if (ti.name.starts_with("std.core.atomic.Atomic(")) {
        const raw = field_named(fs, "raw") ?? return null;
        const rt = os_type_info(symbols, out, raw.type_index) catch return null;
        return format_value(d, symbols, out, rt, raw.type_index, part(b, raw, rt), depth);
    }
    if (ti.name.starts_with("std.core.time.")) return switch (ti.name["std.core.time.".len..]) {
        "Duration" => printed(time.Duration, out, b),
        // 没填好的（栈上剩下的字节）照字段写：排成 0000-92-45T164:46 只会让人去查时间的错
        "DateTime" => if (within(b, "month", fs, 1, 12)
                and within(b, "day", fs, 1, 31)
                and within(b, "hour", fs, 0, 23))
            printed(time.DateTime, out, b) else null,
        "Date" => if (within(b, "month", fs, 1, 12) and within(b, "day", fs, 1, 31)) printed(time.Date, out, b)
            else null,
        else => null
    };
    if (!ti.name.starts_with(home)) return null;
    const name = ti.name[home.len..];
    if (name.starts_with("list.List(") or name.starts_with("list.RawList(")) {
        const items = field_named(fs, "items") ?? return null;
        const it = os_type_info(symbols, out, items.type_index) catch return null;
        const bytes = part(b, items, it);
        if (bytes.len != 16) return null;
        if (le_u64(bytes[8..16]) == 0) return "len=0";
        return format_slice(
            d, symbols, out, it, os_fields(symbols, out, items.type_index) catch return null, bytes, depth
        );
    }
    if (name.starts_with("deque.Deque(")) return deque_text(d, symbols, out, fs, b);
    // 照枚举的成员排的：编译器把里头记成 { left, right }、一位一个名字的标志（selfhost/llvm/debug.bsl 的 by_member）
    if (name.starts_with("bit_set.EnumArray(") or name.starts_with("bit_set.EnumSet(")) {
        const set = name.starts_with("bit_set.EnumSet(");
        const inner = field_named(fs, if (set) "bits" else "items") ?? return null;
        const it = os_type_info(symbols, out, inner.type_index) catch return null;
        const shown = format_value(d, symbols, out, it, inner.type_index, part(b, inner, it), depth);
        return if (set) fmt.alloc_print(
            out, $"{{{if (shown == "0") "" else " "}{if (shown == "0") "" else shown}{if (shown == "0") "" else " "}}}"
        )
            else shown;
    }
    // 里头包着一个的：看里头的。绑在 arena 上的、优先队列（按堆里的次序，头一个是最先出来的）
    const wraps: []const u8 = if (name.starts_with("arena_containers.ArenaList(")
        or name.starts_with("arena_containers.ArenaMap(")) "inner"
        else if (name.starts_with("priority_queue.PriorityQueue(")) "items" else "";
    if (wraps.len != 0) {
        const inner = field_named(fs, wraps) ?? return null;
        const it = os_type_info(symbols, out, inner.type_index) catch return null;
        return format_value(d, symbols, out, it, inner.type_index, part(b, inner, it), depth);
    }
    if (name.starts_with("small_list.SmallList(")) return small_text(d, symbols, out, fs, b);
    if (name.starts_with("array_hash_map.ArrayHashMap(")) return entries_text(d, symbols, out, fs, b);
    if (name.starts_with("soa.SoA(")) return columns_text(d, symbols, out, fs, b);
    if (name.starts_with("slot_map.SlotMap(")) return slots_text(d, symbols, out, fs, b);
    if (name == "bit_set.BitSet") return bits_text(d, out, fs, b);
    if (map_name(name)) return map_text(d, symbols, out, fs, b, false);
    if (set_name(name)) return map_text(d, symbols, out, fs, b, true);
    return null;
}

// 字段 name（一个字节）在 lo 和 hi 之间；没有这个字段的不管
fn within(b: []const u8, name: []const u8, fs: []const Field, lo: u8, hi: u8) bool {
    const f = field_named(fs, name) ?? return true;
    const at = f.offset as usize;
    return at < b.len and b[at] >= lo and b[at] <= hi;
}

// 字节就是这个类型的一个值（调试器和程序是同一份标准库、同一种架构时排法一样；大小对不上的不认）：照它自己的 format 写
fn printed(T: type, out: mem.Allocator, b: []const u8) ?[]const u8 {
    if (b.len != #size_of(T)) return null;
    var v: T = undefined;
    mem.copy((&v as *anyopaque as [*]u8)[0..b.len], b);
    return fmt.alloc_print(out, $"{v}");
}

// 一串元素：第 k 个的字节由 get 给（读不到是 null），写头八个
fn row_text(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, et: TypeInfo, type_index: u32, total: u64,
    get: Fn(u64) ?[]const u8
) ?[]const u8 {
    if (total == 0) return "len=0";
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={total} ["));
    var shown: u64 = 0;
    while (shown < #min(total, 8) and text.items.len < 200) {
        const item = get(shown) ?? break;
        if (item.len != et.size as usize) break;
        if (shown != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, et, type_index, item, 1));
        shown += 1;
    }
    if (shown == 0) return null;
    text.append_slice(if (shown < total) ", ...]" else "]");
    return text.to_owned_slice();
}

// 字段里放着的一个数（usize）；没有这个字段、读不到是 null
fn number_in(fs: []const Field, name: []const u8, b: []const u8) ?u64 {
    const at = (field_named(fs, name) ?? return null).offset as usize;
    return if (at + 8 <= b.len) le_u64(b[at..][0..8]) else null;
}

// 切片字段：元素是什么类型、从哪起
const Row = struct { et: TypeInfo, type_index: u32, at: u64, len: u64 };

fn row_in(symbols: *Symbols, out: mem.Allocator, fs: []const Field, name: []const u8, b: []const u8) ?Row {
    const f = field_named(fs, name) ?? return null;
    const at = f.offset as usize;
    if (at + 16 > b.len) return null;
    const st = os_fields(symbols, out, f.type_index) catch return null;
    if (st.len == 0) return null;
    const pt = os_type_info(symbols, out, st[0].type_index) catch return null;
    const et = os_type_info(symbols, out, pt.target) catch return null;
    if (et.size == 0 or et.size > 1024) return null;
    return .{ .et, .type_index = pt.target, .at = le_u64(b[at..][0..8]), .len = le_u64(b[at + 8 ..][0..8]) };
}

// 字段 name 是一个 RawList：它的 items
fn list_in(symbols: *Symbols, out: mem.Allocator, fs: []const Field, name: []const u8, b: []const u8) ?Row {
    const f = field_named(fs, name) ?? return null;
    const lt = os_type_info(symbols, out, f.type_index) catch return null;
    const inside = os_fields(symbols, out, f.type_index) catch return null;
    return row_in(symbols, out, inside, "items", part(b, f, lt));
}

// SlotMap：还在的那几个，照格子的次序
fn slots_text(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const r = list_in(symbols, out, fs, "slots", b) ?? return null;
    const total = number_in(fs, "count", b) ?? return null;
    const slot = os_fields(symbols, out, r.type_index) catch return null;
    const value = field_named(slot, "value") ?? return null;
    const used = field_named(slot, "occupied") ?? return null;
    const vt = os_type_info(symbols, out, value.type_index) catch return null;
    var at: u64 = 0;
    return row_text(d, symbols, out, vt, value.type_index, total, |_| => {
        while (at < #min(r.len, 4096)) {
            const cell = os_read(d, out, r.at + at * r.et.size as u64, r.et.size as usize) catch return null;
            at += 1;
            if (used.offset as usize < cell.len and cell[used.offset as usize] != 0) return part(cell, value, vt);
        }
        return null;
    });
}

// SoA：一列一列的，每列只写装着的（分好了没用的格子里是垃圾）
fn columns_text(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const total = number_in(fs, "len", b) ?? return null;
    const cols = field_named(fs, "cols") ?? return null;
    const ct = os_type_info(symbols, out, cols.type_index) catch return null;
    const inside = part(b, cols, ct);
    if (total == 0) return "len=0";
    const each = os_fields(symbols, out, cols.type_index) catch return null;
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={total} {{ "));
    for f, i in each, [0..) {
        const r = row_in(symbols, out, each, f.name, inside) ?? return null;
        const size = r.et.size;
        const shown = row_text(
            d,
            symbols,
            out,
            r.et,
            r.type_index,
            total,
            |k| => os_read(d, out, r.at + k * size as u64, size as usize) catch null
        ) ?? return null;
        text.append_slice(fmt.alloc_print(
            out, $"{if (i == 0) "" else ", "}{f.name} = {shown[shown.index_of("[") ?? 0 ..]}"
        ));
    }
    text.append_slice(" }");
    return text.to_owned_slice();
}

// SmallList：装得下的放在自己里面，多了才搬到堆上；没用到的格子不写
fn small_text(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const total = number_in(fs, "count", b) ?? return null;
    const r = row_in(symbols, out, fs, "heap", b) ?? return null;
    const size = r.et.size as usize;
    const own = (field_named(fs, "inline_buf") ?? return null).offset as usize;
    if (r.len != 0 and total > r.len) return null;
    return row_text(d, symbols, out, r.et, r.type_index, total, |k| => {
        if (r.len != 0) return os_read(d, out, r.at + k * size as u64, size) catch null;
        const from = own + k as usize * size;
        return if (from + size <= b.len) b[from .. from + size] else null;
    });
}

// ArrayHashMap：照放进去的先后，键: 值
fn entries_text(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const r = list_in(symbols, out, fs, "entries", b) ?? return null;
    if (r.len == 0) return "len=0";
    const es = os_fields(symbols, out, r.type_index) catch return null;
    const key = field_named(es, "key") ?? return null;
    const value = field_named(es, "value") ?? return null;
    const kt = os_type_info(symbols, out, key.type_index) catch return null;
    const vt = os_type_info(symbols, out, value.type_index) catch return null;
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={r.len} {{ "));
    for k in [0..#min(r.len, 4)) {
        const cell = os_read(d, out, r.at + k * r.et.size as u64, r.et.size as usize) catch return null;
        if (k != 0) text.append_slice(", ");
        text.append_slice(format_value(d, symbols, out, kt, key.type_index, part(cell, key, kt), 1));
        text.append_slice(": ");
        text.append_slice(format_value(d, symbols, out, vt, value.type_index, part(cell, value, vt), 1));
    }
    text.append_slice(if (r.len > 4) ", ... }" else " }");
    return text.to_owned_slice();
}

// BitSet：设着的是哪几位、一共几位
fn bits_text(d: *Debugger, out: mem.Allocator, fs: []const Field, b: []const u8) ?[]const u8 {
    const total = number_in(fs, "bits", b) ?? return null;
    const at = (field_named(fs, "words") ?? return null).offset as usize;
    if (at + 16 > b.len) return null;
    const n = #min(le_u64(b[at + 8 ..][0..8]), 512) as usize;
    const words = if (n == 0) "" as []const u8 else os_read(d, out, le_u64(b[at..][0..8]), n * 8) catch return null;
    var text = List(u8).init(out);
    text.append_slice("{");
    var shown: u32 = 0;
    for i in [0 .. words.len * 8) {
        if (words[i / 8] >> (i % 8) as u3 & 1 == 0) continue;
        if (shown == 16) {
            text.append_slice(", ...");
            break;
        }
        text.append_slice(fmt.alloc_print(out, $"{if (shown == 0) " " else ", "}{i}"));
        shown += 1;
    }
    text.append_slice(fmt.alloc_print(out, $"{if (shown == 0) "" else " "}}} of {total}"));
    return text.to_owned_slice();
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
    return row_text(d, symbols, out, et, pt.target, total, |k| => {
        const slot = (first + k) & (cap - 1);
        return os_read(d, out, at + slot * et.size as u64, et.size as usize) catch null;
    });
}

const home = "std.core.collections.";

// 类型名（去掉 home）是不是一张表、一个集合
fn map_name(name: []const u8) bool {
    return name.starts_with("hash_map.HashMap(") or name.starts_with("sorted_map.SortedMap(");
}

fn set_name(name: []const u8) bool {
    return name.starts_with("hash_map.Set(") or name.starts_with("sorted_map.SortedSet(");
}

pub fn is_list(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return ti.name.starts_with(home ++ "list.List(") or ti.name.starts_with(home ++ "list.RawList(");
}

pub fn is_map(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return map_name(ti.name.strip_prefix(home) ?? return false);
}

/// 下标是枚举成员的表：t[.left]
pub fn is_enum_array(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return ti.name.starts_with(home ++ "bit_set.EnumArray(");
}

pub fn is_set(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return set_name(ti.name.strip_prefix(home) ?? return false);
}

//*
一张表（HashMap、SortedMap，或者包着它们的 Set、SortedSet）：项是什么类型、键和值在项里的哪儿、一项项读出来。
HashMap 的 ctrl 里每个字节管一个格子，最高位是 0 的有东西（空 0x80、删过 0xfe；hash_map.bsl）；
SortedMap 是一棵树，照键的次序走，孩子排在节点后面（sorted_map.bsl 的 Inner）。
*//
const Table = struct {
    d: *Debugger, symbols: *Symbols, out: mem.Allocator,
    entry: TypeInfo, key: Field, key_type: TypeInfo, value: ?Field,
    total: u64,
    at: u64, // 格子从哪里起；树根
    marks: u64 = 0, // 控制字节从哪里起
    cells: u64 = 0,
    node: ?Node = null, // 是树

    const Node = struct { size: usize, len: u32, leaf: u32, items: u32 };

    // 读不懂（类型对不上、还没初始化的）是 null
    fn of(d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8) ?Table {
        if (field_named(fs, "map")) |m| {
            const mt = os_type_info(symbols, out, m.type_index) catch return null;
            return Table.of(d, symbols, out, os_fields(symbols, out, m.type_index) catch return null, part(b, m, mt));
        }
        const count = field_named(fs, "count") ?? return null;
        if (count.offset as usize + 8 > b.len) return null;
        var t: Table = undefined;
        t.d = d;
        t.symbols = symbols;
        t.out = out;
        t.total = le_u64(b[count.offset as usize ..][0..8]);
        t.marks = 0;
        t.cells = 0;
        t.node = null;
        var entry: u32 = 0;
        if (field_named(fs, "root")) |root| {
            if (root.offset as usize + 8 > b.len) return null;
            t.at = le_u64(b[root.offset as usize ..][0..8]);
            // ?*Node 在调试信息里是装着一个指针的结构体
            const rfs = os_fields(symbols, out, root.type_index) catch return null;
            const pointer = if (rfs.len == 0) root.type_index else rfs[0].type_index;
            const pt = os_type_info(symbols, out, pointer) catch return null;
            const nt = os_type_info(symbols, out, pt.target) catch return null;
            const nfs = os_fields(symbols, out, pt.target) catch return null;
            const items = field_named(nfs, "items") ?? return null;
            const len = field_named(nfs, "len") ?? return null;
            const leaf = field_named(nfs, "leaf") ?? return null;
            const at = os_type_info(symbols, out, items.type_index) catch return null;
            entry = at.target;
            t.node = .{ .size = nt.size as usize, .len = len.offset, .leaf = leaf.offset, .items = items.offset };
        } else {
            const ctrl = field_named(fs, "ctrl") ?? return null;
            const slots = field_named(fs, "slots") ?? return null;
            if (ctrl.offset as usize + 16 > b.len or slots.offset as usize + 16 > b.len) return null;
            t.marks = le_u64(b[ctrl.offset as usize ..][0..8]);
            t.at = le_u64(b[slots.offset as usize ..][0..8]);
            const groups = le_u64(b[ctrl.offset as usize + 8 ..][0..8]);
            const cells = le_u64(b[slots.offset as usize + 8 ..][0..8]);
            if (cells > 0xffff_ffff or groups > 0x1fff_ffff) return null;
            t.cells = #min(cells, groups * 8);
            // slots 是切片，它的 ptr 指着 Entry(K, V)
            const st = os_fields(symbols, out, slots.type_index) catch return null;
            if (st.len == 0) return null;
            entry = (os_type_info(symbols, out, st[0].type_index) catch return null).target;
        }
        t.entry = os_type_info(symbols, out, entry) catch return null;
        const efs = os_fields(symbols, out, entry) catch return null;
        t.key = field_named(efs, "key") ?? return null;
        t.key_type = os_type_info(symbols, out, t.key.type_index) catch return null;
        t.value = field_named(efs, "value");
        return if (t.entry.size == 0 or t.entry.size > 1024) null else t;
    }

    // 一项项交给 f（在哪、它的字节），f 说 false 就停。只看头 most 项（再大的表读得太久）
    fn each(self: *const Table, most: usize, f: Fn(u64, []const u8) bool) void {
        const size = self.entry.size as usize;
        if (self.node != null) {
            var left = most;
            _ = self.branch(self.at, 0, &left, f);
            return;
        }
        const look = #min(self.cells, most) as usize;
        var done: usize = 0;
        while (done < look) {
            const n = #min(look - done, 4096);
            const marks = os_read(self.d, self.out, self.marks + done as u64, n) catch return;
            for mark, k in marks, [0..) {
                if (mark & 0x80 != 0) continue;
                const here = self.at + (done + k) as u64 * size as u64;
                const cell = os_read(self.d, self.out, here, size) catch continue;
                if (cell.len == size and !f(here, cell)) return;
            }
            done += n;
        }
    }

    fn branch(self: *const Table, at: u64, depth: u32, left: *usize, f: Fn(u64, []const u8) bool) bool {
        if (at == 0 or depth > 32) return false; // 坏了的树别走不完
        const node = self.node.!;
        const b = os_read(self.d, self.out, at, node.size) catch return false;
        const size = self.entry.size as usize;
        if (b.len != node.size) return false;
        const len = mem.int_at(u16, b, node.len as usize, .little) as usize;
        const leaf = b[node.leaf as usize] != 0;
        if (node.items as usize + len * size > b.len) return false;
        const kids = if (leaf) ""
            else os_read(self.d, self.out, at + node.size as u64, (len + 1) * 8) catch return false;
        for i in [0 .. len + 1) {
            if (!leaf and !self.branch(le_u64(kids[i * 8 ..][0..8]), depth + 1, left, f)) return false;
            if (i == len) break;
            if (left.* == 0) return false;
            left.* -= 1;
            const from = node.items as usize + i * size;
            if (!f(at + from as u64, b[from..][0..size])) return false;
        }
        return true;
    }

    fn key_text(self: *const Table, cell: []const u8) []const u8 {
        return format_value(
            self.d, self.symbols, self.out, self.key_type, self.key.type_index, part(cell, self.key, self.key_type), 1
        );
    }
};

// 找到的那一格：格子在哪、值是哪个字段（Set 的格子里没有值）
const Cell = struct { at: u64, value: ?Field };

// 表 m 里键显示出来是 want 的那一格（"src" 这种带引号的只比引号里的字，不用写后面的 len=）。一格一格地找：
// 调试器不在被调试的程序里算哈希、比先后。没找到是 null
fn find_key(d: *Debugger, out: mem.Allocator, m: ValueRef, want: []const u8) !?Cell {
    const ti = try os_type_info(m.symbols, out, m.type_index);
    const fs = try os_fields(m.symbols, out, m.type_index);
    const t = Table.of(
        d, m.symbols, out, fs, try os_read(d, out, m.address, ti.size as usize)
    ) ?? return error.no_symbols;
    if (t.total == 0) return null;
    const quoted = want.len != 0 and want[0] == '"';
    var hit: ?Cell = null;
    t.each(65536, |at, cell| => {
        const shown = t.key_text(cell);
        if (shown == want or (quoted and shown.starts_with(want) and shown[want.len..].starts_with(" len=")))
            hit = .{ .at, .value = t.value };
        return hit == null;
    });
    return hit;
}

/// m[键]：表里这个键对着的值；没有这个键是 error.not_found
pub fn map_value(d: *Debugger, out: mem.Allocator, m: LocalValue, want: []const u8) !LocalValue {
    const cell = (try find_key(d, out, m.ref, want)) ?? {
        d.why = fmt.alloc_print(out, $"no key {want} in it");
        return error.not_found;
    };
    const value = cell.value ?? return error.not_found;
    const vt = try os_type_info(m.ref.symbols, out, value.type_index);
    return read_value(
        d, m.ref.symbols, out, fmt.alloc_print(out, $"{m.name}[{want}]"), false, cell.at + value.offset as u64, vt,
        value.type_index
    );
}

/// 表、集合里有没有这个键
pub fn has_key(d: *Debugger, out: mem.Allocator, m: LocalValue, want: []const u8) !bool {
    return (try find_key(d, out, m.ref, want)) != null;
}

fn map_text(
    d: *Debugger, symbols: *Symbols, out: mem.Allocator, fs: []const Field, b: []const u8, keys_only: bool
) ?[]const u8 {
    const t = Table.of(d, symbols, out, fs, b) ?? return null;
    if (t.total == 0) return "len=0";
    var text = List(u8).init(out);
    text.append_slice(fmt.alloc_print(out, $"len={t.total} {{ "));
    var shown: u64 = 0;
    t.each(4096, |_, cell| => {
        if (shown == 4 or text.items.len > 200) return false;
        if (shown != 0) text.append_slice(", ");
        text.append_slice(t.key_text(cell));
        if (!keys_only) if (t.value) |value| {
            const vt = os_type_info(symbols, out, value.type_index) catch return false;
            text.append_slice(": ");
            text.append_slice(format_value(d, symbols, out, vt, value.type_index, part(cell, value, vt), 1));
        }
        shown += 1;
        return true;
    });
    if (shown == 0) return null;
    text.append_slice(if (shown < t.total) ", ... }" else " }");
    return text.to_owned_slice();
}
