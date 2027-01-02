//*
泛型类型的实例：实参求出来、按值当键找到或者造出那一份（List(u8)、Matrix(3, 4)）；自己套自己越套越大的停下来报。
*//

import std.core.mem;
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .reflect;
import .code_index;

// “'PriorityQueue' takes 1 parameter (T)”
fn takes_types(a: mem.Allocator, v: *const ast.VarDecl) []const u8 {
    var names: []const u8 = "";
    for p in v.params { names = fmt.alloc_print(a, $"{names}{if (names.len == 0) "" else ", "}{p.name}"); }
    return fmt.alloc_print(
        a, $"'{v.name}' takes {v.params.len} parameter{if (v.params.len == 1) "" else "s"} ({names})"
    );
}

// PriorityQueue(Job, less).init(a)、PriorityQueue(Job, void, less).init(a, {})（C++、Zig 把比较写在类型里）：
// 比较是给 init 的，PriorityQueue(Job).init(less)；字段的类型只去掉多的
fn order_to_init(x: Ctx, args: []*ast.Node) void {
    const c = x.c;
    const text = c.w.prog.units.items[c.unit].text;
    const first = args[0].span;
    const order = args[args.len - 1].span;
    const less = text[order.begin as usize .. order.end as usize];
    const rest = text[order.end as usize ..];
    const tail = rest.strip_prefix(").init(") ?? {
        c.fix(
            "leave the comparison to init: 'PriorityQueue(T).init(less)'",
            .{ .unit = c.unit, .begin = first.end, .end = order.end }, ""
        );
        return;
    };
    const close = tail.index_of(")") ?? return;
    if (tail[0..close].contains("(") or less.contains("\n")) return;
    const end = order.end + (").init(".len + close + 1) as u32;
    const new = fmt.alloc_print(c.al(), $").init({less})");
    c.fix(
        fmt.alloc_print(c.al(), $"give the comparison to init: '{new[1..]}'"),
        .{ .unit = c.unit, .begin = first.end, .end }, new
    );
}

// RawList(u32)、geo.Pair(i32, u8)：实参在调用方这里算，实例在模板所在的模块里造
pub fn instantiate_type(x: Ctx, s: *Symbol, args: []*ast.Node, at: ast.Span) *Type {
    const v = s.decl.!.data.var_decl;
    if (args.len > v.params.len) {
        report_in(x, "S010", at, $"{takes_types(x.al(), v)}, got {args.len}");
        if (v.name == "PriorityQueue" and args.len in [2..3]) order_to_init(x, args);
        const unit = x.c.w.mods[s.owner].unit;
        if (reflect.doc_at(x, unit, v.name_span.begin)) |says|
            x.c.note(x.c.at_unit(unit, v.name_span), fmt.alloc_print(x.al(), $"'{v.name}': {says.headline()}"));
        return x.error_t();
    }
    var given: RawList(hir.Value) = .{};
    defer given.deinit(x.al());
    // 前面的类型实参绑上，后面参数的类型能用它们（comptime edges: []const Edge(S, E)）
    const env = mem.create(x.al(), hir.Env);
    env.* = .{};
    const decl_ctx = Ctx{ .c = &x.c.w.mods[s.owner], .env };
    for arg, i in args, [0..) {
        const p = v.params[i];
        if (is_type_kw(p.ty)) {
            var t = pointee(x, arg);
            if (x.c.w.guessing and types.has_error(t)) t = code_index.unknown_type(x.c); // 别的参数是知道的：照样造
            if (is_error(t)) {
                index_rest(x, v.params, args, i + 1);
                return t;
            }
            given.push(x.al(), .{ .ty = t });
            env.put(x.al(), p.name, .{ .ty = t });
        } else {
            // 参数写了类型（不带 $T）时照它查实参：.{ .closed, .open, .opened } 里的 .closed 要它落地
            var want: ?*Type = null;
            if (p.ty != null and !has_infer(p.ty)) {
                const w = x.c.w;
                const mark = w.mark();
                const t = resolve_type(decl_ctx, p.ty);
                if (w.errors != mark.errors or is_error(t)) w.rewind(mark) else want = t;
            }
            const val = comptime_value(x, arg, want) ?? {
                index_rest(x, v.params, args, i + 1);
                return x.error_t();
            };
            given.push(x.al(), val);
            env.put(x.al(), p.name, val);
        }
    }
    const inst = type_instance(&x.c.w.mods[s.owner], v, &given, x.c.at(at));
    settle_idle(x.c.w); // 函数体里写的实例：没有外层的声明替它解析
    return inst;
}

