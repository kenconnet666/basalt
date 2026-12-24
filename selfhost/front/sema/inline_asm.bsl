// 内联汇编 #asm（syntax.md 第 19.3 节）

import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .hir;
import .code_index;

// #asm("模板", .{ .out = .{ "=r", T }, .in = .{ .{ "r", x }, … }, .clobber = .{ "memory", … }, .pure = true })（syntax.md 第 19.3 节）：
// 约束串照 LLVM（同 GCC / Clang）；模板里 {0}、{1:w} 是第几个操作数（先输出、后输入，同 LLVM 的编号），{{ }} 是花括号本身，$ 照写；
// 不写 .pure = true 的都有副作用（优化器不删、不挪），pure 的要有输出
pub fn inline_asm(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const usage = "'#asm' takes the template and '.{ .out = .{ \"=r\", T }, .in = .{ .{ \"r\", x }, … }, .clobber = .{ \"memory\" }, .pure = true }'";
    if (args.len == 0 or args.len > 2) {
        rep(b, "S010", s, $"{usage}");
        return error_expr(b, s);
    }
    b.own_braces = true; // 模板里的 {0}、{x} 是操作数
    const t = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
    b.own_braces = false;
    if (t.data != .str) {
        if (!is_err(t.ty)) rep(b, "S019", args[0].span, $"'#asm' takes the template as a string known at compile time");
        return error_expr(b, s);
    }
    var out: *Type = tt.void_t;
    var cons = RawList([]const u8){};
    defer cons.deinit(b.al());
    var ins = RawList(*hir.Expr){};
    var clobbers = RawList([]const u8){};
    defer clobbers.deinit(b.al());
    var no_effects = false;
    if (args.len == 2) {
        if (args[1].data != .anon_init) {
            rep(b, "S010", args[1].span, $"{usage}");
            return error_expr(b, s);
        }
        for it in args[1].data.anon_init {
            const v = it.value;
            if (b.x.c.w.opts.index != null and it.name.len != 0)
                code_index.index_builtin(
                    b.x.c,
                    b.at(it.name_span),
                    fmt.alloc_print(b.al(), $".{it.name} (#asm: {asm_option_doc(it.name)})"),
                    .field,
                    .{}
                ); // LSP：选项名着色、悬停
            if (it.name == "out") { // .{ "=r", u32 }
                const pair = asm_pair(b, v, usage) ?? return error_expr(b, s);
                if (!pair.c.starts_with("=")) {
                    rep(b, "S010", pair.c_span, $"an output's constraint starts with '=': '=r', '={{r0}}'");
                    return error_expr(b, s);
                }
                out = resolve_type(b.ctx(), pair.v);
                if (is_err(out)) return error_expr(b, s);
                if (!asm_operand_ok(out)) {
                    rep(
                        b, "S002", pair.v.span,
                        $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, out)}"
                    );
                    return error_expr(b, s);
                }
                cons.insert(b.al(), 0, pair.c);
            } else if (it.name == "in") { // .{ .{ "r", x }, … }
                if (v.data != .anon_init) {
                    rep(b, "S010", v.span, $"{usage}");
                    return error_expr(b, s);
                }
                for x in v.data.anon_init {
                    const pair = asm_pair(b, x.value, usage) ?? return error_expr(b, s);
                    var a = check(b, pair.v, null);
                    if (is_err(a.ty)) return error_expr(b, s);
                    // 函数当输入（"X"：模板里 bl {0}）：按 C 的函数指针 *fn 给，同普通函数能直接给 *fn（@naked 的汇编调别的函数，LTO 看得见这个引用）
                    const callee = a.ty.data == .closure;
                    if (callee) a = expr(b, pair.v, tt.pointer(a.ty.data.closure, false, false, false));
                    // 裸函数没有栈帧：参数还在调用约定放的寄存器里，输入只能是函数或者常量（同 clang 的 naked 不许引用参数）
                    if (!callee and b.func != null and b.func.!.naked) {
                        const k = ct_known(a);
                        if (k.data != .int and k.data != .float and k.data != .bool_) {
                            rep(
                                b, "S025", pair.v.span,
                                $"a '@naked' function's '#asm' inputs are functions or constants: its parameters are still in the registers the calling convention put them in"
                            );
                            return error_expr(b, s);
                        }
                    }
                    if (a.ty.is_untyped()) {
                        rep(b, "S026", pair.v.span, $"an '#asm' input needs a typed value: write '3 as u32'");
                        return error_expr(b, s);
                    }
                    if (!asm_operand_ok(a.ty)) {
                        rep(
                            b, "S002", pair.v.span,
                            $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, a.ty)}"
                        );
                        return error_expr(b, s);
                    }
                    cons.push(b.al(), pair.c);
                    ins.push(b.al(), a);
                }
            } else if (it.name == "clobber") { // .{ "memory", "cc", "r0" }
                if (v.data != .anon_init) {
                    rep(b, "S010", v.span, $"{usage}");
                    return error_expr(b, s);
                }
                for x in v.data.anon_init {
                    const c = ct_known(expr(b, x.value, tt.slice(tt.u8_t(), true)));
                    if (c.data != .str) {
                        if (!is_err(c.ty))
                            rep(
                                b, "S019", x.value.span,
                                $"a clobber is a string known at compile time: \"memory\", \"cc\", \"r0\""
                            );
                        return error_expr(b, s);
                    }
                    clobbers.push(b.al(), fmt.alloc_print(b.al(), $"~{{{c.data.str}}}"));
                }
            } else if (it.name == "pure") {
                const p = ct_known(expr(b, v, tt.bool_t));
                if (p.data != .bool_) {
                    if (!is_err(p.ty)) rep(b, "S019", v.span, $"'.pure' is true or false known at compile time");
                    return error_expr(b, s);
                }
                no_effects = p.data.bool_;
            } else {
                rep(b, "S010", v.span, $"{usage}");
                return error_expr(b, s);
            }
        }
    }
    if (no_effects and out.data == .void_) {
        rep(b, "S010", s, $"a pure '#asm' needs an output ('.out'): one without an output would be removed");
        return error_expr(b, s);
    }
    const operands = ins.items.len + (if (out.data == .void_) 0 else 1);
    const template = asm_template(b, t.data.str, operands, args[0].span) ?? return error_expr(b, s);
    for c in clobbers.items { cons.push(b.al(), c); }
    const constraints = cons.items.join(b.al(), ",");
    return mk(b, out, s, .{ .asm = .{
        .template,
        .constraints,
        .args = ins.to_owned_slice(b.al()),
        .side_effects = !no_effects
    } });
}

