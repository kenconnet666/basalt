//*
字面量：结构体、联合、数组（syntax.md 第 5、7、8 节）。.{ … } 由要的类型定它是什么，没有要的类型的是元组、编译器造的结构体。
从 exprs.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .regions;
import .types;
import .spelling;
import .code_index;
import std.core.text.ascii;

/// .名字、.{ … } 落在 A | B 上：成员里只有一个认得它时就是那个（._accent 落到 Color | Gradient 的 Color 上）；几个都认得的要写明。
/// 不是这种情况、一个都不认得的给 null，照原来的报
pub fn choice_literal(b: *Body, n: *ast.Node, expected: ?*Type) ?*hir.Expr {
    const t = expected ?? return null;
    if (t.data != .union_ or !t.data.union_.choice) return null;
    var found: ?*Type = null;
    for v in t.data.union_.variants.items {
        if (!takes_literal(b, v.payload, n)) continue;
        if (found) |other| {
            rep(
                b, "S006", n.span,
                $"both {tname(b, other)} and {tname(b, v.payload)} take this literal: write '{n_text(b, n.span)} as {tname(b, other)}'"
            );
            return error_expr(b, n.span);
        }
        found = v.payload;
    }
    return coerce(b, expr(b, n, found ?? return null), t);
}

fn takes_literal(b: *Body, t: *Type, n: *ast.Node) bool {
    if (t.named() != null) named_ready(b.x.c.w, t);
    switch (n.data) {
        .enum_lit => |name| return switch (t.data) {
            .enum_ => |e| e.member_index(name) != null,
            .union_ => |u| if (u.variant_index(name)) |i| u.variants.items[i].payload.data == .void_ else false,
            else => false,
        },
        .anon_init => |items| {
            if (items.len == 0) return false;
            if (t.data is .union_ u) return items.len == 1 and u.variant_index(items[0].name) != null;
            const s = if (t.data == .struct_) t.data.struct_ else return false;
            for it in items { if (s.field_index(it.name) == null) return false; }
            return true;
        },
        else => return false,
    }
}

// .{ … }：要的类型定了它是什么；没有要的类型的是元组、编译器造的结构体
pub fn anon_init(b: *Body, n: *ast.Node, items: []ast.InitItem, expected: ?*Type) *hir.Expr {
    const t = expected ?? return anon_literal(b, n, items);
    if (is_err(t)) { // 期望的类型出过错（占位实例里猜的类型参数）：LSP 时照样试查，里面的名字要着色
        for it in shorthand(b, items) { mark_used_in(b, it.value); } // 里面用到的名字照样算用过（self.set(.{ .col, .row }, x)）
        if (b.x.c.w.opts.index != null) {
            shadow_expr(b, n);
            guess_fields(b, items);
        }
        return error_expr(b, n.span);
    }
    if (t.is_untyped()) return anon_literal(b, n, items);
    return init_value(b, n, t, items);
}

// T{ … } / [_]T{ … }
// 字面量的类型不知道（占位实例里猜的类型参数、剪掉的分支）：字段名暂定登记（着色；真查过的登记优先）
fn guess_fields(b: *Body, items: []const ast.InitItem) void {
    const was_t = code_index.set_tentative(b.x.c, true);
    for it in items {
        if (it.name.len != 0 and it.name_span.end > it.name_span.begin)
            code_index.index_builtin(
                b.x.c, b.at(it.name_span), fmt.alloc_print(b.al(), $".{it.name} (its type isn't known here)"), .field,
                .{}
            );
    }
    _ = code_index.set_tentative(b.x.c, was_t);
}

pub fn typed_init(b: *Body, n: *ast.Node, ti: ast.TypedInit) *hir.Expr {
    var t: *Type = undefined;
    if (ti.ty.data == .array_type
            and ti.ty.data.array_type.len.data == .ident
            and ti.ty.data.array_type.len.data.ident == "_") {
        const elem = resolve_type(b.ctx(), ti.ty.data.array_type.elem); // [_]T{ … }：长度是元素的个数
        t = if (is_err(elem)) elem else b.tt().array(elem, ti.items.len as u64);
    } else {
        t = resolve_type(b.ctx(), ti.ty);
    }
    if (is_err(t)) {
        const items = shorthand(b, ti.items);
        for it in items { mark_used_in(b, it.value); } // 类型没找到（报过了）：里面用到的名字照样算用过
        if (b.x.c.w.opts.index != null) { // LSP：值里的名字照样试查（.x 的简写先展开成 .x = x），字段名暂定登记
            for it in items { shadow_expr(b, it.value); }
            guess_fields(b, items);
        }
        return error_expr(b, n.span);
    }
    return init_value(b, n, t, ti.items);
}

