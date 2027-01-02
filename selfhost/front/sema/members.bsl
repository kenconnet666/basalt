//*
字段、下标、切片：x.y（字段、方法、变体、内建的 len / ptr、?. 一串），xs[i]、xs[a..b]，下标查不查得省；
写错了名字、对着可空的值取时怎么说。
*//

import .dangling;
import .code_index.{
    index_guessed_member, index_builtin, probing, probe_module, probe_type, probe_defaults, probe_wants, probe_builtin,
    builtin_detail,
    builtin_type_detail
};
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{List};
import basalt.syntax.ast;
import basalt.syntax.lexer.{duration, tok_text};
import .hir;
import .query_probe;
import .spelling;
import .phrasebook;

// left join 的范围变量（?T）：查询里 o.x 就是 o?.x（取字段遇到 null 整个是 null，和 SQL 一致；用户 2026-12-20 定向 EasyQuery 看齐）
pub fn mark_query_nullable(b: *Body, n0: *ast.Node) void {
    var n = n0;
    var first: ?*ast.Node = null; // 最里面（最左边）的那个 .field
    while (true) {
        switch (n.data) {
            .field => |f| {
                first = n;
                n = f.base;
            },
            .call => |c| n = c.callee,
            .index => |ix| n = ix.base,
            .slice => |se| n = se.base,
            .deref, .unwrap_error => |x| n = x,
            .ident => |name| {
                const l = first ?? return;
                if (b.find_local(name)) |loc| {
                    if (loc.query_nullable) l.data.field.opt = true;
                }
                return;
            },
            else => return,
        }
    }
}

// n 的成员链里最里面（最左边）那一环还没处理的 ?.
pub fn pending_opt_link(b: *Body, n0: *ast.Node) ?*ast.Node {
    var found: ?*ast.Node = null;
    var n = n0;
    while (true) {
        switch (n.data) {
            .field => |f| {
                if (f.opt and !b.chain_base.contains(n)) found = n;
                n = f.base;
            },
            .call => |c| n = c.callee,
            .index => |ix| n = ix.base,
            .slice => |se| n = se.base,
            .deref, .unwrap_error => |x| n = x,
            else => return found,
        }
    }
}

// a?.b.c：a 先算、存进隐藏变量，有值时链接着在它的值上走，没有值时整条是 null；
// 链的末尾本来就是可选的不再包一层，是 void 的（w?.flush()）整条是一句语句
pub fn opt_chain(b: *Body, n: *ast.Node, link: *ast.Node) *hir.Expr {
    const tt = b.tt();
    const lf = link.data.field;
    const o = check_optional(b, lf.base);
    if (o.ty.data != .optional) {
        if (!is_err(o.ty)) {
            rep(b, "S002", lf.name_span, $"'?.' needs an optional on the left, found {tname(b, o.ty)} (write '.')");
            if (b.x.c.text_before(b.at(lf.name_span), "?.")) |q| b.x.c.fix("write '.'", q, ".");
        }
        b.chain_base.put(b.al(), link, error_expr(b, lf.base.span)); // 报过了：链接着查、不连着报
        const r = check(b, n, null);
        b.chain_base.remove(link);
        return r;
    }
    const tmp = hidden_local(b, "__opt", o.ty, lf.base.span);
    b.chain_base.put(
        b.al(),
        link,
        mk(b, o.ty.data.optional, lf.base.span, .{ .opt_value = .{
            .opt = local_ref(b, tmp, lf.base.span),
            .checked = false
        } })
    );
    var r = check(b, n, null);
    b.chain_base.remove(link);
    const pre = new_block(b, n.span);
    pre.stmts.push(b.al(), var_stmt(b, lf.base.span, tmp, o));
    const has = mk(b, tt.bool_t, n.span, .{ .opt_has = local_ref(b, tmp, lf.base.span) });
    if (r.ty.data == .void_ or r.ty.data == .noreturn or is_err(r.ty)) {
        pre.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{ .cond = has, .then = st(b, n.span, .{ .expr = r }), .otherwise = null } })
        );
        return stmt_expr(b, if (is_err(r.ty)) r.ty else tt.void_t, n.span, pre, mk(b, tt.void_t, n.span, .undef));
    }
    if (r.ty.is_untyped()) r = coerce(b, r, if (r.ty.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t());
    const rt = if (r.ty.data == .optional) r.ty else tt.optional(r.ty);
    const some = if (r.ty == rt) r else mk(b, rt, n.span, .{ .opt_wrap = r });
    const res = mk(b, rt, n.span, .{ .if_expr = .{
        .cond = has,
        .then = some,
        .otherwise = mk(b, rt, n.span, .opt_none)
    } });
    return stmt_expr(b, rt, n.span, pre, res);
}

// f.name 的左边：?. 链里已经取出来的值，或者照常查（n 是这个字段节点）
pub fn field_base(b: *Body, n: *ast.Node, f: ast.FieldExpr) *hir.Expr {
    return b.chain_base.get(n) ?? check(b, f.base, null);
}

