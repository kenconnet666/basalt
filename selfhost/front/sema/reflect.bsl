// 反射：#attrs / #attr（库定义的属性）、#fields、#decls、#params、#doc（syntax.md 第 16 节；从 builtins.bsl 拆出来）

import std.core.mem;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.core.collections.{List};
import basalt.syntax.ast;
import basalt.syntax.doc;
import .hir;

// #attr / #attrs 的 x：类型（声明上的）、函数、#fields 给的记录（#StructField / #EnumField 的 .attrs）；别的报错、是 null
pub fn udas_of(b: *Body, n: *ast.Node) ?[]*hir.Expr {
    const e = ct_known(check(b, n, null));
    if (is_err(e.ty)) return null;
    switch (e.data) {
        .type_value => |t| {
            const nd = t.named() ?? return &.{};
            types_ready(b, t);
            return nd.udas;
        },
        .fn_ref => |f| return f.udas,
        .make_closure => |m| return m.func.udas, // 函数名当值是 Fn（不带上下文的转接）
        .struct_init => |xs| {
            if (e.ty == b.tt().struct_field_t() and xs.len > 3) return attrs_list(b, xs[3]);
            if (e.ty == b.tt().enum_field_t() and xs.len > 2) return attrs_list(b, xs[2]);
        },
        else => {},
    }
    rep(b, "S002", n.span, $"#attr takes a type, a function, or a field from #fields, found {tname(b, e.ty)}");
    return null;
}

// 记录里的 .attrs：World.attr_sets 的编号（0 是没有）
fn attrs_list(b: *Body, e: *hir.Expr) []*hir.Expr {
    const sets = b.x.c.w.attr_sets.items;
    return switch (e.data) {
        .int => |i| if (i > 0 and i < (sets.len as i512)) sets[i as usize] else &.{},
        else => &.{},
    };
}

// 具名类型的属性要等它解析完（声明上的属性在 apply_type_attrs 里定）
fn types_ready(b: *Body, t: *Type) void {
    named_ready(b.x.c.w, t);
}

// 字段 / 成员的属性当记录的 .attrs：记进 World.attr_sets、给编号（没有属性是 0）
fn attrs_value(b: *Body, udas: []*hir.Expr, s: ast.Span) *hir.Expr {
    const w = b.x.c.w;
    var id: usize = 0;
    if (udas.len > 0) {
        if (w.attr_sets.items.len == 0) w.attr_sets.push(w.a, &.{}); // 下标 0 留给“没有”
        id = w.attr_sets.items.len;
        w.attr_sets.push(w.a, udas);
    }
    return mk(b, b.tt().int_t(32, false, false), s, .{ .int = id as i512 });
}

// #fields(T)：结构体的字段、联合的变体、元组的元素是 [N]#StructField，枚举的成员是 [N]#EnumField；都是常量。
// .default：字段写了默认值时就是它（按字段的类型；有没有用 #has_default 问）；.attrs：库定义的属性（#attr(f, T) 读）
pub fn fields_of(b: *Body, t: *Type, s: ast.Span, arg: ast.Span) *hir.Expr {
    const tt = b.tt();
    if (is_err(t)) return error_expr(b, s);
    const str_t = tt.slice(tt.u8_t(), true);
    var items = List(*hir.Expr).init(b.al());
    if (t.data == .enum_) {
        const ef = tt.enum_field_t();
        const unit = t.data.enum_.named.unit;
        for m in t.data.enum_.members.items {
            const xs = mem.alloc(b.al(), *hir.Expr, 4);
            xs[0] = mk(b, str_t, s, .{ .str = m.name });
            xs[1] = mk(b, tt.int_t(64, true, false), s, .{ .int = m.value as i512 });
            xs[2] = attrs_value(b, m.udas, s);
            xs[3] = str_value(b, if (m.span.end > 0) doc_text(b, unit, m.span.begin) else "", s);
            items.push(mk(b, ef, s, .{ .struct_init = xs }));
        }
        const n = items.items.len;
        return mk(b, tt.array(ef, n), s, .{ .array_init = items.to_owned_slice() });
    }
    const sf = tt.struct_field_t();
    switch (t.data) {
        .struct_ => |si| { // 写出来的结构体：字段前面的文档注释（元组、编译器造的没有）
            const declared = !si.structural();
            for fd in si.fields.items { items.push(field_item(b, sf, fd.name, fd.ty, fd.default, fd.udas, if (declared and fd.span.end > 0) doc_text(b, si.named.unit, fd.span.begin) else "", s)); }
        },
        .union_ => |ut| {
            for v in ut.variants.items { items.push(field_item(b, sf, v.name, v.payload, null, v.udas, if (v.span.end > 0) doc_text(b, ut.named.unit, v.span.begin) else "", s)); }
        },
        else => {
            rep(b, "S002", arg, $"#fields takes a struct, a tagged union, an enum or a tuple type, found {tname(b, t)}");
            return error_expr(b, s);
        },
    }
    const n = items.items.len;
    return mk(b, tt.array(sf, n), s, .{ .array_init = items.to_owned_slice() });
}

