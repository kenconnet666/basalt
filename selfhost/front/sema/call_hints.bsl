//*
调用没对上时怎么说：少了哪个、多了哪个、放错了位置，照着实参的样子猜想写的是什么，能给改法的给改法。
*//

import std.core.mem;
import std.core.fmt;
import basalt.syntax.ast;
import .hir;
import .query_chain;
import .types;
import .spelling;
import .code_index;

// “3 arguments”、“3 to 4 arguments”（后面的有默认值）。first：前面不用写的（self）有几个
pub fn how_many(b: *Body, ps: []const ast.Param, first: usize) []const u8 {
    const most = ps.len - first;
    var least = most;
    while (least > 0 and ps[first + least - 1].value != null) least -= 1;
    const plural = if (most == 1) "" else "s";
    return if (least == most) fmt.alloc_print(b.al(), $"{most} argument{plural}")
        else fmt.alloc_print(b.al(), $"{least} to {most} argument{plural}");
}

// 参数类型写出来的名字的最后一段（Io、mem.Allocator 的 Allocator）
fn param_kind(p: *const ast.Param) []const u8 {
    const t = p.ty ?? return "";
    return switch (t.data) { .ident => |n| n, .field => |f| f.name, else => "" };
}

// 这个实参写的是不是分配器：就是看得见的那个、testing.allocator() 这样要一个的，或者类型是它的局部变量
pub fn gives_allocator(b: *Body, x: *ast.Node, seen: ?[]const u8) bool {
    const text = n_text(b, x.span);
    if (text == (seen ?? "") or text.ends_with("allocator()") or text.ends_with("gpa()")) return true;
    const t = path_type(b, x) ?? return false;
    return is_err(t) or tname(b, t).ends_with("Allocator"); // 类型报过错的（mem 没 import）不猜它不是
}

// 这个实参写的是不是怎么等（io.blocking()、io.current()、sim.io()、self.io、一个类型是 Io 的变量）
fn gives_io(b: *Body, x: *ast.Node) bool {
    const text = n_text(b, x.span);
    for end in ([_][]const u8{ "blocking()", "current()", ".io", ".io()" }) { if (text.ends_with(end)) return true; }
    const t = path_type(b, x) ?? return false;
    return tname(b, t).ends_with("Io");
}

// 名字里带着这个字段名的方法：stream → respond_stream、count → count_all。没有、不止一个是空的
pub fn method_around(b: *Body, f: *const ast.FieldExpr) []const u8 {
    const t = path_type(b, f.base) ?? return "";
    const nd = t.named() ?? return "";
    const tail = fmt.alloc_print(b.al(), $"_{f.name}");
    const head = fmt.alloc_print(b.al(), $"{f.name}_");
    var found: []const u8 = "";
    for m in nd.methods {
        const name = m.key;
        if (!name.ends_with(tail) and !name.starts_with(head)) continue;
        if (found.len != 0) return "";
        found = name;
    }
    return found;
}

/// 最前面的“怎么等”（Io）、“内存从哪来”（分配器）没写，补上以后个数就对的：补什么、补在第几个实参前面
pub const Lead = struct {
    text: []const u8, // io.blocking()、a，两个都少的是 io.blocking(), a
    at: usize,
    why: []const u8,
    plain: bool, // 占着那个位置的实参一看就是别的东西（字面量、分配器、知道类型的变量）：个数碰巧对得上时也是少了
};

