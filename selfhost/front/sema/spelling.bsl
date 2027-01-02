//*
拼错了的名字：报“不认识这个名字 / 没有这个字段”时给出最像的那个（did you mean）和一键改法。
最像怎么算在 std.core.text.nearest（照 rustc、TypeScript 的界限；只差下划线和大小写的算同一个：startsWith 是 starts_with）。
拼写上没有像的，再看是不是别的语言里的叫法：声明上登记的（@also_called，同 rustc 的 rustc_confusables）在这里，
对照表（类型名、函数、方法、整个是另一种写法的）在 phrasebook，在别的模块里的、忘了 import 的在 whereabouts。
候选的范围同查名字（resolve.lookup）、取成员（code_index.probe_type）的，但只看名字、不解析声明：
报错的路上不再惹出别的错。
*//

import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{HashMap, RawList};
import std.core.text.{Nearest, same_loosely, same_words, ascii};
import basalt.syntax.ast;
import .types.{InterfaceInfo, Type};
import .checker;
import .hir;
import .checker.{Span, Checker, Symbol};
import .resolve;
import .lookup;
import .ifaces;
import .body.{Body};
import .reflect;
import .calls;
import .query_chain;
import .query_sql;
import .types;
import .phrasebook;
import .whereabouts.{import_line, module_path, list_end};

/// 单独写的名字：局部变量（连 lambda 外层的）、泛型绑定、所在类型里的成员和函数、这个模块的声明和 import、
/// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的、内建类型。
/// types_only：写类型的位置，只给能当类型的。没有像的给 ""
pub fn of_name(x: resolve.Ctx, scope: ?*const Body, name: []const u8, types_only: bool) []const u8 {
    if (phrasebook.single(x.c, name, types_only)) |own| return own;
    var n = near(name);
    const c = x.c;
    if (!types_only) {
        for word in ([_][]const u8{ "null", "true", "false", "undefined" }) { n.offer(word); } // 拼错的字面量：nul、flase

        var body = scope;
        while (body) |b| {
            var i = b.names.items.len;
            while (i > 0) {
                i -= 1;
                if (!b.names.items[i].local.hidden) n.offer(b.names.items[i].name);
            }
            body = b.parent;
        }
    }
    if (x.env) |env| {
        for *e in env.items {
            if (!types_only or e.value == .ty) n.offer(e.key);
        }
    }
    var owner = x.owner;
    while (owner) |t| {
        const nd = t.named() ?? break;
        for *m in nd.members.items { offer_symbol(&n, m.name, m, types_only); }
        if (!types_only) {
            var it = nd.methods.iter();
            while (it.next()) |e| offer_plain(&n, e.key);
            var gi = nd.generic_fns.iter();
            while (gi.next()) |e| offer_plain(&n, e.key);
        }
        owner = nd.outer;
    }
    offer_table(&n, c, &c.syms, false, false, types_only);
    const u = c.src();
    for s in u.siblings.items {
        if (s != checker.no_unit) offer_table(&n, &c.w.mods[s], &c.w.mods[s].syms, true, true, types_only);
    }
    for idx in u.index_chain.items {
        offer_table(&n, &c.w.mods[idx], &c.w.mods[idx].auto_syms, false, false, types_only);
    }
    for g in c.globs.items { offer_exports(&n, c.w, g.unit, types_only); }
    for t in builtin_types { n.offer(t); }
    return n.pick();
}

// 任意位宽的整数（u7、i128）不列：常用的这些够认出 ussize、boool、flaot
pub const builtin_types = [_][]const u8{
    "void", "bool", "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "usize", "isize", "f32", "f64", "type",
    "anyerror", "anyopaque", "noreturn",
};

/// x.name（on_type 为假：值的字段、变体、方法）、T.name / .name（on_type：枚举的成员、变体、类型里的函数和常量）
pub fn of_member(c: *Checker, t0: *Type, name: []const u8, on_type: bool) []const u8 {
    var n = near(name);
    var t = t0;
    if (on_type) {
        if (t.data == .optional) t = t.data.optional;
        if (t.data == .error_union) t = t.data.error_union.payload;
    }
    if (t.data == .pointer and !t.data.pointer.many and !on_type) t = t.data.pointer.elem;
    if (!on_type) if (field_known_as(t, name)) |own| return own;
    offer_fields(&n, t, on_type);
    if (!on_type) if (offer_builtin_methods(&n, c, t)) |own| return own;
    const nd = t.named() ?? return n.pick();
    if (known_as(nd, name, on_type)) |d| return d.name;
    var it = nd.methods.iter();
    while (it.next()) |e| {
        if (!e.value.decl.is_pub and nd.unit != c.unit) continue; // 这里调不到的（S017）不拿来说
        if (on_type or ast.receives(e.value.decl, nd.display)) offer_plain(&n, e.key);
    }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| {
        if (!e.value.is_pub and nd.unit != c.unit) continue;
        if (on_type or ast.receives(e.value, nd.display)) offer_plain(&n, e.key);
    }
    if (on_type) {
        for *m in nd.members.items { offer_plain(&n, m.name); }
    }
    return n.pick();
}

/// @also_called("include", "populate") 里登记的别处的叫法；没写是空的
pub fn other_names(attrs: []const ast.Attr) []const *ast.Node {
    for a in attrs { if (a.name == "also_called") return a.args; }
    return &.{};
}

// 登记过也叫 name 的几个里挑一个：一字不差的（不算大小写、下划线）先，再是意思对得上的——read_byte 是 byte，不是也叫 read_bytes 的 take
const Known = struct {
    name: []const u8,
    unordered: bool = false, // 一个个来的先后说不准（名字表里的）：一样合适的给名字靠前的，不给先来的
    best: ?[]const u8 = null,
    exact: bool = false,

    // 换成了它是 true
    @discardable
    fn offer(self: *Known, own: []const u8, also: []const *ast.Node) bool {
        const exact = also.any(|x| => x.data == .string_lit and same_loosely(x.data.string_lit, self.name));
        if (!exact and !among(also, self.name)) return false;
        if (self.best) |held| {
            if (self.exact and !exact) return false;
            if (self.exact == exact and !(self.unordered and own.compare(held) < 0)) return false;
        }
        self.best = own;
        self.exact = exact;
        return true;
    }
};

// 结构体 t 有个字段（枚举有个成员、联合有个变体）登记过也叫 name（on_activate 上的 @also_called("on_row_click")）：它的名字
fn field_known_as(t: *Type, name: []const u8) ?[]const u8 {
    var known = Known{ .name };
    switch (t.data) {
        .struct_ => |x| { for *f in x.fields.items { known.offer(f.name, f.also); } },
        .enum_ => |x| { for *m in x.members.items { known.offer(m.name, m.also); } },
        .union_ => |x| { for *v in x.variants.items { known.offer(v.name, v.also); } },
        else => {},
    }
    return known.best;
}

// 模块 m 里有个 pub 声明登记过也叫 name（@also_called）：它的名字
pub fn registered_name(m: *Checker, name: []const u8) ?[]const u8 {
    var known = Known{ .name };
    for d in m.src().module.decls {
        switch (d.data) {
            .fn_decl => |f| if (f.is_pub) known.offer(f.name, other_names(f.attrs)),
            .var_decl => |v| if (v.is_pub) known.offer(v.name, other_names(v.attrs)),
            else => {},
        }
    }
    return known.best;
}

