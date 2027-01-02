//*
落地：一个值放到要的类型上（coerce）——哪些不用写 as 就能过去、过不去时怎么说、能不能给出改法（mismatch 和它底下的一串），
以及两边的类型统一（unify）。
*//

import std.core.fmt;
import std.core.text.ascii;
import std.core.math;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import basalt.syntax.zig;
import .padding;
import .hir;
import .types;
import .spelling;

// 不丢信息的整数加宽：同符号变宽；无符号到更宽的有符号
pub fn int_widens(from: *Type, to: *Type) bool {
    const f = from.data.int;
    const t = to.data.int;
    if (f.is_signed == t.is_signed) return t.bits >= f.bits;
    return !f.is_signed and t.is_signed and t.bits > f.bits;
}

// 整数能不能不丢精度地变成这种浮点（有效位数）
fn int_fits_float(from: *Type, to: *Type) bool {
    const f = from.data.int;
    return (if (f.is_signed) f.bits - 1 else f.bits) <= to.data.float.precision();
}

// 不写 as 就能过去的数：整数、浮点加宽，装得下的整数到浮点
fn number_widens(from: *Type, to: *Type) bool {
    if (from.is_int() and to.is_int()) return int_widens(from, to);
    if (from.is_float() and to.is_float()) return from.data.float.precision() <= to.data.float.precision();
    return from.is_int() and to.is_float() and int_fits_float(from, to);
}

// ?u8 → ?u32（f(x) catch null 交给要 ?u32 的地方）：有值就加宽了再包上，没有还是没有
fn widened(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const at = ast.Span{ .begin = e.span.begin, .end = e.span.end };
    const tmp = hidden_local(b, "__opt", e.ty, at);
    const pre = new_block(b, at);
    pre.stmts.push(b.al(), var_stmt(b, at, tmp, e));
    const v = mk_at(b, e.ty.data.optional, e.span, .{ .opt_value = .{
        .opt = local_ref(b, tmp, at),
        .checked = false
    } });
    return mk_at(b, to, e.span, .{ .stmt_expr = .{ .body = pre, .value = mk_at(b, to, e.span, .{ .if_expr = .{
        .cond = mk_at(b, b.tt().bool_t, e.span, .{ .opt_has = local_ref(b, tmp, at) }),
        .then = mk_at(b, to, e.span, .{ .opt_wrap = coerce(b, v, to.data.optional) }),
        .otherwise = mk_at(b, to, e.span, .opt_none)
    } }) } });
}

// 没定类型的常量落到浮点类型上：精确值按它的格式舍入一次（就近、一样近取偶，math.RatBig.to_float_bits）；
// 舍入成无穷（f16 最大 65504）报 S007。f80 / f128 的值 f64 装不下时记位模式（float_bits）
pub fn land_rat(b: *Body, e: *hir.Expr, to: *Type, r: math.RatBig) *hir.Expr {
    const k = to.data.float;
    const bits = r.to_float_bits(k.format());
    const v = types.float_from_bits(bits, k);
    if (v != null and v - v != 0) { // 无穷
        const p = k.precision() as i32;
        const emax: i32 = (1 << ((k.exponent_bits() - 1) as u5)) - 1;
        const largest = if (k.fits_f64()) (2.0 - types.pow2(1 - p)) * types.pow2(emax) else 0;
        const hint = if (largest > 0) fmt.alloc_print(b.al(), $" (its largest value is {largest})") else "";
        b.x.c.err("S007", e.span, fmt.alloc_print(b.al(), $"the constant doesn't fit in {tname(b, to)}{hint}"));
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    if (v != null) return mk_at(b, to, e.span, .{ .float = v });
    return mk_at(b, to, e.span, .{ .float_bits = bits });
}

// 结构体里第一个一定要给的字段（没有默认值的）；都有默认值就是第一个
pub fn first_needed(t: *const Type) []const u8 {
    const fields = t.data.struct_.fields.items;
    for *f in fields { if (f.default == null and f.late == 0) return f.name; }
    return if (fields.len == 0) "x" else fields[0].name;
}

// t 上从数造出一个来的函数：.from_ms(…)、.from_secs(…)；没有是空的
fn made_from(b: *Body, t: *Type) []const u8 {
    const nd = t.named() ?? return "";
    var names: RawList([]const u8) = .{};
    defer names.deinit(b.al());
    for e in nd.methods {
        if (e.key.starts_with("from_") and !ast.receives(e.value.decl, nd.display)) names.push(b.al(), e.key);
    }
    if (names.items.len == 0) return "";
    // 名字短的（from_ms、from_secs）多半是常用的，一样长的照字母
    names.items.sort_by(|x, y| => if (x.*.len != y.*.len) x.*.len < y.*.len else x.*.compare(y.*) < 0);
    var out: []const u8 = "";
    for n in names.items[0..#min(5, names.items.len)] {
        out = fmt.alloc_print(b.al(), $"{out}{if (out.len == 0) "" else ", "}'.{n}(…)'");
    }
    return fmt.alloc_print(b.al(), $" (make one with {out})");
}

pub fn mismatch(b: *Body, e: *hir.Expr, to: *Type) *hir.Expr {
    const ns = tname_pair(b, to, e.ty);
    var hint = mismatch_hint(b, e, to);
    const in_variant = if (hint.len == 0) variant_for(b, e, to) else "";
    if (in_variant.len != 0) hint = fmt.alloc_print(b.al(), $" (say which one it is: {in_variant})");
    b.x.c.err("S002", e.span, fmt.alloc_print(b.al(), $"expected {ns[0]}, found {ns[1]}{hint}"));
    if (hint.len == 0) spelling.type_note(b, to);
    if (in_variant.starts_with("'")) if (in_variant[1..].index_of("'")) |end| { // .margin = 0 → .{ .px = 0 }：先写第一种，是猜的
        const first = in_variant[1 .. end + 1];
        b.x.c.guess(fmt.alloc_print(b.al(), $"write '{first}'"), e.span, first);
    };
    if (e.ty.data == .pointer and to.data == .pointer and !to.data.pointer.is_const)
        if (const_behind(b, e)) |l| var_fix(b, l);
    if (untyped_tuple(b, e, to)) |l| {
        const more = fmt.alloc_print(b.al(), $": {tname(b, to)}");
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"declare it as '{l.name}{more}'"),
            .{ .unit = l.span.unit, .begin = l.span.end, .end = l.span.end },
            more
        );
    }
    member_fix(b, e, to);
    if (gives_up(b, e, to))
        b.x.c.fix("return the error", .{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin }, "return ");
    null_check_fix(b, e, to);
    interface_fix(b, e, to);
    address_fix(b, e, to);
    quote_fix(b, e, to);
    if (its_items(b, e, to)) |field| {
        const more = fmt.alloc_print(b.al(), $".{field}");
        const src = b.x.c.span_text(e.span);
        if (src.starts_with("&")) {
            const new = fmt.alloc_print(b.al(), $"{src[1..]}{more}");
            b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
        } else b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '{more}'"),
            .{ .unit = e.span.unit, .begin = e.span.end, .end = e.span.end },
            more
        );
    }
    first_item_fix(b, e, to);
    find_byte_fix(b, e, to);
    ptr_fix(b, e, to);
    list_fix(b, e, to);
    mask_fix(b, e, to);
    if (goes_on(e.ty, to))
        b.x.c.fix("write 'try' in front", .{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin }, "try ");
    if (random_of(b, e, to)) |new| b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new)
    else number_fix(b, e, to);
    if (e.ty.is_numeric() and to.data == .vector and to.data.vector.rows == 0 and text_of(b, e).len != 0) {
        const new = fmt.alloc_print(b.al(), $"#splat({text_of(b, e)})");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
    }
    if (as_function(b, e, to)) |new| b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
    if (in_its_field(b, e, to)) |new| b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
    return mk_at(b, b.tt().error_t, e.span, .undef);
}

// 要窄的整数、给了 rng.next()、rng.below(n)（u64）：直接要那种类型的。写成 as u32 过得了检查，跑起来几乎每次都放不下
fn random_of(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    if (e.data != .call or !to.is_int()) return null;
    const f = e.data.call.callee;
    if (b.x.c.w.prog.units.items[f.unit].prefix != "std.core.math.random") return null;
    const text = text_of(b, e);
    const cut = text.last_index_of(fmt.alloc_print(b.al(), $".{f.decl.name}(")) ?? return null;
    const args = text[cut + f.decl.name.len + 2 .. text.len - 1];
    return switch (f.decl.name) {
        "next" => fmt.alloc_print(b.al(), $"{text[0..cut]}.int({tname(b, to)})"),
        "below" => fmt.alloc_print(b.al(), $"{text[0..cut]}.range({tname(b, to)}, 0, {args})"),
        else => null
    };
}

// s.find('=')：find 收编好的正则，一个字节在哪是 index_of_byte
fn find_byte_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (e.ty == b.tt().u8_t() and types.is_string(to)) { // row.index_of(c)，c 是一个字节
        const before = b.x.c.w.prog.units.items[e.span.unit].text[0 .. e.span.begin as usize];
        const end = e.span.begin - 1;
        for name in [_][]const u8{ "index_of", "contains" } {
            if (before.ends_with(fmt.alloc_print(b.al(), $".{name}(")))
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"change to '{name}_byte'"),
                    .{ .unit = e.span.unit, .begin = end, .end },
                    "_byte"
                );
        }
        return;
    }
    if (e.ty.data != .untyped_int or to.data != .pointer or !tname(b, to.data.pointer.elem).ends_with("Regex")) return;
    const text = b.x.c.w.prog.units.items[e.span.unit].text[0 .. e.span.begin as usize];
    if (!text.ends_with(".find(")) return;
    const at = e.span.begin - "find(".len as u32;
    b.x.c.fix(
        "change to 'index_of_byte'",
        .{ .unit = e.span.unit, .begin = at, .end = at + "find".len as u32 },
        "index_of_byte"
    );
}

