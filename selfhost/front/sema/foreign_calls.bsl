//*
调用里别的语言的写法：方法叫别的名字、差一层（可空、迭代器、少了调用的括号），格式串加一串值，少了分配器——说这里怎么写，
能直接换的带改法。没有这个方法、个数对不上时才来问，合法的调用不经过这里。名字的对照表在 phrasebook.bsl、from_zig.bsl。
*//

import std.core.fmt;
import std.core.collections.{List};
import std.core.text.ascii;
import basalt.syntax.ast;
import basalt.syntax.lexer.{duration};
import basalt.syntax.zig;
import .from_zig;
import .hir;
import .spelling;
import .phrasebook;
import .types;
// ---------------------------------------------------------------- 方法

// base（类型 t，指针的是指着的那个）上没有方法 f：别的语言里的叫法、差的一层、拼错了……说清，能换的带改法
pub fn no_method(b: *Body, n: *ast.Node, c: ast.Call, f: ast.FieldExpr, base: *hir.Expr, t: *Type) void {
    // 切片上的方法来自 std（std.core.text.str、std.core.collections.slice）：程序一个 std.core 的模块都没 import 时它们不在
    const no_std = (base.ty.data == .slice
        and std_decl(b.x.c.w, "std.core.collections.slice", "contains") == null) or
        ((base.ty.data == .int or base.ty.data == .float)
            and !base.ty.is_untyped()
            and std_decl(b.x.c.w, "std.core.math.num", "clamp") == null);
    const hint = if (no_std) " (methods on numbers, slices and strings come from std: import any std.core module)"
        else "";
    if (text_inside(b, t, f)) { // out.ends_with("-")，out 是 String：文本的方法写在 .str() 上
    } else if (called_later(b, base.ty, f)) { // testing.allocator.free(x)：少了调它的括号
    } else if (unwrap_elsewhere(b, n, base, f, c)) { // unwrap()、unwrap_or(x)、is_some()……：这里是运算符
    } else if (base.ty.data == .void_ and f.base.data == .call and f.base.data.call.callee.data == .field) { // xs.sort().join(", ")
        const before = f.base.data.call.callee.data.field;
        rep(
            b, "S012", f.name_span,
            $"'{before.name}' gives nothing back (it changes '{n_text(b, before.base.span)}' itself), so nothing goes on after it: '{before.name}' on a line of its own, then '{n_text(b, before.base.span)}.{f.name}(…)'"
        );
    } else if (base.ty.data == .optional) { // 可空的值、可能出错的值上调方法：差的是先取出里面的值（同取字段时的说法）
        rep(
            b, "S002", f.name_span,
            $"this is {tname(b, base.ty)}: write '?.{f.name}(…)' (null when it's empty) or '.!.{f.name}(…)'"
        );
        offer_unwrap(b, base.ty, f.name, f.name_span);
    } else if (base.ty.data == .error_union) {
        rep(b, "S002", f.name_span, $"{wrapped_error(b, base.ty, f.name)}");
        offer_unwrap(b, base.ty, f.name, f.name_span);
    } else if (through_pointer(b, base.ty, f.name, f.name_span, true)) { // 指针的指针：先写 .*
    } else if (parsed_as(b, t, &f, c)) |own| { // line.parse(f32)：要什么类型写着呢，整句给出来
        rep(
            b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': write '{own}' (import std.core.fmt)"
        );
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (vector_math(b, t, &f, c.args)) |own| { // v.dot(w) → math.dot(v, w)
        const from = if (own.starts_with("math.")) " (import std.core.math)" else "";
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': write '{own}'{from}");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (number_math(b, t, &f, c.args)) |own| { // x.powi(2) → #pow(x, 2)
        const from = if (own.starts_with("math.")) " (import std.core.math)"
            else if (own.starts_with("mem.")) " (import std.core.mem)"
            else "";
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': write '{own}'{from}");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (on_literal(b, t, &f, c.args)) |own| { // 10.min(x) → #min(10, x)
        rep(b, "S012", f.name_span, $"a literal has no type yet, so no methods either: write '{own}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (operator_for(b, t, &f, c.args)) |own| { // t.add(d) → t + d；t.with(.{ .second = 0 }) → DateTime{ ..t, .second = 0 }
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': write '{own}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (byte_test(b, t, &f, c.args)) |own| { // ch.is_alphanumeric() → ascii.is_alnum(ch)
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': write '{own}' (import std.core.text.ascii)"
        );
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (as_builtin(b, t, &f, c.args)) |own| { // x.round() → #round(x)
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': write '{own}'");
        fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), n.span, own);
    } else if (phrasebook.written_here(t, f.name)) |how| { // 别的语言里是方法、这里是另一种写法的
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        const at = b.at(f.name_span);
        const name = phrasebook.seq_method(f.name) ?? f.name;
        const listed = name in .{ "map", "filter", "flat_map" }
            and c.args.len == 2
            and c.args[1].data == .lambda
            and gives_allocator(b, c.args[0], null);
        if (how.starts_with("chains start") and listed) { // xs.map(a, f)：要的是新的一串，分配器给 collect
            const new = fmt.alloc_print(
                b.al(),
                $"seq.items({n_text(b, f.base.span)}).{name}({n_text(b, c.args[1].span)}).collect({n_text(b, c.args[0].span)})"
            );
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        } else if (how.starts_with("chains start")
                or how.starts_with("it's in std.core.seq") and c.args.len == 1 and c.args[0].data == .lambda)
            chain_from(b, &f, "seq.items(", ")");
        if (how.starts_with("it's a function of std.core.seq") and c.args.len == 1) { // xs.chunks(3) → seq.chunks(xs, 3)
            const own = if (f.name in .{ "chunks", "chunked" }) "chunks" else "windows";
            const new = fmt.alloc_print(b.al(), $"seq.{own}({n_text(b, f.base.span)}, {n_text(b, c.args[0].span)})");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        }
        if (indexed(b, n, &f, c.args, how)) |x| fix(b, fmt.alloc_print(b.al(), $"write '{x.1}'"), x.0, x.1);
        if ((how.starts_with("loop over it as it is")
            or how.starts_with("text is its bytes")
            or how.starts_with("it's a slice already")) and c.args.len == 0)
            drop_iter(b, n, &f);
        if (how.starts_with("the length") and c.args.len == 0) // xs.length() → xs.len
            b.x.c.fix(
                "write '.len'",
                .{ .unit = at.unit, .begin = at.begin, .end = b.at(n.span).end },
                "len"
            );
    } else if (t.data == .slice and !types.is_string(t) and phrasebook.seq_method(f.name) != null
            and spelling.builtin_known_as(b.x.c, t, f.name) == null) { // xs.distinct()、xs.drop(2)；切片自己有这么叫的（position）用它的
        const own = phrasebook.seq_method(f.name).!;
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': it's '{own}' of a chain, 'seq.items({n_text(b, f.base.span)}).{own}(…)' (import std.core.seq)"
        );
        chain_from(b, &f, "seq.items(", ")");
    } else if (function_family(b, base)) |how| { // crc32.init()：crc32 是函数，不是类型
        rep(b, "S012", f.name_span, how);
    } else if (t.named() != null and spelling.method_called(t.named().!, f.name) != null
            and phrasebook.on_iterator(t, f.name) != null) { // it.collect()：迭代器自己登记过这么叫的，比绕道 seq 准
        spelling.no_member(
            b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}'{hint}", t, f.name, false
        );
        spelling.sure_when_fits(b, t, f.name, c.args.len);
    } else if (phrasebook.on_iterator(t, f.name)) |how| {
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        if (how.starts_with("an iterator doesn't know") and c.args.len == 0) { // s.split(" ").len()
            const new = fmt.alloc_print(b.al(), $"seq.of({n_text(b, f.base.span)}).count()");
            fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
        } else chain_from(b, &f, "seq.of(", ")");
    } else if (phrasebook.written_on_std(types.made_name(t), f.name)) |how| {
        rep(b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}': {how}");
        entry_to_get_or_put(b, n, &f, c);
        if (how.starts_with("'s.put(a, x)' puts it in") and stands_alone(b, n)) // seen.add(3); 不看结果：换个名字就行
            fix(b, "change to 'put'", f.name_span, "put");
        if (f.name == "iterator" and method_of_any(b, t, "iter"))
            b.x.c.fix("change to 'iter'", b.at(f.name_span), "iter");
    } else if (f.name == "words" and types.is_string(t)) { // text.words 按 Unicode 分词、空白标点也各是一段，多半不是要的
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method 'words': the pieces between spaces are 's.split_whitespace()'; words as Unicode sees them, 'text.words(s)'"
        );
        fix(b, "write 'split_whitespace'", f.name_span, "split_whitespace");
    } else if (types.is_string(t) and case_change(f.name) != null) { // title.lower()：只换英文字母的，还是哪种文字都换的
        const way = case_change(f.name).!;
        const s = n_text(b, f.base.span);
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': '{s}.{way}_ascii(a)' changes A–Z, 'try text.{way}(a, {s})' every script (import std.core.text)"
        );
        if (c.args.len <= 1)
            fix(
                b, fmt.alloc_print(b.al(), $"write '{way}_ascii'"), f.name_span, fmt.alloc_print(b.al(), $"{way}_ascii")
            );
    } else if (spelling.function_not_method(b.x.c, b.at(f.name_span), t, f.name)) |x| {
        var it = x;
        it.by_ref = x.by_ref and base.ty.data != .pointer; // 手里已经是指针的不用再取地址
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': {spelling.not_method(b.x.c, n, &f, &it)}"
        );
        spelling.offer_function(b.x.c, n, &f, &it, c.args.len);
    } else if (c.args.len == 1 and tname(b, t) == "List(u8)" and is_piece(b, c.args[0])
            and f.name in .{
                "append", "add", "push_str", "write", "write_str", "concat", "write_string", "AppendString"
            }) {
        // 往一段文本后面接一截：照名字猜成 push 的话，push 只收一个字节
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': a piece of text goes on the end with 'append_slice(s)', values with 'print($\"…\")', one byte with 'push(c)'"
        );
        const own = if (c.args[0].data == .istring) "print" else "append_slice";
        b.x.c.fix(fmt.alloc_print(b.al(), $"change to '{own}'"), b.at(f.name_span), own);
    } else if (f.name == "append" and c.args.len != 0 and c.args[c.args.len - 1].data == .slice
            and types.made_by(t, &.{ "List(", "RawList(" })) { // out.append(a, base[i .. j])：一段，不是一个
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method 'append': several go on the end with 'append_slice', one with 'push'"
        );
        b.x.c.fix("change to 'append_slice'", b.at(f.name_span), "append_slice");
    } else if (t.data == .enum_ and c.args.len == 0 and f.name in .{
        "to_string", "toString", "to_str", "as_str", "name", "to_text", "label", "ToString"
    }) { // kind.to_string()
        const new = fmt.alloc_print(b.al(), $"#tag_name({n_text(b, f.base.span)})");
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': its name is '{new}'; inside a $\"…\" string the member itself prints its name"
        );
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
    } else if (as_variant(t, f.name)) |v| { // v.as_str()、v.is_null()：是哪一种问它自己
        const x = n_text(b, f.base.span);
        const asks = fmt.alloc_print(b.al(), $"{x} is .{v.name}");
        rep(
            b, "S012", f.name_span,
            if (f.name.starts_with("is_")) $"{tname(b, base.ty)} has no method '{f.name}': write '{asks}'"
                else $"{tname(b, base.ty)} has no method '{f.name}': 'if ({asks} s) …' takes it out ('{x}.{v.name}' when it can't be another)"
        );
        if (f.name.starts_with("is_")) fix(b, fmt.alloc_print(b.al(), $"write '{asks}'"), n.span, asks);
    } else if (from_zig.random_call(b, n, t, f, c.args)) {
    } else if (on_argument(b, n, t, &f, c.args)) { // file.at(fs, n) 写成 fs.at(file, n)
    } else if (on_its_interface(b, base, t, &f)) { // fixed.print(…)：print 是 io.Writer 的
    } else if (!on_items(b, t, f, c.args, true)) {
        const like = spelling.of_member(b.x.c, t, f.name, false);
        if (like.len != 0 and !items_have(b, t, f.name) or !on_items(b, t, f, c.args, false)) {
            spelling.no_member(
                b, "S012", f.name_span, $"{tname(b, base.ty)} has no method '{f.name}'{hint}", t, f.name, false
            );
            spelling.sure_when_fits(b, t, f.name, c.args.len);
        }
    }
}