pub fn field(b: *Body, n: *ast.Node, f: ast.FieldExpr, expected: ?*Type) *hir.Expr {
    if (f.name.len == 0) return error_expr(b, n.span); // . 后面不是名字：语法分析报过了
    const name = f.name;
    const probe = probing(b.x.c, name); // LSP 的补全：模块.探针、T.探针、x.探针
    if (probe) probe_wants(b.x.c, expected);
    // builtin.os。左边是局部变量的肯定不是 builtin（局部的名字不能和模块里的撞）：不去模块、同文件夹的每个文件里找一遍——
    // 取字段多半是在局部变量上取，文件多的文件夹里这一下在采样里占百分之二
    const local_base = f.base.data == .ident and b.find_local(f.base.data.ident) != null;
    if (!local_base and is_builtin_module(b.x, f.base)) {
        if (probe) probe_builtin(b.x.c, false);
        const v = builtin_member(b, name, n.span, f.name_span);
        if (b.x.c.w.opts.index != null) {
            // builtin 跳到它的 import（import builtin as b 时是 b）
            const imported = if (f.base.data == .ident) lookup(b.x.c, f.base.data.ident, b.at(f.base.span)) else null;
            index_builtin(
                b.x.c,
                b.at(f.base.span),
                builtin_detail,
                .module,
                if (imported != null) imported.span else .{}
            );
            if (!is_err(v.ty) and v.data != .type_value) {
                index_builtin(
                    b.x.c,
                    b.at(f.name_span),
                    fmt.alloc_print(b.al(), $"const builtin.{name}: {tname(b, v.ty)}  // {builtin_doc(name)}"),
                    .constant,
                    .{}
                );
            } else if (v.data == .type_value) { // const O = builtin.Os;：类型当值用
                index_builtin(
                    b.x.c, b.at(f.name_span), builtin_type_detail(b.x.c, name, v.data.type_value), .type, .{}
                );
            }
        }
        return v;
    }
    if (module_named(b.ctx(), f.base)) |m| {
        if (probe) probe_module(b.x.c, m, false);
        return module_member_value(b, m, f.base, name, n.span, f.name_span, expected);
    }
    if (as_type_name(b.ctx(), f.base)) |t| {
        if (probe) probe_type(b.x.c, t, true);
        return type_member_value(b, t, name, n.span, f.name_span, expected);
    }
    // x.f 的 x 悬空了（里面存着已经结束的块里的地址）：读的是别的字段时不报
    const quiet = b.quiet_stale;
    if (f.base.data == .ident) b.quiet_stale = true;
    // 要的是这条路径上的可空值本身（check_optional：x.f == null、x.f ?? …、x.f = …）：只管最外面这一段，左边的照常缩小
    const keep = b.keep_optional;
    b.keep_optional = false;
    const base = field_base(b, n, f);
    b.keep_optional = keep;
    b.quiet_stale = quiet;
    if (base.ty.data == .meta) { // 值是类型：f.type.name（for f in #fields(T) 的字段的类型）
        const t = resolve_type(b.ctx(), f.base);
        if (is_err(t)) return error_expr(b, n.span);
        if (probe) probe_type(b.x.c, t, true);
        return type_member_value(b, t, name, n.span, f.name_span, expected);
    }
    if (probe) {
        b.x.c.w.opts.probe.!.can_try = if (b.func) |g| g.ty != null and g.ty.data.function.ret.data == .error_union
            else true;
        probe_type(b.x.c, base.ty, false, f.base.span);
        probe_defaults(b, base.ty);
        query_probe.after_source(b, f.base, base.ty);
    }
    const got = member_of(b, base, name, n.span, f.name_span);
    if (!quiet and base.data == .local) {
        const l = base.data.local;
        const same = got.data == .field
            and got.data.field.base == base
            and got.data.field.index as i32 == l.stale_field;
        if (l.stale != null and (l.stale_field == -1 or same)) report_stale(b, l, f.base.span);
        if (l.dead_store != null) dangling.read_after(b, l, f.base.span);
        if (got.data != .len) { // 切片多长在它自己里面，内容盖掉了也还对
            if (l.over != null) read_over(b, l, f.base.span);
            l.last_read = f.base.span.begin;
        }
    }
    // 判过不是 null 的字段路径：读起来是里面的值（同局部变量的收窄）
    if (!keep) {
        if (b.narrowed_path(got, n.span)) |v| return v;
    }
    return got;
}

// 数组长度只取决于类型。纯粹沿变量取字段、解引用时可以直接折叠，
// 下标、解包或调用则保留基址求值及其运行时检查。
fn static_array_base(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global => true,
        .field => |f| static_array_base(f.base),
        .deref => |p| static_array_base(p),
        else => is_constant(e),
    };
}

// "n = {n}"、"{s.name}"、"{x:.2}"：普通的字符串里写了 {名字}，名字又是这里的局部变量——多半忘了前面的 $（照原样打出来，不会换成值）
pub fn braces_without_dollar(b: *Body, n: *ast.Node, s: []const u8) void {
    if (b.own_braces) return;
    var i: usize = 0;
    while (s[i..].index_of_byte('{')) |k| {
        const from = i + k + 1;
        var end = from;
        while (end < s.len and (ascii.is_alnum(s[end]) or s[end] == '_')) end += 1;
        i = end;
        if (end == from) continue;
        const name = s[from..end];
        var close = end; // 后面还能是 .字段…、:格式
        while (close < s.len and (ascii.is_alnum(s[close]) or s[close] == '_' or s[close] == '.')) close += 1;
        if (close < s.len and s[close] == ':')
            while (close < s.len and s[close] != '}' and s[close] != ' ' and s[close] != '{') close += 1;
        const calls = s[end..].starts_with("("); // {max_speed(balls)}：到配上的右括号
        if (calls) {
            var depth: usize = 0;
            while (close < s.len) : (close += 1) {
                if (s[close] == '(') depth += 1;
                if (s[close] != ')') continue;
                depth -= 1;
                if (depth == 0) break;
            }
            close += 1;
        }
        if (close >= s.len or s[close] != '}' or s[close - 1] == '.') continue;
        var what: []const u8 = "variable";
        if (b.find_local(name)) |l| l.used = true // 补上 $ 就用到它了：不再报“没用到”（两条的改法会撞）
        else {
            const sym = lookup(b.x.c, name, b.at(n.span)) ?? continue;
            what = if (calls and sym.kind == .fn_) "function"
                else if (!calls and sym.kind == .global) "constant"
                else continue;
        }
        const at = b.at(n.span);
        const text = b.x.c.span_text(at);
        const lines = text.starts_with("\\\\"); // 一行一个 \\ 的：$ 加在写着它的那一行前面
        const line = if (lines) text[0 .. text.index_of(s[from - 1 .. close]) ?? 0].last_index_of("\\\\") ?? 0 else 0;
        const put = at.begin + line as u32;
        warn(
            b, "S118", n.span,
            $"this text has '{{{s[from..close]}}}' in it, and '{name}' is a {what} here: without a '$' in front it's printed as written (the value goes in with {if (lines) "'$\\\\' on that line" else "$\"…\""})"
        );
        if (lines or text.starts_with("\""))
            b.x.c.fix("put a '$' in front", .{ .unit = at.unit, .begin = put, .end = put }, "$");
        return;
    }
}