// 要一个结构体、给的正好是它唯一必填的字段（process.run(io, a, &.{ "git" }) 的 Command{ .argv }）：写成 .{ .argv = … }
fn in_its_field(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const text = text_of(b, e);
    if (to.data != .struct_ or text.len == 0 or text.len > 60 or text.contains("\n")) return null;
    var needed: ?*const types.StructField = null;
    for *f in to.data.struct_.fields.items {
        if (f.default != null) continue;
        if (needed != null) return null;
        needed = f;
    }
    const f = needed ?? return null;
    const from = e.ty;
    if (f.ty == from) return fmt.alloc_print(b.al(), $".{{ .{f.name} = {text} }}");
    // 数组：切片要它的地址
    if (f.ty.data != .slice or !f.ty.data.slice.is_const) return null;
    const array = if (from.data == .pointer) from.data.pointer.elem else from;
    if (array.data != .array or array.data.array.elem != f.ty.data.slice.elem) return null;
    return fmt.alloc_print(b.al(), $".{{ .{f.name} = {if (from.data == .pointer) "" else "&"}{text} }}");
}

// 要切片、给了一个个出的（s.split("\\n")）：它的 next 给的正好是那种元素
fn one_by_one(b: *Body, from: *Type, to: *Type) ?[]const u8 {
    if (to.data != .slice) return null;
    const next = method_of(b.x.c.w, from, "next") ?? return null;
    if (next.ty == null) return null;
    const gives = next.ty.data.function.ret;
    if (gives.data != .optional or gives.data.optional != to.data.slice.elem) return null;
    return " (it gives its pieces one at a time: return it as it is and loop over it, 'for x in it { … }', or gather them, 'seq.of(it).collect(a).items', import std.core.seq)";
}

// const at = .{ x, y, z }; 没写类型是个元组，后来当向量、数组、结构体用：是哪个名字
fn untyped_tuple(b: *Body, e: *hir.Expr, to: *Type) ?*hir.Local {
    if (e.ty.data is .struct_ s) { if (s.shape != .tuple) return null; } else return null;
    if (to.data != .vector and to.data != .array and (to.data != .struct_ or to.data.struct_.shape == .tuple))
        return null;
    const l = if (e.data is .local x) x else return null;
    const text = b.x.c.w.prog.units.items[l.span.unit].text;
    return if (l.hidden or l.is_param or !text[l.span.end..].trim_start().starts_with("=")) null else l;
}

// 要能写的指针、给了 &c 或者 &c.x，c 是写了 const 的局部变量：是哪个
fn const_behind(b: *Body, e: *hir.Expr) ?*hir.Local {
    var at = if (e.data is .addr_of x) x else return null;
    while (at.data is .field f) at = f.base;
    const l = if (at.data is .local x) x else return null;
    return if (l.is_mut or l.is_param or l.hidden or const_keyword(b.x.c, l.span, l.name) == null) null else l;
}

// 要能写的切片、给了 const 数组（整个或者一截）：是哪个
fn const_array(e: *hir.Expr) ?*hir.Local {
    var at = e;
    while (true) {
        at = switch (at.data) {
            .const_slice, .addr_of => |x| x,
            .cast => |x| x.value,
            .slice => |x| x.base,
            .local => |l| return if (l.ty.data != .array or l.is_mut or l.is_param or l.hidden) null else l,
            else => return null
        };
    }
}

// 要切片、给了装着它的结构体（List 的 items、process.Args 的 list）：是哪个字段。正好一个字段是那种切片的才说
fn its_items(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const src = b.x.c.span_text(e.span);
    if (to.data != .slice or !one_piece(src)) return null;
    // 给的是列表的地址（sum(&out)）：也说
    const t = if (e.ty.data is .pointer p and !p.many and src.starts_with("&")) p.elem else e.ty;
    if (t.data != .struct_) return null;
    if (types.is_string(to) and method_of(b.x.c.w, t, "str") != null) { // text.String：借来看的 str()，交出去的 to_owned()
        const text = b.x.c.w.prog.units.items[e.span.unit].text;
        const leaves = text[0 .. e.span.begin as usize].trim_end().ends_with("return");
        return if (leaves and method_of(b.x.c.w, t, "to_owned") != null) "to_owned()" else "str()";
    }
    var found: ?[]const u8 = null;
    for *f in t.data.struct_.fields.items {
        if (f.ty.data != .slice or f.ty.data.slice.elem != to.data.slice.elem) continue;
        if (found != null) return null;
        found = f.name;
    }
    return found;
}

// 后面直接接得上 .x 的一段：名字、调用、一条链（括号外面没有空格；链分几行写的算）
fn one_piece(src: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c in .{ '(', '[', '{' }) depth += 1;
        if (c in .{ ')', ']', '}' }) {
            if (depth == 0) return false;
            depth -= 1;
        }
        if (depth == 0 and c in .{ ' ', '\n', '\t', '\r' }) {
            const next = src[i..].trim_start();
            if (next.len == 0 or next[0] != '.') return false;
            i = src.len - next.len;
            continue;
        }
        i += 1;
    }
    return src.len != 0 and depth == 0;
}

// 要文字、给了单引号里的字（split('\\n')）：换成双引号
fn quote_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const src = b.x.c.span_text(e.span);
    if (e.ty.data != .untyped_int or !types.is_string(to) or src.len < 3 or src[0] != '\'' or src[^1] != '\'') return;
    const inner = src[1..^1];
    const new = if (inner == "\"") "\"\\\"\""
        else if (inner == "\\'") "\"'\""
        else fmt.alloc_print(b.al(), $"\"{inner}\"");
    b.x.c.fix("write it with double quotes", e.span, new);
}

// 数和数对不上：写上 as。猜的——会不会装不下、丢不丢小数，写的人才知道；先除后转的那种是确定的
fn number_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (!to.is_int() and !to.is_float()) return;
    const src = b.x.c.span_text(e.span);
    if (e.ty.data == .untyped_int and to.data != .slice or src.len == 0) return;
    if (!e.ty.is_int() and !e.ty.is_float()) return;
    if (e.ty.is_int() and to.is_float()) if (before_division(b, e)) |end| return convert_there(b, e, end, tname(b, to));
    const new = fmt.alloc_print(b.al(), $"{zig.operand(b.al(), src)} as {tname(b, to)}");
    const title = fmt.alloc_print(b.al(), $"write '{new}'");
    if (e.ty.is_float() and to.is_float() and src.ends_with(".float()")) b.x.c.fix(title, e.span, new) // rng.float()：[0, 1) 里的一个数，少几位没关系
    else b.x.c.guess(title, e.span, new);
}

// 这个值在源码里怎么写的（报错里引用）；太长、分几行的是空的
pub fn text_of(b: *Body, e: *const hir.Expr) []const u8 {
    const text = b.x.c.span_text(e.span);
    return if (text.len <= 40 and text.index_of("\n") == null) text else "";
}

// 要联合、给了里头装的那个值（.gap = 8、.stdout = f）：装得下它的变体写出来，最多三个；没有是空的
fn variant_for(b: *Body, e: *const hir.Expr, to0: *const Type) []const u8 {
    const to = if (to0.data == .optional) to0.data.optional else to0;
    if (to.data != .union_ or e.ty.data == .void_) return "";
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.len > 40 or text.index_of("\n") != null) return "";
    var out: []const u8 = "";
    var n: usize = 0;
    for v in to.data.union_.variants.items {
        const fits_in = v.payload == e.ty
            or (e.data == .int and v.payload.is_numeric())
            or (e.data == .float and v.payload.is_float());
        if (!fits_in) continue;
        n += 1;
        if (n > 3) return fmt.alloc_print(b.al(), $"{out}, …");
        out = fmt.alloc_print(b.al(), $"{out}{if (n == 1) "" else ", "}'.{{ .{v.name} = {text} }}'");
    }
    return out;
}

// 要的是没有参数的函数、给的是它该返回的值（col.int().default(0)）：|| => 0
fn as_function(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    const f = if (to.data == .closure) to.data.closure
        else if (to.data == .pointer) to.data.pointer.elem
        else return null;
    if (f.data != .function or f.data.function.params.len != 0) return null;
    const ret = f.data.function.ret;
    const same = e.ty == ret or (e.data == .int and ret.is_int()) or (e.data == .float and ret.is_float());
    const text = b.x.c.span_text(e.span);
    return if (same and text.len != 0 and text.len <= 60) fmt.alloc_print(b.al(), $"|| => {text}") else null;
}

// 要指向一项的指针（C 的 T * 参数都是它）、给了指着一串的（xs.ptr）或者切片：转一下写 as
fn first_item(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const one = if (to.data == .optional) to.data.optional else to;
    if (one.data != .pointer or one.data.pointer.many) return null;
    const p = one.data.pointer;
    const elem = if (e.ty.data is .pointer q) (if (q.many) q.elem else return null)
        else if (e.ty.data is .slice s) s.elem
        else return null;
    if (elem != p.elem) return null;
    return fmt.alloc_print(b.al(), $"{if (e.ty.data == .slice) ".ptr" else ""} as {tname(b, one)}");
}

// List(T) 和 RawList(T) 给错了的那个：从 from 换到 to 调哪个方法；不是这一对的是 null
fn list_pair(from: *Type, to: *Type) ?[]const u8 {
    // *List(T) 给了 *ArenaList(T) 的也说；另外两种要调方法，隔着指针不成
    const behind = from.data == .pointer and to.data == .pointer;
    const own = if (behind) from.data.pointer.elem else from;
    const other = if (behind) to.data.pointer.elem else to;
    if (own.data != .struct_ or other.data != .struct_) return null;
    const x = types.made_name(own);
    const y = types.made_name(other);
    if (x.starts_with("ArenaList(") and x[5..] == y) return "in_arena"; // arena.list(T) 给了要 List(T) 的
    if (behind) return null;
    if (x.starts_with("RawList(") and x[3..] == y) return "with_allocator";
    return if (y.starts_with("RawList(") and y[3..] == x) "to_raw" else null;
}