// 类型自己没有、它满足的接口上有的：自己写的 Writer 只有 write，print、write_byte 是接口的
fn on_its_interface(b: *Body, base: *hir.Expr, t: *Type, f: *const ast.FieldExpr) bool {
    if (t.named() == null or t.data == .interface_) return false;
    const known = [_][3][]const u8{
        .{ "std.core.io", "Writer", "io.Writer" }, .{ "std.core.io", "Reader", "io.Reader" },
        .{ "std.core.mem", "Allocator", "mem.Allocator" }
    };
    for x in known {
        const d = std_decl(b.x.c.w, x[0], x[1]) ?? continue;
        const own = d.ty ?? continue;
        if (d.kind != .type or own.data != .interface_) continue;
        const it = own.data.interface_;
        if (!it.methods.items.any(|m| => m.name == f.name) or satisfies(b, t, it) != null) continue;
        const text = n_text(b, f.base.span);
        const new = fmt.alloc_print(b.al(), $"({if (base.ty.data == .pointer) "" else "&"}{text} as {x[2]})");
        rep(
            b, "S012", f.name_span,
            $"{tname(b, base.ty)} has no method '{f.name}': it belongs to {x[2]}, which this can be seen as: '{new}.{f.name}(…)'"
        );
        fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), f.base.span, new);
        return true;
    }
    return false;
}

// 方法是头一个实参的，报了给 true：fs.set_len(file, n) 该写 file.set_len(fs, n)。整句换成什么照它的参数表排：收这种对象的那格填 fs，别的照先后
pub fn on_argument(
    b: *Body, n: *const ast.Node, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node
) bool {
    if (args.len == 0) return false;
    const of = path_type(b, args[0]) ?? return false;
    if (of == t or of.named() == null) return false;
    const m = method_of(b.x.c.w, of, f.name) ?? return false;
    const ps = (m.ty ?? return false).data.function.params;
    if (ps.len == 0) return false;
    const object = n_text(b, args[0].span);
    var left = args[1..];
    var mine = false;
    var out = List(u8).init(b.al());
    for p, i in ps[1..], [0..) {
        const plain = if (p.data == .pointer and !p.data.pointer.many) p.data.pointer.elem else p;
        var s: []const u8 = "";
        if (!mine and plain == t) {
            s = n_text(b, f.base.span);
            mine = true;
        } else if (left.len != 0) {
            s = n_text(b, left[0].span);
            left = left[1..];
        } else break;
        out.print($"{if (i == 0) "" else ", "}{s}");
    }
    const whole = fmt.alloc_print(b.al(), $"{object}.{f.name}({out.items})");
    const own = if (left.len == 0) whole else fmt.alloc_print(b.al(), $"{object}.{f.name}(…)");
    rep(
        b, "S012", f.name_span,
        $"{tname(b, t)} has no method '{f.name}': it's a method of {tname(b, of)}, write '{own}'"
    );
    if (left.len == 0) fix(b, fmt.alloc_print(b.al(), $"write '{whole}'"), n.span, whole);
    return true;
}