/// 查询里写了翻不成 SQL 的调用：库里有同一件事的函数（标着 SqlFn / SqlCall 的那些模块里同名的、登记过也这么叫的）时，
/// 接在报错后面的一句（o.made.format("yyyy-MM") 是 dates.format(…)）；没有是 null
pub fn sql_function(c: *Checker, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    for *m in c.w.mods {
        const decls = m.src().module.decls;
        if (!decls.any(|d| => d.data == .fn_decl and translated(d.data.fn_decl.attrs))) continue;
        for d in decls {
            if (d.data != .fn_decl) continue;
            const f = d.data.fn_decl;
            if (!f.is_pub or !(f.name == name or called(f.attrs, name))) continue;
            if (m.unit == c.unit) return fmt.alloc_print(c.al(), $"; in a query it's '{f.name}(…)'");
            const prefix = m.src().prefix;
            const last = if (prefix.last_index_of(".")) |k| prefix[k + 1 ..] else prefix;
            return fmt.alloc_print(
                c.al(), $"; in a query it's '{last}.{f.name}(…)' (import {shown_as(c, m, last) ?? prefix})"
            );
        }
    }
    return null;
}

fn translated(attrs: []const ast.Attr) bool {
    return attrs.any(|x| => x.name in .{ "SqlFn", "SqlCall" });
}

// 模块 m 从它的包的 index.bsl 转出来叫什么：query.funcs.dates 对外是 query.dates
fn shown_as(c: *Checker, m: *const Checker, last: []const u8) ?[]const u8 {
    const units = c.w.prog.units.items;
    const me = m.src().prefix;
    for *x, i in c.w.mods, [0..) {
        if (i >= units.len or !units[i].is_index or !me.starts_with(units[i].prefix) or units[i].prefix == me) continue;
        for *e in x.symbols.items {
            if (e.is_pub and e.kind == .module and e.name == last)
                return fmt.alloc_print(c.al(), $"{units[i].prefix}.{last}");
        }
    }
    return null;
}

/// 类型上登记过也叫 name 的 pub 方法（@also_called）：它在这里的名字
pub fn method_called(nd: *const types.Named, name: []const u8) ?[]const u8 {
    const d = known_as(nd, name, true) ?? return null;
    return if (d.is_pub) d.name else null;
}

fn called(attrs: []const ast.Attr, name: []const u8) bool {
    return among(other_names(attrs), name);
}

pub fn among(also: []const *ast.Node, name: []const u8) bool {
    return also.any(|x| => x.data == .string_lit
        and (same_loosely(x.data.string_lit, name) or same_words(x.data.string_lit, name)));
}

/// 类型的函数里登记过“别处叫 name”的那个，它这里的名字
pub fn registered(t: *Type, name: []const u8) ?[]const u8 {
    return (known_as(t.named() ?? return null, name, true) ?? return null).name;
}

// 类型里登记了“别处叫 name”的那个方法
fn known_as(nd: *const types.Named, name: []const u8, on_type: bool) ?*const ast.FnDecl {
    var known = Known{ .name, .unordered = true };
    var best: ?*const ast.FnDecl = null;
    const offer = |d: *const ast.FnDecl| => {
        if (!on_type and !ast.receives(d, nd.display)) return;
        if (known.offer(d.name, other_names(d.attrs))) best = d;
    };
    var it = nd.methods.iter();
    while (it.next()) |e| { offer(e.value.decl); }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| { offer(e.value); }
    return best;
}

/// 刚猜了“change to 'contains'”（has → contains）：这两个叫法登记着是一个意思、实参的个数也对得上（少一个分配器的下一轮会补），
/// 那就是它，不算猜的
pub fn sure_when_fits(b: *Body, t0: *Type, name: []const u8, args: usize) void {
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0;
    const w = b.x.c.w;
    const diag = &w.diags.items[w.last ?? return];
    if (diag.fixes.items.len == 0) return;
    const f = &diag.fixes.items[^1];
    if (f.edits.len != 1) return;
    const like = f.edits[0].text;
    const d = method_decl(b, t, like) ?? return;
    if (!called(d.attrs, name) and !phrasebook.mean_the_same(name, like) or d.params.len == 0) return;
    const ps = d.params[1..];
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if ((args >= needed and args <= ps.len) or (needed > 0 and args + 1 == needed and ps[0].name == "a"))
        f.guess = false;
}

fn method_decl(b: *Body, t: *Type, name: []const u8) ?*const ast.FnDecl {
    if (t.named()) |nd| {
        if (nd.methods.get(name)) |m| return m.decl;
        return nd.generic_fns.get(name);
    }
    const decl = (calls.builtin_method(b, t, name) ?? return null).decl ?? return null;
    return if (decl.data == .fn_decl) decl.data.fn_decl else null;
}

/// 类型 t0 上没有 name：报 message。按 @also_called 认出来的另挂一条备注：那个方法在哪、它的说明的头一句——
/// 名字不一样的多半写法也不一样（别处的 include，这里在 select 里取关系）
pub fn no_member(
    b: *Body, code: []const u8, span: ast.Span, message: fmt.Interp, t0: *Type, name: []const u8, on_type: bool
) void {
    lacks(b, code, span, fmt.alloc_print(b.al(), message), t0, name, on_type);
}

// 同一个文件夹里别的类型有这个方法（response.json(v)：是 Request.respond_json）：名字一样、登记过别的语言里叫这个的，
// 或者名字是它的一段（respond_json 的 json）。至多说两个
fn on_neighbor(b: *Body, of: *const types.Named, name: []const u8) []const u8 {
    const units = b.x.c.w.prog.units.items;
    if (of.unit >= units.len or name.len < 3) return "";
    var out: []const u8 = "";
    var many: usize = 0;
    const mine = units[of.unit].package == b.x.c.src().package; // 别的包里的：旁边文件里碰巧同名的多半不相干（Window.make 和 decimal.make），只提和它同一个文件的
    const whole = [1]u32{of.unit};
    for group in [_][]const u32{ &whole, units[of.unit].siblings.items } {
        for u in group {
            for decl in units[u].module.decls {
                if (decl.data is .fn_decl d) { // server.run()：是模块的函数 serve(…)
                    if (many == 2 or !d.is_pub or !(d.name == name or called(d.attrs, name))) continue;
                    if (!mine and u != of.unit) continue;
                    many += 1;
                    out = fmt.alloc_print(b.al(), $"{out}{if (many == 1) "'" else ", '"}{d.name}(…)'");
                    continue;
                }
                if (decl.data != .var_decl) continue;
                const v = decl.data.var_decl;
                const value = v.value ?? continue;
                if (!v.is_pub or v.name == of.display or value.data != .container_type) continue;
                for n in value.data.container_type.decls {
                    if (n.data != .fn_decl or many == 2) continue;
                    const d = n.data.fn_decl;
                    if (!d.is_pub or !ast.receives(d, v.name)) continue;
                    if (d.name != name
                            and !called(d.attrs, name)
                            and !d.name.ends_with(fmt.alloc_print(b.al(), $"_{name}")))
                        continue;
                    many += 1;
                    out = fmt.alloc_print(b.al(), $"{out}{if (many == 1) "'" else ", '"}{v.name}.{d.name}'");
                }
            }
        }
    }
    return if (many == 0) "" else fmt.alloc_print(b.al(), $"; what's next to it in the same folder: {out}");
}

// 名字在里面一层的结构体里（response.status 是 response.head.status）：给装着它的那个字段；没有、不止一个的是空的
fn field_inside(t: *const Type, name: []const u8) []const u8 {
    return only_inside(t, |of| => of.data == .struct_ and of.data.struct_.field_index(name) != null);
}

// 方法也是（锁的 guard.append 是 guard.value.append）
fn method_inside(b: *Body, t: *const Type, name: []const u8) []const u8 {
    return only_inside(t, |of| => method_of_any(b, of, name));
}

fn only_inside(t: *const Type, has: Fn(*Type) bool) []const u8 {
    if (t.data != .struct_) return "";
    var in: []const u8 = "";
    for f in t.data.struct_.fields.items {
        const of = if (f.ty.data == .pointer and !f.ty.data.pointer.many) f.ty.data.pointer.elem else f.ty;
        if (!has(of)) continue;
        if (in.len != 0) return "";
        in = f.name;
    }
    return in;
}

