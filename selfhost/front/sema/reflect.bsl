// 反射和类型自省的内建（syntax.md 第 16 节；总表在 builtins.bsl）：#attrs / #attr、#fields、#decls、#params、#doc、#type_kind……，编译期造类型的 #Struct / #Union / #Enum

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import basalt.syntax.ast;
import basalt.syntax.doc;
import .hir;
import .types;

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
fn attrs_value(b: *Body, udas: []*hir.Expr, also: []const *ast.Node, s: ast.Span) *hir.Expr {
    return mk(b, b.tt().int_t(32, false, false), s, .{ .int = b.x.c.w.note_attrs(udas, also) as i512 });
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
            note_origin(b, xs[0], m.origin, unit, m.span);
            xs[1] = mk(b, tt.int_t(64, true, false), s, .{ .int = m.value as i512 });
            xs[2] = attrs_value(b, m.udas, m.also, s);
            xs[3] = str_value(b, if (m.span.end > 0) doc_text(b, unit, m.span.begin) else "", s);
            items.push(mk(b, ef, s, .{ .struct_init = xs }));
        }
        const n = items.items.len;
        return mk(b, tt.array(ef, n), s, .{ .array_init = items.to_owned_slice() });
    }
    named_ready(b.x.c.w, t);
    if (t.named()) |nd| if (nd.partial) { // 给残缺的会悄悄错下去
        rep(
            b, "S015", arg,
            $"the fields of '{nd.display}' are still being worked out here: it is used, directly or not, by one of its own fields"
        );
        return error_expr(b, s);
    };
    const sf = tt.struct_field_t();
    switch (t.data) {
        .struct_ => |si| { // 写出来的结构体：字段前面的文档注释（元组、编译器造的没有）
            const declared = !si.structural();
            for fd, i in si.fields.items, [0..) {
                const item = field_item(
                    b, sf, fd.name, fd.ty, default_of(b.x.c.w, si, i), fd.udas, fd.also,
                    if (declared and fd.span.end > 0) doc_text(b, si.named.unit, fd.span.begin) else "", s
                );
                if (declared) note_origin(b, item.data.struct_init[0], fd.origin, si.named.unit, fd.span);
                items.push(item);
            }
        },
        .union_ => |ut| {
            for v in ut.variants.items {
                const item = field_item(
                    b, sf, v.name, v.payload, null, v.udas, v.also,
                    if (v.span.end > 0) doc_text(b, ut.named.unit, v.span.begin) else "", s
                );
                note_origin(b, item.data.struct_init[0], v.origin, ut.named.unit, v.span);
                items.push(item);
            }
        },
        else => {
            rep(
                b, "S002", arg, $"#fields takes a struct, a tagged union, an enum or a tuple type, found {tname(b, t)}"
            );
            return error_expr(b, s);
        },
    }
    const n = items.items.len;
    return mk(b, tt.array(sf, n), s, .{ .array_init = items.to_owned_slice() });
}

// LSP：记下反射给出的这个名字是哪个字段、成员、变体的（照它造的类型里再认回来，eval.bsl 的 make_type）
fn note_origin(b: *Body, name: *hir.Expr, origin: Span, unit: u32, span: ast.Span) void {
    const w = b.x.c.w;
    if (w.opts.index == null) return;
    const from = if (origin.end != 0) origin else b.x.c.at_unit(unit, span);
    if (from.end > from.begin) w.name_origins.put(b.al(), name, from);
}

fn field_item(
    b: *Body, sf: *Type, name: []const u8, ft: *Type, def: ?*hir.Expr, udas: []*hir.Expr,
    also: []const *ast.Node, doc_str: []const u8, s: ast.Span
) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5);
    xs[0] = mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = name });
    xs[1] = type_value(b, ft, s);
    xs[2] = def ?? mk(b, tt.anyval_t, s, .undef);
    xs[3] = attrs_value(b, udas, also, s);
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

pub fn doc_comment(b: *Body, unit: u32, begin: u32) ?doc.DocComment {
    return doc_at(b.x, unit, begin);
}