// Vec3{ .x = 1, .y = 2, .z = 3 }：名字照 x y z w（或者 r g b a）排的，写成按位置的样子；不是的给 null
fn by_position(b: *Body, n: *ast.Node, items: []ast.InitItem) ?[]const u8 {
    const whole = n_text(b, n.span);
    var out = whole[0 .. (whole.index_of("{") ?? return null) + 1];
    for it, i in items, [0..) {
        if (i >= 4 or it.name.len != 1 or (it.name[0] != "xyzw"[i] and it.name[0] != "rgba"[i])) return null;
        out = fmt.alloc_print(b.al(), $"{out}{if (i == 0) " " else ", "}{n_text(b, it.value.span)}");
    }
    return fmt.alloc_print(b.al(), $"{out} }}");
}

// 矩阵写成了一行一行套着的：形状对得上的话，改成按列的一串
fn by_columns(b: *Body, n: *ast.Node, lines: []ast.InitItem, rows: u32, cols: u32) ?[]const u8 {
    if (lines.len != rows) return null;
    for line in lines { if (line.value.data != .anon_init or line.value.data.anon_init.len != cols) return null; }
    const whole = n_text(b, n.span);
    var out = whole[0 .. (whole.index_of("{") ?? return null) + 1];
    for c in [0..cols) {
        for line, r in lines, [0 as u32 ..) {
            const one = line.value.data.anon_init[c].value;
            out = fmt.alloc_print(b.al(), $"{out}{if (c + r == 0) " " else ", "}{n_text(b, one.span)}");
        }
    }
    return fmt.alloc_print(b.al(), $"{out} }}");
}