// 联合上的 as_X()、is_X()，X 是它的一个变体（或者登记过的叫法）；联合自己有登记过也这么叫的方法时不算
fn as_variant(t: *Type, name: []const u8) ?*const types.UnionVariant {
    if (t.data != .union_) return null;
    if (t.named()) |nd| if (spelling.method_called(nd, name) != null) return null;
    var what: []const u8 = "";
    for lead in [_][]const u8{ "as_", "is_", "get_", "to_", "into_", "unwrap_", "expect_" } {
        if (name.strip_prefix(lead)) |rest| what = rest;
    }
    if (what.len == 0) return null;
    for *v in t.data.union_.variants.items { if (v.name == what or spelling.among(v.also, what)) return v; }
    return null;
}

// 换大小写的方法在别处的叫法 → std.core.text 里那个函数的名字
fn case_change(name: []const u8) ?[]const u8 {
    return switch (name) {
        "to_lower", "lower", "to_lowercase", "toLowerCase", "ToLower", "toLower", "downcase", "lowercase",
        "lowercased" =>
            "to_lower",
        "to_upper", "upper", "to_uppercase", "toUpperCase", "ToUpper", "toUpper", "upcase", "uppercase", "uppercased" =>
            "to_upper",
        else => null
    };
}

// 这个调用自己是一句（不看它的结果）
fn stands_alone(b: *Body, n: *const ast.Node) bool {
    const at = b.at(n.span);
    const text = b.x.c.w.prog.units.items[at.unit].text;
    const before = text[0 .. at.begin as usize].trim_end();
    return text[at.end as usize ..].starts_with(";") and before.len != 0 and before[^1] in .{ ';', '{', '}' };
}

// 字面量上的方法（10.min(x)、2.pow(8)、5.ms()）整个换成什么：内建里有的写内建，时长写 .from_ms(5)，别的给它一个类型
fn on_literal(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) ?[]const u8 {
    if (!t.is_untyped()) return null;
    const x = n_text(b, f.base.span);
    if (args.len == 0) if (duration(f.name)) |make| return fmt.alloc_print(b.al(), $".{make}({x})");
    const all = if (args.len == 0) ""
        else fmt.alloc_print(b.al(), $"{n_text(b, .{ .begin = args[0].span.begin, .end = args[^1].span.end })}");
    if (f.name in .{ "min", "max", "pow", "abs", "sqrt", "sin", "cos" })
        return fmt.alloc_print(b.al(), $"#{f.name}({x}{if (args.len == 0) "" else ", "}{all})");
    const real = f.base.data == .float_lit;
    if (builtin_method(b, if (real) b.tt().float_t(.f64) else b.tt().int_t(32, true, false), f.name) == null)
        return null;
    return fmt.alloc_print(b.al(), $"({x} as {if (real) "f64" else "i32"}).{f.name}({all})");
}

// 一个字节上的 is_digit()、to_upper()：std.core.text.ascii 里对应的函数，整个换成什么
fn byte_test(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) ?[]const u8 {
    if (t.data != .int or t.data.int.bits != 8 or args.len != 0) return null;
    return fmt.alloc_print(b.al(), $"ascii.{phrasebook.ascii_name(f.name) ?? return null}({n_text(b, f.base.span)})");
}

// 向量上照别的语言写的方法，整个换成什么
// (a / b).log2() 挪进实参里：外面那层括号不用了
fn unwrapped(text: []const u8) []const u8 {
    if (!text.starts_with("(")) return text;
    var open: u32 = 0;
    for c, i in text, [0..) {
        if (c == '(') open += 1;
        if (c == ')') open -= 1;
        if (open == 0) return if (i + 1 == text.len) text[1..i].trim() else text;
    }
    return text;
}

// 数上的数学函数是内建：写成 #名字(数, …)
fn as_builtin(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) ?[]const u8 {
    if (t.data != .int and t.data != .float or builtin_named(f.name) == null) return null;
    const known = f.name in .{
        "log", "exp", "exp2", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh", "tanh", "cbrt",
        "hypot", "fma"
    };
    if (!known and !(phrasebook.written_here(t, f.name) ?? "").starts_with("math on a number")) return null;
    const x = unwrapped(n_text(b, f.base.span));
    if (args.len == 0) return fmt.alloc_print(b.al(), $"#{f.name}({x})");
    return fmt.alloc_print(
        b.al(), $"#{f.name}({x}, {n_text(b, .{ .begin = args[0].span.begin, .end = args[^1].span.end })})"
    );
}

fn number_math(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) ?[]const u8 {
    if (t.data != .int and t.data != .float or t.is_untyped() or args.len > 2) return null;
    var texts: [2][]const u8 = .{ "", "" };
    for x, i in args, [0..) { texts[i] = n_text(b, x.span); }
    return phrasebook.on_number(b.al(), t, tname(b, t), f.name, unwrapped(n_text(b, f.base.span)), texts[0..args.len]);
}

fn vector_math(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) ?[]const u8 {
    if (t.data != .vector or args.len > 2) return null;
    var texts: [2][]const u8 = .{ "", "" };
    for x, i in args, [0..) { texts[i] = n_text(b, x.span); }
    return phrasebook.on_vector(b.al(), f.name, unwrapped(n_text(b, f.base.span)), texts[0..args.len]);
}

// 写出来的一段文本：字面量、插值，或者拿加号接起来的；一个字符串变量、它的一截
fn is_piece(b: *Body, n: *const ast.Node) bool {
    return switch (n.data) {
        .string_lit, .istring => true,
        .binary => |x| is_piece(b, x.lhs) or is_piece(b, x.rhs),
        .slice => |x| is_piece(b, x.base),
        .if_expr => |x| is_piece(b, x.then) or (if (x.otherwise) |o| is_piece(b, o) else false),
        .ident, .field => if (path_type(b, n)) |t| types.is_string(t) else false,
        else => false
    };
}

// s.find("x")、s.has_match(word)：字符串的这几个方法收编好的正则，给的是一段文字——按文字找的叫别的名字。报了是 true
pub fn plain_search(b: *Body, t: *const Type, f: *const ast.FieldExpr, args: []const *ast.Node) bool {
    if (!types.is_string(t) or args.len != 1 or !is_piece(b, args[0])) return false;
    const own = switch (f.name) { "find" => "index_of", "has_match" => "contains", else => return false };
    rep(
        b, "S012", f.name_span,
        $"'{f.name}' takes a compiled pattern ('regex.compile(a, \"…\")' from std.core.text.regex); plain text is looked for with '{own}(…)'{if (own == "index_of") ": its position, or null" else ""}"
    );
    b.x.c.fix(fmt.alloc_print(b.al(), $"change to '{own}'"), b.at(f.name_span), own);
    return true;
}

// 点前面的是个没有参数的函数（testing.allocator.free(x)、self.name.len()）：要的是它的结果，先调它
pub fn called_later(b: *Body, t: *const Type, f: ast.FieldExpr) bool {
    const sig = switch (t.data) {
        .function => t,
        .closure => |x| x,
        .pointer => |p| if (p.elem.data == .function) p.elem as *const Type else return false,
        else => return false,
    };
    if (sig.data.function.params.len != 0) return false;
    const base = n_text(b, f.base.span);
    rep(b, "S012", f.name_span, $"'{base}' is a function: call it first, '{base}().{f.name}'");
    const at = b.at(.{ .begin = f.base.span.end, .end = f.base.span.end });
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{base}()'"), at, "()");
    return true;
}