// seen.get(w) ?? 0 + 1：?? 比 + 松，1 只加在默认值上，原来有的不加。只报 0 +、0 -、1 *：单看就没意义，一定是漏了括号（数单词的都这么写）；
// life ?? 0.3 + 0.1 * slow 是真要算一个默认值
pub fn loose_default(b: *Body, bin: ast.Binary) void {
    const sum = if (bin.rhs.data is .binary x) x else return;
    const nothing: []const u8 = if (sum.op == .plus or sum.op == .minus) "0" else if (sum.op == .star) "1" else return;
    if (sum.lhs.data not in .{ .int_lit, .float_lit }) return;
    const between = b.x.c.span_text(b.at(.{ .begin = bin.op_span.end, .end = sum.lhs.span.begin }));
    if (between.index_of("(") != null) return; // 自己加了括号：就是要先算默认值
    const op = tok_text(sum.op);
    const zero = b.x.c.span_text(b.at(sum.lhs.span));
    if (zero != nothing and (zero.strip_suffix(".0") ?? "") != nothing) return;
    warn(
        b, "S120", bin.op_span,
        $"'??' binds looser than '{op}', so this is '… ?? ({zero} {op} …)' and a value that is there comes out unchanged: write '(… ?? {zero}) {op} …'"
    );
    const from = b.at(.{ .begin = bin.lhs.span.begin, .end = bin.lhs.span.begin });
    const to = b.at(.{ .begin = sum.lhs.span.end, .end = sum.lhs.span.end });
    b.x.c.w.fix("put the default in parentheses", &.{ .{ .span = from, .text = "(" }, .{ .span = to, .text = ")" } });
}

// 类型的位置上写着的是个枚举（不是位标志：那个能和数一起做位运算）
pub fn enum_cast(b: *Body, ty: *ast.Node) bool {
    if (ty.data != .ident and ty.data != .field) return false;
    const t = as_type_name(b.ctx(), ty) ?? return false;
    return t.data == .enum_ and !t.data.enum_.flags;
}

// 方法里的 this、直接写的字段名（别的语言里 this 可以省）：这里接收者是参数 self，字段经它取。是的话报一条、给 true
pub fn through_receiver(b: *Body, n: *ast.Node, name: []const u8) bool {
    const at = b.at(n.span);
    const has_self = b.find_local("self") != null;
    if (name == "this") {
        if (!has_self) return false;
        rep(b, "S001", n.span, "unknown name 'this': the receiver is the parameter 'self'");
        b.x.c.fix("write 'self'", at, "self");
        return true;
    }
    const t = b.x.owner ?? return false;
    if (t.data != .struct_ or t.data.struct_.field_index(name) == null) return false;
    if (has_self) {
        rep(b, "S001", n.span, $"unknown name '{name}': a field is reached through the receiver, 'self.{name}'");
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write 'self.{name}'"),
            .{ .unit = at.unit, .begin = at.begin, .end = at.begin },
            "self."
        );
    } else {
        rep(
            b, "S001", n.span,
            $"unknown name '{name}': it's a field of {tname(b, t)}, so it belongs to a value ('p.{name}'); a function that works on one takes it as 'self: Self'"
        );
    }
    return true;
}

// 名字写在节点末尾（.name、Enum.name）时它的位置：节点比名字短（合成出来的零长度节点）就没有，别倒推出一个落在前面文本上的区间
// span 末尾写着的名字 name 的位置（.red、Color.red 的 red）；末尾不是它（合成的、内建折出来的值：#type_kind(T) 给的 .int 带着调用的位置）给 null
pub fn name_span_at_end(b: *Body, span: ast.Span, name: []const u8) ?ast.Span {
    if (span.end < span.begin + name.len as u32) return null;
    const at = ast.Span{ .begin = span.end - name.len as u32, .end = span.end };
    if (n_text(b, at) != name) return null;
    return at;
}

// v.name（字段、变体的载荷、len、ptr）：经指针的自动解引用；常量的结构体直接折成字段
// !T 的值上直接 .name：先得把错误处理掉
pub fn wrapped_error(b: *Body, t: *Type, name: []const u8) []const u8 {
    return fmt.alloc_print(
        b.al(),
        $"this is {tname(b, t)}, it may be an error: handle that first ('try', 'catch'), or write '.!.{name}' (panics on an error)"
    );
}

// 刚报了“可空的值、可能出错的值后面直接取成员”：点紧挨着名字的各带猜的改法——?. 是空就整个是空，.!. 是空（出错）就停下
pub fn offer_unwrap(b: *Body, t: *Type, name: []const u8, name_span: ast.Span) void {
    if (name_span.begin == 0) return;
    const c = b.x.c;
    if (c.span_text(b.at(.{ .begin = name_span.begin - 1, .end = name_span.begin })) != ".") return;
    const here = b.at(.{ .begin = name_span.begin - 1, .end = name_span.begin - 1 });
    if (t.data == .optional) {
        c.guess(fmt.alloc_print(b.al(), $"write '?.{name}' (null when it's empty)"), here, "?");
        c.guess(fmt.alloc_print(b.al(), $"write '.!.{name}' (panics when it's empty)"), here, ".!");
    } else {
        c.guess(fmt.alloc_print(b.al(), $"write '.!.{name}' (panics on an error)"), here, ".!");
    }
}

// var head = q.front(); 后面一路当有值的用（没拿它和 null 比过）：在声明那里就取出来
fn unwrap_at_declaration(b: *Body, l: *const hir.Local) void {
    if (l.is_param or l.hidden or l.span.unit != b.x.c.unit) return;
    const text = b.x.c.src().text;
    const rest = text[l.span.end as usize ..];
    const line = rest[0 .. rest.index_of("\n") ?? rest.len];
    if (!line.starts_with(" = ") or !line.ends_with(";") or line.contains("|")) return;
    const body = (b.func ?? return).decl.body ?? return;
    const from = l.span.end as usize + line.len;
    const after = text[from..#max(from, body.span.end as usize)];
    if (after.contains(fmt.alloc_print(b.al(), $"({l.name})"))) return; // if (head) |h|
    for tail in [_][]const u8{ " ??", " ==", " !=", " is " } {
        if (after.contains(fmt.alloc_print(b.al(), $"{l.name}{tail}"))) return;
    }
    const at = l.span.end + (line.len - 1) as u32;
    b.x.c.guess(
        fmt.alloc_print(b.al(), $"take the value out where '{l.name}' is declared: '{line[3..line.len - 1]}.!'"),
        .{ .unit = l.span.unit, .begin = at, .end = at }, ".!"
    );
}

/// 取成员、调方法只经一层指针：指着指针的指针要先写 `.*`（同 C 的 (*pp)->x）。指着的那个有叫 name 的成员（method：方法）时说清楚、
/// 带改法，返回 true
pub fn through_pointer(b: *Body, t: *Type, name: []const u8, name_span: ast.Span, method: bool) bool {
    if (t.data != .pointer or t.data.pointer.many) return false;
    const e = t.data.pointer.elem;
    if (e.data == .error_union or e.data == .optional) { // for *p in rs，rs 是一串 !T：先看这一个成没成
        const inner = if (e.data is .error_union u) u.payload else e.data.optional;
        if (inner.data != .struct_ or inner.data.struct_.field_index(name) == null and !method_of_any(b, inner, name))
            return false;
        rep(
            b, "S002", name_span,
            if (e.data == .error_union) $"this points at a {tname(b, e)}, which may be an error: take the value out first, 'const v = try p.*' (or 'catch')"
            else $"this points at a {tname(b, e)}, which may be null: take the value out first, 'if (p.*) |*v| …' or 'const v = p.* ?? …'"
        );
        return true;
    }
    if (e.data != .pointer or e.data.pointer.many) return false;
    const to = e.data.pointer.elem;
    var has = to.data == .struct_ and to.data.struct_.field_index(name) != null
        or to.data == .slice and (if (method) builtin_method(b, to, name) != null else name in .{ "len", "ptr" });
    if (to.named()) |nd| has = has or nd.methods.contains(name) or nd.generic_fns.contains(name);
    if (!has) return false;
    const call_it = if (method) "(…)" else "";
    rep(b, "S012", name_span, $"{tname(b, t)} is a pointer: write '.*.{name}{call_it}' to use what it points to");
    if (name_span.begin == 0) return true;
    const dot = ast.Span{ .begin = name_span.begin - 1, .end = name_span.begin };
    if (b.x.c.span_text(b.at(dot)) != ".") return true;
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"write '.*.{name}'"), b.at(.{ .begin = dot.begin, .end = dot.begin }), ".*"
    );
    return true;
}