/// ps 是 self 之后的参数
pub fn lead_missing(b: *Body, n: *ast.Node, ps: []const ast.Param, args: []*ast.Node) ?Lead {
    if (ps.len == 0) return null;
    const wants_io = param_kind(&ps[0]) == "Io";
    const second: usize = if (wants_io) 1 else 0;
    const wants_alloc = ps.len > second and param_kind(&ps[second]) == "Allocator";
    if (!wants_io and !wants_alloc) return null;
    const name = if (mem_allocator(b.x.c.w)) |t| allocator_for(b, n, t) else null;
    const no_io = wants_io and (args.len == 0 or !gives_io(b, args[0]));
    const at: usize = if (wants_io and !no_io) 1 else 0;
    const no_alloc = wants_alloc and (args.len <= at or !gives_allocator(b, args[at], name));
    if (!no_io and !no_alloc) return null;
    if (no_alloc and name == null) return null; // 手边没有分配器：补不出来
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    const got = args.len + no_io as usize + no_alloc as usize;
    if (got < needed or got > ps.len) return null;
    const io_name = if (no_io) visible_io(b) else "";
    const text = if (no_io and no_alloc) fmt.alloc_print(b.al(), $"{io_name}, {name.!}")
        else if (no_io) io_name
        else name.!;
    const what = if (no_io and no_alloc)
        fmt.alloc_print(b.al(), $"'{ps[0].name}' says how it waits and '{ps[1].name}' is where its memory comes from")
        else if (no_io) fmt.alloc_print(b.al(), $"'{ps[0].name}' says how it waits")
        else fmt.alloc_print(b.al(), $"'{ps[second].name}' is where its memory comes from");
    return .{
        .text, .at, .plain = args.len > at and plainly_other(b, args[at], name),
        .why = fmt.alloc_print(b.al(), $"{what}: pass '{text}' {if (at == 0) "first" else "after it"}")
    };
}

// 看得见的 Io（变量、self 的字段）；没有的是 io.blocking()
fn visible_io(b: *Body) []const u8 {
    var p: ?*Body = b;
    while (p) |o| {
        for l in o.names.items { if (!l.local.hidden and tname(b, l.local.ty).ends_with(".Io")) return l.local.name; }
        p = o.parent;
    }
    return "io.blocking()";
}

// 占着 Io、分配器的位置的这个实参一看就是别的东西
fn plainly_other(b: *Body, x: *ast.Node, alloc: ?[]const u8) bool {
    if (gives_allocator(b, x, alloc)) return true; // 该写 Io 的地方写了分配器
    switch (x.data) {
        .int_lit, .float_lit, .char_lit, .string_lit, .istring, .anon_init, .typed_init, .lambda => return true,
        else => {},
    }
    const t = path_type(b, x) ?? return false;
    return t.is_numeric() or t.data in .{ .slice, .bool_, .array, .enum_ };
}

// 别的模块里的函数用错了（个数不对）：它在哪、说明的头一句。没写说明的不挂
pub fn doc_note(b: *Body, d: *const ast.FnDecl, unit: u32) void {
    if (unit != b.x.c.unit) spelling.declared_note(b, d, unit);
}

// 这个实参写的是不是一个类型：Note、[]const u8、struct { … }、List(u8)
pub fn names_type(b: *Body, n: *ast.Node) bool {
    return switch (n.data) {
        .container_type, .slice_type, .ptr_type, .array_type, .optional_type, .error_union_type => true,
        .ident, .field, .call => as_type_name(b.ctx(), n) != null,
        else => false,
    };
}

