//*
运算符（syntax.md 第 9 节）：operator+ 这些声明登记到它们的类型上，模块里的、import 进来的也认；签名对不对在这里查。
*//

import std.core.fmt;
import std.core.collections.{List};
import basalt.syntax.ast;
import .types;

// import m.{operator∪}：m 里要有 pub 的（自己写的，或者 pub import 转出的）；target 指到第一份（LSP 的跳转）
pub fn op_import(x: Ctx, s: *Symbol) void {
    const c = x.c;
    if (s.unit == no_unit) return; // 路径没找到，报过了
    s.target = op_target(c.w, &c.w.mods[s.unit], s.member, 0);
    if (s.target == null)
        c.err(
            "S012", s.span,
            fmt.alloc_print(c.al(), $"module '{c.w.prog.units.items[s.unit].prefix}' has no pub '{s.member}'")
        );
}

fn op_target(w: *World, m: *Checker, name: []const u8, depth: u32) ?*Symbol {
    const list = m.ops.get_ptr(name) ?? return null;
    for i in list.items {
        const s = &m.symbols.items[i];
        if (!s.is_pub) continue;
        if (s.kind == .fn_) return s;
        if (s.kind == .alias and s.unit != no_unit and depth < 8) {
            if (op_target(w, &w.mods[s.unit], s.member, depth + 1)) |t| return t;
        }
    }
    return null;
}

// 模块里同一个运算符写了几份时符号名带参数的类型（同 name_overloads；只有一份的不带）
pub fn name_module_ops(c: *Checker) void {
    var it = c.ops.iter();
    while (it.next()) |e| {
        var n: usize = 0;
        for i in e.value.items {
            const s = &c.symbols.items[i];
            if (s.kind == .fn_ and s.func != null) n += 1;
        }
        if (n < 2) continue;
        for i in e.value.items {
            const s = &c.symbols.items[i];
            if (s.kind != .fn_) continue;
            const func = s.func ?? continue;
            var k = List(u8).init(c.al());
            for p, j in func.ty.!.data.function.params, [0..) {
                if (j != 0) k.push(',');
                k.append_slice(types.type_key(c.al(), p));
            }
            func.symbol = fmt.alloc_print(c.al(), $"{func.symbol}({k.items})");
            k.deinit();
        }
    }
}