// 里面那个值取出来就能给 to：一样的、加个 const 的（[]u8 → []const u8、*T → *const T）、整数变宽的
fn inside_fits(from: *Type, to: *Type) bool {
    if (from == to) return true;
    if (from.data is .slice x and to.data is .slice y) return x.elem == y.elem and (y.is_const or !x.is_const);
    if (from.data is .pointer x and to.data is .pointer y)
        return x.elem == y.elem and x.many == y.many and (y.is_const or !x.is_const);
    return from.is_int() and to.is_int() and int_widens(from, to);
}

// !T 给了要 !?T 的（return self.next()）：前面写 try 就行——错误照样交出去，值自己包上
fn goes_on(from: *const Type, to: *const Type) bool {
    if (from.data != .error_union or to.data != .error_union) return false;
    const x = from.data.error_union.payload;
    const y = to.data.error_union.payload;
    return y.data == .optional and y.data.optional == x or x.is_int() and y.is_int() and int_widens(x, y);
}

// if (v == w)：向量一格一格地比，套上 #reduce_and；!= 是 #reduce_or
fn mask_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (to.data != .bool_ or e.ty.data != .vector) return;
    const text = b.x.c.span_text(e.span);
    const equal = text.contains(" == ");
    if (equal == text.contains(" != ") or text.contains("\n")) return;
    const new = fmt.alloc_print(b.al(), $"{if (equal) "#reduce_and" else "#reduce_or"}({text})");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

fn list_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const more = list_pair(e.ty, to) ?? return;
    const a = if (mem_allocator(b.x.c.w)) |at| visible_allocator(b, at) else null;
    if (more == "with_allocator" and a == null) return;
    const call = fmt.alloc_print(b.al(), $".{more}({if (more == "to_raw") "" else a.!})");
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"write '{call}'"),
        .{ .unit = e.span.unit, .begin = e.span.end, .end = e.span.end },
        call
    );
}

fn first_item_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const more = first_item(b, e, to) ?? return;
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.len > 60 or text.index_of("\n") != null) return;
    const simple = is_place(e) or text.ends_with(".ptr");
    const new = if (simple) fmt.alloc_print(b.al(), $"{text}{more}") else fmt.alloc_print(b.al(), $"({text}){more}");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

// 要切片给了数组、要 *T 给了 T：前面加 &（是个能取地址的地方；要能写的，它也得能写）
// 要 [*]T，给了切片：补 .ptr
fn ptr_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (e.ty.data != .slice or to.data != .pointer) return;
    const p = &to.data.pointer;
    const s = &e.ty.data.slice;
    if (!p.many or p.zero_end or p.elem != s.elem or (s.is_const and !p.is_const)) return;
    const at = e.span;
    b.x.c.guess("add '.ptr'", .{ .unit = at.unit, .begin = at.end, .end = at.end }, ".ptr");
}

fn address_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    const writes = if (to.data is .slice s) (if (e.ty.data is .array x) (if (s.elem == x.elem) !s.is_const else return)
        else return)
        else if (to.data is .pointer p) (if (!p.many and p.elem == e.ty) !p.is_const else return)
        else return;
    const shown = b.x.c.span_text(e.span);
    if (to.data == .slice and !writes and (shown.starts_with("[_]") or shown.starts_with(".{"))) { // seq.items([_]i32{ 1, 2 })
        const at = Span{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin };
        return b.x.c.fix("write '&' in front", at, "&");
    }
    if (!is_place(e) or shown.len == 0) return;
    const p = addr_of(b, e, .{ .begin = e.span.begin, .end = e.span.end });
    if (p.ty.data != .pointer or (writes and p.ty.data.pointer.is_const)) return;
    const at = Span{ .unit = e.span.unit, .begin = e.span.begin, .end = e.span.begin };
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '&{b.x.c.span_text(e.span)}'"), at, "&");
}

// 要接口的值、给了满足它的东西：&c → &c as Shape，c → &c as Shape。只在那个接口的名字这里看得见、写的是一个简单的式子时给
fn interface_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (to.data != .interface_) return;
    const shown = tname(b, to);
    const text = b.x.c.span_text(e.span);
    if (text.len == 0 or text.index_of(" ") != null or lookup(b.x.c, shown, e.span) == null) return;
    const from = if (e.ty.data == .pointer) e.ty.data.pointer.elem else e.ty;
    if (from.named() == null) return;
    if (satisfies(b, from, to.data.interface_) != null) return receiver_fix(b, from, to.data.interface_);
    if (e.ty.data != .pointer and !is_place(e)) return;
    const new = fmt.alloc_print(b.al(), $"{if (e.ty.data == .pointer) "" else "&"}{text} as {shown}");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new);
}

// "red" 用在要枚举的地方、这个枚举有叫这个的成员：成员的名字（差的是写法，.red）
fn member_as_text(e: *const hir.Expr, to: *const Type) ?[]const u8 {
    const et = if (to.data == .optional) to.data.optional else to;
    if (e.data != .str or et.data != .enum_ or et.data.enum_.member_index(e.data.str) == null) return null;
    return e.data.str;
}

// "a" 用在要一个字符的地方：别的语言里字符和文本一个写法。给出单引号的写法；不是这种情况是 null
fn char_as_text(b: *Body, e: *const hir.Expr, to: *const Type) ?[]const u8 {
    if (e.data != .str or e.data.str.len != 1) return null;
    // 字符的类型：u8（字节）、u21 / u32（码点）
    const bits = if (to.data == .int and !to.data.int.is_signed) to.data.int.bits else 0;
    if (bits != 8 and bits != 21 and bits != 32) return null;
    const src = b.x.c.span_text(e.span);
    if (src.len < 3 or src[0] != '"' or src[src.len - 1] != '"') return null;
    const inner = src[1 .. src.len - 1];
    if (inner == "'") return "'\\''";
    if (inner == "\\\"") return "'\"'";
    return fmt.alloc_print(b.al(), $"'{inner}'");
}

// e 后面紧跟着的 or（别的语言里 x or 默认值、x || 默认值）的位置
fn or_after(b: *Body, e: *const hir.Expr) ?Span {
    const c = b.x.c;
    if (e.span.unit >= c.w.prog.units.items.len or e.span.end <= e.span.begin) return null;
    const text = c.w.prog.units.items[e.span.unit].text;
    var i = e.span.end as usize;
    while (i < text.len and text[i] == ' ') i += 1;
    const rest = text[i..];
    if (!rest.starts_with("or ") and !rest.starts_with("|| ")) return null;
    return .{ .unit = e.span.unit, .begin = i as u32, .end = i as u32 + 2 };
}

// if (v)、while (v)、if (!v)：v 是可空的、整个条件就是它（两边紧挨着括号）——换成和 null 比；v or 默认值：换成 ?? / catch
fn null_check_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    if (to.data != .bool_) return;
    if (e.ty.data == .optional or e.ty.data == .error_union) {
        if (or_after(b, e)) |at| {
            // 后面是字面量的（x or 0、x or "none"）一定是要默认值；别的也可能是在问“有没有”，只当猜测
            const word = if (e.ty.data == .optional) "??" else "catch";
            const text = b.x.c.w.prog.units.items[at.unit].text;
            var i = at.end as usize;
            while (i < text.len and text[i] == ' ') i += 1;
            const literal = i < text.len
                and ((text[i] >= '0' and text[i] <= '9') or text[i] == '"' or text[i] == '\'' or text[i] == '-');
            const title = fmt.alloc_print(b.al(), $"write '{word}'");
            if (literal) b.x.c.fix(title, at, word) else b.x.c.guess(title, at, word);
            return;
        }
    }
    if (e.ty.data != .optional) return;
    const c = b.x.c;
    if (e.span.unit >= c.w.prog.units.items.len) return;
    const text = c.w.prog.units.items[e.span.unit].text;
    if (e.span.begin == 0 or e.span.end as usize >= text.len or e.span.end <= e.span.begin) return;
    if (text[e.span.end] != ')') return;
    if (text[e.span.begin - 1] == '(') {
        c.fix("compare it with null", .{ .unit = e.span.unit, .begin = e.span.end, .end = e.span.end }, " != null");
    } else if (e.span.begin >= 2 and text[e.span.begin - 1] == '!' and text[e.span.begin - 2] == '(') { // if (!v)
        const name = text[e.span.begin..e.span.end];
        c.fix(
            "compare it with null",
            .{ .unit = e.span.unit, .begin = e.span.begin - 1, .end = e.span.end },
            fmt.alloc_print(b.al(), $"{name} == null")
        );
    }
}

// if (flags & 8)、if (!n)（C 的写法）、if (!line)（Python）：整数、切片当真假——换成和 0 比（切片比 len），前面有 ! 的是 == 0
fn zero_check_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    const c = b.x.c;
    const many = e.ty.data == .slice;
    if (to.data != .bool_ or !(e.ty.is_int() or many) or e.ty.is_untyped() or e.span.unit >= c.w.prog.units.items.len)
        return;
    const text = c.w.prog.units.items[e.span.unit].text;
    var at = e.span;
    if (at.begin == 0 or at.end as usize >= text.len or at.end <= at.begin) return;
    const value = zig.operand(b.al(), text[at.begin..at.end]);
    if (at.begin >= 2 and text[at.begin - 1] == '(' and text[at.end] == ')' and text[at.begin - 2] == '!') { // !(flags & 8)
        at.begin -= 1;
        at.end += 1;
    }
    const not = text[at.begin - 1] == '!';
    if (not) at.begin -= 1;
    const new = fmt.alloc_print(b.al(), $"{value}{if (many) ".len" else ""} {if (not) "==" else "!="} 0");
    c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
}