fn field_item(b: *Body, sf: *Type, name: []const u8, ft: *Type, def: ?*hir.Expr, udas: []*hir.Expr, doc_str: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5);
    xs[0] = mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = name });
    xs[1] = type_value(b, ft, s);
    xs[2] = def ?? mk(b, tt.anyval_t, s, .undef);
    xs[3] = attrs_value(b, udas, s);
    xs[4] = str_value(b, doc_str, s);
    return mk(b, sf, s, .{ .struct_init = xs });
}

fn str_value(b: *Body, text: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
}

// 声明前面紧挨着的文档注释（第一段和正文，不带 @param 这些标签；没有是 ""）：unit 是声明所在的模块，begin 是声明里的一个位置
fn doc_text(b: *Body, unit: u32, begin: u32) []const u8 {
    const d = doc_comment(b, unit, begin) ?? return "";
    return if (d.body.len == 0) d.summary else fmt.alloc_print(b.al(), $"{d.summary}\n\n{d.body}");
}

fn doc_comment(b: *Body, unit: u32, begin: u32) ?doc.DocComment {
    const w = b.x.c.w;
    if (unit >= w.prog.units.items.len) return null;
    var lines: LineIndex = undefined;
    if (w.doc_lines.get(unit)) |existing| lines = existing else {
        const l = LineIndex.init(w.a, w.prog.units.items[unit].text);
        w.doc_lines.put(w.a, unit, l);
        lines = l;
    }
    return doc.doc_before(b.al(), &lines, begin);
}

// #decls：类型里的声明按写的次序；模块的照它的名字表（别的模块只给 pub 的）
pub fn decls_of(b: *Body, arg: *ast.Node, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const w = b.x.c.w;
    const dt = tt.decl_t();
    var items = List(*hir.Expr).init(b.al());
    if (module_named(b.ctx(), arg)) |ms| {
        if (ms.unit >= w.mods.len) return error_expr(b, s);
        const m = &w.mods[ms.unit];
        const own = ms.unit == b.x.c.unit;
        for *sym in m.symbols.items {
            if (!own and !sym.is_pub) continue;
            const node = sym.decl ?? continue;
            var udas: []*hir.Expr = &.{};
            const kind: u8 = switch (sym.kind) {
                .fn_ => 0,
                .global => if (node.data == .var_decl and !node.data.var_decl.is_const) 2 else 1,
                .type => 3,
                else => continue,
            };
            if (sym.kind == .fn_ and !sym.generic) {
                resolve(m, sym);
                if (sym.func) |f| udas = f.udas;
            } else if (sym.kind == .type) {
                resolve(m, sym);
                if (sym.ty) |st| {
                    if (st.named()) |nd| udas = nd.udas;
                }
            }
            items.push(decl_item(b, dt, sym.name, kind, sym.is_pub, udas, doc_text(b, ms.unit, node.span.begin), s));
        }
        return mk(b, tt.array(dt, items.items.len), s, .{ .array_init = items.to_owned_slice() });
    }
    const t = resolve_type(b.ctx(), arg);
    if (is_err(t)) return error_expr(b, s);
    const nd = t.named();
    if (nd == null) {
        rep(b, "S002", arg.span, $"#decls takes a struct, an enum or a union type, or a module, found {tname(b, t)}");
        return error_expr(b, s);
    }
    named_ready(w, t);
    const decl = nd.decl ?? return mk(b, tt.array(dt, 0), s, .{ .array_init = &.{} });
    if (decl.data != .container_type) return mk(b, tt.array(dt, 0), s, .{ .array_init = &.{} });
    for node in decl.data.container_type.decls {
        switch (node.data) {
            .fn_decl => |f| {
                var udas: []*hir.Expr = &.{};
                if (method_of(w, t, f.name)) |m| udas = m.udas;
                items.push(decl_item(b, dt, f.name, 0, f.is_pub, udas, doc_text(b, nd.unit, node.span.begin), s));
            },
            .var_decl => |v| {
                var kind: u8 = if (v.is_const) 1 else 2;
                var udas: []*hir.Expr = &.{};
                if (type_member(w, t, v.name)) |m| {
                    if (m.kind == .type) {
                        kind = 3;
                        if (m.ty) |mt| {
                            if (mt.named()) |mnd| udas = mnd.udas;
                        }
                    }
                }
                items.push(decl_item(b, dt, v.name, kind, v.is_pub, udas, doc_text(b, nd.unit, node.span.begin), s));
            },
            else => {},
        }
    }
    return mk(b, tt.array(dt, items.items.len), s, .{ .array_init = items.to_owned_slice() });
}