pub fn is_operator_name(name: []const u8) bool {
    if (name.len <= 8 or !name.starts_with("operator")) return false;
    const ch = name[8];
    return !((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_');
}

const OpWord = struct { op: []const u8, word: []const u8 };

const op_words = [_]OpWord{
    .{ .op = "+", .word = "add" },
    .{ .op = "-", .word = "sub" },
    .{ .op = "*", .word = "mul" },
    .{ .op = "/", .word = "div" },
    .{ .op = "%", .word = "rem" },
    .{ .op = "==", .word = "eq" },
    .{ .op = "!=", .word = "ne" },
    .{ .op = "<", .word = "lt" },
    .{ .op = "<=", .word = "le" },
    .{ .op = ">", .word = "gt" },
    .{ .op = ">=", .word = "ge" },
    .{ .op = "&", .word = "band" },
    .{ .op = "|", .word = "bor" },
    .{ .op = "^", .word = "bxor" },
    .{ .op = "~", .word = "bnot" },
    .{ .op = "<<", .word = "shl" },
    .{ .op = ">>", .word = "shr" },
    .{ .op = "[]", .word = "index" },
    .{ .op = "[..]", .word = "slice" },
    .{ .op = "+=", .word = "add_assign" },
    .{ .op = "-=", .word = "sub_assign" }, .{ .op = "*=", .word = "mul_assign" }, .{ .op = "/=", .word = "div_assign" },
    .{ .op = "%=", .word = "rem_assign" },
    .{ .op = "&=", .word = "band_assign" },
    .{ .op = "|=", .word = "bor_assign" },
    .{ .op = "^=", .word = "bxor_assign" },
    .{ .op = "<<=", .word = "shl_assign" },
    .{ .op = ">>=", .word = "shr_assign" },
};

// 符号运算符（syntax.md 第 6.4 节）：没有内建的意思（** 只对数有），写在类型里，也能写成模块函数、import 了才生效
const symbol_ops = [_]OpWord{
    .{ .op = "**", .word = "pow" },       .{ .op = "<|", .word = "pipe_left" }, .{ .op = "<|>", .word = "alt" },
    .{ .op = "~>", .word = "seq" },       .{ .op = "<>", .word = "combine" },   .{ .op = "<+>", .word = "plus" },
    .{ .op = "<*>", .word = "apply" },    .{ .op = "∘", .word = "compose" },    .{ .op = "⊗", .word = "otimes" },
    .{ .op = "⊕", .word = "oplus" },      .{ .op = "⊙", .word = "odot" },       .{ .op = "×", .word = "times" },
    .{ .op = "⋅", .word = "cdot" },       .{ .op = "∪", .word = "union" },      .{ .op = "∩", .word = "intersect" },
    .{ .op = "∈", .word = "elem" },       .{ .op = "∉", .word = "not_elem" },   .{ .op = "⊂", .word = "subset" },
    .{ .op = "⊆", .word = "subset_eq" },  .{ .op = "⊃", .word = "superset" },   .{ .op = "⊇", .word = "superset_eq" },
    .{ .op = "≈", .word = "approx" },     .{ .op = "≡", .word = "equiv" },
};

pub fn symbol_op(op: []const u8) bool {
    for e in symbol_ops {
        if (e.op == op) return true;
    }
    return false;
}

// operator 后面的写法 → 它是哪种运算（复合赋值的以 _assign 结尾）；不能重载的给 null
fn op_word(op: []const u8, nparams: usize) ?[]const u8 {
    if (op == "-" and nparams == 1) return "neg";
    for e in op_words {
        if (e.op == op) return e.word;
    }
    for e in symbol_ops {
        if (e.op == op) return e.word;
    }
    return null;
}

// 类型里的 operator 函数：查写法和参数个数、登记进 ops（同一个运算符按参数的类型能写几份，一样的参数写两次报 S003）
pub fn add_operator(x: Ctx, t: *Type, f: *ast.FnDecl) void {
    const nd = t.named().!;
    const op = f.name[8..];
    const np = f.params.len;
    const word = op_word(op, np);
    if (word == null) {
        if (op == "|>") {
            report_in(x, "S005", f.name_span, $"'|>' is built in ('x |> f(a)' is 'f(x, a)'); it can't be overloaded");
        } else {
            report_in(
                x, "S005", f.name_span,
                $"'{f.name}' can't be overloaded (only arithmetic, bitwise, comparison, '[]', '[..]', compound assignment and the symbol operators such as '⊗' '∪' '**'); write a method"
            );
        }
        return;
    }
    const want: usize = if (op == "~") 1 else if (op == "[..]") 3 else 2;
    const count_ok = if (op == "-") np == 1 or np == 2 else if (op == "[]") np >= 2 else np == want;
    if (!count_ok) {
        const what: []const u8 = if (op == "[]") "self and at least one index"
            else if (op == "-") "one or two parameters"
            else if (want == 1) "1 parameter"
            else fmt.alloc_print(x.al(), $"{want} parameters");
        report_in(x, "S010", f.name_span, $"'{f.name}' takes {what}");
        return;
    }
    for p in f.params {
        if (!compile_time_param(p)) continue;
        report_in(
            x, "S005", p.span, $"an operator can't take a compile-time parameter: nothing passes it in 'a {op} b'"
        );
        return;
    }
    for p in f.params {
        if (!has_infer(p.ty)) continue;
        if (nd.ops.get_ptr(f.name) == null) nd.ops.put(x.al(), f.name, .{});
        nd.generic_ops.push(x.al(), f);
        return;
    }
    const func = new_function(x, f, t, true);
    func.symbol = fmt.alloc_print(x.al(), $"{nd.name}.{f.name}"); // 写的名字（Vec3.operator+）：和同名的方法分开
    resolve_signature(x.c.w, func);
    const sig = func.ty.!.data.function;
    if (word.ends_with("_assign")) {
        const ok = sig.params.len > 0
            and sig.params[0].data == .pointer
            and sig.params[0].data.pointer.elem == t
            and !sig.params[0].data.pointer.is_const
            and sig.ret.data == .void_;
        if (!ok) {
            report_in(
                x, "S002", f.name_span,
                $"'{f.name}' changes the value in place: it takes '*{nd.display}' first and returns void"
            );
            return;
        }
    }
    if (nd.ops.get_ptr(f.name) == null) nd.ops.put(x.al(), f.name, .{});
    const list = nd.ops.get_ptr(f.name).!;
    for g in list.items {
        if (same_types(g.ty.!.data.function.params, sig.params)) {
            report_in(
                x, "S003", f.name_span, $"'{f.name}' with these parameter types is declared twice in '{nd.display}'"
            );
            x.c.note(x.c.at(g.decl.name_span), "the other one is here");
            return;
        }
    }
    list.push(x.al(), func);
}

fn same_types(l: []*Type, r: []*Type) bool {
    if (l.len != r.len) return false;
    for a, b in l, r {
        if (a != b) return false;
    }
    return true;
}

// 同一个运算符写了几份时符号名带参数的类型：Vec3.mul(Vec3,f32)（只有一份的不带）
pub fn name_overloads(x: Ctx, t: *Type) void {
    var it = t.named().!.ops.iter();
    while (it.next()) |e| {
        if (e.value.items.len < 2) continue;
        for func in e.value.items {
            var k = List(u8).init(x.al());
            for p, i in func.ty.!.data.function.params, [0..) {
                if (i != 0) k.push(',');
                k.append_slice(types.type_key(x.al(), p));
            }
            func.symbol = fmt.alloc_print(x.al(), $"{func.symbol}({k.items})");
            k.deinit();
        }
    }
}