// 一个结构体的字段：'left', 'right'；没有、多于八个的是空的
fn field_names(b: *Body, t: *const Type) []const u8 {
    if (t.data != .struct_) return "";
    const fields = t.data.struct_.fields.items;
    if (fields.len > 20) return ""; // 再多就是一堵墙
    var out: []const u8 = "";
    for f in fields {
        out = if (out.len == 0) fmt.alloc_print(b.al(), $"'{f.name}'")
            else fmt.alloc_print(b.al(), $"{out}, '{f.name}'");
    }
    return out;
}

// 名字是两个以上字段的前半截（border → border_width、border_color……）：先短的，至多说四个；不是的是空的
fn split_into(b: *Body, t: *const Type, name: []const u8) []const u8 {
    if (t.data != .struct_ or name.len < 3) return "";
    @allow(.deinit) // 在区里
    var own: RawList([]const u8) = .{};
    for f in t.data.struct_.fields.items {
        const rest = f.name.strip_prefix(name) ?? continue;
        if (rest.starts_with("_")) own.push(b.al(), f.name);
    }
    if (own.items.len < 2) return "";
    own.items.sort_by(|x, y| => x.*.len < y.*.len or x.*.len == y.*.len and x.*.compare(y.*) < 0);
    var out: []const u8 = "";
    for x, i in own.items[0..#min(own.items.len, 4)], [0..) {
        out = fmt.alloc_print(b.al(), $"{out}{if (i == 0) "" else ", "}'{x}'");
    }
    return if (own.items.len > 4) fmt.alloc_print(b.al(), $"{out}…") else out;
}

fn lacks(
    b: *Body, code: []const u8, span: ast.Span, message: []const u8, t0: *Type, name: []const u8, on_type: bool
) void {
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0;
    const nd = t.named();
    if (nd) |x| if (phrasebook.instead_of(b.x.c.w.prog.units.items, x, name)) |how|
        return b.x.c.err(
            code, b.at(span),
            fmt.alloc_print(b.al(), $"{message}: here it's written '{how}{if (how.contains("' (")) ")" else "'"}")
        );
    const d = if (nd) |x| known_as(x, name, on_type) else null;
    if (d == null and !on_type and query_sql.is_sql_source(b, t)) { // 查询的子句是编译器认的，类型里没有声明
        if (query_chain.clause_for(name)) |x| {
            b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), $"{message}; here it's {x.how}"));
            if (x.fix.len != 0)
                b.x.c.guess(fmt.alloc_print(b.al(), $"change to '{x.fix}'"), b.at(span), x.fix);
            return;
        }
    }
    const like = if (d) |x| x.name else of_member(b.x.c, t0, name, on_type); // 登记过叫这个的，比只是拼写像的准
    // 没有名字像的：字段少的（自己写的小结构体）把有的列出来；方法在旁边那个类型上的，说在谁那里
    var more: []const u8 = "";
    if (like.len == 0 and d == null and !on_type) {
        if (message.contains(" has no field ")) {
            const own = field_names(b, t);
            const inner = field_inside(t, name);
            if (inner.len != 0) more = fmt.alloc_print(b.al(), $": it's in '{inner}', '.{inner}.{name}'")
            else if (own.len != 0) more = fmt.alloc_print(b.al(), $": it has {own}");
        } else if (nd) |x| {
            // 收尾的不说：里面那个多半是借来的（Group 的 pool）
            const inner = if (name in .{ "deinit", "close", "free", "release" }) "" else method_inside(b, t, name);
            more = if (x.ops.contains("operator[]") and name in .{
                "get", "at", "get_ptr", "get_mut", "set", "put", "insert"
            })
                ": it's indexed: 'x[i]' takes what's there, 'x[i] = v' puts it there"
                else if (inner.len != 0) fmt.alloc_print(b.al(), $": it's in '{inner}', '.{inner}.{name}(…)'")
                else on_neighbor(b, x, name);
            // const config = try json.parse(Config, a, text); defer config.deinit();（Zig 的 Parsed）
            if (more.len == 0 and name == "deinit" and t.data == .struct_)
                more = ": it doesn't say how to release it; what json.parse and the like put in it goes with the allocator they were given, all at once with an arena's";
        }
    }
    report(
        b.x.c, code, b.at(span), if (more.len == 0) message else fmt.alloc_print(b.al(), $"{message}{more}"), name, like
    );
    if (d) |x| declared_note(b, x, nd.!.unit);
}

/// 刚报的那条（要 t、给了别的）挂一条备注：t（? 里面的、指着的）在哪、它的说明的头一句——别处声明的、写了说明的才挂
pub fn type_note(b: *Body, t0: *Type) void {
    var t = t0;
    if (t.data == .optional) t = t.data.optional;
    if (t.data == .pointer and !t.data.pointer.many) t = t.data.pointer.elem;
    const nd = t.named() ?? return;
    if (nd.unit == b.x.c.unit or nd.unit == checker.no_unit) return;
    const says = (reflect.doc_comment(b, nd.unit, nd.name_span.begin) ?? return).headline();
    if (says.len == 0) return;
    b.x.c.note(
        b.x.c.at_unit(nd.unit, nd.name_span),
        fmt.alloc_print(b.al(), $"{types.brief(b.al(), types.type_name(b.al(), t))}: {says}")
    );
}

/// 刚报的那条挂一条备注：函数 d（在模块 unit 里）在哪、它的说明的头一句；没写说明的不挂
pub fn declared_note(b: *Body, d: *const ast.FnDecl, unit: u32) void {
    const says = (reflect.doc_comment(b, unit, d.name_span.begin) ?? return).headline();
    if (says.len != 0) b.x.c.note(b.x.c.at_unit(unit, d.name_span), fmt.alloc_print(b.al(), $"'{d.name}': {says}"));
}