pub fn member_of(b: *Body, base0: *hir.Expr, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    var base = base0;
    var t = base.ty;
    if (is_err(t)) {
        index_guessed_member(b, name_span, t, name, .field); // LSP 的占位实例里推不出类型的值：成员名照样着色
        return error_expr(b, span);
    }
    if (t.data == .optional) {
        rep(b, "S002", name_span, $"this is {tname(b, t)}: write '?.{name}' (null when it's empty) or '.!.{name}'");
        if (base.data == .local) unwrap_at_declaration(b, base.data.local);
        offer_unwrap(b, t, name, name_span);
        return error_expr(b, span);
    }
    if (t.data == .error_union) {
        rep(b, "S002", name_span, $"{wrapped_error(b, t, name)}");
        offer_unwrap(b, t, name, name_span);
        return error_expr(b, span);
    }
    if (t.data == .pointer and !t.data.pointer.many) {
        const e = t.data.pointer.elem;
        if (e.data == .struct_
                or e.data == .union_
                or e.data == .array
                or e.data == .vector
                or (e.data == .slice and name in .{ "len", "ptr" })
                or (e.data == .enum_ and e.data.enum_.flags)) {
            base = mk_at(b, e, base.span, .{ .deref = base }); // 经指针取字段、向量的分量、切片的长度：自动解引用
            t = e;
        }
    }
    if (flags_enum(t)) { // m.ctrl：读一位
        const et = t.data.enum_;
        const i = et.member_index(name);
        if (i == null) {
            var names = List(u8).init(b.al());
            defer names.deinit();
            for m, k in et.members.items, [0..) {
                if (k != 0) names.append_slice(", ");
                names.append_slice(m.name);
            }
            rep(b, "S012", name_span, $"{et.named.display} has no field \'{name}' (its flags: {names.items})");
            return error_expr(b, span);
        }
        return bit_read(b, base, b.tt().bool_t, #ctz(et.members.items[i].value as u128) as u32, true, span);
    }
    if (t.named() != null) named_ready(b.x.c.w, t); // 编译期求值在声明还没全解析完时就查函数体：用到的类型先解析完（字段才都在）
    switch (t.data) {
        .union_ => |ut| { // s.circle：读载荷，debug 档先查标签
            if (ut.variant_index(name)) |i| {
                member_use(b, name_span, t, name, false);
                const pt = ut.variants.items[i].payload;
                if (pt.data == .void_) {
                    rep(b, "S002", name_span, $"'.{name}' carries no value");
                    return error_expr(b, span);
                }
                return mk(b, pt, span, .{ .payload = .{ .base, .variant = i as u32, .checked = true } });
            }
            if (ut.named.methods.contains(name)) {
                method_as_field(b, &ut.named, name, name_span);
            } else {
                spelling.no_variant(b, name_span, t, name);
            }
            return error_expr(b, span);
        },
        .struct_ => |si| {
            if (si.field_index(name) != null) member_use(b, name_span, t, name, false);
            if (si.backing != null) { // f.level：取出那几位
                if (si.field_index(name)) |i| {
                    deprecated_use(b.x.c, si.fields.items[i].deprecated, name, b.at(name_span), info_unit(t));
                    return bit_read(b, base, si.fields.items[i].ty, si.bit_offset.items[i], false, span);
                }
            }
            if (si.field_index(name)) |i| {
                deprecated_use(b.x.c, si.fields.items[i].deprecated, name, b.at(name_span), info_unit(t));
                if (base.data == .struct_init and is_constant(base) and i < base.data.struct_init.len)
                    return base.data.struct_init[i]; // f.name：编译期就知道
                return mk(b, si.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
            }
            if (si.named.methods.contains(name) or si.named.generic_fns.contains(name)) {
                method_as_field(b, &si.named, name, name_span);
            } else if (name == "len" and elements_field(t) != null) { // args.len → args.list.len
                const in = elements_field(t).!;
                rep(
                    b, "S012", name_span,
                    $"{si.named.display} has no field 'len': its elements are in '.{in}', write '.{in}.len'"
                );
                fix(b, fmt.alloc_print(b.al(), $"write '.{in}.len'"), name_span, fmt.alloc_print(b.al(), $"{in}.len"));
            } else if (t.data is .struct_ st and st.shape == .tuple and name in .{ "len", "length", "size", "count" }) { // 元组有几个：类型里就有
                const kinds = st.fields.items.len != 0 and st.fields.items.all(|f| => f.ty.data == .meta);
                rep(
                    b, "S012", name_span,
                    $"{tname(b, t)} has no field '{name}': how many there are is known from its type, '#fields(#TypeOf({b.x.c.span_text(base.span)})).len'{if (kinds) "; a list of types is 'comptime list: []const type', given '&.{ A, B }'" else ""}"
                );
            } else if (numbered(t, name)) |own| { // s.split_once(" ").0：别处是元组，这里两半有名字
                rep(b, "S012", name_span, $"the fields of {tname(b, t)} have names: '.{own}'");
                fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), name_span, own);
            } else if (entry_pointer(b, t, name, name_span)) { // e.value_ptr.*
            } else if (name in .{ "found_existing", "value_ptr", "key_ptr" }) { // Zig 的 getOrPut 给的那一项
                rep(
                    b, "S012", name_span,
                    $"{tname(b, t)} has no field '{name}': 'm.get_or_put(a, k, v)' gives a pointer to the value itself, the one that was there or else the v just put in; there's nothing left to fill"
                );
            } else if (phrasebook.on_iterator(t, name)) |how| { // line.split(",").len
                rep(b, "S012", name_span, $"{si.named.display} has no field '{name}': {how}");
            } else {
                spelling.no_member(b, "S012", name_span, $"{tname(b, t)} has no field \'{name}'", t, name, false);
                index_guessed_member(b, name_span, t, name, .field);
            }
            return error_expr(b, span);
        },
        .gpu_buffer => |g| { // 缓冲没有字段（syntax.md 第 19.2 节）：长度 LLVM 23 的 SPIR-V 后端还取不到（不出 OpArrayLength），当参数传
            if (g.uniform) { // uniform 块就是一个值：camera.view 是 camera[0].view
                const first = mk(b, b.tt().usize_t(), span, .{ .int = 0 });
                return member_of(
                    b,
                    mk(b, g.elem, span, .{ .index = .{ .base = base, .index = first } }),
                    name,
                    span,
                    name_span
                );
            }
            if (name == "len") {
                rep(
                    b, "S012", name_span,
                    $"a GPU buffer's length isn't available yet (LLVM's SPIR-V backend doesn't emit OpArrayLength): pass the count as a parameter"
                );
            } else {
                rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'");
            }
            return error_expr(b, span);
        },
        .slice, .array => {
            if (name == "len") {
                index_builtin(b.x.c, b.at(name_span), "len: usize", .field, .{});
                if (t.data == .array and static_array_base(base))
                    return mk(b, b.tt().usize_t(), span, .{ .int = t.data.array.len as i512 });
                if (base.data == .str) return mk(b, b.tt().usize_t(), span, .{ .int = base.data.str.len as i512 });
                return mk(b, b.tt().usize_t(), span, .{ .len = base });
            }
            if (t.data == .slice and name == "ptr") { // s.ptr：[*]T（[*]const T）；[:0]T 的是 [*:0]T
                const sl = t.data.slice;
                if (b.x.c.w.opts.index != null)
                    index_builtin(
                        b.x.c,
                        b.at(name_span),
                        fmt.alloc_print(b.al(), $"ptr: [*]{tname(b, sl.elem)}"),
                        .field,
                        .{}
                    );
                return mk(b, b.tt().pointer(sl.elem, sl.is_const, true, sl.zero_end), span, .{ .cast = .{
                    .kind = .slice_ptr,
                    .value = base
                } });
            }
            if (name in .{ "items", "data", "elements" }) { // List 才有 .items；切片、数组自己就是那一串
                rep(
                    b, "S012", name_span,
                    $"{tname(b, t)} is the items itself, there's no '.{name}' to take: drop it, 'for x in xs', 'xs[i]', 'xs.len'"
                );
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"drop '.{name}'"),
                    b.at(.{ .begin = name_span.begin - 1, .end = name_span.end }), ""
                );
                return error_expr(b, span);
            }
            rep(
                b, "S012", name_span,
                $"{tname(b, t)} has no field '{name}' (slices have 'len' and 'ptr', arrays have 'len')"
            );
            return error_expr(b, span);
        },
        .vector => |v| {
            if (v.rows == 0) {
                if (name == "len" and static_array_base(base)) { // 几个分量：类型里写着的，编译期就知道
                    index_builtin(b.x.c, b.at(name_span), "len: usize", .field, .{});
                    return mk(b, b.tt().usize_t(), span, .{ .int = v.len as i512 });
                }
                if (swizzle(b, base, t, name, name_span, span)) |sw| return sw;
            }
        },
        else => {},
    }
    if (phrasebook.on_iterator(t, name)) |how| {
        rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}': {how}");
    } else if (t.is_untyped() and duration(name) != null) { // 5.ms
        const new = fmt.alloc_print(b.al(), $".{duration(name).!}({b.x.c.span_text(base.span)})");
        rep(b, "S012", name_span, $"a length of time is made with '{new}' (a 'time.Duration')");
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), span, new);
    } else if (!through_pointer(b, t, name, name_span, false))
        spelling.no_member(b, "S012", name_span, $"{tname(b, t)} has no field '{name}'", t, name, false);
    index_guessed_member(b, name_span, t, name, .field);
    return error_expr(b, span);
}