pub fn init_value(b: *Body, n: *ast.Node, t: *Type, items0: []ast.InitItem) *hir.Expr {
    code_index.probe_init(b.x.c, t, items0); // LSP 的补全：字面量里的字段名
    const tt = b.tt();
    var items = items0;
    if (t.data == .union_) named_ready(b.x.c.w, t); // 当泛型实参只建了对象的（Fn(*const T) Value）：全局的 lambda 头一次用到它，变体还没登记
    switch (t.data) {
        .union_ => |ut| {
            if (items.len == 1 and items[0].name.len == 0) { // .{ .px } 就是 .{ .px = px }；没有载荷的照旧直接写 .名字
                const full = shorthand(b, items);
                const at = ut.variant_index(full[0].name);
                if (full[0].name.len != 0 and at != null) items = full;
            }
            // Shape{ .circle = 2 }：一个变体和它的载荷
            if (items.len != 1 or items[0].name.len == 0) {
                rep(b, "S002", n.span, $"a union is initialized with one variant: '{ut.named.display}{{ .name = … }}'");
                return error_expr(b, n.span);
            }
            const it = items[0];
            const i = ut.variant_index(it.name);
            if (i == null) {
                spelling.no_variant(b, it.name_span, t, it.name);
                return error_expr(b, n.span);
            }
            member_use(b, it.name_span, t, it.name, false);
            deprecated_use(b.x.c, ut.variants.items[i].deprecated, it.name, b.at(it.name_span), info_unit(t));
            const pt = ut.variants.items[i].payload;
            if (pt.data == .void_) {
                rep(b, "S002", it.name_span, $"'.{it.name}' carries no value; write '.{it.name}'");
                const text = n_text(b, n.span);
                if (text.index_of("{")) |brace| { // Shape{ .none = {} } → Shape.none、.{ .none = {} } → .none
                    const head = text[0..brace].trim();
                    const with = fmt.alloc_print(b.al(), $"{if (head.len == 0 or head == ".") "" else head}.{it.name}");
                    fix(b, fmt.alloc_print(b.al(), $"write '{with}'"), n.span, with);
                }
                return error_expr(b, n.span);
            }
            const v = it.value;
            return mk(b, t, n.span, .{ .union_init = .{ .variant = i as u32, .payload = expr(b, v, pt) } });
        },
        .optional => |elem| { // 期望 ?T / !T：按 T 查再包上
            if (elem.data == .pointer) {
                rep(
                    b, "S002", n.span,
                    $"'.{{ … }}' is a value, and {tname(b, t)} wants a pointer: write '&.{{ … }}' (a temporary) or point at a variable"
                );
                return error_expr(b, n.span);
            }
            return coerce(b, init_value(b, n, elem, items), t);
        },
        .error_union => |eu| return coerce(b, init_value(b, n, eu.payload, items), t),
        .struct_ => |si| {
            if (si.shape == .tuple) return tuple_init(b, n, t, si, items);
            return struct_init(b, n, t, si, items);
        },
        .array => |arr| {
            var elems = List(*hir.Expr).init(b.al());
            for it in items {
                if (it.name.len != 0 or it.spread) {
                    rep(
                        b, "S002", it.name_span,
                        if (it.spread) "arrays are joined with '++': 'xs ++ ys' (slices, in a new one: '.{ xs, ys }.concat(a)')"
                        else "an array is initialized by position: '.{ 1, 2, 3 }'"
                    );
                    return error_expr(b, n.span);
                }
                const v = it.value;
                elems.push(expr(b, v, arr.elem));
            }
            if (elems.items.len != arr.len) {
                const zeros = if (elems.items.len == 0) " (all zeros are written '#zero', the same value everywhere '#splat(x)')"
                    else "";
                rep(b, "S002", n.span, $"{tname(b, t)} needs {arr.len} elements, got {elems.items.len}{zeros}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems.to_owned_slice() });
        },
        .vector => |v| { // 向量、矩阵按列主序写（一列一列，和内存里的样子一样）
            if (v.rows > 0 and items.len != 0 and items[0].value.data == .anon_init) {
                const new = by_columns(b, n, items, v.rows, v.len / v.rows);
                rep(
                    b, "S002", n.span,
                    $"a matrix is written as one list, column by column: '.{{ <column 0>, <column 1>, … }}'"
                );
                if (new) |text| fix(b, fmt.alloc_print(b.al(), $"these are rows: write '{text}'"), n.span, text);
                return error_expr(b, n.span);
            }
            const elems = mem.alloc(b.al(), *hir.Expr, items.len);
            for it, i in items, [0..) {
                if (it.name.len != 0 or it.spread) {
                    const new = if (items.len == v.len) by_position(b, n, items) else null;
                    rep(b, "S002", it.name_span, $"a vector is initialized by position: '{new ?? ".{ 1, 2, 3 }"}'");
                    if (new) |text| fix(b, fmt.alloc_print(b.al(), $"write '{text}'"), n.span, text);
                    return error_expr(b, n.span);
                }
                elems[i] = expr(b, it.value, v.elem);
            }
            if (elems.len != v.len) {
                rep(b, "S002", n.span, $"{tname(b, t)} needs {v.len} elements, got {elems.len}");
                return error_expr(b, n.span);
            }
            return mk(b, t, n.span, .{ .array_init = elems });
        },
        .enum_ => {
            if (flags_enum(t)) return flags_value(b, t, items, n.span);
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            return error_expr(b, n.span);
        },
        .slice => { // rows: []const User 上写 .{ .name = "ada" }、xs: []const u32 上写 .{ 1, 2 }
            const one = items.len != 0 and items[0].name.len != 0;
            const how: []const u8 = if (one) "it takes several values: one of them alone is '&.{ .{ … } }'"
                else "a slice points at the values: write '&.{ … }'";
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}; {how}");
            spelling.type_note(b, t.data.slice.elem); // 界面库的 Node 说一串孩子怎么写
            const text = b.x.c.span_text(b.at(n.span));
            const new = if (one) fmt.alloc_print(b.al(), $"&.{{ {text} }}") else fmt.alloc_print(b.al(), $"&{text}");
            if (text.starts_with("."))
                fix(b, if (one) "write '&.{ … }' around it" else "write '&' before it", n.span, new);
            return error_expr(b, n.span);
        },
        .void_ => { // 没有内容的值写 .{}：m.put(a, k, .{})，m 是 HashMap(K, void)
            if (items.len == 0) return mk(b, t, n.span, .undef);
            rep(b, "S002", n.span, "nothing goes in a void: it's written '.{}'");
            return error_expr(b, n.span);
        },
        else => {
            _ = tt;
            const scalar = t.data == .int or t.data == .float or t.data == .bool_;
            if (scalar and items.len == 1 and !items[0].spread) { // db.find(User, .{ .id = 3 })
                const v = b.x.c.span_text(b.at(items[0].value.span));
                if (items[0].name.len != 0 and v.starts_with(".")) { // client.get(url, .{ .timeout = .from_ms(5) })：那个参数是个数，选项归别的函数
                    rep(
                        b, "S002", n.span,
                        $"'.{{ … }}' can't initialize {tname(b, t)}: it's one number, there's no '{items[0].name}' in it"
                    );
                    return error_expr(b, n.span);
                }
                rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}: it's one value, write '{v}'");
                fix(b, fmt.alloc_print(b.al(), $"write '{v}'"), n.span, v);
                return error_expr(b, n.span);
            }
            rep(b, "S002", n.span, $"'.{{ … }}' can't initialize {tname(b, t)}");
            const alloc = mem_allocator(b.x.c.w);
            if (alloc == t) { // thread.spawn(.{}, f, …)（Zig 的写法）：少了前面的分配器
                const name = visible_allocator(b, t) ?? "mem.c_allocator()";
                const at = b.at(.{ .begin = n.span.begin, .end = n.span.begin });
                b.x.c.fix(fmt.alloc_print(b.al(), $"pass '{name}' first"), at, fmt.alloc_print(b.al(), $"{name}, "));
            }
            return error_expr(b, n.span);
        },
    }
}