/// 给别的文件里的结构体填字段，值的类型对不上（said 是查这个值以前有几条）：指到那个字段的声明，带上它的说明
/// ——同一行后面的注释，没有就是上面的。自己文件里的一眼看得见，不指
pub fn field_note(b: *Body, said: usize, f: *const types.StructField, unit: u32) void {
    const w = b.x.c.w;
    if (w.diags.items.len != said + 1) return;
    const d = &w.diags.items[said];
    if (d.code != "S002" or !d.message.starts_with("expected ")) return;
    const text = w.prog.units.items[unit].text[#min(f.span.end as usize, w.prog.units.items[unit].text.len)..];
    const beside = if (text.before("\n").split_once("//")) |x| x.tail.trim() else "";
    const above = if (beside.len != 0) "" else if (reflect.doc_comment(b, unit, f.span.begin)) |x| x.headline() else "";
    b.x.c.note(
        b.x.c.at_unit(unit, f.span),
        fmt.alloc_print(
            b.al(), $"'{f.name}' is declared here{if (beside.len + above.len == 0) "" else ": "}{beside}{above}"
        )
    );
}

/// 接口的值、接口名后面的 .name：它要的方法
pub fn of_interface(it: *const InterfaceInfo, name: []const u8) []const u8 {
    var n = near(name);
    for m in it.methods.items {
        if (called(m.decl.attrs, name)) return m.name;
        n.offer(m.name);
    }
    return n.pick();
}

/// 结构体字面量、解构里的 .name：只有字段（联合是变体，枚举是成员）
pub fn of_field(t: *Type, name: []const u8) []const u8 {
    if (field_known_as(t, name)) |own| return own;
    var n = near(name);
    offer_fields(&n, t, false);
    if (t.data == .enum_) {
        for m in t.data.enum_.members.items { n.offer(m.name); }
    }
    return n.pick();
}

/// 类型 t 没有这个字段（字面量、解构里写的）：有像的给 did you mean，没有的把有的列出来
pub fn no_field(b: *Body, span: ast.Span, message: fmt.Interp, t: *Type, name: []const u8) void {
    missing_field(b, span, fmt.alloc_print(b.al(), message), t, name);
}

fn missing_field(b: *Body, span: ast.Span, said: []const u8, t: *Type, name: []const u8) void {
    const split = split_into(b, t, name);
    if (split.len != 0) return rep(b, "S012", span, $"{said}: it's written in parts, {split}");
    const like = of_field(t, name);
    if (like.len == 0 and t.named() != null) if (phrasebook.written_on_std(types.made_name(t), name)) |how| {
        rep(b, "S012", span, $"{said}: {how}");
        return;
    };
    const own = if (like.len == 0) field_names(b, t) else "";
    const whole = if (own.len == 0) said else fmt.alloc_print(b.al(), $"{said}: it has {own}");
    report(b.x.c, "S012", b.at(span), whole, name, like);
}

/// 枚举没有这个成员、联合没有这个变体：有像的给 did you mean，没有的、一共不多就全列出来；多的只列开头一个词一样的
/// （写了 ._text_subtle：有 ._text、._text_muted……），多半是记错了叫什么
pub fn no_variant(b: *Body, span: ast.Span, t: *Type, name: []const u8) void {
    if (name == "monotonic" and t.data == .enum_ and t.data.enum_.member_index("relaxed") != null) { // Zig、LLVM 的内存次序
        rep(
            b, "S012", span,
            $"{types.brief(b.al(), t.named().!.display)} has no member 'monotonic': it's '.relaxed' here"
        );
        const at = b.at(span);
        return b.x.c.fix(
            "write 'relaxed'",
            .{ .unit = at.unit, .begin = at.end - name.len as u32, .end = at.end },
            "relaxed"
        );
    }
    if (t.named()) |nd| if (phrasebook.instead_of(b.x.c.w.prog.units.items, nd, name)) |how| { // @instead("zstd", …, "写法")
        const word = if (t.data == .enum_) "member" else "variant";
        return rep(b, "S012", span, $"{types.brief(b.al(), nd.display)} has no {word} '{name}': {how}");
    };
    var names: RawList([]const u8) = .{};
    defer names.deinit(b.al());
    if (t.data == .enum_) { for m in t.data.enum_.members.items { names.push(b.al(), m.name); } }
    else { for v in t.data.union_.variants.items { names.push(b.al(), v.name); } }
    const like = of_field(t, name);
    const many = names.items.len;
    if (like.len == 0 and many > 8 and t.data == .union_) {
        // 太多列不下：下划线开头的（主题里的颜色）列各家打头的那个（_text、_border……），别的先列带值的那几个（.px、.pct……），
        // 多半是漏写了里面的值
        const themed = name.starts_with("_");
        names.clear();
        for v in t.data.union_.variants.items {
            if (if (themed) v.name.starts_with("_") and first_word(v.name) == v.name else v.payload.data != .void_)
                names.push(b.al(), v.name);
        }
    }
    const all = like.len == 0 and (names.items.len <= 12 or names.items.len < many);
    const word = first_word(name);
    var listed: []const u8 = "";
    var n: usize = 0;
    for x in names.items {
        if (!all and first_word(x) != word) continue;
        n += 1;
        if (n <= 12) listed = if (n == 1) x else fmt.alloc_print(b.al(), $"{listed}, {x}");
    }
    if (n > 12 or (all and names.items.len < many)) listed = fmt.alloc_print(b.al(), $"{listed}, …");
    // 有像的时候，同一个词开头的不止它一个才列
    listed = if (n > 1 or n == 1 and like.len == 0) fmt.alloc_print(b.al(), $" (it has {listed})") else "";
    if (like.len == 0 and t.data == .union_ and t.named().!.methods.contains("get")) // 动态的 JSON：v.name
        listed = fmt.alloc_print(b.al(), $": a key is looked up with '.get(\"{name}\")'{listed}");
    const what = if (t.data == .enum_) "member" else "variant";
    rep_like(
        b, "S012", span, $"{types.brief(b.al(), t.named().!.display)} has no {what} \'{name}'{listed}", name, like
    );
}

// 开头那个词（连着前面的下划线）：_text_muted 的 _text
fn first_word(name: []const u8) []const u8 {
    var i: usize = 0;
    while (i < name.len and name[i] == '_') i += 1;
    while (i < name.len and name[i] != '_') i += 1;
    return name[0..i];
}

/// 模块.name：它 pub 的声明（pub import 转出的也在里面）
pub fn of_export(m: *Checker, name: []const u8, types_only: bool) []const u8 {
    var n = near(name);
    if (exported_as(m, name)) |own| return own;
    offer_exports(&n, m.w, m.unit, types_only);
    return n.pick();
}

// 模块导出的里面登记了“别处叫 name”的那一个（@also_called）
pub fn exported_as(m: *Checker, name: []const u8) ?[]const u8 {
    var from: RawList(u32) = .{};
    defer from.deinit(m.w.a);
    lookup.exporting(m.w, m.unit, &from);
    var known = Known{ .name };
    for i in from.items {
        for *s in m.w.mods[i].symbols.items { // 照声明的先后，不走名字表：几个都合适时每次给同一个
            if (s.is_pub) known.offer(s.name, other_names(declared_attrs(declared(m.w, s).decl)));
        }
    }
    return known.best;
}

/// 当内建写的名字（#as_bytes、#free）在 std.core.mem 里是个函数：它的名字
pub fn in_mem(w: *World, name: []const u8) ?[]const u8 {
    for *m in w.mods {
        if (m.src().prefix != "std.core.mem") continue;
        if (exported_as(m, name)) |own| return own;
        for *s in m.symbols.items { if (s.is_pub and s.name == name) return s.name; }
    }
    return null;
}

/// 名字在别处：怎么说，整个路径换成什么（空的是写不出来），same 是名字没变
pub const Placed = struct { how: []const u8, write: []const u8 = "", same: bool = false };

/// 模块 m 没有 name，它导出的一个子模块里有叫这个的函数：io.exit(0) → io.process.exit(0)
pub fn in_sub_module(m: *Checker, name: []const u8, at: Span) ?Placed {
    var from: RawList(u32) = .{};
    defer from.deinit(m.w.a);
    lookup.exporting(m.w, m.unit, &from);
    const prefix = m.src().prefix;
    const mod = if (prefix == "std.io.fs") "io" else if (prefix.last_index_of(".")) |k| prefix[k + 1 ..] else prefix;
    for i in from.items {
        for *s in m.w.mods[i].symbols.items {
            if (!s.is_pub or s.kind != .module or s.unit == checker.no_unit) continue;
            if (!lookup.exports_fn(&m.w.mods[s.unit], name, at)) continue;
            const write = fmt.alloc_print(m.al(), $"{mod}.{s.name}.{name}");
            return .{
                .how = fmt.alloc_print(m.al(), $"it's in '{mod}.{s.name}': write '{write}(…)'"),
                .write,
                .same = true
            };
        }
    }
    return null;
}

/// 模块 m 没有 name，它导出的某个类型有这个方法（fs.mkdir 对 Io 的 make_dir，按登记的叫法认；time.parse 对 DateTime.parse）：
/// 说在谁身上、怎么调；没有是 null。只看声明的写法，不解析。sure：只要有把握的——登记过这个叫法的、那个类型的值现成拿得到的；
/// 碰巧同名的（math.sqrt 对 Complex.sqrt）让内建先说
pub fn method_of_export(m: *Checker, name: []const u8, sure: bool) ?Placed {
    if (name in .{ "init", "deinit", "format", "hash" } or exported_as(m, name) != null)
        return null; // 哪个类型都有的说不出是谁；有登记着这个叫法的函数：说那个
    var from: RawList(u32) = .{};
    defer from.deinit(m.w.a);
    lookup.exporting(m.w, m.unit, &from);
    const prefix = m.src().prefix;
    const mod = if (prefix.last_index_of(".")) |k| prefix[k + 1 ..] else prefix;
    // 随手拿得到的东西上的方法（io.blocking().stat(…)）最前，对着一个值调的其次，类型上的函数最后
    for pass in [0..3) {
        for i in from.items {
            for *s in m.w.mods[i].symbols.items { // 照声明的先后，不走名字表：几个都合适时每次给同一个
                if (!s.is_pub) continue;
                const decl = declared(m.w, s).decl ?? continue;
                const d = method_named(decl, name, pass == 2) ?? continue;
                const maker = if (pass == 2) null else made_by(m.w, from.items, s.name);
                if ((pass == 0) != (maker != null) or sure and maker == null and d.name == name) continue;
                if (pass == 2) return .{
                    .how = fmt.alloc_print(m.al(), $"it's a function of {s.name}: '{mod}.{s.name}.{d.name}(…)'")
                };
                // std.io.fs 的 blocking：写出来是 io.blocking()，那是大家用的名字
                const own = if (prefix == "std.io.fs") "io" else mod;
                var f = maker ?? return .{
                    .how = fmt.alloc_print(m.al(), $"it's a method of {s.name}, called on one: 'x.{d.name}(…)'")
                };
                // io.sleep(d)：多半写在协程里，io.blocking() 会把整个事件循环停住；io.current() 哪儿都对
                if (own == "io" and d.name in .{ "sleep", "sleep_until" }) f = "current";
                const write = fmt.alloc_print(m.al(), $"{own}.{f}().{d.name}");
                return .{
                    .how = fmt.alloc_print(m.al(), $"it's a method of {s.name}: '{write}({params_of(m.al(), d)})'"),
                    .write, .same = d.name == name
                };
            }
        }
    }
    return null;
}

// 一个方法除了 self 都要什么：a, path
fn params_of(a: mem.Allocator, d: *const ast.FnDecl) []const u8 {
    var out: []const u8 = "";
    for p, k in d.params, [0..) {
        if (k == 0 and p.name == "self") continue;
        out = fmt.alloc_print(a, $"{out}{if (out.len == 0) "" else ", "}{p.name}");
    }
    return out;
}

// 这几个模块里不带参数、直接给一个 ty 的函数（blocking() Io）；没有是 null
fn made_by(w: *checker.World, units: []const u32, ty: []const u8) ?[]const u8 {
    for i in units {
        for *s in w.mods[i].symbols.items {
            const decl = if (s.is_pub) declared(w, s).decl ?? continue else continue;
            if (decl.data != .fn_decl or decl.data.fn_decl.params.len != 0) continue;
            const ret = decl.data.fn_decl.ret ?? continue;
            if (ret.data == .ident and ret.data.ident == ty) return s.name;
        }
    }
    return null;
}

/// 类型 t 上能造一个它的那些函数（TempDir.create(a, prefix)），至多三个，写成 'A.f(x)', 'A.g()'；没有是空的。只看写法
pub fn makers(b: *Body, t: *Type) []const u8 {
    const of = t.named() ?? return "";
    const units = b.x.c.w.prog.units.items;
    if (of.unit >= units.len) return "";
    var out: []const u8 = "";
    var many: usize = 0;
    for decl in units[of.unit].module.decls {
        if (decl.data != .var_decl or decl.data.var_decl.name != of.display) continue;
        const value = decl.data.var_decl.value ?? continue;
        if (value.data != .container_type) continue;
        for n in value.data.container_type.decls {
            const d = if (n.data is .fn_decl x) x else continue;
            if (many == 3 or !d.is_pub or ast.receives(d, of.display) or !gives(d, of.display)) continue;
            many += 1;
            out = fmt.alloc_print(
                b.al(), $"{out}{if (many == 1) "" else ", "}'{of.display}.{d.name}({params_of(b.al(), d)})'"
            );
        }
    }
    return out;
}

// 返回类型写作 T、!T、?T、*T 或者 Self 的
fn gives(d: *const ast.FnDecl, name: []const u8) bool {
    var ret = d.ret ?? return false;
    while (true) {
        ret = switch (ret.data) {
            .error_union_type => |x| x,
            .optional_type => |x| x,
            .ptr_type => |x| x.elem,
            .self_type => return true,
            .ident => |x| return x == name,
            else => return false,
        };
    }
}

/// 从字符串读出一个数，别的语言里各叫什么
pub fn parses(name: []const u8) bool {
    return name in .{
        "parse", "from_str", "from_string", "parse_int", "parse_float", "parse_from_str", "try_parse", "TryParse",
        "Parse", "valueOf", "value_of", "parseInt", "parseFloat"
    };
}

/// 参数的类型写作 ty（unit 里的声明）是个成员不多的枚举：它的成员，写成 .a, .b, .c；不是的给 null。只看写法，不解析
pub fn members_of(w: *checker.World, unit: u32, ty: *const ast.Node) ?[]const u8 {
    if (ty.data != .ident) return null;
    const m = &w.mods[unit];
    const s = declared(w, &m.symbols.items[m.syms.get(ty.data.ident) ?? return null]);
    const decl = s.decl ?? return null;
    if (decl.data != .var_decl) return null;
    const value = decl.data.var_decl.value ?? return null;
    if (value.data != .container_type) return null;
    const t = value.data.container_type;
    if (t.kind != .enum_ or t.fields.len == 0 or t.fields.len > 8) return null;
    var out: []const u8 = "";
    for *f in t.fields {
        out = if (out.len == 0) fmt.alloc_print(w.a, $".{f.name}") else fmt.alloc_print(w.a, $"{out}, .{f.name}");
    }
    return out;
}

// 类型的声明 decl（const X = struct { … }、interface { … }）里叫 name、或者登记了别处叫 name 的方法；on_type：不收 self 的那些
fn method_named(decl: *const ast.Node, name: []const u8, on_type: bool) ?*const ast.FnDecl {
    if (decl.data != .var_decl) return null;
    const v = decl.data.var_decl;
    const value = v.value ?? return null;
    const inside = switch (value.data) {
        .interface_type => |x| x.methods,
        .container_type => |x| x.decls,
        else => return null
    };
    for n in inside {
        if (n.data != .fn_decl) continue;
        const d = n.data.fn_decl;
        if ((d.name == name or called(d.attrs, name)) and ast.receives(d, v.name) != on_type
            and (d.is_pub or value.data == .interface_type)) return d;
    }
    return null;
}

// pub import .serve.{serve} 转出来的：走到真正的声明。只看名字，不解析；转了好几道的也走到底，找不到的停在半路
fn declared(w: *checker.World, s0: *const Symbol) *const Symbol {
    var s = s0;
    for _ in [0..8) {
        if (s.kind != .alias or s.unit == checker.no_unit) break;
        const m = &w.mods[s.unit];
        s = &m.symbols.items[m.syms.get(if (s.member.len != 0) s.member else s.name) ?? break];
    }
    return s;
}

/// 函数、全局的声明上写着的属性
pub fn declared_attrs(decl: ?*const ast.Node) []const ast.Attr {
    const d = decl ?? return &.{};
    return switch (d.data) { .fn_decl => |f| f.attrs, .var_decl => |v| v.attrs, else => &.{} };
}

// 模块 unit 导出的名字：pub import x.* 转出的也在里面
fn offer_exports(n: *Nearest, w: *checker.World, unit: u32, types_only: bool) void {
    var from: RawList(u32) = .{};
    defer from.deinit(w.a);
    lookup.exporting(w, unit, &from);
    for i in from.items { offer_table(n, &w.mods[i], &w.mods[i].syms, true, false, types_only); }
}

fn near(name: []const u8) Nearest {
    var n = Nearest.to(name);
    if (phrasebook.synonyms(name)) |group| n.alternates = group;
    return n;
}

/// 报错。like 不空时接一句 did you mean，at 里的名字挂上改成 like 的改法（at 的末尾得正是 name：.name 的点留着）。
/// 改法是猜的：编辑器里给人挑，basalt fix 要 --guesses 才套用
pub fn report(c: *Checker, code: []const u8, at: Span, message: []const u8, name: []const u8, like: []const u8) void {
    if (like.len == 0) {
        c.err(code, at, message);
        if (code == "S001") exported_by(c, at, name);
        return;
    }
    c.err(code, at, fmt.alloc_print(c.al(), $"{message}; did you mean '{like}'?"));
    if (code == "S001") exported_by(c, at, name);
    if (!c.span_text(at).ends_with(name)) return;
    const title = fmt.alloc_print(c.al(), $"change to '{like}'");
    const where = Span{ .unit = at.unit, .begin = at.end - (name.len as u32), .end = at.end };
    // 只差写法的（fetchAdd → fetch_add，都是小写开头）：就是它
    const same = phrasebook.certain(name, like)
        or same_loosely(name, like) and name.len != 0 and ascii.is_lower(name[0]) and ascii.is_lower(like[0]);
    if (same) c.fix(title, where, like) else c.guess(title, where, like);
}

// 刚报了“不认识的名字 name”：装进来的别的模块里正好有导出这个名字的（多半是忘了 import），各挂一条备注指到那个声明。
// 同一个包里指声明它的那个文件；别的包的指它的 index.bsl（别的包只看得到 index.bsl 导出的）。到处都有的名字（init、Error）不说
fn exported_by(c: *Checker, at: Span, name: []const u8) void {
    if (phrasebook.read_only_string(c, name)) return;
    const units = c.w.prog.units.items;
    const here = &units[c.unit];
    var found: [3]*Symbol = undefined;
    var from: [3]u32 = undefined;
    var n: usize = 0;
    for *m, i in c.w.mods, [0..) {
        if (i >= units.len or i == c.unit as usize or here.siblings.items.contains(i as u32)) continue;
        const u = &units[i];
        if (u.is_c) continue;
        const s = lookup.exports(m, name) ?? continue;
        if (s.kind == .module or s.kind == .builtin_module) continue; // pub import 转出的模块：不是这个名字的声明
        if (if (u.package == here.package) s.kind == .alias else !u.is_index) continue;
        if (n == found.len) return;
        found[n] = s;
        from[n] = i as u32;
        n += 1;
    }
    for s, k in found[0..n], [0..) {
        c.note(
            s.span,
            fmt.alloc_print(c.al(), $"the module '{units[from[k]].prefix}' exports '{name}' (not imported here)")
        );
    }
    // 只有一处才改；自己包里的都算，别的包的只补类型（函数、常量照习惯带着模块名用，不点名）
    if (n != 1 or name.len == 0) return;
    if (units[from[0]].package != here.package and !ascii.is_upper(name[0])) return;
    import_it(c, .{ .unit = at.unit, .begin = at.end - (name.len as u32), .end = at.end }, name, from[0]);
}

// 名字 name（在 at）只有模块 to 导出：已经整个 import 了的带上模块名，点名 import 过别的并进那个花括号，都没有就加一条
fn import_it(c: *Checker, at: Span, name: []const u8, to: u32) void {
    const units = c.w.prog.units.items;
    const here = &units[c.unit];
    for e in here.imports.items {
        if (e.target.unit != to or e.target.member.len != 0 or e.decl.glob) continue;
        if (e.decl.items.len == 0) {
            const bound = if (e.decl.alias.len != 0) e.decl.alias else e.decl.path[^1];
            const write = fmt.alloc_print(c.al(), $"{bound}.{name}");
            c.fix(fmt.alloc_print(c.al(), $"change to '{write}'"), at, write);
            return;
        }
        const end = list_end(here.text, e.decl.items[^1].span.end) ?? continue;
        c.fix(
            fmt.alloc_print(c.al(), $"import '{name}' too"), .{ .unit = c.unit, .begin = end, .end = end },
            fmt.alloc_print(c.al(), $", {name}")
        );
        return;
    }
    const u = &units[to];
    const path = if (u.package != here.package) u.prefix
        else module_path(
            c.al(), &c.w.prog.packages.items[u.package], io.path.parent(here.key), u.key, u.is_index
        ) ?? return;
    const line = fmt.alloc_print(c.al(), $"import {path}.{{{name}}};");
    const put = import_line(c.al(), here.text, line);
    c.fix(
        fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = c.unit, .begin = put.begin, .end = put.end }, put.text
    );
}