// s.parse(f32)、s.parse_int(u16)：这里写 fmt.parse_float(f32, s)、fmt.parse_int(u16, s)；不是这种写法的是 null
fn parsed_as(b: *Body, t: *const Type, f: *const ast.FieldExpr, c: ast.Call) ?[]const u8 {
    if (c.args.len == 0 and types.is_string(t)) { // s.to_f32()、s.to_int()：会失败，前面要 try
        const word = f.name.strip_prefix("to_") ?? f.name.strip_prefix("as_")
            ?? f.name.strip_prefix("parse_") ?? return null;
        const of = switch (word) {
            "int", "integer" => "i32", "float", "double" => "f64",
            "i32", "i64", "u8", "u16", "u32", "u64", "usize", "f32", "f64" => word,
            else => return null
        };
        const how = if (of[0] == 'f') "parse_float" else "parse_int";
        return fmt.alloc_print(b.al(), $"(try fmt.{how}({of}, {n_text(b, f.base.span)}))");
    }
    if (!(f.name in .{ "parse", "parse_int", "parse_float", "to_int", "to_float" })
            or c.args.len != 1
            or t.data != .slice
            or c.args[0].data != .ident)
        return null;
    const want = n_text(b, c.args[0].span);
    if (want.len < 2 or !ascii.is_digit(want[1]) and want[1..] != "size") return null;
    const how = switch (want[0]) { 'f' => "parse_float", 'i', 'u' => "parse_int", else => return null };
    return fmt.alloc_print(b.al(), $"fmt.{how}({want}, {n_text(b, f.base.span)})");
}

// 直接换得过去的：s.is_empty() → s.len == 0（前面有 ! 的一起换成 !=）、xs.first() → xs[0]、xs.get(i) → xs[i]、xs.slice(a, b) → xs[a..b]
fn indexed(
    b: *Body, n: *ast.Node, f: *const ast.FieldExpr, args: []const *ast.Node, how: []const u8
) ?.{ ast.Span, []const u8 } {
    const al = b.al();
    const xs = zig.operand(al, n_text(b, f.base.span));
    const arg: Fn(usize) []const u8 = |i| => n_text(b, args[i].span);
    if (how == "write 'xs.len == 0'" and args.len == 0) {
        const at = b.at(n.span);
        const not = at.begin > 0 and b.x.c.w.prog.units.items[at.unit].text[at.begin as usize - 1] == '!';
        const whole = ast.Span{ .begin = n.span.begin - (if (not) 1 else 0) as u32, .end = n.span.end };
        return .{ whole, fmt.alloc_print(al, $"{xs}.len {if (not) "!=" else "=="} 0") };
    }
    if (how.starts_with("the first one is") and args.len == 0) return .{ n.span, fmt.alloc_print(al, $"{xs}[0]") };
    if (how.starts_with("the last one is") and args.len == 0) return .{ n.span, fmt.alloc_print(al, $"{xs}[^1]") };
    if (how.starts_with("the i-th one is") and args.len == 1)
        return .{ n.span, fmt.alloc_print(al, $"{xs}[{arg(0)}]") };
    if (how.starts_with("a part of it is written") and f.name != "substr" and args.len in .{ 1, 2 })
        return .{ n.span, fmt.alloc_print(al, $"{xs}[{arg(0)}..{if (args.len == 2) arg(1) else ""}]") };
    return null;
}

// 有 str() 给出里面文本的类型（std.core.text.String）上没有方法 f、文本上有：说写在 .str() 上，带改法
fn text_inside(b: *Body, t: *Type, f: ast.FieldExpr) bool {
    const own = method_of(b.x.c.w, t, "str") ?? return false;
    const sig = own.ty ?? return false;
    if (sig.data.function.params.len != 1 or !types.is_string(sig.data.function.ret)) return false;
    if (spelling.of_member(b.x.c, t, f.name, false).len != 0) return false; // 它自己有个拼写像的
    const text = sig.data.function.ret;
    const name = if (builtin_method(b, text, f.name) != null) f.name
        else spelling.of_member(b.x.c, text, f.name, false);
    if (name.len == 0 or builtin_method(b, text, name) == null) return false;
    const base = n_text(b, f.base.span);
    rep(
        b, "S012", f.name_span,
        $"{tname(b, t)} has no method '{f.name}': its text is '{base}.str()', write '{base}.str().{name}(…)'"
    );
    const new = fmt.alloc_print(b.al(), $"str().{name}");
    const title = fmt.alloc_print(b.al(), $"write '.{new}'");
    if (name == f.name) fix(b, title, f.name_span, new) else b.x.c.guess(title, b.at(f.name_span), new);
    return true;
}

// 元素那段切片上一字不差有这个方法：比这个类型上长得像的准（xs.swap(i, j) 原来说 did you mean 'swap_remove'）
fn items_have(b: *Body, t: *Type, name: []const u8) bool {
    if (!items_field(t)) return false;
    const si = t.data.struct_;
    return builtin_method(b, si.fields.items[si.field_index("items").!].ty, name) != null;
}

