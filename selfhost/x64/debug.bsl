// 自己的后端的调试信息里的类型：HIR 的类型 → dwarf_write 的类型表（ELF 直接写成 DWARF；COFF 由 object.bsl 转成 CodeView 的类型记录）。
// 名字和形状同 llvm/debug.bsl（LLVM 那边）：切片是 { ptr, len }、可选值是 { value, has }、?*T 是 { ptr }、错误联合是 { value, err }、
// 联合是 { tag, payload }、接口和 Fn 是两个指针——调试器的格式化器（runtime/basalt_lldb.py、std.diag 的调试器）按名字认
import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap};
import std.diag.sym.dwarf_write as dw;
import basalt.front.types.{Type};
import basalt.front.types;
import basalt.platform.target as platform;

pub const Types = struct {
    arena: *mem.Arena,
    layout: *const platform.Layout,
    errors: []const []const u8, // 按编号的错误名（[0] 是空的）
    list: ArenaList(dw.Type),
    by_type: ArenaMap(*Type, u32),
    by_name: ArenaMap([]const u8, u32), // 基本类型按名字共用

    pub fn init(arena: *mem.Arena, layout: *const platform.Layout, errors: []const []const u8) Types {
        return .{ .arena, .layout, .errors, .list = arena.list(dw.Type), .by_type = arena.map(*Type, u32), .by_name = arena.map([]const u8, u32) };
    }

    fn size(self: *const Types, t: *Type) u32 {
        return types.type_size(self.layout, t) as u32;
    }

    fn align(self: *const Types, t: *Type) u32 {
        return types.type_align(self.layout, t) as u32;
    }

    fn add(self: *Types, t: dw.Type) u32 {
        self.list.push(t);
        return (self.list.len() - 1) as u32;
    }

    fn base(self: *Types, name: []const u8, bytes: u32, encoding: u8) u32 {
        if (self.by_name.get(name)) |i| return i;
        const i = self.add(.{ .name = mem.dupe(self.arena.allocator(), u8, name), .size = bytes, .encoding });
        self.by_name.put(self.list.items()[i].name, i);
        return i;
    }

    fn pointer(self: *Types, to: u32) u32 {
        return self.add(.{ .kind = .pointer, .size = 8, .target = to });
    }

    fn members(self: *Types, ms: []const dw.Member) []const dw.Member {
        return mem.dupe(self.arena.allocator(), dw.Member, ms);
    }

    // 指针、切片指着的：void（没有大小的）记成 u8
    fn pointee(self: *Types, t: *Type) u32 {
        return if (self.size(t) == 0) self.base("u8", 1, dw.enc_unsigned) else self.of(t);
    }

    // t 在类型表里的下标（没有的先加）
    pub fn of(self: *Types, t: *Type) u32 {
        if (self.by_type.get(t)) |i| return i;
        const a = self.arena.allocator();
        const name = types.type_name(a, t);
        const bytes = self.size(t);
        switch (t.data) {
            .bool_ => return self.remember(t, self.base("bool", 1, dw.enc_boolean)),
            .int => |it| return self.remember(t, self.base(name, bytes, if (it.is_signed) dw.enc_signed else dw.enc_unsigned)),
            .float => return self.remember(t, self.base(name, bytes, dw.enc_float)),
            .pointer => |p| {
                // 先占位：指着的类型可能经指针指回这里
                const i = self.add(.{ .kind = .pointer, .size = 8 });
                self.by_type.put(t, i);
                const to = self.pointee(p.elem);
                self.list.items()[i].target = to;
                return i;
            },
            else => {},
        }
        // 复合的：先占位再填（结构体经指针指回自己）
        const i = self.add(.{ .kind = .structure, .name = name, .size = bytes });
        self.by_type.put(t, i);
        var out = dw.Type{ .kind = .structure, .name = name, .size = bytes };
        switch (t.data) {
            .slice => |s| {
                const p = self.pointer(self.pointee(s.elem));
                out.members = self.members(&.{ .{ .name = "ptr", .type_index = p, .offset = 0 }, .{ .name = "len", .type_index = self.base("usize", 8, dw.enc_unsigned), .offset = 8 } });
            },
            .interface_, .closure => {
                const iface = t.data == .interface_;
                const p = self.pointer(self.base("u8", 1, dw.enc_unsigned));
                out.members = self.members(&.{ .{ .name = if (iface) "ctx" else "fn", .type_index = p, .offset = 0 }, .{ .name = if (iface) "vtable" else "ctx", .type_index = p, .offset = 8 } });
            },
            .optional => |o| {
                if (o.data == .pointer) {
                    const p = self.pointer(self.pointee(o.data.pointer.elem));
                    out.members = self.members(&.{.{ .name = "ptr", .type_index = p, .offset = 0 }});
                } else {
                    out.members = self.members(&.{ .{ .name = "value", .type_index = self.of(o), .offset = 0 }, .{ .name = "has", .type_index = self.base("bool", 1, dw.enc_boolean), .offset = self.size(o) } });
                }
            },
            .error_union => |u| {
                if (u.payload.data == .void_) {
                    out = .{ .name = name, .size = 2, .encoding = dw.enc_unsigned };
                } else {
                    const err_at = mem.align_forward(self.size(u.payload), 2) as u32;
                    out.members = self.members(&.{ .{ .name = "value", .type_index = self.of(u.payload), .offset = 0 }, .{ .name = "err", .type_index = self.error_set(), .offset = err_at } });
                }
            },
            .error_set => { // 先算下标再取：算的时候可能往表里加了类型（列表换了地方）
                const k = self.error_set();
                out = self.list.items()[k];
            },
            .enum_ => |et| {
                var es = self.arena.list(dw.Enumerator);
                for m in et.members.items { es.push(.{ .name = m.name, .value = #trunc(i64, m.value) }); }
                out = .{ .kind = .enumeration, .name = et.named.name, .size = bytes, .target = self.of(et.tag.!), .enumerators = es.items() };
            },
            .array => |ar| out = .{ .kind = .array, .size = bytes, .target = self.of(ar.elem), .count = ar.len },
            .vector => |v| out = .{ .kind = .array, .size = bytes, .target = self.of(v.elem), .count = v.len },
            .struct_ => |st| {
                if (st.backing) |bt| { // packed struct：按它底下的整数看
                    const k = self.of(bt); // 同上：先算下标
                    out = self.list.items()[k];
                    out.name = st.named.name;
                } else {
                    var ms = self.arena.list(dw.Member);
                    for fd, k in st.fields.items, [0..) {
                        if (self.size(fd.ty) == 0) continue;
                        ms.push(.{ .name = fd.name, .type_index = self.of(fd.ty), .offset = types.field_offset(self.layout, st, k) as u32 });
                    }
                    out.name = st.named.name;
                    out.members = ms.items();
                }
            },
            .union_ => |ut| {
                // { tag, payload: 各个变体重叠 }，载荷在标签后面按变体里最严的对齐（同 emit.union_type）
                var vs = self.arena.list(dw.Member);
                var payload_align: u32 = 1;
                var payload_size: u32 = 0;
                for v in ut.variants.items {
                    if (v.payload.data == .void_ or v.payload.data == .error_) continue;
                    payload_align = #max(payload_align, self.align(v.payload));
                    payload_size = #max(payload_size, self.size(v.payload));
                    vs.push(.{ .name = v.name, .type_index = self.of(v.payload), .offset = 0 });
                }
                var ms = self.arena.list(dw.Member);
                const tag = ut.tag.!;
                ms.push(.{ .name = "tag", .type_index = self.of(tag), .offset = 0 });
                if (vs.len() != 0) {
                    const pn = fmt.alloc_print(a, $"{ut.named.name}.payload");
                    const pi = self.add(.{ .kind = .overlay, .name = pn, .size = payload_size, .members = vs.items() });
                    ms.push(.{ .name = "payload", .type_index = pi, .offset = mem.align_forward(self.size(tag), payload_align) as u32 });
                }
                out.name = ut.named.name;
                out.members = ms.items();
            },
            else => out = .{ .name = name, .size = bytes, .encoding = dw.enc_unsigned }, // 别的按无符号的字节看
        }
        self.list.items()[i] = out;
        return i;
    }

    fn remember(self: *Types, t: *Type, i: u32) u32 {
        self.by_type.put(t, i);
        return i;
    }

    // 错误集：枚举，成员是 error.名字 = 全程序的编号
    fn error_set(self: *Types) u32 {
        if (self.by_name.get("anyerror")) |i| return i;
        var es = self.arena.list(dw.Enumerator);
        for n, code in self.errors, [0..) {
            if (code == 0) continue;
            es.push(.{ .name = fmt.alloc_print(self.arena.allocator(), $"error.{n}"), .value = code as i64 });
        }
        const u16t = self.base("u16", 2, dw.enc_unsigned);
        const i = self.add(.{ .kind = .enumeration, .name = "anyerror", .size = 2, .target = u16t, .enumerators = es.items() });
        self.by_name.put("anyerror", i);
        return i;
    }

    pub fn items(self: *const Types) []const dw.Type {
        return self.list.items();
    }
};