// 位置写的值配上字段名（T(1, 2)、T{ 1, 2 } → .w = 1, .h = 2）：是结构体、个数和字段对得上才有
pub fn by_field_name(b: *Body, t: *Type, values: []const *ast.Node) ?[]const u8 {
    if (t.data != .struct_ or values.len == 0) return null;
    named_ready(b.x.c.w, t);
    const fields = t.data.struct_.fields.items;
    if (fields.len != values.len) return null;
    var out: []const u8 = "";
    for f, i in fields, [0..) {
        const v = b.x.c.span_text(b.at(values[i].span));
        const gap = if (i == 0) "" else ", ";
        out = if (v == f.name) fmt.alloc_print(b.al(), $"{out}{gap}.{f.name}") // Row{ name, pay } → .{ .name, .pay }
            else fmt.alloc_print(b.al(), $"{out}{gap}.{f.name} = {v}");
    }
    return out;
}

pub fn struct_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items0: []ast.InitItem) *hir.Expr {
    named_ready(b.x.c.w, t); // 当泛型实参只建了对象的类型：字段还没登记，不补的话造出来一个字段也没有
    const nd = t.named().!;
    const items = shorthand(b, items0);
    const fields = mem.alloc(b.al(), ?*hir.Expr, si.fields.items.len);
    for *f in fields { f.* = null; }
    const pre = new_block(b, n.span);
    var base: ?*hir.Expr = null; // ..x：没写的字段照它的（它先算，存进隐藏变量）
    var const_base: ?[]*hir.Expr = null; // x 是常量结构体：直接拿它的字段（全局变量的初值要合成一个常量）
    var had_spread = false;
    var unknown = false; // 写了没有的字段（多半是拼错的）：那条报了，不再说“缺”它想写的那个
    for it, k in items, [0..) {
        if (it.spread) {
            had_spread = true;
            if (k != 0) rep(b, "S002", it.name_span, $"'..x' goes first in the literal");
            const v = check(b, it.value, null);
            if (is_err(v.ty)) continue;
            if (v.ty != t) {
                rep(
                    b, "S002", it.value.span,
                    $"'..x' must be the same type as the literal ({tname(b, t)}), found {tname(b, v.ty)}"
                );
                continue;
            }
            const known = ct_known(v);
            if (known.data == .struct_init and is_constant(known)) const_base = known.data.struct_init;
            if (base == null and const_base == null) base = hoist(b, v, pre, "__base");
            continue;
        }
        const value = it.value;
        if (it.name.len == 0) {
            // 都是按位置写的、个数对得上：说出配上字段名的样子，带改法
            const values = mem.alloc(b.al(), *ast.Node, items.len);
            var positional = true;
            for x, i in items, [0..) {
                values[i] = x.value;
                positional = positional and x.name.len == 0 and !x.spread;
            }
            const inner = if (positional) by_field_name(b, t, values) else null;
            if (inner) |named| {
                rep(b, "S002", value.span, $"'{nd.display}' is initialized by field name: '.{{ {named} }}'");
                const whole = ast.Span{ .begin = values[0].span.begin, .end = values[values.len - 1].span.end };
                b.x.c.fix(fmt.alloc_print(b.al(), $"write '{named}'"), b.at(whole), named);
            } else {
                const how = if (types.made_by(t, &.{"EnumArray("}))
                    "every member is named, '.init(.{ .first = …, .second = … })', or all alike, '.filled(x)'"
                    else "'.{ .x = … }'";
                rep(b, "S002", value.span, $"'{nd.display}' is initialized by field name: {how}");
            }
            return error_expr(b, n.span);
        }
        const i = si.field_index(it.name);
        if (i == null) {
            spelling.no_field(b, it.name_span, $"{nd.display} has no field \'{it.name}'", t, it.name);
            unknown = true;
            if (b.x.c.w.opts.index != null) { // LSP：剪掉的分支、占位实例里猜错的类型：值照样试查，字段名暂定登记
                shadow_expr(b, value);
                const was_t = code_index.set_tentative(b.x.c, true);
                code_index.index_builtin(
                    b.x.c,
                    b.at(it.name_span),
                    fmt.alloc_print(b.al(), $".{it.name} (its type isn't known here)"),
                    .field,
                    .{}
                );
                _ = code_index.set_tentative(b.x.c, was_t);
            }
            continue;
        }
        member_use(b, it.name_span, t, it.name, value.data == .ident and value.span.begin == it.name_span.begin);
        deprecated_use(b.x.c, si.fields.items[i].deprecated, it.name, b.at(it.name_span), info_unit(t));
        if (fields[i] != null) {
            rep(b, "S003", it.name_span, $"field '{it.name}' is initialized twice");
            continue;
        }
        var ft = si.fields.items[i].ty;
        if (t == b.tt().struct_field_t() and i == 2) { // #StructField 的 .default：.type 检查时就知道的话按它查
            if (fields[1]) |f1| {
                if (f1.data == .type_value) ft = f1.data.type_value;
            }
        }
        const said = b.x.c.w.diags.items.len;
        fields[i] = expr(b, value, ft);
        if (nd.unit != b.x.c.unit) spelling.field_note(b, said, &si.fields.items[i], nd.unit);
    }
    keep_written_order(b, items, si, fields, pre);
    var out = List(*hir.Expr).init(b.al());
    var missing = List(u32).init(b.al()); // 没写、也没有默认值的字段：攒起来报一条
    defer missing.deinit();
    const decl_fields: []ast.FieldDecl = if (nd.decl) |d| d.data.container_type.fields else &.{};
    for f, i in fields, [0..) {
        if (f) |v| {
            out.push(v);
            continue;
        }
        if (const_base) |cb| {
            if (i < cb.len) {
                out.push(cb[i]);
                continue;
            }
        }
        if (base) |x| {
            if (si.backing != null) {
                out.push(from_bits(
                    b, to_bits(b, x, bits_type(b, t)), si.fields.items[i].ty, si.bit_offset.items[i], n.span
                ));
            } else {
                out.push(mk(b, si.fields.items[i].ty, n.span, .{ .field = .{ .base = x, .index = i as u32 } }));
            }
            continue;
        }
        if (default_of(b.x.c.w, si, i)) |d| {
            out.push(d);
            continue;
        }
        if (i < decl_fields.len and decl_fields[i].value != null) { // 写了默认值、解析字段时报过错：不再连着报
            if (b.x.c.w.errors == 0 and b.x.c.w.prog.diags.items.len == 0)
                rep(
                    b, "S019", n.span,
                    $"the default of '{nd.display}.{si.fields.items[i].name}' is still being worked out here: it needs this value"
                );
            out.push(error_expr(b, n.span));
            continue;
        }
        if (b.x.c.w.prog.units.items[nd.unit].is_c) { // C 的结构体：没写的是 0，同 C 的 { .x = 1 }（2026-12-29 自己定的）
            out.push(zero_value(b, si.fields.items[i].ty, n.span));
            continue;
        }
        if (!had_spread and !unknown) missing.push(i as u32);
        out.push(error_expr(b, n.span));
    }
    if (missing.items.len != 0) missing_fields(b, n, t, items, missing.items);
    regions.note_fields(b, t, out.items);
    if (si.backing != null) return with_pre(b, pre, packed_value(b, t, out.items, n.span), n.span); // packed struct：一个整数
    return with_pre(b, pre, mk(b, t, n.span, .{ .struct_init = out.to_owned_slice() }), n.span);
}