// 刚报的那条挂上“写成 .red”、“写成 'a'”的改法
fn member_fix(b: *Body, e: *const hir.Expr, to: *const Type) void {
    zero_check_fix(b, e, to);
    if (random_of(b, e, to) != null) return; // 有更准的改法
    if (e.ty.is_int() and to.is_int() and !e.ty.is_untyped() and b.x.c.span_text(e.span).len != 0) {
        const new = fmt.alloc_print(b.al(), $"{zig.operand(b.al(), b.x.c.span_text(e.span))} as {tname(b, to)}");
        b.x.c.guess(fmt.alloc_print(b.al(), $"write '{new}'"), e.span, new); // 装不装得下由人看
    }
    if (char_as_text(b, e, to)) |quoted| b.x.c.fix(fmt.alloc_print(b.al(), $"write {quoted}"), e.span, quoted);
    const name = member_as_text(e, to) ?? return;
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '.{name}'"), e.span, fmt.alloc_print(b.al(), $".{name}"));
}

// 只差在哪几个参数那边可以是 null（C 的回调：头文件里的指针都说不准空不空）
fn null_comes(b: *Body, have: []const *Type, want: []const *Type) ?[]const u8 {
    var first: usize = have.len;
    for x, i in have, [0..) {
        const w = want[i];
        if (x == w) continue;
        if (w.data != .optional or w.data.optional != x) return null;
        first = #min(first, i);
    }
    if (first == have.len) return null;
    return fmt.alloc_print(
        b.al(),
        $" (null can come in as parameter {first + 1}: take '{tname(b, want[first])}', and write 'x.!' inside where it never is)"
    );
}

// 要的函数按指针收、给的按值收（PriorityQueue 的比较函数，fn less(a: Item, b: Item)）：参数该怎么写
pub fn by_pointer(b: *Body, from: *const Type, to: *const Type) ?[]const u8 {
    const have = signature_of(from) ?? return null;
    const want = signature_of(to) ?? return null;
    if (have.params.len != want.params.len or have.ret != want.ret) return null;
    var differs = false;
    if (null_comes(b, have.params, want.params)) |how| return how;
    for x, i in have.params, [0..) {
        const w = want.params[i];
        if (x == w) continue;
        if (w.data != .pointer or w.data.pointer.many or w.data.pointer.elem != x) return null;
        differs = true;
    }
    if (!differs) return null;
    var list: []const u8 = "";
    for w, i in want.params, [0..) { list = fmt.alloc_print(b.al(), $"{list}{if (i == 0) "" else ", "}{tname(b, w)}"); }
    return fmt.alloc_print(
        b.al(), $" (it's called with addresses: its parameters are to be ({list}), and '.*' or '.field' reads them)"
    );
}

pub fn signature_of(t: *const Type) ?types.FnInfo {
    return switch (t.data) {
        .function => |f| f,
        .pointer => |p| if (p.elem.data == .function) p.elem.data.function else null,
        .closure => |c| c.data.function,
        else => null
    };
}

// 类型对不上时常见的几种：差一步就对了的，说出那一步（“expected i32, found ?i32”后面接的半句）
// 要一个值、给了一个错误，而这个函数能返回错误：多半是想带着它返回
fn gives_up(b: *Body, e: *const hir.Expr, to: *const Type) bool {
    if (e.ty.data != .error_set or to.data == .error_union or b.x.c.span_text(e.span).len == 0) return false;
    const t = b.func?.ty ?? return false;
    return t.data == .function and t.data.function.ret.data in .{ .error_union, .error_set };
}

// 套在里面的类型（Cache.Entries）里写 Self，想说的是外面那个：fields 里的 cache: *const Self 收不下 Cache 的 self
fn self_is_inner(b: *Body, from: *const Type, to: *const Type) ?[]const u8 {
    const inner = if (to.data == .pointer) to.data.pointer.elem else to;
    const around = if (from.data == .pointer) from.data.pointer.elem else from;
    if (inner.data != .struct_ or inner.data.struct_.named.outer != around) return null;
    const name = tname(b, inner);
    const short = name[(if (name.last_index_of(".")) |i| i + 1 else 0)..];
    return fmt.alloc_print(
        b.al(),
        $" (inside '{short}', 'Self' is '{short}' itself: for the type around it write 'const Outer = Self;' next to '{short}' and use that)"
    );
}