// 写的第一个参数收不收 t：不收是 null；是 true 的收它的地址（pool: *Pool，t 是 Pool），要写 &
fn takes_first(d: *const ast.FnDecl, t: *Type) ?bool {
    if (d.params.len == 0) return null;
    const p = d.params[0].ty ?? return null;
    const by_ref = p.data is .ptr_type q and !q.many;
    const bare = if (by_ref) p.data.ptr_type.elem else p;
    const word = switch (bare.data) { .ident => |n| n, .field => |x| x.name, else => return null };
    const pointed = t.data is .pointer q and !q.many;
    const own = if (pointed) t.data.pointer.elem else t;
    const name = if (own.data is .interface_ i) i.display else if (own.named()) |nd| nd.display else return null;
    return if (word == name) by_ref and !pointed else null;
}

/// t 上没有方法 name，但这个文件 import 的模块里（或者点名 import 的、这个文件自己的）有同名的函数、第一个参数正是这个类型：
/// 它是函数不是方法（io.read_file(io, …) 写成了 io.read_file 的接收者 .read_file(…)）——说怎么调。没有是 null
pub fn function_not_method(c: *Checker, at: Span, t: *Type, name: []const u8) ?NotMethod {
    if (known_beside(c, at, t, name)) |x| return x;
    // 先看不带模块名就能调的（点名 import 的、这个文件自己的），再看经模块名调的
    for modules in ([_]bool{ false, true }) {
        for *s in c.symbols.items {
            var shown = s.name;
            var f: ?*hir.Function = null;
            if (s.kind == .module) {
                if (!modules or s.unit == checker.no_unit) continue;
                f = lookup.exported_fn(&c.w.mods[s.unit], name, at);
                shown = fmt.alloc_print(c.al(), $"{s.name}.{name}");
            } else if (modules) {
                continue;
            } else if (s.kind == .alias and s.member == name and s.unit != checker.no_unit) {
                f = lookup.exported_fn(&c.w.mods[s.unit], name, at);
            } else if (s.kind == .fn_ and s.name == name and !s.generic) {
                resolve.resolve(c, s);
                f = s.func;
            } else continue;
            if (f == null and s.kind == .module) { // 泛型的（mem.create(a, T)）：照写的第一个参数的类型名认
                const g = lookup.exports(&c.w.mods[s.unit], name) ?? continue;
                if (g.kind != .fn_ or !g.generic or !g.is_pub) continue;
                const d = g.decl.!.data.fn_decl;
                return .{ .shown, .by_ref = takes_first(d, t) ?? continue, .decl = d };
            }
            const sig = (f ?? continue).ty ?? continue;
            if (sig.data != .function or sig.data.function.params.len == 0) continue;
            const first = sig.data.function.params[0];
            if (first != t and !(first.data == .pointer and first.data.pointer.elem == t)) continue;
            return .{ .shown, .by_ref = first != t };
        }
    }
    // 声明这个类型的模块没 import：a.create(T) 是 std.core.mem 的
    const m = &c.w.mods[home_of(t) ?? return null];
    if (!m.src().prefix.starts_with("std.")) return null;
    const g = lookup.exports(m, name) ?? return null;
    if (g.kind != .fn_ or !g.is_pub) return null;
    const by_ref = takes_first(g.decl.!.data.fn_decl, t) ?? { // io.free_walk(a, all)：是模块里的函数，不收它
        if (of_member(c, t, name, false).len != 0) return null; // 有个像的方法（seq 链上的 drop 是 skip）：说那个
        for *s in c.symbols.items {
            if (s.kind != .module or s.unit == checker.no_unit) continue;
            if (lookup.exports_fn(&c.w.mods[s.unit], name, at))
                return .{ .shown = fmt.alloc_print(c.al(), $"{s.name}.{name}"), .apart = true };
        }
        return null;
    };
    const prefix = m.src().prefix;
    return .{
        .by_ref, .decl = g.decl.!.data.fn_decl,
        .shown = fmt.alloc_print(c.al(), $"{prefix[(prefix.last_index_of(".") ?? 0) + 1 ..]}.{name}"),
        .how = fmt.alloc_print(c.al(), $" (import {prefix})")
    };
}