// 字段的值照写的先后算（syntax.md 的“求值顺序”），生成代码是照声明的先后一个个放的：两个先后不一样、换过来又会算出别的结果时，
// 得抢在前面的那几个先存进 pre 里的隐藏变量。
// 以前没管：return .{ .bones = mem.dupe(al, …), .arena }，arena 声明在最前面，拷走的是分配之前的那块区，
// 以后再从它切内存就盖掉前面的（2026-12-28 给骨架写测试时撞到的）
fn keep_written_order(
    b: *Body, items: []const ast.InitItem, si: *types.StructInfo, fields: []?*hir.Expr, pre: *hir.Block
) void {
    var order = RawList(usize){}; // 照写的先后，各是第几个字段；先后不影响结果的不列
    defer order.deinit(b.al());
    for it in items {
        if (it.spread or it.name.len == 0 or it.value.data == .lambda) continue;
        const i = si.field_index(it.name) ?? continue;
        const e = fields[i] ?? continue;
        const settled = is_err(e.ty) or is_constant(e) or e.data == .undef or e.data == .addr_of
            or (e.data == .local and !e.data.local.is_mut);
        if (!settled and !order.items.contains(i)) order.push(b.al(), i);
    }
    var first: usize = 0; // 前几个要先算
    for i, k in order.items, [0..) {
        for j in order.items[k + 1 ..] { if (j < i and !(pure(fields[i].!) and pure(fields[j].!))) first = k + 1; }
    }
    for i in order.items[0..first] {
        const e = fields[i].!;
        const l = hidden_local(b, "__field", e.ty, n_span(b, e));
        pre.stmts.push(b.al(), var_stmt(b, n_span(b, e), l, e));
        fields[i] = local_ref(b, l, n_span(b, e));
    }
}