fn mismatch_hint(b: *Body, e: *hir.Expr, to: *Type) []const u8 {
    if (to.data is .vector v and e.ty.data is .array x and v.elem == x.elem and v.len as u64 == x.len as u64) { // 数组 → 向量
        const text = text_of(b, e);
        const own = if (text.len != 0 and text.all(|c| => ascii.is_ident(c) or c == '.')) text else "xs";
        return fmt.alloc_print(b.al(), $" (an array is read into a vector with '#load({tname(b, to)}, &{own})')");
    }
    if (to.data is .array x and e.ty.data is .vector v and v.elem == x.elem and v.len as u64 == x.len as u64)
        return " (a vector is written into an array with '#store(&xs, v)')";
    if (as_function(b, e, to)) |new| return fmt.alloc_print(b.al(), $": it wants a function, '{new}'");
    const from = e.ty;
    if (self_is_inner(b, from, to)) |how| return how;
    if (by_pointer(b, from, to)) |how| return how;
    if (its_items(b, e, to)) |field| {
        const text = text_of(b, e);
        const own = if (text.starts_with("&")) text[1..] else text;
        const whole = fmt.alloc_print(b.al(), $"{if (own.len != 0) own else "….collect(…)"}.{field}");
        return if (field == "items") fmt.alloc_print(b.al(), $" (its items are a slice: '{whole}')")
            else if (field == "str()") fmt.alloc_print(b.al(), $" (the text in it is '{whole}')")
            else if (field == "to_owned()") fmt.alloc_print(b.al(), $" (hand over the text in it: '{whole}')")
            else fmt.alloc_print(b.al(), $" (its field '{field}' is one: '{whole}')");
    }
    if (types.is_string(to) and from.data == .struct_ and tname(b, from) == "BodyReader" and e.data is .field f) // res.body
        return fmt.alloc_print(
            b.al(),
            $" (the body is still on its way: 'try {text_of(b, f.base)}.read_all(a, 1 << 20)' takes it in, up to that many bytes)"
        );
    if (types.is_string(from) and to.data == .struct_ and to.data.struct_.named.name == "std.io.fs.File") // .file = "x.log"
        return " (that's its name; open it first: 'try fs.create(path)' to write, 'try fs.open(path, .{})' to read)";
    if (one_by_one(b, from, to)) |how| return how;
    if (untyped_tuple(b, e, to)) |l|
        return fmt.alloc_print(
            b.al(),
            $" (without a type '.{{ … }}' makes a tuple: say what it is where it's made, '{l.name}: {tname(b, to)}')"
        );
    if (member_as_text(e, to)) |name|
        return fmt.alloc_print(b.al(), $" (a member is written with a dot: '.{name}')");
    if (random_of(b, e, to)) |new|
        return fmt.alloc_print(
            b.al(), $" (a random {tname(b, to)} is '{new}': 'as' panics on the ones that don't fit)"
        );
    if (from.is_int() and to.is_int()) return " (narrowing or changing the sign needs 'as')";
    if (from.is_int() and to.is_float()) if (before_division(b, e)) |end|
        return fmt.alloc_print(
            b.al(), $" (an integer division drops the rest, so convert before it: '{with_as(b, e, end, tname(b, to))}')"
        );
    if (from.is_numeric() and to.is_numeric()) return " (convert with 'as')";
    if (from.is_numeric() and to.data == .vector and to.data.vector.rows == 0 and text_of(b, e).len != 0) // num.clamp(p, 0, hi)
        return fmt.alloc_print(b.al(), $" (the same in every lane is '#splat({text_of(b, e)})')");
    if (from.is_numeric() and to.data == .struct_) return made_from(b, to); // thread.sleep(10)
    if (in_its_field(b, e, to)) |new| return fmt.alloc_print(b.al(), $" (it's made of its fields: '{new}')");
    if (to.data is .pointer pt)
        if (pt.elem.data is .array arr) if (from.data == .slice and arr.elem == from.data.slice.elem)
            return fmt.alloc_print(
                b.al(),
                $" (a slice seen as an array of a known length is 'xs[0..{arr.len}].*': pass '&{if (e.data == .slice and text_of(b, e).len != 0) text_of(b, e) else fmt.alloc_print(b.al(), $"xs[0..{arr.len}]")}.*')"
            );
    if (to.data == .array and from.data == .slice and to.data.array.elem == from.data.slice.elem) // .magic = bytes[0..4]
        return fmt.alloc_print(
            b.al(),
            $" (a slice whose length is known is copied into an array with '.*': 'xs[0..{to.data.array.len}].*')"
        );
    const text = b.x.c.span_text(e.span);
    // vars.get(n) ?? error.unknown、?? self.fail(…)：算到一半要放弃，是 return
    if (gives_up(b, e, to))
        return fmt.alloc_print(
            b.al(), $" (to give up with that error from here, write 'return {if (text.len <= 40) text else "…"}')"
        );
    // 要接口的值、给了满足它的东西：转成接口值要显式写 as，而且是从指针转（接口值指着那个东西，不存一份）；不满足的说差在哪
    if (to.data == .interface_) {
        const it = to.data.interface_;
        const shown = tname(b, to);
        const short = text.len != 0 and text.len <= 40 and text.index_of("\n") == null;
        if (from.data == .pointer) {
            if (satisfies(b, from.data.pointer.elem, it)) |why| return fmt.alloc_print(b.al(), $": {why}");
            const giver = shown.to_lower_ascii(b.al()); // &arena → arena.allocator()、&file → file.reader()
            if (short and method_of_any(b, from.data.pointer.elem, giver))
                return fmt.alloc_print(b.al(), $": write '{text.strip_prefix("&") ?? text}.{giver}()'");
            return fmt.alloc_print(
                b.al(), $": an interface value is made with 'as', write '{if (short) text else "p"} as {shown}'"
            );
        }
        if (from.named() != null) {
            if (satisfies(b, from, it)) |why| return fmt.alloc_print(b.al(), $": {why}");
            if (short and is_place(e))
                return fmt.alloc_print(
                    b.al(),
                    $": an interface value points at the thing (it holds no copy) and is made with 'as', write '&{text} as {shown}'"
                );
            return fmt.alloc_print(
                b.al(),
                $": an interface value points at the thing (it holds no copy): keep this in a variable and write '&x as {shown}'"
            );
        }
    }
    // 要指向一项的指针、给了数组的地址（C 的函数的 T* 参数常这样）：指向第一项的写 &a[0]
    const one = if (to.data == .optional) to.data.optional else to;
    if (one.data == .pointer
            and !one.data.pointer.many
            and from.data == .pointer
            and !from.data.pointer.many
            and from.data.pointer.elem.data == .array
            and from.data.pointer.elem.data.array.elem == one.data.pointer.elem) {
        const shown = if (text.starts_with("&") and text.len <= 40 and text.index_of("\n") == null) text else "&a";
        return fmt.alloc_print(
            b.al(), $" (this points at the whole array; a pointer to its first item is written '{shown}[0]')"
        );
    }
    if (first_item(b, e, to)) |more|
        return fmt.alloc_print(
            b.al(),
            $" (that points to one item, as a C 'T *' does here: write '{if (text.len != 0 and text.len <= 40) text else "xs"}{more}')"
        );
    // 引号用错了：'a' 是一个字（整数），"a" 是字符串
    if (from.data == .untyped_int and text.starts_with("'") and to.data == .slice)
        return " (a string is written with double quotes; single quotes are one character, an integer)";
    if ((from == b.tt().u8_t() or from.data == .untyped_int) and types.is_string(to)) { // methods.contains(0)
        const before = b.x.c.w.prog.units.items[e.span.unit].text[0 .. e.span.begin as usize];
        for name in [_][]const u8{ "index_of", "contains" } {
            if (before.ends_with(fmt.alloc_print(b.al(), $".{name}(")))
                return fmt.alloc_print(b.al(), $" (one byte is looked for with '{name}_byte({text})')");
        }
    }
    // 字符的类型：u8（字节）、u21 / u32（码点）；别的整数要的多半是个数，不提引号
    const bits = if (to.data == .int and !to.data.int.is_signed) to.data.int.bits else 0;
    const char_like = bits == 8 or bits == 21 or bits == 32;
    if (e.data == .str and char_like) {
        if (bits == 8 and e.data.str.len > 1) // out.push("abc")
            return " (that's a piece of text, a u8 is one byte: on the end of a List(u8) text goes with 'append_slice(s)')";
        const quoted = char_as_text(b, e, to) ?? "'a'";
        return fmt.alloc_print(
            b.al(), $" (one character is written with single quotes: {quoted}; double quotes are a string)"
        );
    }
    if (goes_on(from, to)) return " (put 'try' in front: the error goes on by itself, and the value fits)";
    if (list_pair(from, to)) |more| return if (more == "in_arena")
        " (a list made by 'arena.list(T)' goes with its arena: take '*ArenaList(T)' here, or make the list with 'List(T).init(arena.allocator())')"
        else if (more == "to_raw")
        " (a RawList doesn't keep an allocator: 'x.to_raw()' gives it the same memory)"
        else " (a RawList doesn't keep its allocator: 'x.with_allocator(a)' gives the List)";
    // s.find("b")：这些方法要的是编译好的正则
    if (e.data == .str and to.data == .pointer and tname(b, to.data.pointer.elem).ends_with("Regex"))
        return " (this takes a compiled pattern, 'regex.compile(a, \"…\")' from std.core.text.regex; plain text is looked for with 's.index_of(\"…\")' (its position, or null) or 's.contains(\"…\")')";
    if (from.data == .untyped_int and text.starts_with("'") and to.data == .pointer
            and tname(b, to.data.pointer.elem).ends_with("Regex"))
        return " (this takes a compiled pattern; one character is looked for with 's.index_of_byte(c)': its position, or null)";
    const from_number = from.is_int() or from.data == .untyped_int;
    const to_number = to.is_int() or to.data == .untyped_int;
    if (to.data == .bool_ and from.data == .untyped_int) return " (a bool is 'true' or 'false')";
    if (to.data == .bool_ and from.is_int()) return if (text.contains(".compare("))
        " (a bool is needed here: 'x.compare(y) < 0' is whether x comes first)"
        else " (a bool is needed here: compare it, e.g. 'x != 0')";
    if (to.data == .bool_ and from.data is .vector v) if (v.elem.data == .bool_)
        return if (text.contains("!="))
        " (comparing vectors gives one bool for each component: '#reduce_or(v != w)' is whether any of them differs)"
        else " (comparing vectors gives one bool for each component: '#reduce_and(v == w)' is whether all of them are true)";
    if (to.data == .bool_ and from.data == .slice)
        return " (a slice isn't true or false: whether it has anything in it is 'xs.len != 0')";
    if (to.data == .bool_ and from.data == .pointer)
        return " (a pointer isn't true or false, and a plain one is never null: one that may be missing has the type '?*T' and is compared, 'p != null')";
    if (to.data == .bool_ and from.data == .optional) {
        if (or_after(b, e) != null)
            return ": 'or' joins bools; a value to use when it's null is written 'x ?? other' (whether it has one is 'x != null')";
        return " (an optional isn't a bool: compare it, 'x != null'; 'x ?? other' gives a value to use when it's null)";
    }
    if (to.data == .bool_ and from.data == .error_union) {
        if (or_after(b, e) != null)
            return ": 'or' joins bools; a value to use instead of the error is written 'f() catch other'";
        return " (it may be an error, not a bool: 'f() catch other' gives a value to use instead; 'if (f()) |v| { … } else |e| { … }' takes both ways)";
    }
    if ((from.data == .bool_ and to_number)
            or (from.data == .enum_ and to_number)
            or (from_number and to.data == .enum_))
        return " (bool, enums and integers don't convert on their own: write 'as')";
    switch (from.data) {
        .optional => |inner| {
            if (inside_fits(inner, to))
                return " (it may be null: give a default with '??', or unwrap it with '.!' or 'if (x) |v|')";
        },
        .error_union => |eu| {
            if (inside_fits(eu.payload, to)) return " (it may be an error: handle it with 'try', 'catch' or '.!')";
        },
        .pointer => |p| {
            if (!p.many and p.elem == to) return if (to.data == .pointer and takes_address(e))
                " (it's a pointer already: drop the '&')" else " (it's a pointer: read what it points at with '.*')";
            // &cart，cart 是 const
            if (p.is_const and !p.many and p.elem.data is .array arr and to.data is .slice s and s.elem == arr.elem)
                return " (the array is const, and a '[]T' can write to its items: take a '[]const T' where they're only read, or declare the array with 'var')";
            if (to.data == .pointer and to.data.pointer.elem == p.elem and to.data.pointer.many == p.many
                    and p.is_const and !to.data.pointer.is_const) {
                if (e.data is .addr_of x) if (passed(b, x, true)) |how| return fmt.alloc_print(b.al(), $" ({how})");
                if (const_behind(b, e)) |l|
                    return fmt.alloc_print(
                        b.al(),
                        $" ('{l.name}' is declared 'const', so it can only be read through its address: declare it with 'var')"
                    );
                return " (it points at read-only data: a '*const' pointer can't become a writable one)";
            }
        },
        .slice => |s| {
            if (to.data == .pointer and to.data.pointer.many and to.data.pointer.elem == s.elem)
                return if (to.data.pointer.zero_end) " (C wants a 0 after the text: 'c.dupe_z(a, text)' copies it with one, import std.core.c)"
                    else " (a slice's pointer is its '.ptr')";
            if (to.data == .slice and to.data.slice.elem == s.elem and s.is_const and !to.data.slice.is_const) {
                // const names = [_][]const u8{ … }; names.sort();
                if (const_array(e)) |l| return fmt.alloc_print(
                    b.al(), $" ('{l.name}' is declared 'const', so its items can't be changed: declare it with 'var')"
                );
                return if (b.x.c.span_text(e.span) == "\"\"") " (a text is read-only: an empty slice that can be written is '&.{}')"
                    else " (it's read-only: a '[]const' slice can't become a writable one)";
            }
        },
        .array => |arr| {
            if (to.data == .slice and to.data.slice.elem == arr.elem) return " (take a slice of the array: '&x')";
        },
        else => {},
    }
    if (to.data == .pointer and !to.data.pointer.many and to.data.pointer.elem == from) {
        if (from.data == .interface_) return fmt.alloc_print( // w: *io.Writer（Zig 的写法）
            b.al(),
            $" ({tname(b, from)} is a pointer and a method table already: take it as it is, '{tname(b, from)}' and not '{tname(b, to)}')"
        );
        const given = text_of(b, e);
        if (!to.data.pointer.is_const) if (passed(b, e, false)) |how| return fmt.alloc_print(b.al(), $" ({how})");
        if (given.len == 0 or (e.data != .call and given.contains(" "))) return " (pass its address: '&x')";
        return fmt.alloc_print(b.al(), $" (pass its address: '&{given}')");
    }
    if (from.data == .function or from.data == .closure) { // testing.allocator：函数本身，没调
        const f = if (from.data == .closure) from.data.closure.data.function else from.data.function;
        if (f.params.len == 0 and f.ret == to)
            return fmt.alloc_print(b.al(), $" (this is the function itself: call it, '{text}()')");
    }
    return untyped_literal(b, e, to) ?? "";
}