pub fn doc_at(x: Ctx, unit: u32, begin: u32) ?doc.DocComment {
    return x.c.w.doc_at(x.al(), unit, begin);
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

fn decl_item(
    b: *Body, dt: *Type, name: []const u8, kind: u8, is_pub: bool, udas: []*hir.Expr, doc_str: []const u8, s: ast.Span
) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5);
    xs[0] = str_value(b, name, s);
    xs[1] = mk(b, tt.decl_kind_t(), s, .{ .int = kind as i512 });
    xs[2] = mk(b, tt.bool_t, s, .{ .bool_ = is_pub });
    xs[3] = attrs_value(b, udas, &.{}, s);
    xs[4] = str_value(b, doc_str, s);
    return mk(b, dt, s, .{ .struct_init = xs });
}

// #params(f)：f 是函数（名字、类型上的函数、函数值）
pub fn params_of(b: *Body, e: *hir.Expr, s: ast.Span, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    // #params(F)，F 是函数的类型（泛型里从 $F 来的，同 #return_type(F)）：只有类型，没有名字、默认值
    if (e.data is .type_value t) {
        const of = if (t.data is .closure x) x else if (t.data is .pointer p) p.elem else t;
        if (of.data is .function sig) {
            const pt = tt.param_t();
            var items = List(*hir.Expr).init(b.al());
            for p in sig.params {
                const xs = mem.alloc(b.al(), *hir.Expr, 4);
                xs[0] = str_value(b, "", s);
                xs[1] = type_value(b, p, s);
                xs[2] = mk(b, tt.anyval_t, s, .undef);
                xs[3] = str_value(b, "", s);
                items.push(mk(b, pt, s, .{ .struct_init = xs }));
            }
            return mk(b, tt.array(pt, items.items.len), s, .{ .array_init = items.to_owned_slice() });
        }
    }
    const f: *hir.Function = switch (e.data) {
        .fn_ref => |x| x,
        .make_closure => |m| m.func,
        else => {
            if (b.x.c.w.guessing) return error_expr(b, s); // 没人用的泛型：F 是猜的
            const got = if (e.data is .type_value t) fmt.alloc_print(b.al(), $"the type {tname(b, t)}")
                else tname(b, e.ty);
            if (!is_err(e.ty)) rep(b, "S002", at, $"#params takes a function, found {got}");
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
    if (!is_err(e.ty))
        rep(
            b, "S002", at,
            $"#doc takes a type, a function, or an item of #fields / #decls / #params, found {tname(b, e.ty)}"
        );
    return error_expr(b, s);
}

// 类型自省的内建的那个参数；报过错是 null
pub fn type_arg(site: *const Site) ?*Type {
    const t = resolve_type(site.b.ctx(), site.args[0]);
    return if (is_err(t)) null else t;
}

pub fn on_type_kind(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    const tt = b.tt();
    const k: []const u8 = switch (t.data) {
        .void_ => "void",
        .noreturn => "noreturn",
        .bool_ => "bool",
        .int => "int",
        .float => "float",
        .pointer => "pointer",
        .slice => "slice",
        .array => "array",
        .struct_ => "struct_",
        .enum_ => "enum_",
        .union_ => "union_",
        .optional => "optional",
        .error_set => "error_set",
        .error_union => "error_union",
        .function => "function",
        .interface_ => "interface_",
        .closure => "closure",
        .decimal => "decimal",
        .fixed => "fixed",
        .vector => |v| if (v.rows > 0) "matrix" else "vector",
        else => "type",
    };
    return enum_member(b, tt.type_kind_t(), k, s);
}

pub fn on_elem(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    const e: ?*Type = switch (t.data) {
        .pointer => |p| p.elem,
        .slice => |x| x.elem,
        .array => |x| x.elem,
        .optional => |x| x,
        .error_union => |x| x.payload,
        .vector => |x| x.elem, // 向量、矩阵的分量
        .gpu_tex => |g| g.elem, // 纹理的分量类型（采样器没有）
        else => null,
    };
    if (e == null) {
        rep(
            b, "S002", s,
            $"#elem takes a pointer, slice, array, vector, matrix, optional or error union, found {tname(b, t)}"
        );
        return error_expr(b, s);
    }
    return type_value(b, e, s);
}

// #return_type(F)：函数类型（Fn(…) R、*fn (…) R）的 R
pub fn on_return_type(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    var sig: ?*Type = null;
    if (t.data == .function) sig = t;
    if (t.data == .closure) sig = t.data.closure;
    if (t.data == .pointer and t.data.pointer.elem.data == .function) sig = t.data.pointer.elem;
    const f = sig;
    if (f == null) {
        rep(b, "S002", s, $"#return_type takes a function type ('Fn(…) R' or '*fn (…) R'), found {tname(b, t)}");
        return error_expr(b, s);
    }
    return type_value(b, f.data.function.ret, s);
}

pub fn on_bits(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    const tt = b.tt();
    var bits: u32 = 0;
    if (types.int_repr(t)) |it| {
        bits = it.data.int.bits;
    } else if (t.is_float()) {
        bits = t.data.float.bits();
    } else if (t.is_decimal()) {
        bits = t.data.decimal.bits();
    } else if (t.is_fixed()) {
        bits = t.data.fixed.int.data.int.bits;
    } else if (t.data == .bool_) {
        bits = 1;
    } else if (types.packed_int(t)) |it| {
        bits = it.data.int.bits;
    } else {
        rep(b, "S002", s, $"#bits takes an integer, float, bool, enum or packed struct, found {tname(b, t)}");
        return error_expr(b, s);
    }
    return mk(b, tt.untyped_int_t, s, .{ .int = bits });
}

// #is_anon(T)：编译器造的结构体（没写类型的结构体字面量、元组）；别的类型都是 false
pub fn on_is_anon(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    const tt = b.tt();
    return mk(b, tt.bool_t, s, .{ .bool_ = t.data == .struct_ and t.data.struct_.shape != .declared });
}

// #is_tagged(T)：带标签的联合（能用 #tag_name、#union_init、switch）；别的类型都是 false
pub fn on_is_tagged(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const yes = t.data == .union_ and t.data.union_.tag != null;
    return mk(site.b, site.b.tt().bool_t, site.n.span, .{ .bool_ = yes });
}

// #is_packed(T)：packed struct（整个是一个整数，字段没有地址）；别的类型都是 false
pub fn on_is_packed(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    return mk(site.b, site.b.tt().bool_t, site.n.span, .{ .bool_ = types.packed_int(t) != null });
}

pub fn on_is_signed(site: *const Site) *hir.Expr {
    const t = type_arg(site) ?? return error_expr(site.b, site.n.span);
    const b = site.b;
    const s = site.n.span;
    const tt = b.tt();
    const it = types.int_repr(t);
    if (it == null) {
        rep(b, "S002", s, $"#is_signed takes an integer, found {tname(b, t)}");
        return error_expr(b, s);
    }
    return mk(b, tt.bool_t, s, .{ .bool_ = it.data.int.is_signed });
}

// const F8 = #Vector(8, f32);、const U = #Int(.unsigned, 2 * #bits(T));
pub fn on_type(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const s = site.n.span;
    if (site.bc.name == "Int"
            and at_compile_time(b)
            and site.bc.args.len == 2
            and site.bc.args[0].data is .enum_lit sign) {
        const bits = ct_value(b, check(b, site.bc.args[1], null)); // for f in fields { … #Int(.unsigned, f.bits) … }
        if (sign in .{ "signed", "unsigned" } and bits.ty.is_int() and !bits.ty.is_untyped() and !is_constant(bits))
            return intrinsic(b, b.tt().meta_t, s, .int_type, &.{
                mk(b, b.tt().bool_t, s, .{ .bool_ = sign == "signed" }),
                bits
            });
    }
    return type_value(b, resolve_type(b.ctx(), n), s);
}

// #attr_set(.{ 属性的值, … })：一组库定义的属性（编译期跑的代码里造），给编号——#StructField 的 .attrs、#Struct 的第二个参数收它；
// 第二个参数（可选）是已有的一组的编号：在它后面接着加（按条件一个个加属性）。
// 类型函数按构建链造实体时用（basalt-query 的 .fields(…)：col.i64().pk() → Pk 属性）
pub fn on_attr_set(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len != 2 and !takes(b, n, name, args.len, 1)) return error_expr(b, s);
    if (!at_compile_time(b)) {
        rep(b, "S019", s, $"#attr_set only works in code run while compiling (type functions, comptime {{ … }})");
        return error_expr(b, s);
    }
    const v = check(b, args[0], null);
    if (is_err(v.ty)) return error_expr(b, s);
    if (v.ty.data != .struct_) {
        rep(b, "S002", args[0].span, $"#attr_set takes the attribute values as .{{ a, b, … }}");
        return error_expr(b, s);
    }
    const base = if (args.len == 2) coerce(b, check(b, args[1], tt.int_t(32, false, false)), tt.int_t(32, false, false))
        else mk(b, tt.int_t(32, false, false), s, .{ .int = 0 });
    if (is_err(base.ty)) return error_expr(b, s);
    const xs = mem.dupe(b.al(), *hir.Expr, &.{ v, base });
    return mk(b, tt.int_t(32, false, false), s, .{ .intrinsic = .{ .op = .attr_set, .args = xs } });
}

// #Struct / #Union / #Enum(列表)：只在类型函数里；列表是 #StructField / #EnumField 的切片（或者指向数组的指针），解释器跑到时造。
// #Struct 的第二个参数（可选）是类型上的属性（#attr_set 给的编号）
pub fn on_make_type(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (!(name == "Struct" and args.len == 2) and !takes(b, n, name, args.len, 1)) return error_expr(b, s);
    if (!in_type_fn(b)) {
        rep(
            b, "S019", s,
            $"#{name} only works in type functions (functions that return 'type'): the type is named after the function's instance"
        );
        return error_expr(b, s);
    }
    const list = check(b, args[0], null);
    if (is_err(list.ty)) return error_expr(b, s);
    const want = if (name == "Enum") tt.enum_field_t() else tt.struct_field_t();
    var elem: ?*Type = null;
    if (list.ty.data == .slice) elem = list.ty.data.slice.elem;
    if (list.ty.data == .pointer and !list.ty.data.pointer.many and list.ty.data.pointer.elem.data == .array)
        elem = list.ty.data.pointer.elem.data.array.elem;
    if (elem != want) {
        rep(
            b, "S002", args[0].span,
            $"#{name} takes a slice of {tname(b, want)} (or a pointer to an array of them), found {tname(b, list.ty)}"
        );
        return error_expr(b, s);
    }
    const mt = mem.create(b.al(), hir.MakeType);
    const f = b.func.!;
    mt.* = .{
        .make = if (name == "Struct") .struct_ else if (name == "Union") .union_ else .enum_,
        .list,
        .name = f.symbol,
        .display = f.display,
        .name_span = f.decl.name_span
    };
    if (args.len == 2) {
        const at = coerce(b, check(b, args[1], tt.int_t(32, false, false)), tt.int_t(32, false, false));
        if (is_err(at.ty)) return error_expr(b, s);
        mt.attrs = at;
    }
    return mk(b, tt.meta_t, s, .{ .make_type = mt });
}

// #Item(x)：序列 / 迭代器 / 容器 / 查询值 / 计划的元素类型；x 是值或者类型（同 std.core.collections.seq.Item）
pub fn on_item(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const e = check(b, args[0], null);
    if (is_err(e.ty)) return error_expr(b, s);
    const t = if (e.data == .type_value) e.data.type_value else e.ty;
    const item = item_type(b, t, 0) ?? {
        rep(
            b, "S002", args[0].span,
            $"#Item takes a slice, an array, an iterator (next()), a container (iter(), or an 'items' slice) or a type with 'pub const Item', found {tname(b, t)}"
        );
        return error_expr(b, s);
    };
    return type_value(b, item, s);
}

// #TypeOf(e)：e 的类型（不求值）；没有自己类型的字面量是错
pub fn on_type_of(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (args.len != 1) {
        rep(b, "S010", s, $"'#TypeOf' takes one expression");
        return error_expr(b, s);
    }
    // #TypeOf(Command.serve)：联合的一种写在类型上不是值，要的是它带着的类型
    if (args[0].data is .field f) if (as_type_name(b.ctx(), f.base)) |t| if (t.data is .union_ u) {
        if (u.variant_index(f.name)) |i| if (u.variants.items[i].payload.data != .void_) {
            const new = fmt.alloc_print(b.al(), $"types.FieldType({n_text(b, f.base.span)}, \"{f.name}\")");
            rep(b, "S002", s, $"what '.{f.name}' carries is the type '{new}' (import std.core.types)");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), s, new);
            return error_expr(b, s);
        };
    };
    const e = check(b, args[0], null);
    if (is_err(e.ty)) return error_expr(b, s);
    if (e.ty.is_untyped()) {
        rep(b, "S006", args[0].span, $"this literal has no type of its own; write one, e.g. '1 as i32'");
        return error_expr(b, s);
    }
    return type_value(b, e.ty, s);
}