// .{ .x }：字段同名的简写（语法上是枚举字面量的元组）换成 .{ .x = x }
// 字面量里没写、也没有默认值的字段：一条报完（以前一个字段一条，都指着同一处）。
// 猜的改法：接在最后一项后面把它们补上——数写 0、bool 写 false、可空的写 null、文本写 ""、结构体写 .{}（它缺的字段下一遍再补），
// 别的先写 #panic("todo")（得人来填）
fn missing_fields(b: *Body, n: *ast.Node, t: *Type, items: []const ast.InitItem, missing: []const u32) void {
    const fields = t.data.struct_.fields.items;
    var names = List(u8).init(b.al());
    var added = List(u8).init(b.al());
    for i in missing {
        const f = fields[i];
        if (names.items.len != 0) names.append_slice(", ");
        names.append_slice(fmt.alloc_print(b.al(), $"'{f.name}'"));
        added.append_slice(fmt.alloc_print(b.al(), $", .{f.name} = {placeholder(b, f.ty)}"));
    }
    const what = if (missing.len == 1) "field" else "fields";
    rep(b, "S002", n.span, $"missing {what} {names.to_owned_slice()} of '{tname(b, t)}'");
    const text = added.to_owned_slice(); // 改法留着这段字
    const title = fmt.alloc_print(b.al(), $"add the missing {what}");
    if (items.len != 0) {
        const end = items[items.len - 1].value.span.end;
        return b.x.c.guess(title, b.at(.{ .begin = end, .end = end }), text);
    }
    if (n.span.end < n.span.begin + 2) return; // T{}：换成 T{ .x = … }
    const braces = b.at(.{ .begin = n.span.end - 2, .end = n.span.end });
    if (b.x.c.span_text(braces) == "{}")
        b.x.c.guess(title, braces, fmt.alloc_print(b.al(), $"{{ {text[2..]} }}"));
}

fn placeholder(b: *Body, t: *Type) []const u8 {
    if (t.is_int() or t.is_float()) return "0";
    if (t == b.tt().bool_t) return "false";
    if (t.data == .optional) return "null";
    if (t.data == .slice) {
        const e = t.data.slice.elem;
        if (e.data == .int and e.data.int.bits == 8 and !e.data.int.is_signed) return "\"\"";
    }
    if (t.data == .struct_ and t.data.struct_.shape == .declared) return ".{}";
    return "#panic(\"todo\")";
}

fn shorthand(b: *Body, items: []ast.InitItem) []ast.InitItem {
    const out = mem.dupe(b.al(), ast.InitItem, items);
    for *it in out {
        if (it.name.len != 0 or it.spread) continue;
        const v = it.value;
        if (v.data != .enum_lit) continue;
        const name = v.data.enum_lit;
        const span = name_span_at_end(b, v.span, name) ?? v.span; // 合成出来的（零长度）字面量：没有名字的位置，沿用它自己的
        const id = mem.create(b.al(), ast.Node);
        id.* = .{ .span, .data = .{ .ident = name } };
        it.* = .{ .name, .name_span = span, .value = id };
    }
    return out;
}

// const xs = &.{ .cut, .copy };：没有类型，里面的 .名字 一个也不是看得见的变量——想写的是枚举的成员，不是字段的简写
fn members_without_type(b: *Body, n: *ast.Node, items: []const ast.InitItem) bool {
    if (items.len == 0) return false;
    for it in items {
        if (it.name.len != 0 or it.spread or it.value.data != .enum_lit) return false;
        const name = it.value.data.enum_lit;
        if (name.len == 0 or probing(b.x.c, name)) return false; // LSP 的补全照旧
        if (b.outer_local(name) != null or bound(b.x, name) != null or member_here(b.x, name) != null
            or lookup(b.x.c, name, b.at(it.value.span)) != null) return false;
    }
    const first = items[0].value.data.enum_lit;
    rep(
        b, "S006", n.span,
        $"nothing here says which enum '.{first}' is a member of: write the type, 'const xs: []const E = &.{{ .{first}, … }}' (without one '.{{ .{first} }}' means a field '{first}' set to a variable of that name)"
    );
    return true;
}