// LSP：前面的实参出了错、实例造不出来了，后面写的类型实参照样解析一遍（HashMap(FieldType(Row, key), Row) 里后一个 Row：
// 只为登记，着色、跳转；报的错丢掉）
fn index_rest(x: Ctx, params: []const ast.Param, args: []*ast.Node, from: usize) void {
    const w = x.c.w;
    if (w.opts.index == null) return;
    const mark = w.mark();
    for arg, i in args, [0..) {
        if (i >= from and i < params.len and is_type_kw(params[i].ty)) _ = pointee(x, arg);
    }
    w.rewind(mark);
}

// 类型构造器的编译期实参：整数、bool、字符串，或者由它们（和类型、枚举成员）组成的结构体、数组、元组（写字面量、常量的名字、
// 编译期的式子都行；函数体里能用局部常量）。复合的按渲染出的键分实例（同函数的 comptime 参数，fsm.Machine 的转移表、ecs.World 的类型元组）
fn comptime_value(x: Ctx, n: *ast.Node, want: ?*Type) ?hir.Value {
    switch (n.data) {
        .bool_lit => |b| if (want == null or want.data == .bool_) return .{ .bool_ = b },
        .string_lit => |s| if (want == null or want.data == .slice)
            return .{ .str = .{ .text = s, .at = x.c.at(n.span) } },
        else => {},
    }
    if (want == null or want.is_int()) {
        if (known_int(x, n, 0)) |v| return .{ .int = .{ .v, .ty = x.tt().untyped_int_t } };
    }
    const errors = x.c.w.errors;
    const e = ct_known(if (x.scope) |sb| expr(sb, n, want) else check_outside(x, n, want));
    if (x.c.w.errors != errors) return null; // 实参里有报过错的（.{ .a, .go, .d } 写错了名字）：不造实例，错不往里面带
    switch (e.data) {
        .int => |v| return .{ .int = .{ .v = v as i128, .ty = x.tt().untyped_int_t } },
        .bool_ => |v| return .{ .bool_ = v },
        .str => |t| return .{ .str = .{ .text = t, .at = x.c.at(n.span) } },
        else => {},
    }
    if (is_error(e.ty)) return null;
    if (is_constant(e) and has_key(e)) return .{ .expr = e };
    report_in(
        x, "S019", n.span,
        $"a type's compile-time argument must be known when compiling: an integer, a bool, a string, or a struct / array / tuple built from them"
    );
    return null;
}

// 类型里的编译期整数（数组和 #Vector 的长度、#Int 的位数、#Fixed 的小数位）：函数体里能写局部常量，函数体以外照全局常量的初值算
pub fn type_int(x: Ctx, n: *ast.Node, want: *Type) ConstInt {
    return if (x.scope) |sb| const_int_in(sb, n, want) else const_int_of(x, n, want);
}

// 泛型拿越来越大的实参实例化自己（S028）：最多套几层（实参里套着的、正在一层层解析的；仓库和 basalt-query 里最多 6 层，
// 2026-12-21 量的）、实参写出来最长多少（越来越长的常量）
const max_instance_key = 16384;

const max_instance_depth = 64;

pub const max_made_depth = 24; // 类型函数：一层要在解释器里跑一遍，栈用得多

// 一个实参里最多套着几层泛型实例（编译期常量里放着的类型也算）
fn value_depth(v: hir.Value) u32 {
    return switch (v) {
        .ty => |t| #max(types.instance_depth(t), types.wraps(t) / 4), // P(*T) 里再造 P(*T)：长出来的是一串指针
        .expr => |e| const_depth(e),
        else => 0,
    };
}