// #attr(x, T)：x 上第一个 T 类型的库定义属性（?T）；#attrs(x, T)：全部（[N]T）
pub fn on_attr(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const want = resolve_type(b.ctx(), args[1]);
    if (is_err(want)) return error_expr(b, s);
    const list = udas_of(b, args[0]) ?? return error_expr(b, s);
    var hits = List(*hir.Expr).init(b.al());
    for v in list {
        if (v.ty == want) hits.push(v);
    }
    if (name == "attr") {
        const ot = tt.optional(want);
        if (hits.items.len == 0) return mk(b, ot, s, .opt_none);
        return coerce(b, hits.items[0], ot);
    }
    const k = hits.items.len;
    return mk(b, tt.array(want, k), s, .{ .array_init = hits.to_owned_slice() });
}

// #fields(T)：字段 / 变体 / 成员的列表（编译期常量，反射循环 走它）
pub fn on_fields(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    return fields_of(b, resolve_type(b.ctx(), args[0]), s, args[0].span);
}

// #type_name(T)：报错里的那个名字（Point、Partial(Style)、?u32）
pub fn on_type_name(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    return if (is_err(t)) error_expr(b, s) else mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = tname(b, t) });
}

// #has_default(T, 名字)：结构体的这个字段写了默认值没有（编译期常量）
pub fn on_has_default(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    const i = if (t.data == .struct_) t.data.struct_.field_index(nm) else null;
    const k = i;
    if (k == null) {
        rep(b, "S012", args[1].span, $"{tname(b, t)} has no field '{nm}'");
        return error_expr(b, s);
    }
    return mk(b, tt.bool_t, s, .{ .bool_ = default_of(b.x.c.w, t.data.struct_, k) != null });
}