// 不是位置（调了函数这些）的值先存进 pre 里的隐藏变量：只算一次
pub fn hoist(b: *Body, e: *hir.Expr, pre: *hir.Block, name: []const u8) *hir.Expr {
    if (e.data == .local or e.data == .global or is_constant(e)) return e;
    const h = hidden_local(b, name, e.ty, n_span(b, e));
    h.points_to = escaping_local(e); // for *x in arr[0..]：经它拿到的指针也指着 arr（S031）
    pre.stmts.push(b.al(), var_stmt(b, n_span(b, e), h, e));
    return local_ref(b, h, n_span(b, e));
}

// 表达式的位置（字节范围；模块是这个函数的）
pub fn n_span(b: *Body, e: *hir.Expr) ast.Span {
    _ = b;
    return .{ .begin = e.span.begin, .end = e.span.end };
}

// 元组：按位置，个数要对上，元素按它的类型查
fn tuple_init(b: *Body, n: *ast.Node, t: *Type, si: *types.StructInfo, items: []ast.InitItem) *hir.Expr {
    for it in items {
        if (it.name.len != 0 or it.spread) {
            rep(b, "S002", it.name_span, $"a tuple is initialized by position: '.{{ a, b }}'");
            return error_expr(b, n.span);
        }
    }
    if (items.len != si.fields.items.len) {
        rep(b, "S002", n.span, $"{tname(b, t)} has {si.fields.items.len} elements, the literal has {items.len}");
        return error_expr(b, n.span);
    }
    const elems = mem.alloc(b.al(), *hir.Expr, items.len);
    for it, i in items, [0..) { elems[i] = expr(b, it.value, si.fields.items[i].ty); }
    return mk(b, t, n.span, .{ .struct_init = elems });
}

// 没有期望的类型时的 .{ … }：都按位置是元组，都带名字（和空的 .{}）是编译器造的结构体；元素要自己有类型
fn anon_literal(b: *Body, n: *ast.Node, items: []ast.InitItem) *hir.Expr {
    return anon_like(b, n, items, null);
}

// .{ p.name, .total = … }：有的写了名字、有的没写。没写的是取字段的，名字就照它：一起报、给改法
fn unnamed_among(b: *Body, items: []const ast.InitItem) void {
    const first = items.find(|it| => it.name.len == 0 and !it.spread).!;
    const own = field_named(first.value);
    const how = if (own) |n| fmt.alloc_print(b.al(), $": '.{n} = {n_text(b, first.value.span)}'") else "";
    rep(b, "S002", first.value.span, $"a struct literal names every field (or none: a tuple){how}");
    if (own == null) return;
    var edits: RawList(Edit) = .{};
    for it in items {
        if (it.name.len != 0 or it.spread) continue;
        const n = field_named(it.value) ?? return;
        const at = ast.Span{ .begin = it.value.span.begin, .end = it.value.span.begin };
        edits.push(b.al(), .{ .span = b.at(at), .text = fmt.alloc_print(b.al(), $".{n} = ") });
    }
    b.x.c.w.fix("name the others after the fields they read", edits.items);
}

// m.year、f(x).year 的 year
fn field_named(n: *const ast.Node) ?[]const u8 {
    return if (n.data is .field f) f.name else null;
}