// List 这样把元素放在 items（一段切片）里的类型上没有方法 f、切片上有（xs.contains(1)、xs.sort()）或者另有写法（xs.first()）：
// 说写在 .items 上；名字对得上的带改法。chains：只认链式的那几个名字（map、filter……），它们排在“这个类型上最像的名字”前面——
// xs.map(…) 原来说 did you mean 'cap'
pub fn on_items(b: *Body, t: *Type, f: ast.FieldExpr, args: []const *ast.Node, chains: bool) bool {
    if (!items_field(t)) return false;
    const si = t.data.struct_;
    const items = si.fields.items[si.field_index("items").!].ty;
    const how = phrasebook.written_here(items, f.name);
    var chain = false;
    if (how) |h| chain = h.starts_with("chains") and builtin_method(b, items, f.name) == null;
    // 带着条件的 count(|x| => …)、any、all：切片上的那几个
    if (args.len == 1 and args[0].data == .lambda and f.name in .{
        "count", "count_if", "any", "some", "all", "every", "none"
    }) {
        const own = switch (f.name) {
            "count", "count_if" => "count_where",
            "any", "some", "none" => "any",
            else => "all"
        };
        const xs = fmt.alloc_print(b.al(), $"{if (f.name == "none") "!" else ""}{n_text(b, f.base.span)}.items.{own}");
        rep(b, "S012", f.name_span, $"{tname(b, t)} has no method '{f.name}': write '{xs}(…)'");
        if (f.name != "none")
            fix(
                b, fmt.alloc_print(b.al(), $"write '.items.{own}'"), f.name_span,
                fmt.alloc_print(b.al(), $"items.{own}")
            );
        return true;
    }
    if (args.len == 1 and args[0].data is .lambda l and f.name in .{
        "remove_if", "removeIf", "erase_if", "delete_if", "remove_where", "removeAll", "remove_all", "reject"
    }) if (l.body) |body| { // 留下的正好反过来
        const text = n_text(b, args[0].span);
        const cut = (body.span.begin - args[0].span.begin) as usize;
        const test = text[cut..];
        const bare = test.strip_prefix("!") ?? "";
        const keep = if (bare.len == 0
            or bare.contains(" and ")
            or bare.contains(" or ")) fmt.alloc_print(b.al(), $"!({test})")
            else bare;
        const new = fmt.alloc_print(b.al(), $"retain({text[0..cut]}{keep})");
        rep(
            b, "S012", f.name_span,
            $"{tname(b, t)} has no method '{f.name}': 'retain' keeps the ones that fit, so the test turns round: '{new}'"
        );
        if (body.data != .block and !new.contains("\n"))
            fix(
                b,
                fmt.alloc_print(b.al(), $"write '{new}'"),
                .{ .begin = f.name_span.begin, .end = args[0].span.end + 1 },
                new
            );
        return true;
    };
    if (args.len == 1
            and f.name in .{ "extend", "extend_from_slice", "add_all", "addAll", "push_all", "append_all", "AddRange" }
            and method_of(b.x.c.w, t, "append_slice") != null) {
        const text = n_text(b, args[0].span);
        const new = fmt.alloc_print(b.al(), $"append_slice({if (args[0].data == .anon_init) "&" else ""}{text})");
        rep(
            b, "S012", f.name_span,
            $"{tname(b, t)} has no method '{f.name}': several go on the end with '{if (new.len < 60) new else "append_slice(xs)"}'"
        );
        fix(b, "write 'append_slice'", .{ .begin = f.name_span.begin, .end = args[0].span.end }, new[0 .. new.len - 1]);
        return true;
    }
    if (chains and !chain) return false;
    if (args.len == 0 and types.is_string(items) and f.name in .{
        "toString", "to_string", "str", "string", "as_str", "as_slice", "asSlice", "c_str", "ToString"
    }) { // 一段段接起来的文本：要的就是 .items
        const base = n_text(b, f.base.span);
        rep(
            b, "S012", f.name_span,
            $"{tname(b, t)} has no method '{f.name}': the text is '{base}.items' (gone when {base} is freed); '{base}.to_owned_slice()' hands it to the caller"
        );
        const call = b.at(f.name_span);
        b.x.c.guess("write '.items'", .{ .unit = call.unit, .begin = call.begin, .end = call.end + 2 }, "items");
        return true;
    }
    var name = if (chain) "" else f.name;
    if (!chain and builtin_method(b, items, name) == null) name = spelling.of_member(b.x.c, items, f.name, false);
    if (name == "sort" and args.len != 0) name = "sort_by"; // all.sort(|x, y| => x.n > y.n)
    if (name.len != 0 and builtin_method(b, items, name) != null) {
        rep(
            b, "S012", f.name_span,
            $"{tname(b, t)} has no method '{f.name}': its elements are in '.items' (a slice), write '.items.{name}(…)'"
        );
        const new = fmt.alloc_print(b.al(), $"items.{name}");
        const title = fmt.alloc_print(b.al(), $"write '.{new}'");
        const sure = name == f.name or f.name == "sort"; // sort 带着比较的 lambda：就是 sort_by
        if (sure) fix(b, title, f.name_span, new) else b.x.c.guess(title, b.at(f.name_span), new);
        return true;
    }
    const h = how ?? return false;
    rep(
        b, "S012", f.name_span,
        $"{tname(b, t)} has no method '{f.name}': its elements are in '.items' (a slice 'xs'), where {h}"
    );
    if (chain or h.starts_with("it's in std.core.seq") and args.len == 1 and args[0].data == .lambda)
        chain_from(b, &f, "seq.items(", ".items)"); // rows.filter(…) → seq.items(rows.items).filter(…)
    if (args.len == 0) for .{ start, at } in [_].{ []const u8, []const u8 }{ // list.first() → list.items[0]
        .{ "the first one is", "[0]" }, .{ "the last one is", "[^1]" }
    } {
        const new = fmt.alloc_print(b.al(), $"items{at}");
        if (h.starts_with(start))
            fix(
                b,
                fmt.alloc_print(b.al(), $"write '.{new}'"),
                .{ .begin = f.name_span.begin, .end = f.name_span.end + 2 },
                new
            );
    };
    return true;
}

// Rust / Java / C++ 里在可空的值、可能出错的值上调的方法（unwrap、expect、unwrap_or、is_some、is_none、is_ok……）：这里是运算符。
// 是的话说这里怎么写（换得过去的带改法：整个调用换掉；换成二元运算、又夹在别的式子中间时套上括号），给 true
pub fn unwrap_elsewhere(b: *Body, n: *ast.Node, base: *hir.Expr, f: ast.FieldExpr, c: ast.Call) bool {
    const opt = base.ty.data == .optional;
    if (!opt and base.ty.data != .error_union) return false;
    const cx = b.x.c;
    const recv = cx.span_text(b.at(f.base.span));
    const arg = if (c.args.len == 1) cx.span_text(b.at(c.args[0].span)) else "";
    var how: []const u8 = "";
    var new: []const u8 = "";
    var binary = true;
    switch (f.name) {
        "unwrap", "expect", "orElseThrow", "value" => {
            how = "taking the value out is written '.!' (it panics when there is none)";
            new = fmt.alloc_print(b.al(), $"{recv}.!");
            binary = false;
        },
        "unwrap_or", "orElse", "value_or", "getOrElse", "or_else" => {
            how = if (opt) "a value to use when it's null is written with '??': 'x ?? other'"
                else "a value to use instead of the error is written with 'catch': 'f() catch other'";
            if (arg.len != 0) new = fmt.alloc_print(b.al(), $"{recv} {if (opt) "??" else "catch"} {arg}");
        },
        "is_some", "isSome", "isPresent", "has_value", "is_ok", "isOk" => {
            if (opt) {
                how = "whether there is a value is a comparison with null: 'x != null'";
                new = fmt.alloc_print(b.al(), $"{recv} != null");
            }
        },
        "is_none", "isNone", "isEmpty", "is_err", "isErr" => {
            if (opt) {
                how = "whether it's empty is a comparison with null: 'x == null'";
                new = fmt.alloc_print(b.al(), $"{recv} == null");
            }
        },
        else => return false,
    }
    if (how.len == 0) // !T 上的 is_ok / is_err
        how = "whether it failed is found by handling it: 'f() catch |e| { … }', or 'if (f()) |v| { … } else |e| { … }'";
    rep(b, "S002", f.name_span, $"this is {tname(b, base.ty)}: {how}");
    if (new.len == 0) return true;
    // 换成二元运算时：两边紧挨着 = ( , ; ) return 的不用括号，夹在别的式子中间的套上
    const at = b.at(n.span);
    if (binary and at.unit < cx.w.prog.units.items.len) {
        const text = cx.w.prog.units.items[at.unit].text;
        const before = text[0..at.begin].trim_end();
        var after = at.end as usize;
        while (after < text.len and text[after] == ' ') after += 1;
        const opens = before.ends_with("=")
            or before.ends_with("(")
            or before.ends_with(",")
            or before.ends_with("return");
        const closes = after < text.len and (text[after] == ';' or text[after] == ')' or text[after] == ',');
        if (!opens or !closes) new = fmt.alloc_print(b.al(), $"({new})");
    }
    cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
    return true;
}

// xs.map(…)、it.collect(a)：链从 seq.items(xs)、seq.of(it) 起（start 是哪个）；一串上没有这个方法的不改
pub fn chain_from(b: *Body, f: *const ast.FieldExpr, start: []const u8, end: []const u8) void {
    const name = phrasebook.seq_method(f.name) ?? return;
    const at = b.at(f.base.span);
    const c = b.x.c;
    if (name != f.name) {
        c.w.fix(fmt.alloc_print(b.al(), $"write '{start}…).{name}'"), &.{
            .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = start },
            .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = end },
            .{ .span = b.at(f.name_span), .text = name }
        });
        return;
    }
    c.w.fix(fmt.alloc_print(b.al(), $"write '{start}…).{name}'"), &.{
        .{ .span = .{ .unit = at.unit, .begin = at.begin, .end = at.begin }, .text = start },
        .{ .span = .{ .unit = at.unit, .begin = at.end, .end = at.end }, .text = end }
    });
}