// #field(v, 名字)：v.名字，能读能写；v 是类型、模块时是 T.名字（里面的常量、函数、类型……，#decls 给的名字用它取）
pub fn on_field(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (module_named(b.ctx(), args[0])) |m| {
        const mn = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
        return module_member_value(b, m, args[0], mn, s, args[1].span, null);
    }
    const base = check(b, args[0], null);
    const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
    if (base.data == .type_value) {
        const e = type_member_value(b, base.data.type_value, nm, s, args[1].span, null);
        if (in_quotes(b, args[1])) |at| index_value(b, b.at(at), e);
        return e;
    }
    return member_of(b, base, nm, s, args[1].span);
}

// #decls(T) / #decls(模块)：类型里、模块里的声明（编译期常量，反射循环 走它；值用 #field(T, d.name) 取）
pub fn on_decls(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    return decls_of(b, args[0], s);
}

// #params(f)：函数的参数（名字、类型、默认值、文档注释里 @param 那条）
pub fn on_params(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    return params_of(b, check(b, args[0], null), s, args[0].span);
}

// #doc(x)：类型、函数的文档注释（#fields / #decls / #params 给的项带 .doc）
pub fn on_doc(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    return doc_of(b, check(b, args[0], null), s, args[0].span);
}

// #has_field(T, 名字)：结构体的字段、联合的变体
pub fn on_has_field(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    var has = false;
    switch (t.data) {
        .struct_ => |si| has = si.field_index(nm) != null,
        .union_ => |ut| has = ut.variant_index(nm) != null,
        else => rep(b, "S002", args[0].span, $"#has_field takes a struct or a tagged union type, found {tname(b, t)}"),
    }
    if (has) member_use(b, args[1].span, t, nm, false); // 改名要带上它：落下了不报错，悄悄变成 false
    return mk(b, tt.bool_t, s, .{ .bool_ = has });
}