// .0、.1 写在字段有名字的结构体上：是第几个字段
fn numbered(t: *Type, name: []const u8) ?[]const u8 {
    if (t.data != .struct_ or name.len != 1 or !ascii.is_digit(name[0])) return null;
    const fields = t.data.struct_.fields.items;
    const k = (name[0] - '0') as usize;
    return if (k < fields.len and fields.len <= 3) fields[k].name else null;
}

// Zig 的 entry.value_ptr.*、entry.key_ptr.*（映射的一项）：这里一项里就是键和值自己。是的话报了、给 true
fn entry_pointer(b: *Body, t: *Type, name: []const u8, name_span: ast.Span) bool {
    if (name not in .{ "value_ptr", "key_ptr" }) return false;
    const own = name[0 .. name.len - "_ptr".len];
    if (t.data.struct_.field_index(own) == null) return false;
    rep(b, "S012", name_span, $"{tname(b, t)} has no field '{name}': the item holds the {own} itself, 'e.{own}'");
    const at = b.at(name_span);
    const text = b.x.c.w.prog.units.items[at.unit].text[at.end..];
    const rest = (text.strip_prefix(".*") ?? return true).trim_start();
    const writes = rest.len > 1
        and (rest[0] == '=' and rest[1] != '=' or rest[1] == '=' and rest[0] not in .{ '=', '!', '<', '>' });
    if (!writes) // 要写进去的（value_ptr.* = 1）改了也写不到表里
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '{own}'"), .{ .unit = at.unit, .begin = at.begin, .end = at.end + 2 }, own
        );
    return true;
}