// 切片上的 .iter()：接着写链的从 seq.items(xs) 起，别的去掉就行
pub fn drop_iter(b: *Body, n: *ast.Node, f: *const ast.FieldExpr) void {
    const c = b.x.c;
    const at = b.at(n.span);
    const text = c.w.prog.units.items[at.unit].text;
    const recv = c.span_text(b.at(f.base.span));
    const new = if (text[at.end..].trim_start().starts_with(".")) fmt.alloc_print(b.al(), $"seq.items({recv})")
        else recv;
    c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
}

// m.entry(k).or_insert(v)（现在在 m.entry(k) 上）：m.get_or_put(a, k, v)
pub fn entry_to_get_or_put(b: *Body, n: *ast.Node, f: *const ast.FieldExpr, c: ast.Call) void {
    if (f.name != "entry" or c.args.len != 1) return;
    const cx = b.x.c;
    const at = b.at(n.span);
    const text = cx.w.prog.units.items[at.unit].text;
    const rest = text[at.end..];
    const from = if (rest.starts_with(".or_insert(")) ".or_insert(".len else return;
    var depth: i32 = 1;
    var i = from;
    while (i < rest.len and depth != 0) : (i += 1) {
        if (rest[i] in .{ '(', '[', '{' }) depth += 1;
        if (rest[i] in .{ ')', ']', '}' }) depth -= 1;
        if (rest[i] in .{ '"', '\'', ';' }) return; // 文字里可能有括号：不猜
    }
    if (depth != 0) return;
    const alloc = visible_allocator(b, mem_allocator(cx.w) ?? return) ?? return;
    const new = fmt.alloc_print(
        b.al(), $"get_or_put({alloc}, {cx.span_text(b.at(c.args[0].span))}, {rest[from..i - 1]})"
    );
    cx.fix(
        fmt.alloc_print(b.al(), $"write '{new}'"),
        .{ .unit = at.unit, .begin = f.name_span.begin, .end = at.end + i as u32 }, new
    );
}

// seq.items(xs).reduce(0, f)、JavaScript 的 reduce(f, 0)：带初值的是 fold(0, f)
pub fn reduce_to_fold(b: *Body, n: *ast.Node, func: *const hir.Function, args: []const *ast.Node) void {
    if (func.decl.name != "reduce" or args.len != 2 or !func.display.starts_with("Seq(") or n.data != .call) return;
    const callee = if (n.data.call.callee.data is .field x) x else return;
    const first: usize = if (args[0].data == .lambda) 1 else 0; // 初值是哪个
    const start = b.x.c.span_text(b.at(args[first].span));
    const f = b.x.c.span_text(b.at(args[1 - first].span));
    const new = fmt.alloc_print(b.al(), $"fold({start}, {f})");
    fix(
        b, fmt.alloc_print(b.al(), $"write '{new}'"), .{ .begin = callee.name_span.begin, .end = n.span.end }, new
    );
}

// ---------------------------------------------------------------- 格式串

// io.println("%d items", n)、io.print("{} items", .{n})（别的语言的格式串）：这里的值写在文本里面。
// 占位（%d、%s、%f……、{}、{d:.2}、{:>8}）和后面的值一一对得上时带改法。值可以是一个个参数，也可以是 Zig 的一个元组
pub fn format_call(b: *Body, n: *ast.Node, func: *const hir.Function, c: ast.Call) bool {
    var k: usize = 0; // 格式串是第几个：fmt.alloc_print(a, "…", …) 前面还有分配器
    while (k < c.args.len and c.args[k].data != .string_lit) k += 1;
    if (k > 1 or c.args.len < k + 2) return false;
    const cx = b.x.c;
    rep(
        b, "S010", n.span,
        $"'{func.display}' takes one text, with the values written inside it: '$\"n = {{n}}\"' (not a format and its arguments)"
    );
    var given = List(*ast.Node).init(b.al());
    defer given.deinit();
    if (c.args.len == k + 2 and c.args[k + 1].data is .anon_init items) {
        for it in items {
            if (it.name.len != 0) return true;
            given.push(it.value);
        }
    } else given.append_slice(c.args[k + 1 ..]);
    const new = interpolated(b, c.args[k], given.items) ?? return true;
    const whole = ast.Span{ .begin = c.args[k].span.begin, .end = c.args[^1].span.end };
    cx.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(whole), new);
    return true;
}