/// 同上；like（参数写了 @like(T)）：字段照 T 的同名字段定类型，T 里没有的报错。结果还是只有写了的那几个字段的结构体，
/// 套着的 .{ … } 也一样（只改值对象的一个字段）；要整个的写 Addr{ … }。place 是按位置的（元组）每个元素的类型
pub fn anon_like(
    b: *Body, n: *ast.Node, items0: []ast.InitItem, like: ?*Type, place: []*Type = &.{}
) *hir.Expr {
    if (like) |t| code_index.probe_init(b.x.c, t, items0); // LSP 的补全：照着的那个类型的字段名（ORM 的 .value(.{ … })、.set(.{ … })）
    // .{ .n, .id }：没有期望的类型时，单独的 .名字 不会是枚举字面量（它没有类型）；每个位置的类型都知道的照枚举字面量
    if (like == null and place.len == 0 and members_without_type(b, n, items0)) return error_expr(b, n.span);
    const items = if (place.len != 0) items0 else shorthand(b, items0);
    const lead = items.find(|it| => !it.spread); // ..x 自己没有名字，不算
    const named = if (lead) |it| it.name.len != 0 else true;
    b.tuple_depth += 1;
    defer {
        b.tuple_depth -= 1;
        if (b.tuple_depth == 0) b.tuple_said = false;
    }
    var tys = List(*Type).init(b.al());
    var names: RawList([]const u8) = .{};
    var written: RawList(ast.Span) = .{};
    var vals = List(*hir.Expr).init(b.al());
    var bad = false;
    for it, at in items, [0..) {
        if (it.spread) {
            rep(
                b, "S006", it.name_span,
                $"'..x' needs the literal's type: write 'T{{ ..x, … }}' or give the variable a type"
            );
            bad = true;
            continue;
        }
        const value = it.value;
        if ((it.name.len == 0) == named) {
            unnamed_among(b, items);
            bad = true;
            break;
        }
        if (named) {
            var dup = false;
            for x in names.items { dup = dup or x == it.name; }
            if (dup) {
                rep(b, "S003", it.name_span, $"field '{it.name}' is given twice");
                bad = true;
                continue;
            }
        }
        const want = if (like) |t| field_type(b, t, it) else if (at < place.len) place[at] else null;
        if (like != null and want == null) {
            bad = true;
            continue;
        }
        const by_were = b.words_by;
        defer b.words_by = by_were;
        if (named and value.data == .anon_init) if (type_called(b, it.name, it.name_span)) |t| b.words_by = t;
        if (!named and want == null and value.data in .{ .if_expr, .switch_expr }) b.mix_at = value;
        const v = if (like != null and want != null and part_of(b, want) != null and value.data == .anon_init)
            anon_like(b, value, value.data.anon_init, part_of(b, want))
            else expr(b, value, want);
        if (is_err(v.ty)) {
            bad = true;
            continue;
        }
        // .x 的简写：这个名字既是字段又是同名的变量（改名时拆成 .x = 名字）
        if (named) index_field_here(
            b, it.name_span, it.name, v.ty, value.data == .ident and value.span.begin == it.name_span.begin
        );
        if (v.ty.is_untyped() and !named) {
            if (b.tuple_said) {
                bad = true;
                continue;
            }
            b.tuple_said = true;
        }
        if (v.ty.is_untyped() or v.ty.data == .void_ or v.ty.data == .noreturn) {
            const what = if (named) "give the field a type" else "give the tuple element a type";
            if (v.ty.is_untyped()) {
                const as_t = if (v.ty.data == .untyped_float) "f64" else "i32";
                const whole = if (named) "" else ", or put a type in front of the whole list ('[_]T{ … }')";
                rep(b, "S006", value.span, $"{what}: write '{n_text(b, value.span)} as {as_t}'{whole}");
            } else {
                rep(b, "S006", value.span, $"{what}");
            }
            bad = true;
            continue;
        }
        tys.push(v.ty);
        names.push(b.al(), it.name);
        written.push(b.al(), it.name_span);
        vals.push(v);
    }
    if (bad) return error_expr(b, n.span);
    const elem_tys = tys.to_owned_slice();
    const t = if (named) b.tt().anon_struct(names.to_owned_slice(b.al()), elem_tys) else b.tt().tuple(elem_tys);
    if (named) note_shape(b, t, written.to_owned_slice(b.al()));
    return mk(b, t, n.span, .{ .struct_init = vals.to_owned_slice() });
}

// @like 里套着的一层：字段是结构体（或者可空的结构体）时是哪个
fn part_of(b: *Body, t: *Type) ?*Type {
    const s = if (t.data == .optional) t.data.optional else t;
    if (s.data != .struct_) return null;
    if (s.named() != null) named_ready(b.x.c.w, s);
    return s;
}

// @like(T) 的一项在 T 里的类型；没有这个字段的报错、给 null
fn field_type(b: *Body, t: *Type, it: ast.InitItem) ?*Type {
    if (it.name.len == 0) {
        rep(b, "S002", it.value.span, $"name the fields here: '.{{ .field = … }}', the fields of {tname(b, t)}");
        return null;
    }
    for f in t.data.struct_.fields.items { if (f.name == it.name) return f.ty; }
    spelling.no_field(b, it.name_span, $"{tname(b, t)} has no field '{it.name}'", t, it.name);
    return null;
}

// LSP：字面量里大写开头的字段名正好是这里看得到的一个结构体类型（关系表 .{ .Post = .{ … } } 这种按类型名写的）
fn type_called(b: *Body, name: []const u8, at: ast.Span) ?*Type {
    const w = b.x.c.w;
    if (w.opts.index == null and w.opts.probe == null or name.len == 0 or !ascii.is_upper(name[0])) return null;
    if (lookup(b.x.c, name, b.at(at)) == null) return null;
    const was = set_tentative(b.x.c, true); // 这个名字还是字段名，下面正式登记
    defer _ = set_tentative(b.x.c, was);
    const mark = w.mark();
    const t = resolve_type(b.ctx(), mem.new(b.al(), ast.Node{ .data = .{ .ident = name }, .span = at }));
    w.rewind(mark);
    return if (t.data == .struct_) t else null;
}