// builtin.os 这些：编译这个程序的目标和设置
fn builtin_member(b: *Body, name: []const u8, span: ast.Span, name_span: ast.Span) *hir.Expr {
    const tt = b.tt();
    const opts = b.x.c.w.opts;
    if (name == "arch") return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = opts.target.arch_name() });
    if (name == "libc")
        return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = if (opts.nocrt) "none" else opts.target.libc_name() });
    if (name == "endian")
        return mk(b, tt.slice(tt.u8_t(), true), span, .{ .str = if (opts.target.big_endian()) "big" else "little" });
    if (name == "os")
        return mk(b, tt.os_t(), span, .{ .int = switch (opts.target.os) {
            .windows => 0,
            .linux => 1,
            .macos => 2,
            .android => 3,
            .wasi => 4,
            .vulkan => 5,
            .amdhsa => 6,
            .webgpu => 7,
            .none => 8
        } });
    if (name == "mode") return mk(b, tt.mode_t(), span, .{ .int = if (opts.release) 1 else 0 });
    if (name == "is_test") return mk(b, tt.bool_t, span, .{ .bool_ = opts.tests });
    if (name == "sanitize") return mk(b, tt.sanitize_t(), span, .{ .int = opts.sanitize });
    if (name == "profile") return mk(b, tt.bool_t, span, .{ .bool_ = opts.profile });
    if (name == "hot") return mk(b, tt.bool_t, span, .{ .bool_ = opts.hot });
    if (name == "counters") return mk(b, tt.bool_t, span, .{ .bool_ = opts.counters });
    if (name == "Src") return type_value(b, tt.src_t(), span);
    if (name == "Os") return type_value(b, tt.os_t(), span);
    if (name == "Mode") return type_value(b, tt.mode_t(), span);
    if (name == "Sanitize") return type_value(b, tt.sanitize_t(), span);
    rep(
        b, "S012", name_span,
        $"builtin has no '{name}' (it has {builtin_names(b.al(), false)} and the types {builtin_names(b.al(), true)})"
    );
    return error_expr(b, span);
}

// 类型当值（只在编译期有：f.type == i32、交给 type 参数）
pub fn type_value(b: *Body, t: ?*Type, span: ast.Span) *hir.Expr {
    const ty = t ?? return error_expr(b, span);
    if (is_err(ty)) return error_expr(b, span);
    return mk(b, b.tt().meta_t, span, .{ .type_value = ty });
}

pub fn enum_member(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const et = t.data.enum_;
    const i = et.member_index(name);
    if (i == null) {
        spelling.no_variant(b, span, t, name);
        return error_expr(b, span);
    }
    deprecated_use(b.x.c, et.members.items[i].deprecated, name, b.at(span), info_unit(t));
    if (name_span_at_end(b, span, name)) |at| member_use(b, at, t, name, false);
    return mk(b, t, span, .{ .int = et.members.items[i].value as i512 });
}

// Shape.none、.none：联合里没有载荷的变体
pub fn union_void(b: *Body, t: *Type, name: []const u8, span: ast.Span) *hir.Expr {
    const ut = t.data.union_;
    const i = ut.variant_index(name);
    if (i == null) {
        spelling.no_variant(b, span, t, name);
        return error_expr(b, span);
    }
    if (name_span_at_end(b, span, name)) |at| {
        member_use(b, at, t, name, false);
        deprecated_use(b.x.c, ut.variants.items[i].deprecated, name, b.at(at), info_unit(t));
    }
    const pt = ut.variants.items[i].payload;
    if (pt.data != .void_) {
        rep(b, "S002", span, $"'.{name}' carries {tname(b, pt)}: write '{ut.named.display}{{ .{name} = … }}'");
        return error_expr(b, span);
    }
    return mk(b, t, span, .{ .union_init = .{ .variant = i as u32, .payload = null } });
}

// row[k]，k 是编译期就知道的（一个个走 #fields、类型列表时的下标）：元组的第 k 个。每个的类型不一样，所以要跑起来才知道的不行；
// 直接写数的照旧写 .0（2026-12-30 自己定的）：是 null，由别处说
fn tuple_at(b: *Body, base: *hir.Expr, n: *ast.Node, ix: ast.IndexExpr) ?*hir.Expr {
    if (ix.more.len != 0 or ix.index.data == .int_lit) return null;
    const k = ct_value(b, check(b, ix.index, b.tt().usize_t()));
    if (is_err(k.ty)) return error_expr(b, n.span);
    if (!k.ty.is_int() and !k.ty.is_untyped()) return null;
    const all = base.ty.data.struct_.fields.items;
    const i = const_int(k) ?? {
        rep(
            b, "S019", ix.index.span,
            $"the elements of a tuple can each have their own type, so which one has to be known while compiling: '.0', or the counter of a loop over it"
        );
        return error_expr(b, n.span);
    };
    if (i < 0 or i >= all.len as i512) {
        rep(b, "S007", ix.index.span, $"{tname(b, base.ty)} has {all.len} elements, there is no number {i}");
        return error_expr(b, n.span);
    }
    return mk(b, all[i as usize].ty, n.span, .{ .field = .{ .base, .index = i as u32 } });
}