// 声明 t 的模块
fn home_of(t: *Type) ?u32 {
    if (t.data is .interface_ i) return if (i.methods.items.len != 0) i.methods.items[0].owner_unit else null;
    return if (t.named()) |nd| nd.unit else null;
}

// 声明 t 的那个标准库模块里登记过也叫 name 的函数，头一个收它：r.pipe(w) 是 io.copy(r, w)。
// 比别的模块里碰巧同名的（fmt.write_int 是写成文字）准
fn known_beside(c: *Checker, at: Span, t: *Type, name: []const u8) ?NotMethod {
    const unit = home_of(t) ?? return null;
    const m = &c.w.mods[unit];
    const prefix = m.src().prefix;
    if (!prefix.starts_with("std.")) return null;
    const own = registered_name(m, name) ?? return null;
    const g = lookup.exports(m, own) ?? return null;
    if (g.kind != .fn_) return null;
    const by_ref = takes_first(g.decl.!.data.fn_decl, t) ?? return null;
    for *s in c.symbols.items { // 已经 import 了它，或者转出它的那个（std.io）
        if (s.kind != .module or s.unit == checker.no_unit) continue;
        if (s.unit == unit or lookup.exports_fn(&c.w.mods[s.unit], own, at))
            return .{ .shown = fmt.alloc_print(c.al(), $"{s.name}.{own}"), .by_ref, .decl = g.decl.!.data.fn_decl };
    }
    return .{
        .by_ref, .decl = g.decl.!.data.fn_decl,
        .shown = fmt.alloc_print(c.al(), $"{prefix[(prefix.last_index_of(".") ?? 0) + 1 ..]}.{own}"),
        .how = fmt.alloc_print(c.al(), $" (import {prefix})")
    };
}

