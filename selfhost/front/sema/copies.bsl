//*
改到的是不是一份拷贝：for 的项、捕获、解构拿出来的、const best = xs.last().!; 这样存下来的。照着“声明成 var”“取它的地址”
改，编得过，改到的却是拷贝，原来那个纹丝不动——所以说出它是从哪拷来的、怎么指着原来那一个（赋值、调会改 self 的方法、
传给要 *T 的参数，三处一样说）。
*//

import std.core.fmt;
import basalt.syntax.ast;
import .hir;
import .statements.{is_mutable, is_place, root_of};

// at 处的名字是不是 for 的项（for x, i in …）：往前只隔着别的项的名字、逗号、*，就是这一行开头的 for
pub fn loop_item(c: *const Checker, at: Span) bool {
    if (at.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[at.unit].text;
    var i = #min(at.begin as usize, text.len);
    while (i > 0) {
        const ch = text[i - 1];
        const word = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
        if (!(word or ch == ' ' or ch == ',' or ch == '*')) break;
        i -= 1;
    }
    const before = text[i..at.begin].trim();
    return before == "for" or before.starts_with("for ");
}

/// l 是 |x|、|a, x| 捕获的（|*x| 不算）
pub fn captured(b: *const Body, l: *const hir.Local) bool {
    const line = ahead(b, l);
    return line.ends_with("|") or line.ends_with(",") and line.count("|") % 2 == 1;
}

/// |*x| 捕获的是一个调用刚给的值：那是临时的，指针只读——要改、要放的自己拿着。不是的是空的
pub fn held_still(b: *const Body, e: *const hir.Expr) []const u8 {
    const l = if (e.data is .local l) l else return "";
    if (l.is_param or !ahead(b, l).ends_with("|*")) return "";
    return fmt.alloc_print(
        b.al(),
        $": what a call gave is captured to be read; to change or release it take it, '|{l.name}|', then 'var own = {l.name};'"
    );
}

// 归这里放的（S106 看着的）
fn is_ours(b: *const Body, l: *const hir.Local) bool { return b.owned.items.any(|x| => x == l); }

// 声明 l 的那一行，它前面的
fn ahead(b: *const Body, l: *const hir.Local) []const u8 {
    const units = b.x.c.w.prog.units.items;
    if (l.hidden or l.span.unit >= units.len) return "";
    const text = units[l.span.unit].text[0..l.span.begin];
    return text[(if (text.last_index_of("\n")) |k| k + 1 else 0)..].trim_end();
}

/// l 是捕获、解构拿出来的一份拷贝：怎么换成指着原来那个（the capture took out: …）；不是的是 null
fn taken_out(b: *Body, l: *const hir.Local) ?[]const u8 {
    const c = b.x.c;
    if (l.is_mut or l.is_param or l.hidden or l.span.unit >= c.w.prog.units.items.len) return null;
    const line = ahead(b, l);
    if (captured(b, l)) {
        if (is_ours(b, l)) return fmt.alloc_print( // while (jobs.pop_front()) |x|：拿到的就是这里的，没有“原来那个”
            b.al(), $"the capture took out, and it's yours now: 'var own = {l.name};', then change that one"
        );
        return fmt.alloc_print(
            b.al(),
            $"the capture took out: capture a pointer, '|*{l.name}|' (from a call: the one that gives a pointer, 'm.get_ptr(k)' for 'm.get(k)', 'xs.last_ptr()' for 'xs.last()')"
        );
    }
    if (line.ends_with("=") and line.last_index_of(".{") != null) // for .{ .value = s } in m：拆出来的
        return fmt.alloc_print(
            b.al(), $"the pattern took out: take a pointer, '{line[line.last_index_of(".").!..]} *{l.name}'"
        );
    return null;
}

/// 改的是捕获、解构拿出来的拷贝：报（so 是前半句）、带上“名字前面加 *”的猜的改法。不是的是 false
pub fn copied_out(b: *Body, l: *const hir.Local, at: ast.Span, so: []const u8) bool {
    const how = taken_out(b, l) ?? return false;
    rep(b, "S009", at, $"{so} '{l.name}' is a copy {how}");
    if (is_ours(b, l)) return true;
    b.x.c.guess(
        fmt.alloc_print(b.al(), $"write '*{l.name}'"),
        .{ .unit = l.span.unit, .begin = l.span.begin, .end = l.span.begin }, "*"
    );
    return true;
}

/// const 的局部变量 l 存的是别处一个东西的拷贝时，声明该怎么写才指着原来那一个（const best = xs.last_ptr().!;）；不是的、
/// 说不准的是 null
pub fn pointing(b: *Body, l: *const hir.Local) ?[]const u8 {
    if (l.is_mut or l.is_param or l.hidden) return null;
    const from = l.init ?? return null;
    if (from.ty.data == .pointer or from.ty.data == .slice) return null;
    const own = source(b, from) ?? return null;
    return if (own.len <= 72 and own.index_of("\n") == null) fmt.alloc_print(b.al(), $"const {l.name} = {own};")
        else null;
}

// 指着拷来的那一个怎么写。有地方放的取它的地址；调用给的看那个类型有没有同名的 _ptr（last 对 last_ptr、get 对 get_ptr）
fn source(b: *Body, e: *hir.Expr) ?[]const u8 {
    const c = b.x.c;
    const a = b.al();
    const text = c.span_text(e.span);
    if (is_place(e)) return if (is_mutable(e)) fmt.alloc_print(a, $"&{text}") else null;
    const from = whole(e) ?? return null; // 取出来以前的那个 ?T
    const shown = c.span_text(from.span);
    if (!text.starts_with(shown)) return null;
    const tail = text[shown.len..]; // .!、 ?? return
    const rest = if (tail.starts_with(".!")) tail
        else if (tail.trim_start().starts_with("??")) " ?? …"
        else return null;
    if (is_place(from)) { // self.opt ?? return：&(…) 指着里面那个
        const away = tail.contains("return") or tail.contains("break") or tail.contains("continue");
        return if (is_mutable(from) and rest != ".!" and away) fmt.alloc_print(a, $"&({shown}{rest})") else null;
    }
    const call = if (from.data is .call x) x else return null;
    if (call.args.len == 0) return null;
    const name = call.callee.decl.name;
    const at = shown.last_index_of(fmt.alloc_print(a, $".{name}(")) ?? return null;
    const given = if (call.args[0].ty.data is .pointer p and !p.many) p.elem else call.args[0].ty;
    if (given.named() != null) {
        const own = fmt.alloc_print(a, $"{name}_ptr");
        if (method_of(c.w, given, own) == null) return null;
        return fmt.alloc_print(a, $"{shown[0..at]}.{own}{shown[at + name.len + 1 ..]}{rest}");
    }
    if (given.data != .slice or rest != ".!" or from_const(call.args[0])) return null;
    return switch (name) { // 切片的：xs.last().! 是 &xs[^1]
        "last" => fmt.alloc_print(a, $"&{shown[0..at]}[^1]"),
        "first" => fmt.alloc_print(a, $"&{shown[0..at]}[0]"),
        else => null
    };
}

// x.!、x ?? y 里的 x（?? 先把它存进一个隐藏的变量）；别的是 null
fn whole(e: *hir.Expr) ?*hir.Expr {
    switch (e.data) {
        .opt_value => |o| return o.opt,
        .stmt_expr => |x| {
            if (x.body.stmts.items.len == 0) return null;
            return if (x.body.stmts.items[0].data is .var_ v) v.init else null;
        },
        else => return null,
    }
}

// []T 当 []const T 传进去的，原来是能写的
fn from_const(e: *const hir.Expr) bool {
    return switch (e.data) {
        .const_slice => |x| x.ty.data is .slice s and s.is_const,
        .cast => |x| from_const(x.value),
        else => e.ty.data is .slice s and s.is_const
    };
}

/// 要 *T、给了一个值（addressed：给了它的地址），而它（或者装着它的那个变量）是一份改不动的拷贝：怎么说；给的是别的
/// （var、算出来的）是 null
pub fn passed(b: *Body, e: *hir.Expr, addressed: bool) ?[]const u8 {
    const root = root_of(e);
    const l = if (root.data is .local x) x else return null;
    if (l.is_mut or l.hidden) return null;
    const a = b.al();
    const then = if (root == e) fmt.alloc_print(a, $"and pass '{l.name}' itself")
        else fmt.alloc_print(a, $"and pass '&{b.x.c.span_text(e.span)}'");
    if (l.is_param) return fmt.alloc_print(
        a, $"'{l.name}' is a parameter, a copy of the caller's: take '{l.name}: *{tname(b, l.ty)}' {then}"
    );
    if (loop_item(b.x.c, l.span))
        return fmt.alloc_print(
            a, $"'{l.name}' is the loop's item, a copy: loop over pointers, 'for *{l.name} in …', {then}"
        );
    if (taken_out(b, l)) |how| return fmt.alloc_print(a, $"'{l.name}' is a copy {how}, {then}");
    if (pointing(b, l)) |own| return fmt.alloc_print(
        a, $"'{l.name}' is a copy: to change the one it came from point at it, '{own}', {then}"
    );
    if (addressed or const_keyword(b.x.c, l.span, l.name) == null) return null;
    return fmt.alloc_print(a, $"declare '{l.name}' with 'var' and pass its address, '&{b.x.c.span_text(e.span)}'");
}