// #asm 的选项（悬停的说明）
fn asm_option_doc(name: []const u8) []const u8 {
    if (name == "out") return "the output, .{ \"=r\", T }";
    if (name == "in") return "the inputs, .{ .{ \"r\", value }, … }";
    if (name == "clobber") return "registers and memory it changes, .{ \"memory\", \"cc\" }";
    if (name == "pure") return "no side effects: removable when the output isn't used";
    return "unknown option";
}

const AsmPair = struct { c: []const u8, c_span: ast.Span, v: *ast.Node };

// .{ "约束", 值或类型 }
fn asm_pair(b: *Body, n: *ast.Node, usage: []const u8) ?AsmPair {
    if (n.data != .anon_init or n.data.anon_init.len != 2) {
        rep(b, "S010", n.span, $"{usage}");
        return null;
    }
    const its = n.data.anon_init;
    const c = ct_known(expr(b, its[0].value, b.tt().slice(b.tt().u8_t(), true)));
    if (c.data != .str) {
        if (!is_err(c.ty))
            rep(
                b, "S019", its[0].value.span,
                $"an '#asm' constraint is a string known at compile time: \"r\", \"=r\", \"{{r0}}\""
            );
        return null;
    }
    return .{ .c = c.data.str, .c_span = its[0].value.span, .v = its[1].value };
}

fn asm_operand_ok(t: *Type) bool {
    return t.is_int() or t.is_float() or t.data == .pointer or t.data == .vector;
}

// {0}、{1:w} → $0、${1:w}；{{ }} → { }；$ → $$（LLVM 的内联汇编里 $ 起头的是操作数）
fn asm_template(b: *Body, src: []const u8, operands: usize, span: ast.Span) ?[]const u8 {
    var out = RawList(u8){};
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '$') {
            out.append_slice(b.al(), "$$");
            i += 1;
        } else if (ch == '{' and i + 1 < src.len and src[i + 1] == '{') {
            out.push(b.al(), '{');
            i += 2;
        } else if (ch == '}' and i + 1 < src.len and src[i + 1] == '}') {
            out.push(b.al(), '}');
            i += 2;
        } else if (ch == '{') {
            const rel = src[i..].index_of_byte('}');
            if (rel == null) {
                rep(b, "S010", span, $"'#asm': '{{' without '}}' in the template (write '{{{{' for a brace)");
                return null;
            }
            const close = i + rel;
            const inside = src[i + 1 .. close];
            const colon = inside.index_of_byte(':');
            const num = if (colon != null) inside[0..colon] else inside;
            const k = fmt.parse_int(usize, num, 10) catch {
                rep(b, "S010", span, $"'#asm': '{{{inside}}}' in the template isn't an operand: '{{0}}', '{{1:w}}'");
                return null;
            };
            if (k >= operands) {
                rep(
                    b, "S010", span,
                    $"'#asm': the template uses operand {k}, there are {operands} (outputs first, then inputs)"
                );
                return null;
            }
            if (colon != null) {
                out.append_slice(b.al(), "${");
                out.append_slice(b.al(), inside);
                out.push(b.al(), '}');
            } else {
                out.push(b.al(), '$');
                out.append_slice(b.al(), num);
            }
            i = close + 1;
        } else if (ch == '}') {
            rep(b, "S010", span, $"'#asm': '}}' without '{{' in the template (write '}}}}' for a brace)");
            return null;
        } else {
            out.push(b.al(), ch);
            i += 1;
        }
    }
    return out.to_owned_slice(b.al());
}