/// n 是那个调用（a.create(T)），f 是它的被调的：整个怎么写短的直接写出来，长的、跨行的只写头一个参数
pub fn not_method(c: *Checker, n: *const ast.Node, f: *const ast.FieldExpr, x: *const NotMethod) []const u8 {
    const whole = c.span_text(c.at(n.span));
    const from = (f.name_span.end - n.span.begin) as usize; // 名字后面的 (
    const base = c.span_text(c.at(f.base.span));
    const plain = from < whole.len and whole[from] == '(' and whole.len < 80 and whole.index_of("\n") == null;
    const rest = if (plain) whole[from + 1 ..] else "…)";
    if (names_module(x.shown, base, rest)) // fn f(io: Io) 里写 io.is_dir(io, p)：这个 io 是参数，不是模块
        return fmt.alloc_print(
            c.al(),
            $"'{base}' is a value here, not the module: '{x.shown}' can't be reached past it, give the value another name"
        );
    if (x.apart) return fmt.alloc_print(c.al(), $"it's a function of the module: '{x.shown}({rest}'{x.how}");
    const start = if (plain) fmt.alloc_print(c.al(), $"{if (x.by_ref) "&" else ""}{base}{untold_type(x, n)}") else "x";
    return fmt.alloc_print(
        c.al(),
        $"'{x.shown}' is a function, not a method: write '{x.shown}({start}{if (rest == ")") "" else ", "}{rest}'{x.how}"
    );
}

// a.dupe(s)：mem.dupe 第二个收的是元素的类型，调用里没写——补上那个参数的名字，照抄才编得过
fn untold_type(x: *const NotMethod, n: *const ast.Node) []const u8 {
    const d = x.decl ?? return "";
    if (n.data != .call or d.params.len < 2 or n.data.call.args.len + 2 != d.params.len) return "";
    const p = &d.params[1];
    const is_type = if (p.ty) |t| t.data == .ident and t.data.ident == "type" else false;
    return if (is_type and p.name == "T") ", T" else "";
}

// 收的头一个就是它自己（io.is_dir(io, p)），名字和模块的一样：想写的是模块
fn names_module(shown: []const u8, base: []const u8, rest: []const u8) bool {
    if (!shown.starts_with(base) or shown.len <= base.len or shown[base.len] != '.') return false;
    return rest.starts_with(base) and rest.len > base.len and rest[base.len] in .{ ',', ')' };
}

/// 写成了方法调用的函数：怎么说、在这个文件里叫什么（mem.create）、第一个参数收不收指针
/// apart：不收那个值，它只是和这个类型在同一个模块里
pub const NotMethod = struct {
    shown: []const u8, how: []const u8 = "", by_ref: bool = false, apart: bool = false, decl: ?*const ast.FnDecl = null
};

/// 上一条报的那句带上改法：a.create(T) → mem.create(a, T)。n 是整个调用，f 是它的被调的 a.create
pub fn offer_function(c: *Checker, n: *const ast.Node, f: *const ast.FieldExpr, x: *const NotMethod, args: usize) void {
    const base = c.span_text(c.at(f.base.span));
    if (x.apart) return c.fix(
        fmt.alloc_print(c.al(), $"write '{x.shown}(…)'"),
        c.at(.{ .begin = n.span.begin, .end = f.name_span.end }), x.shown
    );
    if (names_module(x.shown, base, c.span_text(c.at(n.span))[(f.name_span.end - n.span.begin + 1) as usize ..]))
        return;
    const text = fmt.alloc_print(
        c.al(), $"{x.shown}({if (x.by_ref) "&" else ""}{base}{if (args == 0) "" else ", "}"
    );
    const whole = c.span_text(c.at(n.span));
    const from = f.name_span.end - n.span.begin; // 名字后面的 (
    if (from as usize >= whole.len or whole[from] != '(') return;
    c.fix(
        fmt.alloc_print(c.al(), $"write '{x.shown}({if (x.by_ref) "&" else ""}{base}, …)'"),
        c.at(.{ .begin = n.span.begin, .end = f.name_span.end + 1 }), text
    );
}

/// 泛型的类型怎么写：Thread(R)、HashMap(K, V)——照声明里参数的名字
pub fn with_params(c: *Checker, name: []const u8, decl: ?*const ast.Node) []const u8 {
    const params: []const ast.Param = if (decl) |d| (switch (d.data) {
        .var_decl => |v| v.params,
        .fn_decl => |f| f.params,
        else => &.{},
    }) else &.{};
    if (params.len == 0) return fmt.alloc_print(c.al(), $"{name}(…)");
    var out: []const u8 = "";
    for p in params {
        out = fmt.alloc_print(c.al(), $"{out}{if (out.len == 0) "" else ", "}{if (p.name.len == 0) "…" else p.name}");
    }
    return fmt.alloc_print(c.al(), $"{name}({out})");
}