// 格式串（format 是一个字符串字面量）和它的几个值写成一个插值串；占位和值对不上、认不出的是 null
fn interpolated(b: *Body, format: *const ast.Node, given: []const *ast.Node) ?[]const u8 {
    const cx = b.x.c;
    const raw = cx.span_text(b.at(format.span));
    if (raw.len < 2 or raw[0] != '"' or raw[^1] != '"') return null;
    const inner = raw[1 .. raw.len - 1];
    var out = List(u8).init(b.al());
    defer out.deinit();
    var next: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        const rest = inner[i..];
        if (rest[0] == '\\') { // 转义照原样留着
            out.append_slice(rest[0..#min(2, rest.len)]);
            i += 2;
            continue;
        }
        if (rest.starts_with("{{") or rest.starts_with("}}")) { // 花括号自己；没有值的话不是插值，写一个就行
            out.append_slice(rest[0..if (given.len == 0) 1 else 2]);
            i += 2;
            continue;
        }
        if (rest.starts_with("%%")) {
            out.push('%');
            i += 2;
            continue;
        }
        var spec: []const u8 = "";
        var before: []const u8 = "";
        var width: usize = 0;
        if (rest[0] == '{') {
            const end = rest.index_of("}") ?? return null;
            if (!brace_spec(b, rest[1..end], &before, &spec)) return null;
            width = end + 1;
        } else if (rest[0] == '%') {
            width = format_spec(b, rest, &spec);
            if (width == 0) return null;
        } else if (rest[0] == '}') {
            return null;
        } else {
            out.push(rest[0]);
            i += 1;
            continue;
        }
        if (next >= given.len) return null;
        if (!put_value(b, &out, given[next], before, spec)) return null;
        next += 1;
        i += width;
    }
    if (next != given.len) return null;
    return fmt.alloc_print(b.al(), $"{if (given.len == 0) "" else "$"}\"{out.items}\"");
}

// 一个值写进插值串：文本的字面量直接写进去（里面有要转义的、花括号的不敢动，给 false），别的写成 {x:格式}
fn put_value(b: *Body, out: *List(u8), value: *const ast.Node, before: []const u8, spec: []const u8) bool {
    const text = b.x.c.span_text(b.at(value.span));
    if (value.data == .string_lit and spec.len == 0 and text.len >= 2 and text[0] == '"') {
        for x in text[1 .. text.len - 1] { if (x in .{ '\\', '{', '}', '"' }) return false; }
        out.append_slice(text[1 .. text.len - 1]);
        return true;
    }
    out.append_slice(fmt.alloc_print(b.al(), $"{before}{{{text}{if (spec.len == 0) "" else ":"}{spec}}}"));
    return true;
}

// 别的语言里往外写字的函数：整条路径 → 这里的哪个。format：头一个实参是格式串；不然几个值用空格隔开。
// skip：前面有几个实参不是要写的（fprintf 的流）
const Print = struct { names: []const []const u8, ours: []const u8, format: bool = false, skip: usize = 0 };
const prints = [_]Print{
    .{
        .names = &.{ "printf", "fmt.Printf", "System.out.printf", "std.printf", "io.printf" },
        .ours = "io.print",
        .format = true
    },
    .{ .names = &.{ "fprintf", "fmt.Fprintf" }, .ours = "io.print", .format = true, .skip = 1 },
    .{
        .names = &.{
            "print", "println", "puts", "echo", "fmt.Println", "console.log", "console.info", "System.out.println",
            "Console.WriteLine"
        },
        .ours = "io.println"
    },
    .{ .names = &.{ "fmt.Print", "System.out.print", "Console.Write" }, .ours = "io.print" },
    .{ .names = &.{ "console.error", "console.warn", "System.err.println", "eprintln" }, .ours = "io.eprintln" },
    .{ .names = &.{"eprint"}, .ours = "io.eprint" },
    .{ .names = &.{"fmt.Sprintf"}, .ours = "fmt.alloc_print", .format = true }
};

/// 没有的函数是别的语言里往外写字的（printf("%d\n", n)、fmt.Println(a, b)、console.log(x)）：说这里怎么写，
/// 值对得上的带改法——都写成一个插值串。报了是 true
pub fn print_elsewhere(b: *Body, n: *ast.Node, c: ast.Call) bool {
    const path = n_text(b, c.callee.span);
    for way in prints {
        if (!way.names.contains(path)) continue;
        const how = if (way.ours == "fmt.alloc_print") "text with values in it is 'fmt.alloc_print(a, $\"…{x}…\")' (import std.core.fmt)"
            else "printing is 'io.println(…)' (import std.io); values go in an interpolated string, '$\"{x}\"'";
        rep(b, "S001", c.callee.span, $"unknown function '{path}': {how}");
        if (c.args.len < way.skip) return true;
        const args = c.args[way.skip..];
        var ours = way.ours;
        if (way.skip == 1) ours = switch (n_text(b, c.args[0].span)) {
            "stdout", "os.Stdout" => "io.print", "stderr", "os.Stderr" => "io.eprint", else => return true
        };
        var text: []const u8 = "\"\"";
        if (way.format) {
            if (args.len == 0 or args[0].data != .string_lit) return true;
            text = interpolated(b, args[0], args[1..]) ?? return true;
        } else if (args.len == 1 and args[0].data in .{ .string_lit, .istring }) {
            text = n_text(b, args[0].span);
        } else if (args.len != 0) {
            var out = List(u8).init(b.al());
            defer out.deinit();
            for v, i in args, [0..) {
                if (i != 0) out.push(' ');
                if (!put_value(b, &out, v, "", "")) return true;
            }
            text = fmt.alloc_print(b.al(), $"$\"{out.items}\"");
        }
        if (ours == "fmt.alloc_print") {
            const alloc = mem_allocator(b.x.c.w);
            const who = (if (alloc) |a| visible_allocator(b, a) else null) ?? "mem.c_allocator()";
            text = fmt.alloc_print(b.al(), $"{who}, {text}");
        }
        const new = fmt.alloc_print(b.al(), $"{ours}({text})");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        return true;
    }
    return false;
}

// {} 里面写的：Zig 的 d、s、any、x、d:.2、x:0>8，Rust 的 :?、:>8、:#x。换成这里的格式，写在前面的 0x 另给；认不出的给 false
pub fn brace_spec(b: *Body, s: []const u8, before: *[]const u8, spec: *[]const u8) bool {
    const colon = s.index_of(":");
    const kind = if (colon) |k| s[0..k] else s;
    var rest = if (colon) |k| s[k + 1 ..] else "";
    const tail = switch (kind) {
        "", "d", "s" => "", "any", "?" => "?", "x", "X", "b", "o", "c" => kind, "u" => "c",
        else => return false
    };
    if (rest.index_of("#")) |k| { // {:#x}、{:#?}
        if (k + 2 != rest.len or rest[^1] not in .{ 'x', 'X', 'b', 'o', '?' }) return false;
        before.* = switch (rest[^1]) { 'b' => "0b", 'o' => "0o", '?' => "", else => "0x" };
        rest = fmt.alloc_print(b.al(), $"{rest[0..k]}{rest[k + 1 ..]}");
    }
    if (tail == "?" and rest.len != 0) return false;
    spec.* = fmt.alloc_print(b.al(), $"{rest}{tail}");
    return true;
}

// s 以 % 开头：printf 的一个占位（%d、%-8s、%05.2f、%lu、%x，Go 的 %v、%q）占几个字节，这里的格式放进 spec；认不出是 0
fn format_spec(b: *Body, s: []const u8, spec: *[]const u8) usize {
    var i: usize = 1;
    var left = false;
    var zero = false;
    while (i < s.len and s[i] in .{ '-', '0', '+', '#', ' ' }) : (i += 1) {
        left = left or s[i] == '-';
        zero = zero or s[i] == '0';
    }
    const from = i;
    while (i < s.len and ascii.is_digit(s[i])) i += 1;
    const width = s[from..i];
    var more: []const u8 = "";
    if (i < s.len and s[i] == '.') {
        const dot = i;
        i += 1;
        while (i < s.len and ascii.is_digit(s[i])) i += 1;
        more = s[dot..i];
    }
    while (i < s.len and s[i] in .{ 'l', 'z', 'h', 'j', 't' }) i += 1;
    if (i >= s.len) return 0;
    const kind = switch (s[i]) {
        'd', 'i', 'u', 's', 'g', 'v', 'p' => "", 'x' => "x", 'X' => "X", 'o' => "o", 'b' => "b", 'c' => "c", 'q' => "?",
        'f', 'F' => "",
        else => return 0
    };
    if (s[i] in .{ 'f', 'F' } and more.len == 0) more = ".6"; // C 的 %f 写六位小数
    const pad = if (width.len == 0) "" else if (left) "<" else if (zero) "0>" else ">";
    spec.* = fmt.alloc_print(b.al(), $"{pad}{width}{more}{kind}");
    return i + 1;
}

// ---------------------------------------------------------------- 分配器

// 差在分配器上（m.put("a", 1) 少了头一个；PriorityQueue(T).init(a, less) 多了头一个）：带上改法
pub fn offer_allocator(b: *Body, n: *ast.Node, func: *hir.Function, args: []*ast.Node, first: usize, want: usize) void {
    if (offer_lead(b, n, func, args, first)) return;
    const alloc = mem_allocator(b.x.c.w) ?? return;
    const params = func.ty.!.data.function.params;
    if (n.data != .call or n.data.call.args.len != args.len) return;
    if (args.len != want + 1 or args[0].data != .ident) return;
    const l = any_local(b, args[0].data.ident) ?? return;
    if (l.ty != alloc) return;
    for p in params[first..] { if (p == alloc) return; }
    const end = if (args.len > 1) args[1].span.begin else args[0].span.end;
    fix(b, "drop the allocator (it isn't taken here)", .{ .begin = args[0].span.begin, .end }, "");
}

/// m.get(k, 0)（Python、Java 的 getOrDefault）：没有时给什么写在 ?? 后面，(m.get(k) ?? 0)
pub fn get_or(b: *Body, n: *ast.Node, func: *hir.Function, args: []*ast.Node, want: usize) void {
    const sig = func.ty ?? return;
    if (func.decl.name != "get" or args.len != want + 1 or want == 0 or n.data != .call
            or sig.data.function.ret.data != .optional)
        return;
    const callee = n_text(b, n.data.call.callee.span);
    const new = fmt.alloc_print(
        b.al(), $"({callee}({n_text(b, args[0].span.to(args[want - 1].span))}) ?? {n_text(b, args[want].span)})"
    );
    fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
}

/// 少的是最前面的 Io、分配器（call_hints.bsl 的 lead_missing）：补上
pub fn offer_lead(b: *Body, n: *ast.Node, func: *hir.Function, args: []*ast.Node, first: usize) bool {
    const ps = func.decl.params;
    if (first >= ps.len or n.data != .call or n.data.call.args.len != args.len) return false;
    const x = lead_missing(b, n, ps[first..], args) ?? return false;
    const last = x.at >= args.len; // 后面没有了：写在 ) 前面
    const at = if (last) n.span.end - 1 else args[x.at].span.begin;
    const text = if (!last) fmt.alloc_print(b.al(), $"{x.text}, ")
        else if (args.len == 0) x.text
        else fmt.alloc_print(b.al(), $", {x.text}");
    fix(
        b, fmt.alloc_print(b.al(), $"pass '{x.text}'{if (last) "" else if (x.at == 0) " first" else " after it"}"),
        .{ .begin = at, .end = at }, text
    );
    return true;
}

// 调用 n 少了分配器：装着接收者的那个结构体自己有的（self.names.put(k, v) 的 self.a、bank.accounts 的 bank.a）最准——
// 旁边的参数 a 常常是一次请求的区，拿它给活得久的表要内存，请求完了表就悬空（2026-12-28 写缓存代理时踩过）；没有的用看得见的
pub fn allocator_for(b: *Body, n: *ast.Node, alloc: *Type) ?[]const u8 {
    return held_beside(b, n, |t| => t == alloc) ?? visible_allocator(b, alloc);
}

/// 同 allocator_for，找的是 Io：self.file.close() 旁边的 self.fs、参数里的 io
pub fn io_for(b: *Body, n: *ast.Node) ?[]const u8 {
    const is_io = |t: *Type| => tname(b, t).ends_with("Io") and t.data == .interface_;
    return held_beside(b, n, is_io) ?? visible(b, is_io);
}

fn held_beside(b: *Body, n: *ast.Node, fits: Fn(*Type) bool) ?[]const u8 {
    const f = if (n.data is .call c) (if (c.callee.data is .field x) x else return null) else return null;
    const held = if (f.base.data is .field x) x else return null;
    const t0 = path_type(b, held.base) ?? return null;
    const t = if (t0.data is .pointer p) p.elem else t0;
    if (t.data != .struct_) return null;
    for x in t.data.struct_.fields.items {
        if (fits(x.ty)) return fmt.alloc_print(b.al(), $"{b.x.c.span_text(b.at(held.base.span))}.{x.name}");
    }
    return null;
}

/// 这里看得见的分配器怎么写：Allocator 类型的局部变量，或者 self 里这样的字段；没有是 null
pub fn visible_allocator(b: *Body, alloc: *Type) ?[]const u8 {
    return visible(b, |t| => t == alloc);
}

/// 这里看得见的、自己会拼一段字的东西：它的 text 收 $"…"、给一段字（http.Request、界面库的 Cx：字放在它自己的内存里）
pub fn text_maker(b: *Body) ?[]const u8 {
    return visible(b, |t| => {
        const of = if (t.data is .pointer x) x.elem else t;
        const m = method_of(b.x.c.w, of, "text") ?? return false;
        const f = (m.ty ?? return false).data.function;
        return f.params.len == 2 and is_interp(f.params[1]) and types.is_string(f.ret);
    });
}

fn visible(b: *Body, fits: Fn(*Type) bool) ?[]const u8 {
    var p: ?*Body = b;
    while (p) |o| {
        var i = o.names.items.len;
        while (i > 0) {
            i -= 1;
            const l = o.names.items[i].local;
            if (l.hidden) continue;
            if (fits(l.ty)) return l.name;
            if (l.name == "self") if (field_that(b, l, fits)) |x| return x;
        }
        p = o.parent;
    }
    // 都没有：看得见的东西里装着的（repo.a）
    p = b;
    while (p) |o| {
        for *n in o.names.items {
            const l = n.local;
            if (l.hidden or l.name.starts_with("__")) continue;
            if (field_that(b, l, fits)) |x| return x;
        }
        p = o.parent;
    }
    return null;
}

fn field_that(b: *Body, l: *const hir.Local, fits: Fn(*Type) bool) ?[]const u8 {
    const of = if (l.ty.data is .pointer x) x.elem else l.ty;
    if (of.data != .struct_) return null;
    for f in of.data.struct_.fields.items {
        if (f.name.len != 0 and fits(f.ty)) return fmt.alloc_print(b.al(), $"{l.name}.{f.name}");
    }
    return null;
}

// 别的语言里是方法、这里是运算符的（类型自己定了那个运算符）；改几个字段拷一份的
fn operator_for(b: *Body, t: *Type, f: *const ast.FieldExpr, args: []*ast.Node) ?[]const u8 {
    if (args.len != 1) return null;
    const left = n_text(b, f.base.span);
    const right = n_text(b, args[0].span);
    if (t.data == .struct_ and args[0].data == .anon_init
            and f.name in .{ "with", "copy_with", "copyWith", "replace", "update", "copy" }) {
        const inner = right.strip_prefix(".{") ?? return null;
        const fields = (inner.strip_suffix("}") ?? return null).trim();
        return fmt.alloc_print(b.al(), $"{tname(b, t)}{{ ..{left}, {fields} }}");
    }
    const op = switch (f.name) {
        "add", "plus" => "+",
        "sub", "minus", "subtract" => "-",
        "mul", "times", "multiply" => "*",
        "div", "divide" => "/",
        "equals", "eq", "is_equal", "isEqual", "equal", "isSame" => "==",
        "before", "is_before", "isBefore", "lt", "less_than", "is_less_than" => "<",
        "after", "is_after", "isAfter", "gt", "greater_than", "is_greater_than" => ">",
        else => return null,
    };
    const defined = fmt.alloc_print(b.al(), $"operator{if (op == ">") "<" else op}");
    if (!(t.named() ?? return null).ops.contains(defined)) return null;
    return fmt.alloc_print(b.al(), $"{left} {op} {right}");
}

pub fn method_of_any(b: *Body, t: *Type, name: []const u8) bool {
    return method_of(b.x.c.w, t, name) != null or (t.named() ?? return false).generic_fns.contains(name);
}

// 多给了实参：旁边有个名字多一截（_by、_with）、正好收这么多的（xs.sort(|x, y| => …) 是 sort_by），说它
pub fn taking(b: *Body, m: *Checker, owner: ?*Type, name: []const u8, n: usize) ?[]const u8 {
    for tail in ([_][]const u8{ "_by", "_with", "_text" }) {
        const other = fmt.alloc_print(b.al(), $"{name}{tail}");
        const decl: ?*const ast.FnDecl = if (owner) |t| (if (method_of(b.x.c.w, t, other)) |x| x.decl
            else if (t.named()) |nd| nd.generic_fns.get(other) else null)
            else if (m.syms.get(other)) |i| (if (m.symbols.items[i].decl) |d| (if (d.data is .fn_decl f) f else null)
                else null)
            else null;
        if (decl) |d| if (d.params.len == n) return other;
    }
    return null;
}

// base 是个函数、同一个模块里还有名字拿它打头的 pub 函数（crc32 → crc32_update）：怎么说；不是的给 null
fn function_family(b: *Body, base: *hir.Expr) ?[]const u8 {
    const func = switch (base.data) {
        .fn_ref => |x| x,
        .make_closure => |m| m.func.thunk_of ?? return null,
        else => return null,
    };
    const own = func.decl.name;
    var list: []const u8 = "";
    for *s in b.x.c.w.mods[func.unit].symbols.items {
        const rest = s.name.strip_prefix(own) ?? continue;
        if (!s.is_pub or !rest.starts_with("_")) continue;
        list = fmt.alloc_print(b.al(), $"{list}{if (list.len == 0) "" else ", "}'{s.name}'");
    }
    if (list.len == 0) return null;
    return fmt.alloc_print(
        b.al(), $"'{own}' is a function, not a type: it's called at once, '{own}(…)'; next to it is {list}"
    );
}