pub fn index(b: *Body, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    var base = check(b, ix.base, null);
    if (is_err(base.ty)) {
        if (b.x.c.w.opts.index != null) { // LSP：下标里的名字照样试查（out[i] 的 out 推不出类型时 i 也要着色）
            shadow_expr(b, ix.index);
            for m in ix.more { shadow_expr(b, m); }
        } else { // 不连带报“没用过”
            skip_expr(b, ix.index);
            for m in ix.more { skip_expr(b, m); }
        }
        return base;
    }
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.data == .vector or e.named() != null)
            base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.data == .vector) return vector_index(b, base, n, ix); // v[i]、m[r, c]
    if (t.data == .struct_ and t.data.struct_.positional()) if (tuple_at(b, base, n, ix)) |e| return e;
    if (t.named() != null) return op_index(b, t, base, n, ix); // operator[]
    if (ix.more.len != 0) {
        rep(b, "S002", ix.more[0].span, $"only types with 'operator[]' take several indices");
        return error_expr(b, n.span);
    }
    // xs[-1]（Python）：从后面数写 ^
    if (ix.index.data == .unary and ix.index.data.unary.op == .minus and ix.index.data.unary.operand.data == .int_lit) {
        const back = ix.index.data.unary.operand.data.int_lit;
        rep(
            b, "S002", ix.index.span,
            $"an index counts from the front; from the back it's written with '^' ('xs[^1]' is the last one)"
        );
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"write '^{back}'"), b.at(ix.index.span), fmt.alloc_print(b.al(), $"^{back}")
        );
        return error_expr(b, n.span);
    }
    const pre = new_block(b, n.span);
    const i = index_bound(b, ix.index, &base, pre);
    var checked = true;
    const elem_t: ?*Type = switch (t.data) {
        .array => |a| a.elem,
        .slice => |sl| sl.elem,
        .pointer => |pt| if (pt.many) pt.elem else null,
        .gpu_buffer => |g| g.elem,
        else => null,
    };
    if (t.data == .pointer or t.data == .gpu_buffer) checked = false; // GPU 上不做运行时检查（syntax.md 第 19.2 节）
    const elem = elem_t;
    if (elem == null) {
        if (t.data is .pointer one) {
            const text = n_text(b, ix.base.span);
            const how = fmt.alloc_print(b.al(), $"({text} as [*]{tname(b, one.elem)})");
            rep(
                b, "S002", n.span,
                $"{tname(b, t)} points at one value; when it's the first of several (a C array), say so: '{how}[i]', or take 'c.slice({text}, count)' (import std.core.c)"
            );
            b.x.c.guess("it points at several", b.at(ix.base.span), how);
            return error_expr(b, n.span);
        }
        rep(b, "S002", n.span, $"can't index {tname(b, t)} (only arrays, slices and [*]T)");
        return error_expr(b, n.span);
    }
    if (is_err(i.ty)) return error_expr(b, n.span);
    if (t.data == .array) { // 常量下标越界：编译期就报
        if (const_int(i)) |v| {
            if (v >= t.data.array.len as i512) {
                rep(b, "S007", ix.index.span, $"index {v} is out of bounds for {tname(b, t)}");
                return error_expr(b, n.span);
            }
        }
    }
    return with_pre(b, pre, mk(b, elem, n.span, .{ .index = .{ .base, .index = i, .checked } }), n.span);
}

// xs[lo..hi]：数组（要是位置）、切片、[*]T（要写 hi）
// xs[0..4]、xs[i..][0..4]、xs[0..#size_of(T)]：长度编译期就知道的切片有多长；不知道是 null
pub fn fixed_slice(b: *Body, e: *hir.Expr) ?u64 {
    if (e.ty.data != .slice) return null;
    if (e.data is .str text) return text.len; // "BM".*
    if (e.data is .stmt_expr x) return if (x.value) |v| fixed_slice(b, v) else null; // f()[0..4]：先把 f() 放进临时变量
    if (e.data != .slice) return null;
    var last = e.data.slice.hi ?? return null;
    const lo = settled(b, e.data.slice.lo) ?? {
        // xs[p .. p + 20]：从哪开始运行时才知道，多长写着
        var first = e.data.slice.lo;
        if (first.data is .cast x) if (last.data is .cast y) if (x.kind == .int_resize and y.kind == x.kind) { // p 是 u16：两头一样放宽
            first = x.value;
            last = y.value;
        };
        const sum = if (last.data is .binary x) x else return null;
        if (sum.op != .add or !same_place(sum.lhs, first)) return null;
        const n = settled(b, sum.rhs) ?? return null;
        return if (n < 0) null else n as u64;
    };
    const hi = settled(b, last) ?? return null;
    return if (hi < lo) null else (hi - lo) as u64;
}

// 编译期就定下来的整数：写死的，还有 #size_of(T) 和拿它算出来的（它到生成时才填，这里照布局先算）
fn settled(b: *Body, e: *hir.Expr) ?i512 {
    if (hir.const_int(e)) |v| return v;
    if (!e.ty.is_int() or !ct_leaves(b, e)) return null;
    return hir.const_int(ct_eval(b, e, e.span, true) ?? return null);
}

// 两个式子是同一个变量、它的同一个字段（读两次是一样的）
fn same_place(x: *const hir.Expr, y: *const hir.Expr) bool {
    switch (x.data) {
        .local => |l| { if (y.data is .local m) return l == m; },
        .field => |f| { if (y.data is .field g) return f.index == g.index and same_place(f.base, g.base); },
        .deref => |p| { if (y.data is .deref q) return same_place(p, q); },
        .cast => |c| {
            if (y.data is .cast d) return c.kind == d.kind and x.ty == y.ty and same_place(c.value, d.value);
        },
        else => {},
    }
    return false;
}

// xs[0..4].*：拷出来当数组（2026-12-26 自己定的，同 Zig）；切的时候照常查界
pub fn array_from(b: *Body, s: *hir.Expr, len: u64, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const st = s.ty.data.slice;
    const first = mk(b, tt.pointer(st.elem, st.is_const, true, false), at, .{ .cast = .{
        .kind = .slice_ptr,
        .value = s
    } });
    const arr = tt.array(st.elem, len);
    const whole = mk(b, tt.pointer(arr, st.is_const, false, false), at, .{ .cast = .{
        .kind = .ptr_cast,
        .value = first
    } });
    return mk(b, arr, at, .{ .deref = whole });
}