// const paint = .{ .main = … }; 再把 paint 交给要 Colors 的地方：没写类型的 .{ … } 存下来时已经定成它自己的一种类型，
// 该在写它的地方写上类型。x 本身、x 的地址都算
fn untyped_literal(b: *Body, e: *hir.Expr, to: *Type) ?[]const u8 {
    const pointed = e.ty.data == .pointer and !e.ty.data.pointer.many;
    const from = if (pointed) e.ty.data.pointer.elem else e.ty;
    if (from.data != .struct_ or from.data.struct_.shape == .declared) return null;
    var want = if (to.data == .optional) to.data.optional else to;
    if (pointed) want = switch (want.data) {
        .pointer => |p| p.elem,
        .slice => |s| s.elem,
        else => return null
    };
    const many = pointed and to.data == .slice;
    if (!many and (want.data != .struct_ or want.data.struct_.shape != .declared)) return null;
    var text = b.x.c.span_text(e.span);
    if (many and !text.starts_with("&")) // const argv = if (…) &.{ … } else &.{ … }：类型写在变量上
        return fmt.alloc_print(
            b.al(),
            $" (a '.{{ … }}' kept in a variable has a type of its own; say this one where it's declared: '{if (text.all(ascii.is_ident)) text else "x"}: {tname(b, to)} = …')"
        );
    if (text.starts_with("&")) text = text[1..];
    const short = text.len != 0 and text.len <= 40 and text.index_of("\n") == null and !text.starts_with(".{");
    const typed = if (many) fmt.alloc_print(b.al(), $"[_]{tname(b, want)}") else tname(b, want);
    return fmt.alloc_print(
        b.al(),
        $" (a '.{{ … }}' kept in a variable has a type of its own; give it this one where it's written: '{if (short) text else "x"} = {typed}{{ … }}')"
    );
}

fn cast_to(b: *Body, e: *hir.Expr, to: *Type, kind: hir.CastKind) *hir.Expr {
    return mk_at(b, to, e.span, .{ .cast = .{ .kind, .value = e } });
}

// 隐式的转换（syntax.md 第 2.2 节）：不丢信息的才行；不行时报 S002 / S007
// f80 和 f128 互转调 compiler-rt 的 __extendxftf2 / __trunctfxf2：long double 不是 x87 的目标（安卓 x86_64，NDK 的 compiler-rt）没有，报错
pub fn float_resize_ok(b: *Body, from: *Type, to: *Type, at: Span) bool {
    const t = b.x.c.w.opts.target;
    if (!t.is_x86() or t.x87_long_double()) return true;
    const f = types.scalar_of(from).data.float;
    const g = types.scalar_of(to).data.float;
    if (!((f == .f80 and g == .f128) or (f == .f128 and g == .f80))) return true;
    b.x.c.err(
        "S002", at,
        fmt.alloc_print(
            b.al(),
            $"converting between f80 and f128 calls compiler-rt's __extendxftf2 / __trunctfxf2, which {t.name()} doesn't have (its long double is binary128, not x87's); convert through f64"
        )
    );
    return false;
}

// to 是不是 from 包了几层 ? / ! 的样子（?D、!D、!?D）
fn wraps(to: *Type, from: *Type) bool {
    var t = to;
    while (true) {
        t = switch (t.data) {
            .optional => |x| x,
            .error_union => |eu| eu.payload,
            else => return false,
        };
        if (t == from) return true;
    }
}

// *T、[*]T → *anyopaque：不管指着什么、指着几个（同 C 的 void *，c.fwrite(buf.ptr, 1, n, f)），访问的限定照旧
fn forgets(b: *Body, from: *Type, to: *Type) bool {
    if (from.data != .pointer or to.data != .pointer) return false;
    const fp = from.data.pointer;
    const tp = to.data.pointer;
    return !tp.many and tp.elem == b.tt().anyopaque() and (tp.is_const or !fp.is_const)
        and (tp.is_volatile or !fp.is_volatile) and fp.elem.data != .function;
}

