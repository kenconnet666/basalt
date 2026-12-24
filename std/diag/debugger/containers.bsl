//*
std 的容器在调试器里照装着的东西显示（format_value 在最外面一层问这里）。
按类型的全名认（同 runtime/basalt_lldb.py 给 LLDB 的格式化器）：List / RawList 显示成里面装着的（items 那个切片的样子），
Deque 从头到尾按顺序列，HashMap 显示成 len=3 { 键: 值, … }，Set 显示成 len=3 { 键, … }（头 4 个）。只在最外面一层（一个变量、p 出来的值）这样显示：
展开、取字段（p m.count）看到的还是它自己的字段。认不出、读不到是 null（照普通结构体显示）
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import ..sym.frame.{TypeInfo, Field};

fn field_named(fs: []const Field, name: []const u8) ?Field {
    for f in fs { if (f.name == name) return f; }
    return null;
}

pub fn container_text(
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