fn const_depth(e: *const hir.Expr) u32 {
    var d = types.instance_depth(e.ty);
    switch (e.data) {
        .type_value => |t| d = #max(d, types.instance_depth(t)),
        .opt_wrap, .const_slice => |x| d = #max(d, const_depth(x)),
        .struct_init, .array_init => |xs| {
            for x in xs { d = #max(d, const_depth(x)); }
        },
        .union_init => |u| {
            if (u.payload) |x| d = #max(d, const_depth(x));
        },
        else => {},
    }
    return d;
}

pub fn env_depth(env: *const hir.Env) u32 {
    var d: u32 = 0;
    for *kv in env.items { d = #max(d, value_depth(kv.value)); }
    return d + 1;
}

// 套了 deep 层、实参写出来 long 个字符的实例还造不造：太深、太长是没完没了地造自己，报一条，是 true
pub fn keeps_growing(
    m: *Checker, name: []const u8, deep: u32, long: usize, at: Span, most: u32 = max_instance_depth
) bool {
    if (deep <= most and long <= max_instance_key) return false;
    for *d in m.w.diags.items { // 停下来往回走的时候又碰到同一处（F(F(T)) 的里头、外头那个）
        if (d.code == "S028" and d.span.unit == at.unit and d.span.begin < at.end and at.begin < d.span.end)
            return true;
    }
    const how = if (deep > most) fmt.alloc_print(m.al(), $"{deep} generics deep")
        else fmt.alloc_print(m.al(), $"{long} characters");
    m.err(
        "S028", at,
        fmt.alloc_print(
            m.al(), $"the arguments of '{name}' keep growing ({how}): a generic that instantiates itself without end?"
        )
    );
    return true;
}

// const Vector(N: usize, T: type) = Matrix(N, 1, T);：右边是另一个类型，不是新造的——那是个函数
fn another_type(m: *Checker, v: *const ast.VarDecl, value: *const ast.Node) void {
    const text = m.w.prog.units.items[m.unit].text;
    const name = m.span_text(m.at(v.name_span));
    const head = text[v.name_span.end as usize .. value.span.begin as usize]; // (N: usize, T: type) =
    const eq = head.last_index_of("=") ?? head.len;
    const body = m.span_text(m.at(value.span));
    const write = fmt.alloc_print(m.al(), $"fn {name}{head[0..eq].trim()} type {{ return {body}; }}");
    m.err(
        "S005", m.at(v.name_span),
        fmt.alloc_print(
            m.al(),
            $"'const Name(…) = struct {{ … }};' makes a new struct, union or enum; '{name}' stands for a type made elsewhere, so it's a function: '{write}'"
        )
    );
    const from = v.name_span.begin as usize;
    const semi = value.span.end as usize;
    if (from >= 6 and text[from - 6 .. from] == "const " and semi < text.len and text[semi] == ';')
        m.fix(
            fmt.alloc_print(m.al(), $"write '{write}'"),
            .{ .unit = m.unit, .begin = from as u32 - 6, .end = semi as u32 + 1 }, write
        );
}

// 按实参造（或者找到造过的）类型的实例：少了的参数用默认值（能用前面的参数）
pub fn type_instance(m: *Checker, v: *ast.VarDecl, given: *RawList(hir.Value), at: Span) *Type {
    const tt = m.w.types;
    const decl = v.value ?? return tt.error_t;
    if (decl.data != .container_type) {
        another_type(m, v, decl);
        return tt.error_t;
    }
    const env = mem.create(m.al(), hir.Env);
    env.* = .{};
    const x = Ctx{ .c = m, .env };
    for p, i in v.params, [0..) {
        var b: hir.Value = undefined;
        if (i < given.items.len) {
            b = given.items[i];
        } else {
            const dv = p.value;
            if (dv == null) {
                m.err(
                    "S010", at,
                    fmt.alloc_print(m.al(), $"{takes_types(m.al(), v)}, got {given.items.len}")
                );
                return tt.error_t;
            }
            if (is_type_kw(p.ty)) {
                b = .{ .ty = resolve_type(x, dv) };
            } else {
                const found_b = comptime_value(
                    x, dv, if (p.ty != null and !has_infer(p.ty)) resolve_type(x, p.ty) else null
                );
                if (found_b == null) return tt.error_t;
                b = found_b;
            }
            given.push(m.al(), b);
        }
        if (b == .int and !is_type_kw(p.ty) and !has_infer(p.ty))
            b = .{ .int = .{ .v = b.int.v, .ty = resolve_type(x, p.ty) } }; // 落到参数的类型上
        // comptime table: $T：按常量的类型绑 T
        if (b == .expr and p.ty != null and p.ty.data == .infer_type)
            env.put(m.al(), p.ty.data.infer_type, .{ .ty = b.expr.ty });
        env.put(m.al(), p.name, b);
    }
    // 实参里带着报过错的类型不造实例：错报过了，造出来里面的错一层层放大
    for b in given.items {
        if (b == .ty and types.has_error(b.ty)) return tt.error_t;
    }
    var tmp = mem.Arena.init(mem.c_allocator()); // 键在这里拼，查到就不要了（同 generic_calls.bsl 的 fn_instance）
    defer tmp.deinit();
    const ta = tmp.allocator();
    const full = args_text(ta, given.items, true);
    var depth: u32 = 1;
    for b in given.items {
        depth = #max(depth, value_depth(b) + 1);
    }
    if (keeps_growing(m, v.name, #max(depth, m.w.instancing + 1), full.len, at)) return tt.error_t;
    const key_args = types.bounded(ta, full);
    const addr: u64 = #int_from_ptr(v);
    const looked = fmt.alloc_print(ta, $"{addr}{key_args}");
    if (m.instances.get(looked)) |t| return t;
    const key = mem.dupe(m.al(), u8, looked);
    const display = fmt.alloc_print(m.al(), $"{v.name}{args_text(ta, given.items, false)}");
    const t = new_named(m, decl, display, v.name_span);
    const nd = t.named().!;
    nd.name = fmt.alloc_print(m.al(), $"{prefixed(m, v.name)}{key_args}");
    nd.env = env;
    nd.depth = depth;
    nd.site = at;
    nd.ctor = v;
    nd.attrs = v.attrs;
    m.instances.put(m.al(), key, t);
    m.made_types.push(m.al(), t);
    m.w.instancing += 1;
    defer m.w.instancing -= 1;
    resolve_named(m, t);
    return t;
}

// 实例的名字：key 时用 type_key（不会撞），显示用 basalt 的写法（太长的截短）
pub fn args_text(a: mem.Allocator, args: []const hir.Value, key: bool) []const u8 {
    var out = List(u8).init(a);
    out.push('(');
    for b, i in args, [0..) {
        if (i != 0) out.append_slice(", ");
        out.append_slice(value_text(a, b, key));
    }
    out.push(')');
    return out.to_owned_slice();
}

fn value_text(a: mem.Allocator, b: hir.Value, key: bool) []const u8 {
    const s: []const u8 = switch (b) {
        .ty => |t| return if (key) types.type_key(a, t) else types.shown(a, types.type_name(a, t)),
        .str => |sv| {
            const str = sv.text;
            return if (key or str.len <= 24) fmt.alloc_print(a, $"\"{str}\"")
                else fmt.alloc_print(a, $"\"{str[0..21]}…\"");
        },
        .int => |iv| if (if (key) null else named_member(iv.ty, iv.v)) |m| fmt.alloc_print(a, $".{m}")
            else fmt.alloc_print(a, $"{iv.v}"),
        .bool_ => |v| if (v) "true" else "false",
        .expr => |x| return if (key) (const_key(a, x) ?? "?") else short_const(a, x),
    };
    return if (!key and s.len > 24) fmt.alloc_print(a, $"{s[0..21]}…") else s;
}

// 实例名里复合的编译期实参（报错、悬停、调用栈里看的）：装得下的原样写，&.{ 1, 3, 5 }；长的、里面还有别的写成 .{…}、&.{…}；别的照类型名
fn short_const(a: mem.Allocator, e: *const hir.Expr) []const u8 {
    return switch (e.data) {
        .struct_init, .array_init => |xs| {
            var all = List([]const u8).init(a);
            defer all.deinit();
            // 结构体的写出字段名，是 0、false、空的略去：Quantity(.{ .m = 1, .s = -1 })
            const fields = if (e.ty.data is .struct_ s and s.shape == .declared) s.fields.items else &.{};
            for x, i in xs, [0..) {
                const v = plain_const(a, x) ?? return ".{…}";
                if (i >= fields.len) all.push(v)
                else if (!(v in .{ "0", "false", "\"\"" })) all.push(fmt.alloc_print(a, $".{fields[i].name} = {v}"));
            }
            if (all.items.len == 0) return ".{}";
            const text = fmt.alloc_print(a, $".{{ {all.items.join(a, ", ")} }}");
            return if (text.len <= if (fields.len != 0) 36 as usize else 23) text else ".{…}"; // 前面还可能有个 &
        },
        .const_slice => |x| fmt.alloc_print(a, $"&{short_const(a, x)}"),
        else => fmt.alloc_print(a, $"{types.type_name(a, e.ty)}{{…}}"),
    };
}

fn plain_const(a: mem.Allocator, e: *const hir.Expr) ?[]const u8 {
    return switch (e.data) {
        .int => |v| if (named_member(e.ty, v)) |m| fmt.alloc_print(a, $".{m}") else fmt.alloc_print(a, $"{v}"),
        .bool_ => |v| if (v) "true" else "false",
        .str => |s| fmt.alloc_print(a, $"\"{s}\""),
        else => null,
    };
}

// 常量有没有键（const_key 给不给得出）：只问能不能当编译期实参时用，不拼文字
pub fn has_key(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .float_bits, .rat, .bool_, .str, .undef, .opt_none, .type_value, .error_const, .fn_ref => true,
        .opt_wrap, .const_slice => |x| has_key(x),
        .struct_init, .array_init => |xs| {
            for x in xs { if (!has_key(x)) return false; }
            return true;
        },
        .union_init => |u| if (u.payload) |x| has_key(x) else true,
        .cast => |c| text_cast(&c), // [:0]const u8、[*:0]const u8 的字面量
        else => false,
    };
}

// 字面量当带 0 结尾的文字、C 的字符串用：只换了个类型（同 constant_like 认的）
fn text_cast(c: *const hir.Cast) bool {
    return c.kind in .{ .slice_to_const, .slice_ptr } and c.value.data == .str;
}

// 编译期常量的键：类型和每个值（两个常量的键一样就是同一个值）；有渲染不了的（指针这些）给空。
// 整棵常量写进一份缓冲（查询的计划当实参时一个键几十 KB：一层层拼的话每层都拷一遍）
pub fn const_key(a: mem.Allocator, e: *const hir.Expr) ?[]const u8 {
    var out = KeyOut{ .a };
    if (!write_const_key(&out, e)) {
        out.buf.deinit(a);
        return null;
    }
    return out.buf.to_owned_slice(a);
}

const KeyOut = struct {
    a: mem.Allocator,
    buf: RawList(u8) = .{},

    pub fn write(self: *KeyOut, bytes: []const u8) !void {
        self.buf.append_slice(self.a, bytes);
    }

    fn add(self: *KeyOut, s: fmt.Interp) void {
        #write(self as io.Writer, s) catch {};
    }

    fn ty(self: *KeyOut, t: *const Type) void {
        types.type_key_into(self.a, &self.buf, t);
    }
};

fn write_const_key(out: *KeyOut, e: *const hir.Expr) bool {
    switch (e.data) {
        .int => |v| {
            out.ty(e.ty);
            out.add($":{v}");
        },
        .float => |v| {
            out.ty(e.ty);
            out.add($":{#bit_cast(u64, v):x}");
        },
        .float_bits => |v| {
            out.ty(e.ty);
            out.add($":{v:x}");
        },
        .rat => |r| {
            out.ty(e.ty);
            out.add($":{r.num.digits(16, false)}/{r.den.digits(16, false)}{if (r.num.neg) "-" else ""}");
        },
        .bool_ => |v| out.add($"{if (v) "true" else "false"}"),
        .str => |v| out.add($"\"{v}\"#{v.len}"),
        .undef => out.add($"undefined"),
        .opt_none => {
            out.ty(e.ty);
            out.add($":null");
        },
        .type_value => |t| {
            out.add($"type:");
            out.ty(t);
        },
        .error_const => |n| out.add($"error.{n}"),
        .fn_ref => |f| out.add($"fn:{f.symbol}"),
        .opt_wrap, .const_slice => |x| {
            out.ty(e.ty);
            out.add($"(");
            if (!write_const_key(out, x)) return false;
            out.add($")");
        },
        .struct_init, .array_init => |xs| {
            out.ty(e.ty);
            out.add($"{{");
            for x, i in xs, [0..) {
                if (i != 0) out.add($",");
                if (!write_const_key(out, x)) return false;
            }
            out.add($"}}");
        },
        .union_init => |u| {
            out.ty(e.ty);
            out.add($".{u.variant}(");
            if (u.payload) |x| {
                if (!write_const_key(out, x)) return false;
            }
            out.add($")");
        },
        .cast => |c| {
            if (!text_cast(&c)) return false;
            out.ty(e.ty);
            return write_const_key(out, c.value);
        },
        else => return false,
    }
    return true;
}

pub fn new_named(c: *Checker, decl: *ast.Node, display: []const u8, name_span: ast.Span) *Type {
    const tt = c.w.types;
    const t = switch (decl.data.container_type.kind) {
        .struct_ => tt.new_struct(),
        .enum_ => tt.new_enum(),
        .union_ => tt.new_union(),
    };
    const nd = t.named().!;
    nd.decl = decl;
    nd.display = display;
    nd.name = prefixed(c, display);
    nd.span = decl.span;
    nd.name_span = name_span;
    nd.unit = c.unit;
    return t;
}