pub fn coerce(b: *Body, e: *hir.Expr, to0: ?*Type) *hir.Expr {
    const to = to0 ?? return e;
    const from = e.ty;
    if (from == to or is_err(to) or is_err(from) or to.data == .anyval or from.data == .noreturn) return e;
    if (to.data is .slice want)
        if (from.data is .slice got) if (want.is_const and !got.is_const) padding.check_given(b, e);
    // .magic = "BM"：文字正好那么长的，直接是一段定长的字节（2026-12-27 自己定的，同 C；多了少了都报）
    // 要 *const [4]u8 的（chunk(&out, "IHDR", …)）就指着那段文字：它是常量，一直在
    const by_address = to.data == .pointer and !to.data.pointer.many and to.data.pointer.is_const;
    const lands = if (by_address) to.data.pointer.elem else to;
    if (e.data is .str text) if (lands.data is .array want) {
        if (want.elem == b.tt().u8_t() and want.len == text.len)
            return if (by_address) cast_to(b, e, to, .slice_ptr)
                else array_from(b, e, want.len, .{ .begin = e.span.begin, .end = e.span.end });
        if (want.elem == b.tt().u8_t()) {
            b.x.c.err(
                "S002", e.span,
                fmt.alloc_print(b.al(), $"this text is {text.len} bytes, {tname(b, lands)} holds {want.len}")
            );
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
    };
    if (to.data == .union_ and to.data.union_.choice) {
        if (from.data == .union_ and from.data.union_.choice) return widen_choice(b, e, to);
        if (from.data == .optional) return widen_optional(b, e, to);
        var match: ?u32 = null;
        for v, i in to.data.union_.variants.items, [0..) {
            if (v.name == "null" or v.payload.data == .void_) continue;
            if (v.payload != from
                    and !(from.data == .untyped_int and v.payload.is_int())
                    and !(from.data == .untyped_float and v.payload.is_float()))
                continue;
            if (match != null) {
                b.x.c.err(
                    "S002", e.span,
                    fmt.alloc_print(
                        b.al(),
                        $"multiple alternatives of {tname(b, to)} accept this literal; use 'as' to select its type"
                    )
                );
                return mk_at(b, b.tt().error_t, e.span, .undef);
            }
            match = i as u32;
        }
        // 0 给 f64 | Fault：没有整数的那种，就是浮点的（只有一种浮点时）
        if (match == null and from.data == .untyped_int) {
            for v, i in to.data.union_.variants.items, [0..) {
                if (!v.payload.is_float()) continue;
                if (match != null) return mismatch(b, e, to);
                match = i as u32;
            }
        }
        // u32 给 i64 | []const u8、[]u8 给它：不写 as 就能过去的只有一种时落在那种上（自己定的 2026-12-30）；
        // 整数只找整数的，符号一样的（u32 给 u64 | i64 是 u64）先挑
        for same_sign in [_]bool{ true, false } {
            if (match != null) break;
            for v, i in to.data.union_.variants.items, [0..) {
                const p = v.payload;
                if (v.name == "null" or p.data == .void_ or from.is_int() != p.is_int()) continue;
                if (from.is_int() and same_sign and p.data.int.is_signed != from.data.int.is_signed) continue;
                if (!types.can_requalify(from, p) and !number_widens(from, p)) continue;
                if (match != null) return mismatch(b, e, to);
                match = i as u32;
            }
        }
        const which = match ?? return mismatch(b, e, to);
        const payload = coerce(b, e, to.data.union_.variants.items[which].payload);
        if (is_err(payload.ty)) return payload;
        return mk_at(b, to, e.span, .{ .union_init = .{ .variant = which, .payload } });
    }
    // distinct 的值包成它自己的 ?D / !D / !?D：照常（下面的 switch 包），不算混用
    const wraps_self = wraps(to, from);
    if ((from.distinct_name != null or to.distinct_name != null) and !from.is_untyped() and !wraps_self) {
        const ns = tname_pair(b, to, from);
        b.x.c.err(
            "S002", e.span,
            fmt.alloc_print(
                b.al(), $"expected {ns[0]}, found {ns[1]}: a distinct type doesn't mix with others (convert with 'as')"
            )
        );
        return mk_at(b, b.tt().error_t, e.span, .undef);
    }
    // 函数指针的变量给要 Fn 的地方：上下文就是那个指针
    if (to.data == .closure and from.data is .pointer q)
        if (!q.many and q.elem == to.data.closure) return closure_of_pointer(b, e, to);
    if (to.is_decimal()) { // 十进制：字面量精确落地、窄的十进制、装得下的整数（sema/decimals.bsl）
        if (to_decimal(b, e, to)) |r| return r;
    }
    if (to.is_fixed()) { // 定点：只有字面量（舍入到最近的一格，sema/fixed_point.bsl）
        if (to_fixed(b, e, to)) |r| return r;
    }
    if (from.data == .enum_literal and e.data == .if_expr and to.data != .enum_literal) { // if (c) .a else .b：两支各自落下去
        const f = e.data.if_expr;
        const then = coerce(b, f.then, to);
        const otherwise = coerce(b, f.otherwise, to);
        if (is_err(then.ty) or is_err(otherwise.ty)) return mk_at(b, b.tt().error_t, e.span, .undef);
        return mk_at(b, to, e.span, .{ .if_expr = .{ .cond = f.cond, .then, .otherwise } });
    }
    // 枚举字面量碰到有类型的地方：照那个类型重新查 .名字。要的就是包着枚举字面量的（?T、!T，T 是 comptime x: $T 收的 .left）：
    // 没有可查的成员，照常包（下面的 switch）——再去查会回到这里，没完没了
    if (from.data == .enum_literal and e.data == .str and !wraps_self) {
        if (to.data == .enum_literal) return e;
        var node = ast.Node{
            .span = .{ .begin = e.span.begin, .end = e.span.end },
            .data = .{ .enum_lit = e.data.str }
        };
        return enum_lit(b, &node, e.data.str, to);
    }
    switch (to.data) {
        .error_union => |tu| {
            // !noreturn（只会失败的函数）→ 任意 !T：把那个错误接着往外给（return self.fail(…)）
            if (from.data == .error_union and from.data.error_union.payload.data == .noreturn)
                return mk_at(b, to, e.span, .{ .err_wrap_err = mk_at(
                    b,
                    b.tt().any_error(),
                    e.span,
                    .{ .err_code = e }
                ) });
            if (from.data == .error_union) { // ![]u8 → ![]const u8：表示一样
                if (types.can_requalify(from.data.error_union.payload, tu.payload))
                    return cast_to(b, e, to, .error_set);
                return mismatch(b, e, to);
            }
            if (from.data == .error_set) return mk_at(b, to, e.span, .{ .err_wrap_err = e }); // return error.x
            const inner = coerce(b, e, tu.payload); // T → !T
            if (is_err(inner.ty)) return inner;
            if (tu.payload.data == .void_) { // !void 没有值：右边是调用这类有副作用的要先算（return list.push(a, x); 以前被丢掉）
                const ok = mk_at(b, to, e.span, .{ .err_wrap_ok = null });
                if (inner.data == .undef) return ok;
                const pre = new_block(b, .{ .begin = e.span.begin, .end = e.span.end });
                pre.stmts.push(b.al(), st(b, .{ .begin = e.span.begin, .end = e.span.end }, .{ .expr = inner }));
                return mk_at(b, to, e.span, .{ .stmt_expr = .{ .body = pre, .value = ok } });
            }
            return mk_at(b, to, e.span, .{ .err_wrap_ok = inner });
        },
        .optional => |elem| {
            if (from == elem) return mk_at(b, to, e.span, .{ .opt_wrap = e }); // ?T → ??T（容器里放可选的值：RawList(?T).pop）
            if (from.data == .optional) { // ?*T → ?*const T、?[]u8 → ?[]const u8（表示一样）
                if (types.can_requalify(from.data.optional, elem)) return cast_to(b, e, to, .slice_to_const);
                if (forgets(b, from.data.optional, elem)) return cast_to(b, e, to, .ptr_cast); // ?*T → ?*anyopaque：c.free(l.items)
                return if (number_widens(from.data.optional, elem)) widened(b, e, to) else mismatch(b, e, to);
            }
            const inner = coerce(b, e, elem); // T → ?T：先落到 T 上再包
            if (is_err(inner.ty)) return inner;
            return mk_at(b, to, e.span, .{ .opt_wrap = inner });
        },
        else => {},
    }
    // const script = "…"; lua.dostring(l, script)：编译期就知道的文字后面有结尾的 0，同直接写在这里的（2026-12-29 自己定的）
    const wants_zero = (to.data is .pointer zp and zp.zero_end and zp.elem == b.tt().u8_t() and zp.is_const)
        or (to.data is .slice zs and zs.zero_end and zs.elem == b.tt().u8_t() and zs.is_const);
    if (from.data is .slice fs and fs.zero_end and to.data is .pointer zp) // [:0]const u8 当 C 的字符串交：结尾的 0 类型上写着
        if (zp.many
            and zp.zero_end
            and zp.elem == fs.elem
            and (zp.is_const or !fs.is_const)) return cast_to(b, e, to, .slice_ptr);
    if (wants_zero and e.data != .str and from.data == .slice and from.data.slice.elem == b.tt().u8_t()) {
        const k = ct_value(b, e);
        if (k.data == .str) return coerce(b, k, to);
    }
    if (e.data == .str
            and to.data == .pointer
            and to.data.pointer.many
            and to.data.pointer.is_const
            and to.data.pointer.elem == b.tt().u8_t())
        return cast_to(b, e, to, .slice_ptr);
    if (e.data == .str
            and to.data == .slice
            and to.data.slice.zero_end
            and to.data.slice.is_const
            and to.data.slice.elem == b.tt().u8_t())
        return cast_to(b, e, to, .slice_to_const);
    if (from.data == .untyped_int) {
        if (e.data != .int) { // 没定类型的整数总是检查时折好的常量；折不出来的是前面报过错的
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        const v = e.data.int;
        if (to.is_int()) {
            if (!fits(v, to)) {
                b.x.c.err(
                    "S007", e.span,
                    fmt.alloc_print(b.al(), $"the constant {v} doesn't fit in {tname(b, to)}{same_bits(b, v, to)}")
                );
                return mk_at(b, b.tt().error_t, e.span, .{ .int = v });
            }
            return mk_at(b, to, e.span, .{ .int = v });
        }
        if (to.is_float()) return land_rat(b, e, to, rat_of(b, e));
    }
    if (from.data == .untyped_float and to.is_float()) {
        if (e.data != .rat) { // 同上：没定类型的小数是折好的有理数
            return mk_at(b, b.tt().error_t, e.span, .undef);
        }
        return land_rat(b, e, to, e.data.rat.*);
    }
    if (from.is_int()) {
        if (to.is_int() and int_widens(from, to)) return cast_to(b, e, to, .int_resize);
        if (to.is_float() and int_fits_float(from, to)) return cast_to(b, e, to, .int_to_float);
    }
    if (from.is_float()
            and to.is_float()
            and from.data.float != to.data.float
            and from.data.float.widens_to(to.data.float)) {
        if (!float_resize_ok(b, from, to, e.span)) return mk_at(b, b.tt().error_t, e.span, .undef);
        return cast_to(b, e, to, .float_resize);
    }
    switch (from.data) {
        .pointer => |fp| {
            switch (to.data) {
                .pointer => |tp| {
                    if (tp.many
                            and !fp.many
                            and fp.elem.data == .array
                            and fp.elem.data.array.elem == tp.elem
                            and (tp.is_const or !fp.is_const)
                            and (tp.is_volatile or !fp.is_volatile))
                        return cast_to(b, e, to, .ptr_cast);
                    if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const);
                    if (forgets(b, from, to)) return cast_to(b, e, to, .ptr_cast);
                },
                .slice => |ts| {
                    if (!fp.many
                            and !fp.is_volatile
                            and fp.elem.data == .array
                            and types.behind_ok(fp.elem.data.array.elem, ts.elem, ts.is_const)
                            and (ts.is_const or !fp.is_const))
                        return cast_to(b, e, to, .array_ptr_to_slice);
                },
                else => {},
            }
        },
        .slice => if (types.can_requalify(from, to)) return cast_to(b, e, to, .slice_to_const),
        else => {},
    }
    return mismatch(b, e, to);
}

// 里面有整数除法的整数算式（x / w * 2）：该转成小数的是除法左边最前头的那个，给出它在哪儿结束；没有除法是 null
fn before_division(b: *Body, e: *const hir.Expr) ?u32 {
    var at = e;
    var found: ?*const hir.Expr = null;
    while (at.data is .binary q) {
        if (q.op == .div and at.ty.is_int()) found = at;
        at = q.lhs;
    }
    var l: *const hir.Expr = (found ?? return null).data.binary.lhs;
    while (l.data is .binary q) {
        if (q.op != .mul and q.op != .div) break;
        l = q.lhs;
    }
    if (l.data == .int and l.ty.is_untyped()) return null;
    // 括号不在 HIR 的位置里：(a + b) / 2 转在括号后面
    const text = b.x.c.w.prog.units.items[l.span.unit].text;
    var end = l.span.end;
    var begin = l.span.begin;
    while (begin > 0 and text[begin as usize - 1] == '(' and end as usize < text.len and text[end as usize] == ')'
            and begin > e.span.begin) {
        begin -= 1;
        end += 1;
    }
    return if (end <= e.span.end) end else null;
}

// e 的源码，在 end 那儿插上 as to
fn with_as(b: *Body, e: *const hir.Expr, end: u32, to: []const u8) []const u8 {
    const text = b.x.c.span_text(e.span);
    const at = (end - e.span.begin) as usize;
    return fmt.alloc_print(b.al(), $"{text[0..at]} as {to}{text[at..]}");
}

fn convert_there(b: *Body, e: *const hir.Expr, end: u32, to: []const u8) void {
    b.x.c.fix(
        "convert before dividing", .{ .unit = e.span.unit, .begin = end, .end = end },
        fmt.alloc_print(b.al(), $" as {to}")
    );
}

// total / n、1.5 * n：一边浮点（字面量也算）、一边是整数的变量——说把整数那边转成浮点，带改法；不是这样的给 false
fn int_beside_float(b: *Body, x: *hir.Expr, y: *hir.Expr, op_span: ast.Span) bool {
    const n = if (x.ty.is_int()) x else y;
    const f = if (n == x) y.ty else x.ty;
    if (!n.ty.is_int() or (!f.is_float() and f.data != .untyped_float)) return false;
    const old = b.x.c.span_text(n.span);
    const to = if (f.is_float()) tname(b, f) else "f64";
    if (before_division(b, n)) |end| { // x / w * 3.5：(x / w) as f64 已经丢了余数
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, x.ty)} and {tname(b, y.ty)} (an integer division drops the rest, so convert before it: '{with_as(b, n, end, to)}')"
        );
        convert_there(b, n, end, to);
        return true;
    }
    const new = if (old.index_of(" ") == null) fmt.alloc_print(b.al(), $"{old} as {to}")
        else fmt.alloc_print(b.al(), $"({old}) as {to}");
    rep(
        b, "S002", op_span,
        $"the two sides have different types: {tname(b, x.ty)} and {tname(b, y.ty)} (convert the integer: '{new}')"
    );
    if (old.len != 0) b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    return true;
}

// p 是指向数组的指针（不是多个的），数组的元素和切片 s 的一样
fn array_ptr_of(p: *Type, s: *Type) bool {
    if (p.data != .pointer or p.data.pointer.many) return false;
    const e = p.data.pointer.elem;
    return e.data == .array and e.data.array.elem == s.data.slice.elem;
}

