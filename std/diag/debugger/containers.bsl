//*
std 的容器、时间在调试器里照装着的东西、给人看的样子显示（format_value 问这里）。
按类型的全名认（同 runtime/basalt_lldb.py 给 LLDB 的格式化器）：List / RawList 显示成里面装着的（items 那个切片的样子），
Deque 从头到尾按顺序列，HashMap 显示成 len=3 { 键: 值, … }，Set 显示成 len=3 { 键, … }（头 4 个）；Atomic 是里面的值，
Duration、DateTime、Date 是打印出来的样子。指针指着的、结构体的字段里的也这样；展开、取字段（p m.count）看到的还是它自己的字段。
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
    if (!ti.name.starts_with("std.core.")) return null;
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
    if (name.starts_with("hash_map.HashMap(")) return map_text(d, symbols, out, fs, b, false);
    if (name.starts_with("hash_map.Set(")) {
        const m = field_named(fs, "map") ?? return null;
        const mt = os_type_info(symbols, out, m.type_index) catch return null;
        return map_text(d, symbols, out, os_fields(symbols, out, m.type_index) catch return null, part(b, m, mt), true);
    }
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

const home = "std.core.collections.";

pub fn is_list(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return ti.name.starts_with(home ++ "list.List(") or ti.name.starts_with(home ++ "list.RawList(");
}

pub fn is_map(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return ti.name.starts_with(home ++ "hash_map.HashMap(");
}

pub fn is_set(symbols: *Symbols, out: mem.Allocator, type_index: u32) bool {
    const ti = os_type_info(symbols, out, type_index) catch return false;
    return ti.name.starts_with(home ++ "hash_map.Set(");
}

// 找到的那一格：格子在哪、值是哪个字段（Set 的格子里没有值）
const Cell = struct { at: u64, value: ?Field };

// HashMap m 里键显示出来是 want 的那一格（"src" 这种带引号的只比引号里的字，不用写后面的 len=）。一格一格地找：
// 调试器不在被调试的程序里算哈希。只看头 65536 个格子（再大的表读得太久），没找到是 null
fn find_key(d: *Debugger, out: mem.Allocator, m: ValueRef, want: []const u8) !?Cell {
    const symbols = m.symbols;
    const ti = try os_type_info(symbols, out, m.type_index);
    const fs = try os_fields(symbols, out, m.type_index);
    const b = try os_read(d, out, m.address, ti.size as usize);
    const ctrl = field_named(fs, "ctrl") ?? return error.no_symbols;
    const slots = field_named(fs, "slots") ?? return error.no_symbols;
    if (ctrl.offset as usize + 16 > b.len or slots.offset as usize + 16 > b.len) return error.bad_state;
    const groups = le_u64(b[ctrl.offset as usize + 8 ..][0..8]);
    const cells = le_u64(b[slots.offset as usize + 8 ..][0..8]);
    const at = le_u64(b[slots.offset as usize ..][0..8]);
    const marks_at = le_u64(b[ctrl.offset as usize ..][0..8]);
    if (cells == 0) return null;
    if (cells > 0xffff_ffff or groups > 0x1fff_ffff) return error.bad_state;
    const st = try os_fields(symbols, out, slots.type_index);
    if (st.len == 0) return error.no_symbols;
    const pt = try os_type_info(symbols, out, st[0].type_index);
    const et = try os_type_info(symbols, out, pt.target);
    const efs = try os_fields(symbols, out, pt.target);
    const key = field_named(efs, "key") ?? return error.no_symbols;
    const kt = try os_type_info(symbols, out, key.type_index);
    if (et.size == 0 or et.size > 1024) return error.bad_state;
    const quoted = want.len != 0 and want[0] == '"';
    const look = #min(#min(cells, groups * 8), 65536) as usize;
    var done: usize = 0;
    while (done < look) {
        const n = #min(look - done, 4096);
        const marks = try os_read(d, out, marks_at + done as u64, n);
        for mark, k in marks, [0..) {
            if (mark & 0x80 != 0) continue;
            const here = at + (done + k) as u64 * et.size as u64;
            const cell = os_read(d, out, here, et.size as usize) catch continue;
            if (cell.len != et.size as usize) continue;
            const shown = format_value(d, symbols, out, kt, key.type_index, part(cell, key, kt), 1);
            if (shown == want or (quoted and shown.starts_with(want) and shown[want.len..].starts_with(" len=")))
                return .{ .at = here, .value = field_named(efs, "value") };
        }
        done += n;
    }
    return null;
}

/// m[键]：HashMap 里这个键对着的值；没有这个键是 error.not_found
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

/// HashMap、Set 里有没有这个键
pub fn has_key(d: *Debugger, out: mem.Allocator, m: LocalValue, want: []const u8) !bool {
    return (try find_key(d, out, m.ref, want)) != null;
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