// Size(1, 2)、math.Vec3(1, 2, 3)（别的语言里的构造）：个数和字段对得上的说出配上字段名的样子，带改法。shown 是这个类型怎么写的
pub fn type_called(b: *Body, n: *ast.Node, c: ast.Call, shown: []const u8) void {
    const t = as_type_name(b.ctx(), c.callee);
    const inner = if (t) |x| (if (x.data == .vector) in_order(b, c.args) else by_field_name(b, x, c.args)) else null;
    if (t != null and t.data == .enum_ and c.args.len == 1) { // Color(1)：数变成枚举写 as
        const new = fmt.alloc_print(b.al(), $"{n_text(b, c.args[0].span)} as {shown}");
        rep(b, "S011", c.callee.span, $"'{shown}' is an enum: a number becomes one with 'as' ('{new}')");
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    } else if (inner) |named| {
        const new = fmt.alloc_print(b.al(), $"{shown}{{ {named} }}");
        rep(b, "S011", c.callee.span, $"'{shown}' is a type; initialize it with '{new}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    } else rep(b, "S011", c.callee.span, $"'{shown}' is a type; initialize it with '{shown}{{ … }}'");
}

// 实参照写的次序排开：Vec2(x, y) → Vec2{ x, y }
fn in_order(b: *Body, args: []const *ast.Node) ?[]const u8 {
    if (args.len == 0) return null;
    const c = b.x.c;
    return c.span_text(b.at(args[0].span.to(args[^1].span)));
}

// mem.dupe(a, v)、mem.alloc(a, n)：分配器后面少写了元素的类型。at 是补在哪，text 是补什么（看不出来的是 T）
const MissingType = struct { at: ast.Span, text: []const u8, known: bool };

pub fn missing_type(b: *Body, ps: []const ast.Param, args: []*ast.Node) ?MissingType {
    if (ps.len < 3 or args.len == 0 or !is_type_kw(ps[1].ty)) return null;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if (args.len + 1 != needed) return null;
    const seen = if (mem_allocator(b.x.c.w)) |at| visible_allocator(b, at) else null;
    if (!gives_allocator(b, args[0], seen)) return null;
    if (args.len > 1 and names_type(b, args[1])) return null; // 类型写了，少的是后面的
    const at: ast.Span = .{ .begin = args[0].span.end, .end = args[0].span.end };
    const unknown = MissingType{ .at, .text = ps[1].name, .known = false };
    if (args.len < 2) return unknown;
    const want = ps[2].ty ?? return unknown;
    // mem.dupe(a, self.name(x))：调用也查一遍，它给什么就是什么
    var ty = if (args[1].data is .call) trial_type(b, args[1]) else glimpse_type(b, args[1]) ?? return unknown;
    if (is_err(ty)) return unknown;
    if (want.data == .slice_type) ty = switch (ty.data) {
        .slice => |x| x.elem,
        .array => |x| x.elem,
        .pointer => |x| if (x.elem.data is .array y) y.elem else return unknown,
        else => return unknown,
    };
    return if (ty.is_untyped()) unknown else .{ .at, .text = tname(b, ty), .known = true };
}

// rng.range(0, n)、json.free(a, config)：头一个参数是类型、没写。照别的实参的类型（n、config），都是字面量的照这个调用要的类型；看不出来是 null
pub fn leading_type(b: *Body, ps: []const ast.Param, args: []*ast.Node) ?*Type {
    if (ps.len < 2 or args.len == 0 or !is_type_kw(ps[0].ty) or names_type(b, args[0])) return null;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    if (args.len + 1 != needed) return null;
    var takes = false; // 后面有参数就是这个类型的
    for p, i in ps[1..], [0..) {
        const ty = p.ty ?? continue;
        if (i >= args.len or ty.data != .ident or ty.data.ident != ps[0].name) continue;
        takes = true;
        const seen = glimpse_type(b, args[i]) ?? continue;
        if (!seen.is_untyped() and !is_err(seen)) return seen;
    }
    const want = b.wants ?? return null;
    return if (takes and want.is_numeric() and !want.is_untyped()) want else null;
}

// total.load()、n.fetch_add(1)：少的是内存序。照 C++ 不写时的意思补 .seq_cst（最稳的那个）
pub fn memory_order_fix(b: *Body, n: *const ast.Node, ps: []const ast.Param, unit: u32, got: usize) void {
    if (got + 1 != ps.len) return;
    const names = spelling.members_of(b.x.c.w, unit, ps[got].ty ?? return) ?? return;
    if (!names.contains(".seq_cst")) return;
    const at = ast.Span{ .begin = n.span.end - 1, .end = n.span.end - 1 };
    fix(b, "write '.seq_cst' (the strictest order)", at, if (got == 0) ".seq_cst" else ", .seq_cst");
}

// 少写的那个参数是枚举（total.load() 少了内存序）：列出有哪几个可写
fn choices(b: *Body, p: *const ast.Param, unit: u32) []const u8 {
    const names = spelling.members_of(b.x.c.w, unit, p.ty ?? return "") ?? return "";
    return fmt.alloc_print(b.al(), $"'{p.name}' is one of {names}");
}

// xs.sum(|x| => x.n)：别的语言的 sum 收一个函数，这里先取出来再加
pub fn sum_of_each(b: *Body, args: []*ast.Node, at_call: *ast.Node) []const u8 {
    const c = if (at_call.data is .call x) x else return "";
    const f = if (c.callee.data is .field x) x else return "";
    if (args.len != 1 or args[0].data != .lambda or !(f.name in .{ "sum", "min", "max" })) return "";
    return fmt.alloc_print(
        b.al(),
        $": it takes the numbers themselves; for something of each one 'seq.items({n_text(b, f.base.span)}).map({n_text(b, args[0].span)}).{f.name}()' (import std.core.seq)"
    );
}

// s.recv_from(io, &buf, .{ .timeout = d })：多给了一个，它又有个带时限的兄弟（recv_from_within）
fn limited_twin(b: *Body, at_call: *ast.Node) []const u8 {
    const c = if (at_call.data is .call x) x else return "";
    const f = if (c.callee.data is .field x) x else return "";
    const t0 = glimpse_type(b, f.base) ?? return "";
    const t = if (t0.data == .pointer) t0.data.pointer.elem else t0;
    const twin = fmt.alloc_print(b.al(), $"{f.name}_within");
    const m = method_of(b.x.c.w, t, twin) ?? return "";
    const last = m.decl.params[^1].name;
    return fmt.alloc_print(b.al(), $"with a time limit it's '{twin}(…, {last})', {last} being a 'time.Duration'");
}

// line.starts_with($"{key}=")、strip_prefix、ends_with、strip_suffix 收运行时才排得出来的字（2026-12-30 自己定的，同 $"…" == s）：
// 不拼一个字符串出来，边排边比（std.core.fmt.print）
pub fn ends_of_text(b: *Body, n: *ast.Node, c: ast.Call) ?*hir.Expr {
    const f = if (c.callee.data is .field x) x else return null;
    if (c.args.len != 1 or c.args[0].data != .istring or f.name not in .{
        "starts_with", "ends_with", "strip_prefix", "strip_suffix"
    })
        return null;
    const t = glimpse_type(b, f.base) ?? return null;
    if (!types.is_string(t) or at_compile_time(b) or checks_clean(b, c.args[0])) return null;
    const w = b.x.c.w;
    const name = if (f.name in .{ "ends_with", "strip_suffix" }) "before_suffix" else "past_prefix";
    const way = (if (std_decl(w, "std.core.fmt.print", name)) |s| s.func else null) ?? return null;
    if (std_decl(w, "std.core.text.str", f.name)) |s|
        if (s.func) |own| code_index.index_fn_use(b.x.c, b.at(f.name_span), own);
    const rest = paste_call(
        b, n, way, null, .{ .callee = n, .args = mem.dupe(b.al(), *ast.Node, &.{ f.base, c.args[0] }) }, &.{}
    );
    return if (f.name.starts_with("strip_") or is_err(rest.ty)) rest else has_value(b, rest, n.span);
}

// 参数个数不对时接在后面的半句：参数都叫什么（m.put("a", 1) 少了头一个 a），少的多半是哪个、写什么。
// first：前面不用写的（self）有几个
pub fn param_names(
    b: *Body,
    ps: []const ast.Param,
    unit: u32,
    first: usize,
    args: []*ast.Node,
    at_call: *ast.Node
) []const u8 {
    if (ps.len <= first) return "";
    const al = b.al();
    var names: []const u8 = "";
    for p in ps[first..] {
        if (p.name.len == 0) return "";
        const text: Fn(ast.Span) []const u8 = |s| => b.x.c.span_text(.{ .unit = unit, .begin = s.begin, .end = s.end });
        const one = if (p.value) |v| fmt.alloc_print(al, $"{p.name} = {text(v.span)}") else p.name; // 有默认值的连着写：能不给
        names = if (names.len == 0) one else fmt.alloc_print(al, $"{names}, {one}");
    }
    var what = lacking(b, ps, unit, first, args, at_call);
    // now.format(a, "%Y-%m-%d")：format 是往 Writer 里写的那个，按自己的格式写成字是 to_text
    const wrong = at_call.data is .call c and c.callee.data is .field f and f.name == "format";
    if (what.len == 0 and wrong and args.len > 1 and param_kind(&ps[first]) == "Writer")
        what = "it's what '{x}' calls to write itself; a layout of your own goes to 'to_text': 't.to_text(a, \"yyyy-MM-dd HH:mm\")'";
    if (what.len == 0 and args.len > ps.len - first) what = limited_twin(b, at_call);
    return fmt.alloc_print(
        al, $": its parameters are ({names}){if (what.len == 0) "" else "; "}{what}{c_twin(b, unit, at_call)}"
    );
}

// 去掉前缀以后撞名的 C 函数（lua_newstate 叫 newstate，luaL_newstate 就叫全名）：个数不对多半想的是另一个
fn c_twin(b: *Body, unit: u32, at_call: *const ast.Node) []const u8 {
    const w = b.x.c.w;
    if (at_call.data != .call or at_call.data.call.callee.data != .field) return "";
    if (!w.prog.units.items[unit].is_c) return "";
    const name = at_call.data.call.callee.data.field.name;
    for *s in w.mods[unit].symbols.items {
        if (s.name.len > name.len + 1 and s.name.ends_with(name) and s.name[s.name.len - name.len - 1] == '_')
            return fmt.alloc_print(
                b.al(), $" ('{s.name}' is another function: both would be '{name}' without their prefixes)"
            );
    }
    return "";
}

// 少的多半是哪个、写什么；说不准的是空的
fn lacking(
    b: *Body,
    ps0: []const ast.Param,
    unit: u32,
    first: usize,
    args0: []*ast.Node,
    at_call: *ast.Node
) []const u8 {
    const al = b.al();
    // json.parse(Note, text)：头一个是类型、已经写对了，少的在它后面
    const typed = is_type_kw(ps0[first].ty) and ps0.len > first + 1 and args0.len != 0 and names_type(b, args0[0]);
    const ps = ps0[first + (if (typed) 1 else 0) ..];
    const args = if (typed) args0[1..] else args0;
    const got = args.len;
    var needed: usize = 0;
    for p in ps { if (p.value == null) needed += 1; }
    const kind = param_kind(&ps[0]);
    const next_kind = if (ps.len > 1) param_kind(&ps[1]) else "";
    const seen = if (mem_allocator(b.x.c.w)) |at| allocator_for(b, at_call, at) else null;
    const any_alloc = seen ?? "mem.c_allocator()";

    // thread.spawn(f, .{ … })：分配器和选项两个都没写
    if (kind == "Allocator" and next_kind.ends_with("Options") and got != 0 and args[0].data != .anon_init
            and args[0].data != .typed_init and n_text(b, args[0].span) != (seen ?? "")) {
        const given = fmt.alloc_print(al, $"{n_text(b, args[0].span)}{if (got == 1) "" else ", …"}");
        return fmt.alloc_print(
            al,
            $"'{ps[0].name}' is where its memory comes from and '{ps[1].name}' can be '.{{}}': '({any_alloc}, .{{}}, {given})'"
        );
    }
    // io.read_file(a, path)、process.run(a, …)：少的是最前面那个 Io；它后面的分配器也没写的一次说全
    const has_io = kind == "Io" and got > 0 and gives_io(b, args[0]);
    if (kind == "Io" and !has_io and got < needed) {
        const how = io_for(b, at_call) ?? "io.current()"; // 在事件循环里是那个循环，别处就是等着：哪儿都对
        if (next_kind != "Allocator" or got + 2 != needed)
            return fmt.alloc_print(al, $"'{ps[0].name}' says how it waits: pass '{how}' first");
        return fmt.alloc_print(
            al,
            $"'{ps[0].name}' says how it waits and '{ps[1].name}' is where its memory comes from: '({how}, {any_alloc}, …)'"
        );
    }
    // m.put(k, v)、m.deinit()、io.read_file(io.blocking(), path)：少的是分配器。已经给了的
    //（path.join(a, .{ x, y }) 把两段写成了一列）不说
    const at: usize = if (has_io) 1 else 0;
    if (got + 1 == needed and (if (has_io) next_kind else kind) == "Allocator"
            and !(got > at and gives_allocator(b, args[at], seen))) {
        if (seen == null) return fmt.alloc_print(
            al,
            $"'{ps[at].name}' is where its memory comes from: {if (b.func != null and b.func.test_decl != null) "'testing.allocator()' in a test, it finds leaks (import std.core.testing)" else "'mem.c_allocator()' in a small program (import std.core.mem)"}"
        );
        const before = |on: bool, n: *ast.Node| => if (on) fmt.alloc_print(al, $"{n_text(b, n.span)}, ") else "";
        const lead = if (args0.len == 0) ""
            else fmt.alloc_print(al, $"{before(typed, args0[0])}{if (has_io) before(true, args[0]) else ""}");
        return fmt.alloc_print(
            al,
            $"it doesn't keep the allocator, pass one {if (has_io or typed) "after it" else "first"}: '{lead}{seen}{if (needed == 1) "" else ", …"}'"
        );
    }
    if (missing_type(b, ps, args)) |x| return fmt.alloc_print(
        al,
        $"'{ps[1].name}' is the type of an element, write it after the allocator: '({n_text(b, args[0].span)}, {x.text}, …)'"
    );
    if (is_type_kw(ps[0].ty) and got + 1 == needed) { // rng.range(1, 30)
        const t = if (leading_type(b, ps, args)) |x| tname(b, x) else "u32";
        const rest = if (needed == 1) "" else fmt.alloc_print(al, $", {in_order(b, args) ?? "…"}");
        return fmt.alloc_print(al, $"'{ps[0].name}' is a type, write it first: '({t}{rest})'");
    }
    // hex.encode(id)：少的是往哪里写
    const shape = if (ps[0].ty) |t| b.x.c.span_text(.{ .unit, .begin = t.span.begin, .end = t.span.end }) else "";
    if (got + 1 == needed and got != 0 and shape == "[]u8" and ps[0].name in .{ "out", "buf", "to", "into", "dst" }) {
        const given = glimpse_type(b, args[0]);
        if (given == null or tname(b, given) != "[]u8") return fmt.alloc_print(
            al,
            $"'{ps[0].name}' is where it's written, a buffer of your own that's big enough: 'var {ps[0].name}: [N]u8 = undefined;', then '(&{ps[0].name}, {in_order(b, args) ?? "…"})'"
        );
    }
    return if (got < needed) choices(b, &ps[got], unit) else "";
}

// 实参多给了：同一个模块里有没有名字接着往下写、正好收这么多个的（s.index_of(x, from) → index_of_from）。没有是空的
pub fn longer_one(b: *Body, func: *const hir.Function, first: usize, got: usize) []const u8 {
    if (func.unit as usize >= b.x.c.w.mods.len) return "";
    const m = &b.x.c.w.mods[func.unit];
    for tail in [_][]const u8{ "_from", "_at", "_after", "_with", "_in", "_n" } {
        const name = fmt.alloc_print(b.al(), $"{func.decl.name}{tail}");
        const s = exports(m, name) ?? continue;
        const d = s.decl ?? continue;
        if (s.kind != .fn_ or d.data != .fn_decl) continue;
        const ps = d.data.fn_decl.params;
        if (ps.len != got + first) continue;
        var names: []const u8 = "";
        for p in ps[first..] { names = if (names.len == 0) p.name else fmt.alloc_print(b.al(), $"{names}, {p.name}"); }
        return fmt.alloc_print(b.al(), $"; '{name}' takes ({names})");
    }
    if (func.decl.name == "find" and got == 2 and exports(m, "index_of_from") != null) // s.find("x", from)：别的语言找一段文本的写法
        return "; plain text is looked for with 'index_of_from(needle, from)'";
    return "";
}

// xs.index_of(|x| => x.id == 3)、xs.contains(|x| …)、xs.count(|x| …)：这几个找的是一个值，按条件找的是另外几个。说了是 true
pub fn value_wanted(b: *Body, n: *ast.Node, name: []const u8, c: ast.Call) bool {
    if (c.args.len != 1 or c.args[0].data != .lambda or name not in .{ "index_of", "contains", "count" }) return false;
    const f = if (c.callee.data is .field x) x else return false;
    const args = c.args;
    const xs = n_text(b, f.base.span);
    const test = n_text(b, args[0].span);
    const al = b.al();
    const new = switch (name) {
        "index_of" => fmt.alloc_print(al, $"{xs}.index_where({test})"),
        "contains" => fmt.alloc_print(al, $"{xs}.any({test})"),
        else => fmt.alloc_print(al, $"{xs}.count_where({test})"),
    };
    rep(b, "S002", args[0].span, $"'{name}' looks for one value; the ones that fit a test: '{new}'");
    if (!new.contains("\n")) fix(b, fmt.alloc_print(al, $"write '{new}'"), n.span, new);
    _ = lambda_untyped(b, args[0], args[0].data.lambda);
    return true;
}

// path.join(a, &.{ x, y })（Zig）、path.join(a, v, w, x, y, z)：join 接两段到四段，更多的、一个列表的是 join_all。说了是 true
pub fn several_paths(b: *Body, n: *ast.Node, func: *const hir.Function, args: []*ast.Node) bool {
    if (func.decl.name != "join" or args.len < 2 or func.unit as usize >= b.x.c.w.mods.len) return false;
    if (b.x.c.w.mods[func.unit].src().prefix != "std.io.path" or n.data != .call) return false;
    const f = if (n.data.call.callee.data is .field x) x else return false;
    const al = b.al();
    const list = if (args.len == 2) args[1] else null;
    const inner = if (list) |x| (if (x.data is .unary u) u.operand else x) else null;
    const items: []const ast.InitItem = if (inner) |x| (switch (x.data) {
        .anon_init => |xs| xs, .typed_init => |t| t.items, else => return false
    }) else &.{};
    var parts: []const u8 = "";
    var many: usize = 0;
    const add: Fn(*const ast.Node) void = |x| => {
        parts = fmt.alloc_print(al, $"{parts}{if (many == 0) "" else ", "}{n_text(b, x.span)}");
        many += 1;
    };
    for it in items { add(it.value); }
    if (list == null) for x in args[1..] { add(x); };
    const at = n_text(b, f.base.span);
    const own = n_text(b, args[0].span);
    const new = if (many in [2..4]) fmt.alloc_print(al, $"{at}.join({own}, {parts})")
        else fmt.alloc_print(al, $"{at}.join_all({own}, &.{{ {parts} }})");
    rep(
        b, "S010", n.span,
        $"'join' takes the parts one by one, two to four of them, 'join_all' a list of any length: '{new}'"
    );
    fix(b, fmt.alloc_print(al, $"write '{new}'"), n.span, new);
    for x in args { skip_expr(b, x); }
    return true;
}

// col.decimal(12, 2)，头一个参数要的是类型：说是哪个参数、整个该怎么给
pub fn type_first(b: *Body, f: *const ast.FnDecl, i: usize, unit: u32) void {
    var all: []const u8 = "";
    for p in f.params {
        if (p.name == "self") continue;
        const word = if (is_type_kw(p.ty)) fmt.alloc_print(b.al(), $"{p.name}: type") else p.name;
        all = fmt.alloc_print(b.al(), $"{all}{if (all.len == 0) "" else ", "}{word}");
    }
    b.x.c.w.note(
        .{ .unit, .begin = f.params[i].span.begin, .end = f.params[i].span.end },
        fmt.alloc_print(b.al(), $"'{f.params[i].name}' in '{f.name}({all})' is a type, like u32 or d128")
    );
}

// req.respond(200, "ok")：最后一个实参落在有默认值的参数上、类型不对，后面某个参数正好收它——没有按名字给的写法，
// 前面几个的默认值要写出来
pub fn skipped_defaults(b: *Body, a: *ast.Node, func: *const hir.Function, k: usize) void {
    const ps = func.decl.params;
    const types_of = (func.ty ?? return).data.function.params;
    if (ps[k].value == null or types_of.len != ps.len) return;
    const reported = b.x.c.w.last;
    const got = glimpse_type(b, a) ?? return;
    b.x.c.w.last = reported; // 附注、改法还是给刚报的那条
    var text: []const u8 = "";
    for j in [k..ps.len) {
        const want = types_of[j];
        if (j > k and (want == got or types.can_requalify(got, want))) {
            const new = fmt.alloc_print(b.al(), $"{text}{n_text(b, a.span)}");
            b.x.c.note(
                b.at(a.span),
                fmt.alloc_print(b.al(), $"it fits '{ps[j].name}', further on: write the defaults before it, '{new}'")
            );
            b.x.c.fix("write the defaults before it", b.at(a.span), new);
            return;
        }
        const own = ps[j].value ?? return;
        text = fmt.alloc_print(b.al(), $"{text}{b.x.c.w.mods[func.unit].src().text[own.span.begin..own.span.end]}, ");
    }
}

// q.any(|x| => …)、q.sum(|x| => x.n)（EF、别的 ORM 的写法），而 q 是一步步接下去的查询（有 where 和 select）：
// 条件、取哪一列在这里自己占一步：q.where(…).any()、q.select(…).sum()。不是的给 null
pub fn step_before(b: *Body, n: *ast.Node, t0: *Type, args: []*ast.Node) ?[]const u8 {
    if (args.len != 1 or args[0].data != .lambda or n.data != .call) return null;
    const f = if (n.data.call.callee.data is .field x) x else return null;
    const test = f.name in .{ "any", "count", "first", "single", "to_list", "exists" };
    if (!test and !(f.name in .{ "sum", "avg", "min", "max" })) return null;
    if (!query_chain.is_query_type(b, t0)) return null;
    return fmt.alloc_print(
        b.al(),
        $"{n_text(b, f.base.span)}.{if (test) "where" else "select"}({n_text(b, args[0].span)}).{f.name}()"
    );
}