// 有符号的 wide 装得下无符号的 t 的每个值（i64 和 u32）
fn holds_all(wide: *Type, t: *Type) bool {
    return wide.data.int.is_signed and !t.data.int.is_signed and wide.data.int.bits > t.data.int.bits;
}

fn widen_fix(b: *Body, e: *hir.Expr, to: *Type) void {
    if (e.span.unit != b.x.c.unit) return;
    const new = fmt.alloc_print(b.al(), $"{zig.operand(b.al(), b.x.c.span_text(e.span))} as {tname(b, to)}");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}' (nothing is lost)"), e.span, new);
}

/// 两个指针（可空的也算）指着同一种类型：两边都转得过去的那一种，有一边只读就只读，有一边可空就可空；不是这种的是 null
pub fn same_target(b: *Body, ta: *Type, tb: *Type) ?*Type {
    const xa = if (ta.data == .optional) ta.data.optional else ta;
    const xb = if (tb.data == .optional) tb.data.optional else tb;
    if (xa.data != .pointer or xb.data != .pointer) return null;
    const pa = xa.data.pointer;
    const pb = xb.data.pointer;
    if (pa.elem != pb.elem or pa.many != pb.many or pa.is_volatile != pb.is_volatile) return null;
    const both = b.tt()
        .pointer_of(.{ ..pa, .is_const = pa.is_const or pb.is_const, .zero_end = pa.zero_end and pb.zero_end });
    return if (ta != xa or tb != xb) b.tt().optional(both) else both;
}

// 二元运算两边落到同一个类型上（字面量跟着另一边；同符号的窄的加宽）
pub fn unify(b: *Body, x: **hir.Expr, y: **hir.Expr, op_span: ast.Span) bool {
    const ta = x.*.ty;
    const tb = y.*.ty;
    if (is_err(ta) or is_err(tb)) return false;
    if (ta == tb) return true;
    if (ta.data == .noreturn or tb.data == .noreturn) return true;
    if ((ta.distinct_name != null or tb.distinct_name != null) and !ta.is_untyped() and !tb.is_untyped()) {
        rep(
            b, "S002", op_span,
            $"this mixes {tname(b, ta)} and {tname(b, tb)} (a distinct type doesn't mix with others; convert one with 'as')"
        );
        return false;
    }
    if (ta.is_untyped() and tb.is_untyped()) { // 一个整数一个小数：整数变成（精确的）小数
        if (ta.data == .untyped_int) {
            x.* = rat_expr(b, x.*.span, rat_of(b, x.*));
        } else {
            y.* = rat_expr(b, y.*.span, rat_of(b, y.*));
        }
        return true;
    }
    if ((ta.data == .untyped_float or tb.data == .untyped_float) and int_beside_float(b, x.*, y.*, op_span))
        return false; // 1.5 * n
    if (ta.is_untyped() or (ta.data == .enum_literal and tb.data != .enum_literal)) { // if (c) .r else prev：.r 照另一边的类型查
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    if (tb.is_untyped() or (tb.data == .enum_literal and ta.data != .enum_literal)) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (ta.data == .slice and tb.data == .slice and ta.data.slice.elem == tb.data.slice.elem) {
        // 两边都变成装得下它们的那一种：有一边只读就只读，有一边不带结尾的 0 就不带（z == s 和 s == z 一样能写）
        const sa = ta.data.slice;
        const sb = tb.data.slice;
        const both = b.tt().slice_z(sa.elem, sa.is_const or sb.is_const, sa.zero_end and sb.zero_end);
        if (ta != both) x.* = coerce(b, x.*, both);
        if (tb != both) y.* = coerce(b, y.*, both);
        return true;
    }
    if (same_target(b, ta, tb)) |both| { // 指着同一种东西的指针，只差只读：比的是地址
        if (ta != both) x.* = coerce(b, x.*, both);
        if (tb != both) y.* = coerce(b, y.*, both);
        return !is_err(x.*.ty) and !is_err(y.*.ty);
    }
    if (ta.is_int() and tb.is_int()) {
        if (ta.data.int.is_signed != tb.data.int.is_signed) {
            const wide = if (holds_all(ta, tb)) ta else if (holds_all(tb, ta)) tb else null;
            const other = if (wide == ta) tb else ta;
            const how = if (wide) |t| fmt.alloc_print(b.al(), $" ({tname(b, t)} holds every {tname(b, other)})")
                else "";
            rep(
                b, "S008", op_span,
                $"signed and unsigned integers don't mix ({tname(b, ta)} and {tname(b, tb)}); convert one side with 'as'{how}"
            );
            if (wide) |t| widen_fix(b, if (t == ta) y.* else x.*, t);
            return false;
        }
        if (ta.data.int.bits >= tb.data.int.bits) y.* = coerce(b, y.*, ta) else x.* = coerce(b, x.*, tb);
        return true;
    }
    if (ta.is_float() and tb.is_float()) { // 往不丢信息的一边变；f16 和 bf16 谁也装不下谁
        if (tb.data.float.widens_to(ta.data.float)) {
            y.* = coerce(b, y.*, ta);
        } else if (ta.data.float.widens_to(tb.data.float)) {
            x.* = coerce(b, x.*, tb);
        } else {
            rep(
                b, "S008", op_span,
                $"{tname(b, ta)} and {tname(b, tb)} don't mix (neither holds every value of the other); convert one side with 'as'"
            );
            return false;
        }
        return true;
    }
    // 切片和指向数组的指针（word == &buf）：指针转成切片（同传参）
    if (ta.data == .slice and array_ptr_of(tb, ta)) {
        y.* = coerce(b, y.*, ta);
        return !is_err(y.*.ty);
    }
    if (tb.data == .slice and array_ptr_of(ta, tb)) {
        x.* = coerce(b, x.*, tb);
        return !is_err(x.*.ty);
    }
    // xs == [_]u32{ 1, 2 }：切片和数组（不是它的地址）
    const side = if (ta.data == .slice) tb else ta;
    const side_e = if (ta.data == .slice) y else x;
    const seen = if (ta.data == .slice) ta else tb;
    if (seen.data == .slice and side.data == .array and side.data.array.elem == seen.data.slice.elem) {
        if (types.is_string(seen) and (is_place(side_e.*) or b.func != null)) { // end == "\r\n"（end 是 [2]u8）：文字按内容比、数组也按内容比，混着的把数组当切片
            const at = ast.Span{ .begin = side_e.*.span.begin, .end = side_e.*.span.end };
            const ptr = if (is_place(side_e.*)) addr_of(b, side_e.*, at) else temporary_addr(b, side_e.*, true, at, at);
            side_e.* = coerce(b, ptr, b.tt().slice(side.data.array.elem, true));
            return !is_err(side_e.*.ty);
        }
        const xs = if (ta.data == .slice) x.* else y.*;
        const ys = if (ta.data == .slice) y.* else x.*;
        const how = fmt.alloc_print(b.al(), $"{text_of(b, xs)}.eql(&{text_of(b, ys)})");
        const both = text_of(b, xs).len != 0 and text_of(b, ys).len != 0;
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)} (compare what's in them with 'eql', the array by its address: '{if (both) how else "xs.eql(&ys)"}')"
        );
        if (both and b.x.c.span_text(b.at(op_span)) in .{ "==", "!=" }) {
            const new = fmt.alloc_print(b.al(), $"{if (b.x.c.span_text(b.at(op_span)) == "!=") "!" else ""}{how}");
            b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), .{
                .unit = x.*.span.unit, .begin = #min(x.*.span.begin, y.*.span.begin),
                .end = #max(x.*.span.end, y.*.span.end)
            }, new);
        }
        return false;
    }
    // c == "red"：枚举和写成文本的成员名
    const text = if (member_as_text(y.*, ta) != null) y.* else x.*;
    const enum_t = if (text == y.*) ta else tb;
    if (member_as_text(text, enum_t)) |name| {
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)} (a member is written with a dot: '.{name}')"
        );
        member_fix(b, text, enum_t);
        return false;
    }
    // s[0] == "a"：一个字节和写成文本的一个字符
    const one = if (char_as_text(b, y.*, ta) != null) y.* else x.*;
    if (char_as_text(b, one, if (one == y.*) ta else tb)) |quoted| {
        rep(
            b, "S002", op_span,
            $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)} (one character is written with single quotes: {quoted}; double quotes are a string)"
        );
        member_fix(b, one, if (one == y.*) ta else tb);
        return false;
    }
    if (int_beside_float(b, x.*, y.*, op_span)) return false;
    if ((ta.data == .error_union and tb.data == .error_set) or (tb.data == .error_union and ta.data == .error_set)) {
        const whole = if (ta.data == .error_union) ta else tb;
        rep(
            b, "S002", op_span,
            $"a {tname(b, whole)} holds a value or an error, take it apart first: 'if (x) |v| {{ … }} else |e| {{ … e == error.name … }}' (in a test: 'try #expect_error(error.name, f())')"
        );
        return false;
    }
    rep(b, "S002", op_span, $"the two sides have different types: {tname(b, ta)} and {tname(b, tb)}");
    return false;
}

// 写的是 &x：&f() 这样的是先放进临时变量再取地址
fn takes_address(e: *const hir.Expr) bool {
    if (e.data is .stmt_expr s) if (s.value) |v| return v.data == .addr_of;
    return e.data == .addr_of;
}

// -1 as u32：要的多半是那几位的补码，说怎么写；一样宽的带符号的也放不下的不是
fn same_bits(b: *Body, v: i512, to: *Type) []const u8 {
    const bits = to.data.int.bits;
    if (v >= 0 or to.data.int.is_signed or bits == 0 or bits > 256 or v < -(1 as i512 << (bits - 1) as u9)) return "";
    const t = tname(b, to);
    return fmt.alloc_print(b.al(), $": the same bits, as two's complement, are '#bit_cast({t}, {v} as i{bits})'");
}