/// 泛型的类型没写参数（List(thread.Thread)）：要写哪几个；别的文件里的带上它的说明（R 是线程函数的返回值）
pub fn needs_params(c: *Checker, at: Span, name: []const u8, s: *const Symbol) void {
    if (s.decl) |d| if (s.owner == c.unit and at.unit == c.unit and d.span.begin <= at.begin and at.end <= d.span.end) {
        c.err("S026", at, fmt.alloc_print(c.al(), $"'{name}' is generic; inside its own braces this type is 'Self'"));
        c.fix("write 'Self'", at, "Self");
        return;
    };
    c.err(
        "S026", at,
        fmt.alloc_print(c.al(), $"'{name}' is generic: give its parameters, '{with_params(c, name, s.decl)}'")
    );
    const d = s.decl ?? return;
    if (s.owner == checker.no_unit or s.owner == c.unit) return;
    const begin = switch (d.data) {
        .var_decl => |v| v.name_span,
        .fn_decl => |f| f.name_span,
        else => return,
    };
    const says = (reflect.doc_at(resolve.Ctx{ .c }, s.owner, begin.begin) ?? return).headline();
    if (says.len != 0) c.note(c.at_unit(s.owner, begin), fmt.alloc_print(c.al(), $"'{name}': {says}"));
}

/// 类型 t 上没有函数 name，声明它的那个模块里有（Regex.compile：regex.compile）：这个文件里怎么叫；没 import 的带上要 import 什么
pub fn beside_type(c: *Checker, at: Span, t: *Type, name: []const u8) ?[]const u8 {
    const nd = t.named() ?? return null;
    const m = &c.w.mods[nd.unit];
    if (nd.unit == c.unit) return if (hide_symbol(c, name)) |s| (if (s.kind == .fn_) name else null) else null;
    if (!lookup.exports_fn(m, name, at)) return null;
    for *s in c.symbols.items {
        if (s.kind == .module and s.unit == nd.unit) return fmt.alloc_print(c.al(), $"{s.name}.{name}");
    }
    const prefix = m.src().prefix;
    const last = if (prefix.last_index_of(".")) |dot| prefix[dot + 1 ..] else prefix;
    return fmt.alloc_print(c.al(), $"{last}.{name}");
}

/// http.Server.listen(…)：类型上没有，写它时经过的那个模块里登记着这个叫法（http.serve 登记了 listen）
pub fn beside_named(c: *Checker, base: *const ast.Node, name: []const u8) ?[]const u8 {
    if (base.data != .field or base.data.field.base.data != .ident) return null;
    const mod = base.data.field.base.data.ident;
    for *s in c.symbols.items {
        if (s.kind != .module or s.name != mod or s.unit == checker.no_unit) continue;
        const own = exported_as(&c.w.mods[s.unit], name) ?? return null;
        return fmt.alloc_print(c.al(), $"{mod}.{own}");
    }
    return null;
}

/// 接口的方法调错了个数（a.free(xs)：mem.Allocator 的 free 是底下的接口，收指针、大小、对齐）：声明这个接口的模块里
/// 另有同名的函数（带类型的那个，mem.free(a, xs)）时说它，given 是照那边的写法该给的（接口的值放第一个）；这个文件 import 了那个模块才说（说得出怎么写）
pub fn module_function(c: *Checker, at: Span, declared_in: u32, name: []const u8, given: []const u8) ?NotMethod {
    for *s in c.symbols.items {
        if (s.kind != .module or s.unit == checker.no_unit) continue;
        const m = &c.w.mods[s.unit];
        if (s.unit != declared_in) continue; // 同一个包里别的模块也有叫 free 的（json.free）：不是它
        if (!lookup.exports_fn(m, name, at)) continue;
        const shown = fmt.alloc_print(c.al(), $"{s.name}.{name}");
        return .{ .shown, .how = fmt.alloc_print(
            c.al(),
            $"; with types it's a function of that module: '{shown}({given})'"
        ) };
    }
    const m = &c.w.mods[declared_in]; // 没 import：照它的全名说
    if (!m.src().prefix.starts_with("std.") or !lookup.exports_fn(m, name, at)) return null;
    const last = m.src().prefix[(m.src().prefix.last_index_of(".") ?? 0) + 1 ..];
    const shown = fmt.alloc_print(c.al(), $"{last}.{name}");
    return .{ .shown, .how = fmt.alloc_print(
        c.al(), $"; with types it's a function of that module: '{shown}({given})' (import {m.src().prefix})"
    ) };
}

/// 函数体里报：同 body.rep
pub fn rep_like(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp, name: []const u8, like: []const u8) void {
    report(b.x.c, code, b.at(span), fmt.alloc_print(b.al(), s), name, like);
}

fn offer_fields(n: *Nearest, t: *Type, on_type: bool) void {
    switch (t.data) {
        .enum_ => |et| {
            if (on_type or et.flags) { for m in et.members.items { n.offer(m.name); } }
        },
        .union_ => |ut| { for v in ut.variants.items { n.offer(v.name); } },
        .struct_ => |st| {
            if (!on_type) { for f in st.fields.items { n.offer(f.name); } }
        },
        .interface_ => |it| { for m in it.methods.items { n.offer(m.name); } },
        .slice => if (!on_type) {
            n.offer("len");
            n.offer("ptr");
        },
        .array => if (!on_type) n.offer("len"),
        else => {},
    }
}

/// 数、切片、字符串自己的方法里登记过 name 这个叫法的（切片的 position 是 index_where）
pub fn builtin_known_as(c: *Checker, t: *Type, name: []const u8) ?[]const u8 {
    var n = near(name);
    return offer_builtin_methods(&n, c, t);
}

// 数、切片、字符串上的方法在 std 里（同 code_index.probe_builtin_methods 的来处）。登记过别处这么叫的（@also_called）直接给它
fn offer_builtin_methods(n: *Nearest, c: *Checker, t: *Type) ?[]const u8 {
    const num = t.data == .int or t.data == .float or t.data == .decimal;
    const elem = switch (t.data) { .slice => |s| s.elem, .array => |x| x.elem, else => if (num) t else return null };
    const bytes = !num and elem.data == .int and elem.data.int.bits == 8 and !elem.data.int.is_signed;
    const names = [_][]const u8{ "std.core.math.num", "std.core.text.str", "std.core.collections.slice" };
    for name, k in names, [0..) {
        if (num != (k == 0) or (k == 1 and !bytes)) continue;
        const m = ifaces.std_module(c.w, name) ?? continue;
        var it = m.syms.iter();
        while (it.next()) |e| {
            const s = &m.symbols.items[e.value];
            if (s.kind != .fn_ or !s.is_pub or s.is_import) continue;
            const d = (s.decl ?? continue).data.fn_decl;
            if (d.params.len == 0) continue;
            const p = d.params[0].ty ?? continue;
            if (num != (p.data != .slice_type)) continue;
            if (called(d.attrs, n.name)) return e.key;
            offer_plain(n, e.key);
        }
    }
    return null;
}

fn offer_table(
    n: *Nearest, m: *Checker, table: *const HashMap([]const u8, u32), only_pub: bool, no_imports: bool, types_only: bool
) void {
    var it = table.iter();
    while (it.next()) |e| {
        const s = &m.symbols.items[e.value];
        if (only_pub and !s.is_pub) continue;
        if (no_imports and s.is_import) continue;
        offer_symbol(n, e.key, s, types_only);
    }
}

fn offer_symbol(n: *Nearest, name: []const u8, s: *const Symbol, types_only: bool) void {
    // 类型的位置：函数、变量不是类型；别名（import 绑的）、常量可能是，留着
    if (types_only and (s.kind == .fn_ or (s.kind == .global and s.global != null and s.global.is_mut))) return;
    offer_plain(n, name);
}

// 运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不算
fn offer_plain(n: *Nearest, name: []const u8) void {
    if ((name.starts_with("operator") and name.len > 8) or name.index_of(".") != null or name.index_of("$") != null)
        return;
    n.offer(name);
}