pub fn slice_expr(b: *Body, n: *ast.Node, se: ast.SliceExpr) *hir.Expr {
    var base = check(b, se.base, null);
    if (is_err(base.ty)) {
        if (b.x.c.w.opts.index != null) { // LSP：两头里的名字照样试查（同下标）
            shadow_expr(b, se.lo);
            if (se.hi) |h| shadow_expr(b, h);
        } else { // 不连带报“没用过”
            skip_expr(b, se.lo);
            if (se.hi) |h| skip_expr(b, h);
        }
        return base;
    }
    if (base.ty.data == .pointer and !base.ty.data.pointer.many) {
        const e = base.ty.data.pointer.elem;
        if (e.data == .array or e.named() != null) base = mk_at(b, e, base.span, .{ .deref = base });
    }
    const t = base.ty;
    if (t.named() != null) return op_slice(b, t, base, n, se); // operator[..]
    if (t.data == .array and base.data == .local and base.data.local.comptime_init) {
        // const all = comptime …; return all[0..n]：切的是一份常量（同 &all），带得出函数
        if (b.const_inits.get(base.data.local)) |v| {
            base.data.local.used = true;
            base = mk_at(b, t, base.span, .{ .deref = static_addr(b, v, se.base.span) });
        }
    }
    const pre = new_block(b, n.span);
    const lo = index_bound(b, se.lo, &base, pre);
    const hi = if (se.hi) |h| index_bound(b, h, &base, pre) else null;
    const tt = b.tt();
    var result: *Type = undefined;
    switch (t.data) {
        .array => |a| {
            if (!is_place(base)) {
                if (b.func == null or !computed(se.base)) {
                    rep(b, "S016", se.base.span, $"can't slice an array value; store it in a variable first");
                    return error_expr(b, n.span);
                }
                const tmp = hidden_local(b, "__whole", t, se.base.span); // f()[0..]：同 &f()，放进临时值、只读
                pre.stmts.push(b.al(), var_stmt(b, se.base.span, tmp, base));
                base = local_ref(b, tmp, se.base.span);
            }
            if (hir.is_volatile(base)) return volatile_slice(b, n);
            result = tt.slice(a.elem, !is_mutable(base));
        },
        .slice => result = t,
        .pointer => |pt| {
            if (!pt.many) {
                rep(
                    b, "S002", n.span,
                    $"{tname(b, t)} points at one value; when it's the first of several (a C array), write 'c.slice({n_text(b, se.base.span)}, count)' (import std.core.c)"
                );
                return error_expr(b, n.span);
            }
            if (hi == null) {
                rep(b, "S002", n.span, $"slicing a [*]T needs the end: 'p[lo..hi]' (its length isn't known)");
                return error_expr(b, n.span);
            }
            if (pt.is_volatile) return volatile_slice(b, n);
            result = tt.slice(pt.elem, pt.is_const);
        },
        else => {
            rep(b, "S002", n.span, $"can't slice {tname(b, t)} (only arrays, slices and [*]T)");
            return error_expr(b, n.span);
        },
    }
    if (is_err(lo.ty) or (hi != null and is_err(hi.ty))) return error_expr(b, n.span);
    if (hi) |h| if (const_int(lo)) |x| if (const_int(h)) |y| if (x > y) { // 两头都是常量：跑起来一定停的现在就报
        rep(b, "S007", n.span, $"this slice ends at {y}, before it starts at {x}");
        return error_expr(b, n.span);
    };
    return with_pre(b, pre, mk(b, result, n.span, .{ .slice = .{ .base, .lo, .hi } }), n.span);
}

// 切片不带 volatile（syntax.md 第 19.3 节）：切出来就丢了，不让切
fn volatile_slice(b: *Body, n: *ast.Node) *hir.Expr {
    rep(b, "S002", n.span, $"can't slice volatile memory (a slice isn't volatile); index the '[*]volatile T' instead");
    return error_expr(b, n.span);
}

// 下标：usize（有符号的要写 as）
pub fn usize_index(b: *Body, n: *ast.Node) *hir.Expr {
    const e = check(b, n, b.tt().usize_t());
    if (e.ty.is_int() and e.ty.data.int.is_signed) {
        rep(b, "S008", n.span, $"an index is unsigned (usize); convert {tname(b, e.ty)} with 'as'");
        // 一个名字、字段直接接上（负的在 debug 档停下）；式子要套括号、多半想的是别的写法，只猜
        const text = b.x.c.span_text(b.at(n.span));
        if (n.data == .ident or n.data == .field)
            fix(b, "convert it with 'as usize'", .{ .begin = n.span.end, .end = n.span.end }, " as usize")
        else if (n.data == .binary)
            b.x.c.guess("convert it with 'as usize'", b.at(n.span), fmt.alloc_print(b.al(), $"({text}) as usize"));
        return error_expr(b, n.span);
    }
    if (e.ty.data == .enum_ and !e.ty.data.enum_.flags) { // exits[Dir.north]：拿枚举当下标
        const text = b.x.c.span_text(b.at(n.span));
        rep(
            b, "S002", n.span,
            $"an index is a number: a member's is '{text} as usize'; an array with a place for each member, 'EnumArray({tname(b, e.ty)}, T)' (std.core.collections), takes them as they are"
        );
        fix(b, "write 'as usize'", .{ .begin = n.span.end, .end = n.span.end }, " as usize");
        return error_expr(b, n.span);
    }
    return coerce(b, e, b.tt().usize_t());
}

// 下标、切片的一头；^n 从末尾数：长度 - n（切片有副作用的先存进 pre 里的隐藏变量，只算一次）
fn index_bound(b: *Body, n: *ast.Node, base: **hir.Expr, pre: *hir.Block) *hir.Expr {
    if (n.data is .unary u) if (u.op == .minus and u.operand.data is .int_lit k) { // s[1..-1]：Python 里从末尾数的
        rep(b, "S007", n.span, $"an index can't be negative: counting from the end is '^{k}'");
        fix(b, fmt.alloc_print(b.al(), $"write '^{k}'"), n.span, fmt.alloc_print(b.al(), $"^{k}"));
        return error_expr(b, n.span);
    };
    if (n.data != .unary or n.data.unary.op != .caret) return usize_index(b, n);
    const k = usize_index(b, n.data.unary.operand);
    const t = base.*.ty;
    if (is_err(t) or is_err(k.ty)) return error_expr(b, n.span);
    const tt = b.tt();
    var len: *hir.Expr = undefined;
    switch (t.data) {
        .array => |a| len = mk(b, tt.usize_t(), n.span, .{ .int = a.len as i512 }),
        .slice => {
            if (!pure(base.*)) { // 有副作用的（调用）先存起来只算一次；名字、字段直接再读一遍长度（结果照旧是能赋值、能取地址的位置）
                const h = hidden_local(b, "__base", t, n.span);
                pre.stmts.push(b.al(), var_stmt(b, n.span, h, base.*));
                base.* = local_ref(b, h, n.span);
            }
            len = mk(b, tt.usize_t(), n.span, .{ .len = base.* });
        },
        else => {
            rep(
                b, "S002", n.span,
                $"'^n' counts from the end, so it needs a length: it works on arrays and slices, not {tname(b, t)}"
            );
            return error_expr(b, n.span);
        },
    }
    if (const_int(len)) |lv| { // 都是常量：编译期就算（数组的越界编译期报）
        if (const_int(k)) |kv| {
            if (kv > lv) {
                rep(b, "S007", n.span, $"'^{kv}' is before the start of {tname(b, t)}");
                return error_expr(b, n.span);
            }
            return mk(b, tt.usize_t(), n.span, .{ .int = lv - kv });
        }
    }
    return mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .sub, .lhs = len, .rhs = k, .from_end = true } });
}

// pre 里有语句时套成语句表达式
pub fn with_pre(b: *Body, pre: *hir.Block, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (pre.stmts.items.len == 0) return e;
    return stmt_expr(b, e.ty, span, pre, e);
}