// #has_decl(T, 名字)：类型里有没有这个常量 / 类型声明（pub const 名字 = …）；不是具名类型就是 false。ORM 按它看实体写没写 relations
pub fn on_has_decl(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    const has = t.named() != null and type_member(b.x.c.w, t, nm) != null;
    if (has) if (in_quotes(b, args[1])) |at| index_value(b, b.at(at), type_member_value(b, t, nm, s, at, null));
    return mk(b, tt.bool_t, s, .{ .bool_ = has });
}

// #has_method(T, 名字)：类型上有没有这个函数（泛型的也算）；不是具名类型就是 false
pub fn on_has_method(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    var has = false;
    if (t.named()) |nd| {
        const f = method_of(b.x.c.w, t, nm);
        has = f != null or nd.generic_fns.contains(nm);
        if (f) |x| if (in_quotes(b, args[1])) |at| index_fn_use(b.x.c, b.at(at), x);
    }
    if (flags_enum(t) and nm in .{ "has_all", "has_any" }) has = true; // 位标志自带的：库里认出位标志靠它
    return mk(b, tt.bool_t, s, .{ .bool_ = has });
}

// #union_init(T, 名字, 载荷)：按编译期的名字造联合的一个变体（没有载荷的不写第三个）
pub fn on_union_init(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (args.len != 2 and args.len != 3) {
        rep(
            b, "S010", s, $"#union_init takes (T, \"variant\", payload), or (T, \"variant\") for a variant without one"
        );
        return error_expr(b, s);
    }
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the variant's name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    if (t.data != .union_ or t.data.union_.tag == null) {
        rep(b, "S002", args[0].span, $"#union_init takes a tagged union type, found {tname(b, t)}");
        return error_expr(b, s);
    }
    const ut = t.data.union_;
    const vi = ut.variant_index(nm);
    if (vi == null) {
        rep(b, "S012", args[1].span, $"{tname(b, t)} has no variant '{nm}'");
        return error_expr(b, s);
    }
    member_use(b, args[1].span, t, nm, false);
    const pt = ut.variants.items[vi].payload;
    const empty = pt.data == .void_;
    if (empty != (args.len == 2)) {
        if (empty) {
            rep(b, "S010", s, $"variant '{nm}' has no payload: write #union_init(T, \"{nm}\")");
        } else {
            rep(b, "S010", s, $"variant '{nm}' needs a payload ({tname(b, pt)})");
        }
        return error_expr(b, s);
    }
    const payload = if (empty) null else expr(b, args[2], pt);
    return mk(b, t, s, .{ .union_init = .{ .variant = vi as u32, .payload } });
}