fn decl_item(b: *Body, dt: *Type, name: []const u8, kind: u8, is_pub: bool, udas: []*hir.Expr, doc_str: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5);
    xs[0] = str_value(b, name, s);
    xs[1] = mk(b, tt.decl_kind_t(), s, .{ .int = kind as i512 });
    xs[2] = mk(b, tt.bool_t, s, .{ .bool_ = is_pub });
    xs[3] = attrs_value(b, udas, s);
    xs[4] = str_value(b, doc_str, s);
    return mk(b, dt, s, .{ .struct_init = xs });
}

// #params(f)：f 是函数（名字、类型上的函数、函数值）
pub fn params_of(b: *Body, e: *hir.Expr, s: ast.Span, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const f: *hir.Function = switch (e.data) {
        .fn_ref => |x| x,
        .make_closure => |m| m.func,
        else => {
            if (!is_err(e.ty)) rep(b, "S002", at, $"#params takes a function, found {tname(b, e.ty)}");
            return error_expr(b, s);
        },
    };
    const sig = f.ty ?? return error_expr(b, s);
    const ps = sig.data.function.params;
    // 函数当值时拿到的可能是转接函数（Fn 的前面多一个上下文参数）：按声明的参数从后面对齐
    const off = if (ps.len > f.decl.params.len) ps.len - f.decl.params.len else 0;
    const pt = tt.param_t();
    const dc = doc_comment(b, f.unit, f.decl.name_span.begin);
    var items = List(*hir.Expr).init(b.al());
    for p, i in f.decl.params, [0..) {
        if (i + off >= ps.len) break;
        const xs = mem.alloc(b.al(), *hir.Expr, 4);
        xs[0] = str_value(b, p.name, s);
        xs[1] = type_value(b, ps[i + off], s);
        xs[2] = if (i < f.defaults.len and f.defaults[i] != null) f.defaults[i].! else mk(b, tt.anyval_t, s, .undef);
        xs[3] = str_value(b, if (dc != null) (if (dc.param(p.name)) |tag| tag.text else "") else "", s);
        items.push(mk(b, pt, s, .{ .struct_init = xs }));
    }
    return mk(b, tt.array(pt, items.items.len), s, .{ .array_init = items.to_owned_slice() });
}

// #doc(x)：类型（声明上的）、函数的文档注释；#fields / #decls / #params 的项就是它的 .doc
pub fn doc_of(b: *Body, e: *hir.Expr, s: ast.Span, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    switch (e.data) {
        .type_value => |t| {
            const nd = t.named() ?? return str_value(b, "", s);
            return str_value(b, doc_text(b, nd.unit, nd.name_span.begin), s);
        },
        .fn_ref => |f| return str_value(b, doc_text(b, f.unit, f.decl.name_span.begin), s),
        .make_closure => |m| return str_value(b, doc_text(b, m.func.unit, m.func.decl.name_span.begin), s),
        .struct_init => |xs| {
            if (e.ty == tt.struct_field_t() or e.ty == tt.decl_t()) return xs[4];
            if (e.ty == tt.enum_field_t() or e.ty == tt.param_t()) return xs[3];
        },
        else => {},
    }
    if (!is_err(e.ty)) rep(b, "S002", at, $"#doc takes a type, a function, or an item of #fields / #decls / #params, found {tname(b, e.ty)}");
    return error_expr(b, s);
}