// #offset_of(T, "字段")：C 的 offsetof（照生成时的布局算）
pub fn on_offset_of(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const nm = ct_string(b, args[1], "the field name") ?? return error_expr(b, s);
    if (is_err(t)) return error_expr(b, s);
    named_ready(b.x.c.w, t); // 写在它前面的常量、默认值里：字段可能还没解析
    if (t.named()) |nd| if (nd.partial) {
        rep(
            b, "S015", args[0].span,
            $"the fields of '{nd.display}' are still being worked out here: it is used, directly or not, by one of its own fields"
        );
        return error_expr(b, s);
    };
    const i = if (t.data == .struct_ and t.data.struct_.backing == null) t.data.struct_.field_index(nm) else null;
    const k = i;
    if (k == null) {
        rep(
            b, "S012", s,
            $"#offset_of takes a struct type and the name of one of its fields ({tname(b, t)} has no field '{nm}')"
        );
        return error_expr(b, s);
    }
    member_use(b, args[1].span, t, nm, false);
    return mk(b, tt.usize_t(), s, .{ .int = types.field_offset(&b.tt().layout, t.data.struct_, k) as i512 });
}

// 类型自省（第五批）：都是检查时就知道的常量
// 序列、迭代器、容器的元素类型（#Item）：切片、数组取元素；指针先解引用；类型自己声明了 `pub const Item` 的（co.Generator、Plan、查询值）用它；
// 带 next() 的取它返回的 ?T 里的 T；带 iter() 的容器先取迭代器；List / RawList 取 items 的元素。认不出给 null
fn item_type(b: *Body, t: *Type, depth: u32) ?*Type {
    if (depth > 8) return null;
    switch (t.data) {
        .slice => |x| return x.elem,
        .array => |x| return x.elem,
        .pointer => |p| return item_type(b, p.elem, depth + 1),
        else => {},
    }
    if (t.named() == null) return null;
    const w = b.x.c.w;
    if (type_member(w, t, "Item")) |m| {
        if (m.kind == .type) return m.ty;
    }
    if (method_of(w, t, "next")) |f| {
        const sig = f.ty ?? return null;
        if (sig.data == .function and sig.data.function.ret.data == .optional)
            return sig.data.function.ret.data.optional;
        return null;
    }
    if (method_of(w, t, "iter")) |f| {
        const sig = f.ty ?? return null;
        if (sig.data == .function) return item_type(b, sig.data.function.ret, depth + 1);
        return null;
    }
    if (t.data == .struct_) {
        if (t.data.struct_.field_index("items")) |i| return item_type(b, t.data.struct_.fields.items[i].ty, depth + 1);
    }
    return null;
}
