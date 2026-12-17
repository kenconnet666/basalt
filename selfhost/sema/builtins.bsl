//*
内建（syntax.md 第 11 节的表，同 C++ 的 check/meta.cpp、vectors.cpp）：常用的一组、原子和提示和类型自省、向量和矩阵。
*//

import std.core.mem;
import std.core.atomic.{Order};
import std.core.text.{LineIndex};
import std.core.fmt;
import std.io;
import std.core.collections.{List};
import ..syntax.ast;
import ..syntax.lexer.{tok_text};
import ..syntax.doc;
import .hir;
import .types;
import .code_index;
import ..platform;

// ---------------------------------------------------------------- 内建（syntax.md 第 11 节的表；第一组：常用的、不碰编译期求值的）

// #asm("模板", .{ .out = .{ "=r", T }, .in = .{ .{ "r", x }, … }, .clobber = .{ "memory", … }, .pure = true })（syntax.md 第 19.3 节）：
// 约束串照 LLVM（同 GCC / Clang）；模板里 {0}、{1:w} 是第几个操作数（先输出、后输入，同 LLVM 的编号），{{ }} 是花括号本身，$ 照写；
// 不写 .pure = true 的都有副作用（优化器不删、不挪），pure 的要有输出
fn inline_asm(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const usage = "'#asm' takes the template and '.{ .out = .{ \"=r\", T }, .in = .{ .{ \"r\", x }, … }, .clobber = .{ \"memory\" }, .pure = true }'";
    if (args.len == 0 or args.len > 2) {
        rep(b, "S010", s, $"{usage}");
        return error_expr(b, s);
    }
    const t = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
    if (t.data != .str) {
        if (!is_err(t.ty)) rep(b, "S019", args[0].span, $"'#asm' takes the template as a string known at compile time");
        return error_expr(b, s);
    }
    var out: *Type = tt.void_t;
    var cons = List([]const u8){};
    var ins = List(*hir.Expr){};
    var clobbers = List([]const u8){};
    var no_effects = false;
    if (args.len == 2) {
        if (args[1].data != .anon_init) {
            rep(b, "S010", args[1].span, $"{usage}");
            const outcome: *hir.Expr = error_expr(b, s);
            clobbers.deinit(b.al());
            cons.deinit(b.al());
            return outcome;
        }
        for it in args[1].data.anon_init {
            const v = it.value;
            if (it.name == "out") { // .{ "=r", u32 }
                const pair = asm_pair(b, v, usage);
                if (pair == null) { const outcome: *hir.Expr = error_expr(b, s); clobbers.deinit(b.al()); cons.deinit(b.al()); return outcome; }
                if (!pair.c.starts_with("=")) {
                    rep(b, "S010", pair.c_span, $"an output's constraint starts with '=': '=r', '={{r0}}'");
                    const outcome: *hir.Expr = error_expr(b, s);
                    clobbers.deinit(b.al());
                    cons.deinit(b.al());
                    return outcome;
                }
                out = resolve_type(b.ctx(), pair.v);
                if (is_err(out)) { const outcome: *hir.Expr = error_expr(b, s); clobbers.deinit(b.al()); cons.deinit(b.al()); return outcome; };
                if (!asm_operand_ok(out)) {
                    rep(b, "S002", pair.v.span, $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, out)}");
                    const outcome: *hir.Expr = error_expr(b, s);
                    clobbers.deinit(b.al());
                    cons.deinit(b.al());
                    return outcome;
                }
                cons.insert(b.al(), 0, pair.c).!;
            } else if (it.name == "in") { // .{ .{ "r", x }, … }
                if (v.data != .anon_init) {
                    rep(b, "S010", v.span, $"{usage}");
                    const outcome: *hir.Expr = error_expr(b, s);
                    clobbers.deinit(b.al());
                    cons.deinit(b.al());
                    return outcome;
                }
                for x in v.data.anon_init {
                    const pair = asm_pair(b, x.value, usage);
                    if (pair == null) { const outcome: *hir.Expr = error_expr(b, s); clobbers.deinit(b.al()); cons.deinit(b.al()); return outcome; }
                    var a = check(b, pair.v, null);
                    if (is_err(a.ty)) { const outcome: *hir.Expr = error_expr(b, s); clobbers.deinit(b.al()); cons.deinit(b.al()); return outcome; };
                    // 函数当输入（"X"：模板里 bl {0}）：按 C 的函数指针 *fn 给，同普通函数能直接给 *fn（@naked 的汇编调别的函数，LTO 看得见这个引用）
                    if (a.ty.data == .closure) a = expr(b, pair.v, tt.pointer(a.ty.data.closure, false, false, false));
                    if (a.ty.is_untyped()) {
                        rep(b, "S026", pair.v.span, $"an '#asm' input needs a typed value: write '3 as u32'");
                        const outcome: *hir.Expr = error_expr(b, s);
                        clobbers.deinit(b.al());
                        cons.deinit(b.al());
                        return outcome;
                    }
                    if (!asm_operand_ok(a.ty)) {
                        rep(b, "S002", pair.v.span, $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, a.ty)}");
                        const outcome: *hir.Expr = error_expr(b, s);
                        clobbers.deinit(b.al());
                        cons.deinit(b.al());
                        return outcome;
                    }
                    cons.push(b.al(), pair.c).!;
                    ins.push(b.al(), a).!;
                }
            } else if (it.name == "clobber") { // .{ "memory", "cc", "r0" }
                if (v.data != .anon_init) {
                    rep(b, "S010", v.span, $"{usage}");
                    const outcome: *hir.Expr = error_expr(b, s);
                    clobbers.deinit(b.al());
                    cons.deinit(b.al());
                    return outcome;
                }
                for x in v.data.anon_init {
                    const c = ct_known(expr(b, x.value, tt.slice(tt.u8_t(), true)));
                    if (c.data != .str) {
                        if (!is_err(c.ty)) rep(b, "S019", x.value.span, $"a clobber is a string known at compile time: \"memory\", \"cc\", \"r0\"");
                        const outcome: *hir.Expr = error_expr(b, s);
                        clobbers.deinit(b.al());
                        cons.deinit(b.al());
                        return outcome;
                    }
                    clobbers.push(b.al(), fmt.alloc_print(b.al(), $"~{{{c.data.str}}}").!).!;
                }
            } else if (it.name == "pure") {
                const p = ct_known(expr(b, v, tt.bool_t));
                if (p.data != .bool_) {
                    if (!is_err(p.ty)) rep(b, "S019", v.span, $"'.pure' is true or false known at compile time");
                    const outcome: *hir.Expr = error_expr(b, s);
                    clobbers.deinit(b.al());
                    cons.deinit(b.al());
                    return outcome;
                }
                no_effects = p.data.bool_;
            } else {
                rep(b, "S010", v.span, $"{usage}");
                const outcome: *hir.Expr = error_expr(b, s);
                clobbers.deinit(b.al());
                cons.deinit(b.al());
                return outcome;
            }
        }
    }
    if (no_effects and out.data == .void_) {
        rep(b, "S010", s, $"a pure '#asm' needs an output ('.out'): one without an output would be removed");
        const outcome: *hir.Expr = error_expr(b, s);
        clobbers.deinit(b.al());
        cons.deinit(b.al());
        return outcome;
    }
    const operands = ins.items.len + (if (out.data == .void_) 0 else 1);
    const template = asm_template(b, t.data.str, operands, args[0].span);
    if (template == null) { const outcome: *hir.Expr = error_expr(b, s); clobbers.deinit(b.al()); cons.deinit(b.al()); return outcome; }
    for c in clobbers.items { cons.push(b.al(), c).!; }
    const constraints = cons.items.join(b.al(), ",").!;
    const outcome: *hir.Expr = mk(b, out, s, .{ .asm = .{ .template, .constraints, .args = ins.to_owned_slice(b.al()).!, .side_effects = !no_effects } });
    clobbers.deinit(b.al());
    cons.deinit(b.al());
    return outcome;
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
        if (!is_err(c.ty)) rep(b, "S019", its[0].value.span, $"an '#asm' constraint is a string known at compile time: \"r\", \"=r\", \"{{r0}}\"");
        return null;
    }
    return .{ .c = c.data.str, .c_span = its[0].value.span, .v = its[1].value };
}

fn asm_operand_ok(t: *Type) bool {
    return t.is_int() or t.is_float() or t.data == .pointer or t.data == .vector;
}

// {0}、{1:w} → $0、${1:w}；{{ }} → { }；$ → $$（LLVM 的内联汇编里 $ 起头的是操作数）
fn asm_template(b: *Body, src: []const u8, operands: usize, span: ast.Span) ?[]const u8 {
    var out = List(u8){};
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '$') {
            out.append_slice(b.al(), "$$").!;
            i += 1;
        } else if (ch == '{' and i + 1 < src.len and src[i + 1] == '{') {
            out.push(b.al(), '{').!;
            i += 2;
        } else if (ch == '}' and i + 1 < src.len and src[i + 1] == '}') {
            out.push(b.al(), '}').!;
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
                rep(b, "S010", span, $"'#asm': the template uses operand {k}, there are {operands} (outputs first, then inputs)");
                return null;
            }
            if (colon != null) {
                out.append_slice(b.al(), "${").!;
                out.append_slice(b.al(), inside).!;
                out.push(b.al(), '}').!;
            } else {
                out.push(b.al(), '$').!;
                out.append_slice(b.al(), num).!;
            }
            i = close + 1;
        } else if (ch == '}') {
            rep(b, "S010", span, $"'#asm': '}}' without '{{' in the template (write '}}}}' for a brace)");
            return null;
        } else {
            out.push(b.al(), ch).!;
            i += 1;
        }
    }
    return out.to_owned_slice(b.al()).!;
}

pub fn intrinsic(b: *Body, ty: *Type, span: ast.Span, op: hir.Intr, args: []const *hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .intrinsic = .{ .op, .args = mem.dupe(b.al(), *hir.Expr, args).! } });
}

// 截到整数类型的位宽（有符号的按有符号解释）
fn wrap_int(v: i512, t: *const Type) i512 {
    const i = t.data.int;
    if (i.bits >= 512) return v;
    const full = (1 as i512) << (i.bits as u9);
    var r = v & (full - 1);
    if (i.is_signed and r >= full >> 1) r -= full;
    return r;
}

// 认的内建（# 后面的名字；LSP 的补全列它们），按 syntax.md 第 11 节的表（同 C++ 的 builtin_names）
pub const builtin_names = [_][]const u8{
    // 类型和编译期
    "TypeOf", "type_name", "type_kind", "size_of", "align_of", "offset_of", "bits", "is_signed", "elem", "fields", "field",
    "has_field", "union_init", "has_method", "has_default", "return_type", "is_constant", "zero", "tag_name", "error_name", "src",
    "compile_error", "compile_error_at", "eval_quota", "error_code", "embed_file", "gpu_module", "Struct", "Union", "Enum", "StructField", "EnumField", "hash",
    "attr", "attrs", "decls", "params", "doc", "Decl", "DeclKind", "Param", "parts", "hole", "Part", "write",
    // 运算和转换
    "checked_add", "checked_sub", "checked_mul", "ctz", "clz", "pop_count", "min", "max", "abs", "bit_reverse", "byte_swap",
    "rotl", "rotr", "deposit_bits", "extract_bits", "clmul", "aes_round", "aes_last_round", "aes_inv_round", "aes_inv_last_round", "aes_inv_mix",
    "aes_keygen_assist", "bitmask", "trunc", "bit_cast", "int_from_ptr", "ptr_from_int", "const_cast", "sqrt", "floor", "ceil", "round", "fma",
    "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "exp", "exp2", "log", "log2", "log10", "pow", "cpu_supports", "lanes", "read_mxcsr",
    "write_mxcsr", "read_fpcr", "write_fpcr", "black_box", "asm", "GpuBuffer", "gpu_id", "gpu_barrier",
    // 控制、测试、调试
    "expect", "expect_error", "expect_snapshot", "likely", "unlikely", "unpredictable", "branch_hint", "assume", "assume_aligned", "trap", "breakpoint", "panic", "tail", "prefetch", "where",
    "return_address", "frame_address", "call", "write",
    // 原子
    "atomic_load", "atomic_store", "atomic_rmw", "atomic_cmpxchg", "atomic_cmpxchg_weak", "fence", "spin_hint",
    // 闭包和协程
    "fn_box", "fn_free", "coro_on_close", "coro_resume", "coro_destroy", "coro_done", "coro_promise",
    // 向量和矩阵
    "Vector", "Matrix", "Int", "Fixed", "splat", "load", "load_aligned", "store", "store_aligned", "shuffle", "select", "reduce_add",
    "reduce_mul", "reduce_min", "reduce_max", "reduce_and", "reduce_or", "reduce_xor", "masked_load", "masked_store", "gather",
    "scatter", "transpose", "identity",
};

pub fn builtin_call(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    const e = builtin_inner(b, n, bc, expected);
    // LSP：出错的内建常是一个实参不对就返回了、后面的没查（占位的实例里最常见）：实参都试查一遍，里面的名字照样着色、能跳
    const w = b.x.c.w;
    if ((w.opts.index != null or w.opts.probe != null) and is_err(e.ty)) {
        for x in bc.args {
            if (x.data == .enum_lit) { // .xchg、.acquire：没有期望的类型时查不出是谁的成员，照内建的名字着色
                if (w.opts.index != null) code_index.index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = x.span.end - x.data.enum_lit.len as u32, .end = x.span.end }, fmt.alloc_print(b.al(), $".{x.data.enum_lit} (#{bc.name})").!, .enum_member, .{});
            } else {
                shadow_expr(b, x);
            }
        }
    }
    return e;
}

fn builtin_inner(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    _ = expected;
    const tt = b.tt();
    const name = bc.name;
    const args = bc.args;
    const s = n.span;
    if (name == "coro_on_close") {
        rep(b, "S013", s, $"#coro_on_close must be a direct statement in an async function body");
        return error_expr(b, s);
    }
    if (name == "write") return write_interp(b, n, bc); // #write(w, s)：插值字符串展开成一串写入
    if (name == "parts") return parts_interp(b, n, bc); // #parts(s)：插值字符串编译期的段（富文本）
    if (name == "hole") return hole_interp(b, n, bc); // #hole(s, i)：第 i 段（一个洞）的值
    if (name == "size_of" or name == "align_of") { // #size_of(T)：生成时照 DataLayout 填常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return mk(b, tt.usize_t(), s, .{ .size_of = .{ .of = resolve_type(b.ctx(), args[0]), .align = name == "align_of" } });
    }
    if (name == "zero") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return zero_value(b, resolve_type(b.ctx(), args[0]), s);
    }
    if (name == "panic") { // 打消息和调用栈、结束
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const msg = expr(b, args[0], tt.slice(tt.u8_t(), true));
        return intrinsic(b, tt.noreturn_t, s, .panic, &.{msg});
    }
    if (name == "error_name" or name == "tag_name") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        var a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (name == "error_name") {
            if (a.ty.data == .error_set) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .error_name = a });
            if (a.ty.error_base == null) {
                rep(b, "S002", args[0].span, $"'#error_name' takes an error, found {tname(b, a.ty)}");
                return error_expr(b, s);
            }
        }
        if (a.ty.data == .union_) a = mk_at(b, a.ty.data.union_.tag.!, a.span, .{ .tag_of = a });
        if (a.ty.data == .enum_ and !a.ty.data.enum_.flags) {
            // 编译期就知道的成员（comptime 参数、常量）：直接是名字的字符串常量（#compile_error 的插值、编译期的 if 都认）
            const av = ct_value(b, a);
            if (av.data == .int) {
                for m in a.ty.data.enum_.members.items {
                    if (m.value == av.data.int) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = m.name });
                }
            }
            return mk(b, tt.slice(tt.u8_t(), true), s, .{ .enum_name = a });
        }
        rep(b, "S002", args[0].span, $"'#tag_name' takes an enum or a tagged union, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    if (name == "src") { // 写它的地方：builtin.Src{ .file, .line, .func }
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return src_value(b, s);
    }
    if (name == "min" or name == "max" or name == "checked_add" or name == "checked_sub" or name == "checked_mul") {
        const floats = name == "min" or name == "max";
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        var a = check(b, args[0], null);
        var c = check(b, args[1], null);
        if (a.ty.data == .vector and floats) { // #min / #max 也接向量（逐个分量，另一边是标量时广播）
            c = broadcast(b, c, a.ty);
        } else if (c.ty.data == .vector and floats) {
            a = broadcast(b, a, c.ty);
        }
        if ((a.ty.is_fixed() or c.ty.is_fixed()) and floats) return fixed_minmax(b, name == "min", a, c, s); // 定点：raw 比大小
        if (a.ty.is_decimal() or c.ty.is_decimal()) { // 十进制：调 std.core.decimal 的同名函数（#checked_* 给 ?T）
            const xy = decimal_pair(b, a, c, s);
            if (xy == null) return error_expr(b, s);
            return decimal_call(b, name, &.{}, &.{ xy[0], xy[1] }, b.at(s));
        }
        if (!unify(b, &a, &c, s)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            // 两边都是常数的整数（#max(16, #lanes(u8))）：编译期算出来，结果还是没定类型的常数（同 Zig 的 @max 对 comptime_int）
            if (floats and a.ty.data == .untyped_int and c.ty.data == .untyped_int) {
                if (const_int(ct_known(a))) |x| {
                    if (const_int(ct_known(c))) |y| {
                        const v = if (name == "min") #min(x, y) else #max(x, y);
                        return mk(b, tt.untyped_int_t, s, .{ .int = v });
                    }
                }
            }
            rep(b, "S006", s, $"give one of the literals a type before '#{name}': '{n_text(b, args[0].span)} as i32'");
            return error_expr(b, s);
        }
        const et = if (floats) types.scalar_of(a.ty) else a.ty; // #checked_* 给 ?T，只接标量
        if (!et.is_int() and !(floats and et.is_float())) {
            const what = if (floats) "numbers" else "integers";
            rep(b, "S002", s, $"'#{name}' takes {what}, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        if (floats) return intrinsic(b, a.ty, s, if (name == "min") .min else .max, &.{ a, c });
        const op: hir.Intr = if (name == "checked_add") .checked_add else if (name == "checked_sub") .checked_sub else .checked_mul;
        return intrinsic(b, tt.optional(a.ty), s, op, &.{ a, c });
    }
    if (name == "ctz" or name == "clz" or name == "pop_count") { // 结果是 u32
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]);
        if (a == null) return error_expr(b, s);
        const op: hir.Intr = if (name == "ctz") .ctz else if (name == "clz") .clz else .pop_count;
        return intrinsic(b, tt.int_t(32, false, false), s, op, &.{a});
    }
    if (name == "abs") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S006", args[0].span, $"give the literal a type before '#abs'");
            return error_expr(b, s);
        }
        if (!types.scalar_of(a.ty).is_numeric()) {
            rep(b, "S002", args[0].span, $"'#abs' takes a number, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        if (a.ty.is_decimal()) return decimal_call(b, "abs", &.{}, &.{a}, b.at(s));
        if (a.ty.is_fixed()) return fixed_abs(b, a, s);
        return intrinsic(b, a.ty, s, .abs, &.{a});
    }
    if (float_fn(name)) |ff| return float_math(b, n, name, args, ff.op, ff.arity);
    if (name == "trunc" and args.len == 1) return float_math(b, n, name, args, .trunc, 1);
    if (name == "bit_reverse" or name == "byte_swap") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]);
        if (a == null) return error_expr(b, s);
        const bits = a.ty.data.int.bits;
        if (name == "byte_swap" and (bits % 8 != 0 or bits < 16)) {
            rep(b, "S002", args[0].span, $"'#byte_swap' takes whole bytes (16, 32, 64 bits …), found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, a.ty, s, if (name == "bit_reverse") .bit_reverse else .byte_swap, &.{a});
    }
    if (name == "deposit_bits" or name == "extract_bits" or name == "clmul") {
        // #deposit_bits(x, mask)：x 的低位依次放进 mask 置位的地方（pdep）；#extract_bits 反过来（pext）；#clmul(a, b)：无进位乘的低位
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]);
        if (a == null) return error_expr(b, s);
        const it = a.ty.data.int;
        if (name == "clmul" and it.is_signed) {
            rep(b, "S002", args[0].span, $"'#clmul' takes unsigned integers, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        if (name != "clmul" and (it.is_signed or (it.bits != 32 and it.bits != 64))) {
            rep(b, "S002", args[0].span, $"'#{name}' takes u32 or u64, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        const c = expr(b, args[1], a.ty);
        if (is_err(c.ty)) return error_expr(b, s);
        const op: hir.Intr = if (name == "clmul") .clmul else if (name == "deposit_bits") .deposit_bits else .extract_bits;
        return intrinsic(b, a.ty, s, op, &.{ a, c });
    }
    // AES 的一轮加密 / 最后一轮 / 解密的 / 逆 MixColumns / 密钥扩展的辅助，都是 #Vector(2, u64)，照 x86 的 AES-NI 的意思：
    // x86 是 AES-NI，aarch64 是 ARMv8 的加密扩展（AESE / AESMC / AESD / AESIMC 拼出同样的结果；2026-12-13 加的，都是硬件、常数时间）
    if (name.starts_with("aes_") and !b.x.c.w.opts.target.is_x86() and b.x.c.w.opts.target.arch != .aarch64) { // riscv64 的标量加密扩展（Zkn）不在 RV64GC 里、LoongArch 没有：只有 x86 / aarch64 有
        rep(b, "S033", n.span, $"'#{name}' needs AES instructions (x86 AES-NI or the ARMv8 crypto extension), and the target is {b.x.c.w.opts.target.name()}");
        return error_expr(b, s);
    }
    if (name.starts_with("aes_")) {
        const op: ?hir.Intr = if (name == "aes_round") .aes_round else if (name == "aes_last_round") .aes_last_round else if (name == "aes_inv_round") .aes_inv_round else if (name == "aes_inv_last_round") .aes_inv_last_round else if (name == "aes_inv_mix") .aes_inv_mix else if (name == "aes_keygen_assist") .aes_keygen_assist else null;
        if (op) |o| {
            const one = o == .aes_inv_mix;
            if (!takes(b, n, name, args.len, if (one) 1 else 2)) return error_expr(b, s);
            const block = b.tt().vector(b.tt().int_t(64, false, false), 2, 0);
            const x0 = expr(b, args[0], block);
            if (is_err(x0.ty)) return error_expr(b, s);
            if (one) return intrinsic(b, block, s, o, &.{x0});
            if (o == .aes_keygen_assist) { // 轮常数要是常量（指令的立即数）
                const rcon = expr(b, args[1], b.tt().int_t(8, false, false));
                if (is_err(rcon.ty)) return error_expr(b, s);
                if (rcon.data != .int) {
                    rep(b, "S002", args[1].span, $"'#aes_keygen_assist' needs a constant round constant");
                    return error_expr(b, s);
                }
                return intrinsic(b, block, s, o, &.{ x0, rcon });
            }
            const x1 = expr(b, args[1], block);
            if (is_err(x1.ty)) return error_expr(b, s);
            return intrinsic(b, block, s, o, &.{ x0, x1 });
        }
    }
    if (name == "rotl" or name == "rotr") { // 位数按 x 的位宽取模
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const a = int_arg(b, name, args[0]);
        if (a == null) return error_expr(b, s);
        var c = check(b, args[1], null);
        if (c.ty.is_untyped()) {
            c = coerce(b, c, a.ty);
        } else if (c.ty.is_int()) {
            c = mk_at(b, a.ty, c.span, .{ .cast = .{ .kind = .int_resize, .value = c } });
        } else if (!is_err(c.ty)) {
            rep(b, "S002", args[1].span, $"the amount of '#{name}' is an integer, found {tname(b, c.ty)}");
        }
        if (is_err(c.ty)) return error_expr(b, s);
        return intrinsic(b, a.ty, s, if (name == "rotl") .rotl else .rotr, &.{ a, c });
    }
    if (name == "embed_file") { // #embed_file("路径")：文件的内容当字符串常量（相对这个 .bsl 所在的文件夹）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
        if (is_err(pe.ty)) return error_expr(b, s);
        if (pe.data != .str) {
            rep(b, "S019", args[0].span, $"the path must be known at compile time");
            return error_expr(b, s);
        }
        const rel = pe.data.str;
        const path = io.path.sibling(b.al(), b.x.c.src().path, rel).!; // 相对源文件；绝对路径照用
        const text = io.read_file(io.blocking(), b.al(), path) catch |e| {
            rep(b, "S004", args[0].span, $"cannot read '{path}': {#error_name(e)}");
            return error_expr(b, s);
        };
        b.x.c.w.embedded.append_slice(b.x.c.w.a, &.{ path, text }).!;
        return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
    }
    if (name == "gpu_module") { // #gpu_module("k.bsl")：那个模块按 spirv-vulkan 编成的 .spv 的字节（syntax.md 第 19.2 节：构建时编、嵌进程序）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
        if (is_err(pe.ty)) return error_expr(b, s);
        if (pe.data != .str) {
            rep(b, "S019", args[0].span, $"the path must be known at compile time");
            return error_expr(b, s);
        }
        const path = io.path.sibling(b.al(), b.x.c.src().path, pe.data.str).!; // 相对源文件；绝对路径照用
        if (!io.exists(io.blocking(), path)) {
            rep(b, "S004", args[0].span, $"cannot read '{path}'");
            return error_expr(b, s);
        }
        const hook = b.x.c.w.opts.gpu_build;
        if (hook == null) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = "" }); // LSP 的分析：不编（计算核的文件自己按包的 "target" 查）
        const spv = hook.f(hook.ctx, path, b.x.c.w.a);
        if (spv == null) {
            rep(b, "S004", args[0].span, $"the GPU module '{pe.data.str}' doesn't build (its errors are above)");
            return error_expr(b, s);
        }
        b.x.c.w.embedded.append_slice(b.x.c.w.a, &.{ path, spv }).!; // 计算核改了，宿主跟着重新生成（同 #embed_file）
        return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = spv });
    }
    if (name == "trunc" and args.len == 2) { // #trunc(T, x)：截掉高位，不查
        const t = resolve_type(b.ctx(), args[0]);
        const a = check(b, args[1], null);
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (!t.is_int()) {
            rep(b, "S002", args[0].span, $"'#trunc' makes an integer type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        if (a.data == .int and a.ty.is_untyped()) return mk(b, t, s, .{ .int = wrap_int(a.data.int, t) });
        if (!a.ty.is_int() or a.ty.data.int.bits < t.data.int.bits) {
            if (a.ty.is_int()) {
                rep(b, "S002", args[1].span, $"'#trunc' makes an integer narrower; {tname(b, a.ty)} is already narrower than {tname(b, t)} (widen with 'as')");
            } else {
                rep(b, "S002", args[1].span, $"'#trunc' takes an integer, found {tname(b, a.ty)}");
            }
            return error_expr(b, s);
        }
        return mk(b, t, s, .{ .cast = .{ .kind = .int_resize, .value = a } });
    }
    if (name == "int_from_ptr") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#int_from_ptr' takes a pointer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.usize_t(), s, .int_from_ptr, &.{a});
    }
    if (name == "ptr_from_int") {
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const a = expr(b, args[1], tt.usize_t());
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (t.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#ptr_from_int' makes a pointer type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return intrinsic(b, t, s, .ptr_from_int, &.{a});
    }
    if (name == "bit_cast") { // 按位重新解释：大小要一样
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const a = check(b, args[1], null);
        if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S006", args[1].span, $"give the literal a type before #bit_cast: '{n_text(b, args[1].span)} as u32'");
            return error_expr(b, s);
        }
        if (types.comptime_only(t) or types.comptime_only(a.ty) or t.data == .void_ or t.data == .noreturn) {
            rep(b, "S012", s, $"#bit_cast needs types with a known size, found {tname(b, a.ty)} → {tname(b, t)}");
            return error_expr(b, s);
        }
        const from = types.type_size(&b.tt().layout, a.ty);
        const to = types.type_size(&b.tt().layout, t);
        if (from != to) {
            rep(b, "S012", s, $"#bit_cast needs the same size: {tname(b, a.ty)} is {from} bytes, {tname(b, t)} is {to}");
            return error_expr(b, s);
        }
        if (a.ty == t) return a;
        return intrinsic(b, t, s, .bit_cast, &.{a});
    }
    if (name == "fn_box") return fn_box(b, n, bc, expected);
    if (name == "fn_free") return fn_free(b, n, bc);
    if (builtin2(b, n, name, args, expected)) |v| return v; // 原子、提示、类型自省、#compile_error ……
    if (builtin3(b, n, name, args)) |v| return v; // 协程的句柄、#prefetch、#cpu_supports、#eval_quota、#Vector 当值
    if (vector_builtin(b, n, name, args)) |v| return v; // #splat / #load / #shuffle / #reduce_* ……
    rep(b, "S001", s, $"unknown builtin '#{name}' (the builtins are listed in syntax.md section 11)");
    return error_expr(b, s);
}

// GPU 的内建（syntax.md 第 19.2 节，std.gpu 包着它们）：#gpu_id(.global / .local / .group / .groups) 是 #Vector(3, u32)，
// #gpu_barrier() 等工作组里的都到这里、共享内存的写都看得见。只在 GPU 的目标上能生成（生成时报 S033：std.gpu 的 inline 函数
// 在宿主的构建里也会按自己查一遍，检查时不能报）
fn gpu_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (name == "gpu_barrier") return if (takes(b, n, name, args.len, 0)) intrinsic(b, tt.void_t, s, .gpu_barrier, &.{}) else error_expr(b, s);
    if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
    const which: []const u8 = if (args[0].data == .enum_lit) args[0].data.enum_lit else "";
    const op: hir.Intr = if (which == "global") .gpu_global_id else if (which == "local") .gpu_local_id else if (which == "group") .gpu_group_id else if (which == "groups") .gpu_num_groups else {
        rep(b, "S002", args[0].span, $"'#gpu_id' takes .global, .local, .group or .groups");
        return error_expr(b, s);
    };
    return intrinsic(b, tt.vector(tt.int_t(32, false, false), 3, 0), s, op, &.{});
}

// 浮点的数学函数：名字 → 内建、几个参数
const FloatFn = struct { name: []const u8, op: hir.Intr, arity: u32 };

fn float_fn(name: []const u8) ?FloatFn {
    const table = [_]FloatFn{
        .{ .name = "sqrt", .op = .sqrt, .arity = 1 },   .{ .name = "floor", .op = .floor, .arity = 1 }, .{ .name = "ceil", .op = .ceil, .arity = 1 },
        .{ .name = "round", .op = .round, .arity = 1 }, .{ .name = "fma", .op = .fma, .arity = 3 },     .{ .name = "sin", .op = .sin, .arity = 1 },
        .{ .name = "cos", .op = .cos, .arity = 1 },     .{ .name = "tan", .op = .tan, .arity = 1 },     .{ .name = "asin", .op = .asin, .arity = 1 },
        .{ .name = "acos", .op = .acos, .arity = 1 },   .{ .name = "atan", .op = .atan, .arity = 1 },   .{ .name = "atan2", .op = .atan2, .arity = 2 },
        .{ .name = "exp", .op = .exp, .arity = 1 },     .{ .name = "exp2", .op = .exp2, .arity = 1 },   .{ .name = "log", .op = .log, .arity = 1 },
        .{ .name = "log2", .op = .log2, .arity = 1 },   .{ .name = "log10", .op = .log10, .arity = 1 }, .{ .name = "pow", .op = .pow, .arity = 2 },
    };
    for e in table {
        if (e.name == name) return e;
    }
    return null;
}

// 浮点的数学函数：第一个参数定类型（字面量当 f64），后面的落到它上面
fn float_math(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node, op: hir.Intr, arity: u32) *hir.Expr {
    const s = n.span;
    if (!takes(b, n, name, args.len, arity)) return error_expr(b, s);
    var xs: List(*hir.Expr) = .{};
    var ft: ?*Type = null;
    for arg in args {
        var x = check(b, arg, ft);
        if (is_err(x.ty)) return error_expr(b, s);
        if (ft == null) {
            if (x.ty.data == .untyped_float or x.ty.data == .untyped_int) x = coerce(b, x, b.tt().f64_t());
            if (!types.scalar_of(x.ty).is_float()) {
                rep(b, "S002", arg.span, $"'#{name}' takes a float, found {tname(b, x.ty)} (convert with 'as f64')");
                return error_expr(b, s);
            }
            // f128 的这些都是调 C 库的 sqrtf128 / sinf128 这类（LLVM 不自己展开）：只有 glibc 有（platform.Target.has_quad_math）
            const t = b.x.c.w.opts.target;
            if (!t.has_quad_math() and types.scalar_of(x.ty).data.float == .f128) {
                const instead = if (t.is_x86()) "f80 or f64" else "f64";
                rep(b, "S002", arg.span, $"'#{name}' on f128 calls the C library's {name}f128, which {t.no_quad_math()} doesn't have (x86_64's glibc does); compute in {instead}");
                return error_expr(b, s);
            }
            // f80 的（x87 自己有的 sqrt 以外）调 C 库的 floorl / sinl 这类：long double 不是 x87 的目标上（安卓 x86_64）算错
            if (t.is_x86() and !t.x87_long_double() and types.scalar_of(x.ty).data.float == .f80 and name != "sqrt") {
                rep(b, "S002", arg.span, $"'#{name}' on f80 calls the C library's {name}l, whose long double on {t.name()} is binary128, not x87's 80 bits; compute in f64 or f128");
                return error_expr(b, s);
            }
            ft = x.ty;
        }
        x = if (ft.!.data == .vector) broadcast(b, x, ft.!) else coerce(b, x, ft.!); // 向量：逐个分量，标量广播
        if (is_err(x.ty)) return error_expr(b, s);
        xs.push(b.al(), x).!;
    }
    return intrinsic(b, ft.!, s, op, xs.to_owned_slice(b.al()).!);
}

fn takes(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: usize) bool {
    if (got == want) return true;
    const word = if (want == 1) "argument" else "arguments";
    rep(b, "S010", n.span, $"'#{name}' takes {want} {word}, got {got}");
    return false;
}

// 位运算一类内建的整数实参
fn int_arg(b: *Body, name: []const u8, n: *ast.Node) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.is_untyped()) {
        rep(b, "S006", n.span, $"give the literal a type before '#{name}': '{n_text(b, n.span)} as u32'");
        return null;
    }
    if (!e.ty.is_int()) {
        rep(b, "S002", n.span, $"'#{name}' takes an integer, found {tname(b, e.ty)}");
        return null;
    }
    return e;
}

// #zero(T)：全 0 的值（结构体、数组、联合这些是那一步）
fn zero_value(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    switch (t.data) {
        .error_ => return error_expr(b, s),
        .int => return mk(b, t, s, .{ .int = 0 }),
        .float => return mk(b, t, s, .{ .float = 0 }),
        .bool_ => return mk(b, t, s, .{ .bool_ = false }),
        .optional => return mk(b, t, s, .opt_none),
        .enum_ => |et| {
            for m in et.members.items {
                if (m.value == 0) return mk(b, t, s, .{ .int = 0 });
            }
            rep(b, "S002", s, $"#zero({tname(b, t)}): the enum has no member with the value 0");
            return error_expr(b, s);
        },
        .struct_ => |si| {
            if (si.backing != null) {
                rep(b, "S002", s, $"#zero({tname(b, t)}): all zero bits isn't a valid value of this type (pointers, slices, unions and functions)");
                return error_expr(b, s);
            }
            const fs = mem.alloc(b.al(), *hir.Expr, si.fields.items.len).!;
            for f, i in si.fields.items, [0..) {
                fs[i] = zero_value(b, f.ty, s);
                if (is_err(fs[i].ty)) return fs[i];
            }
            return mk(b, t, s, .{ .struct_init = fs });
        },
        .array => |at| {
            const es = mem.alloc(b.al(), *hir.Expr, at.len as usize).!;
            for *e in es {
                e.* = zero_value(b, at.elem, s);
                if (is_err(e.*.ty)) return e.*;
            }
            return mk(b, t, s, .{ .array_init = es });
        },
        .vector => |v| {
            const z = zero_value(b, v.elem, s);
            return if (is_err(z.ty)) z else splat_value(b, z, t, s);
        },
        .void_ => return mk(b, b.tt().void_t, s, .undef), // void 只有一个值（按编译档选成 void 的字段：#zero(Owner)）
        else => {
            rep(b, "S002", s, $"#zero({tname(b, t)}): all zero bits isn't a valid value of this type (pointers, slices, unions and functions)");
            return error_expr(b, s);
        },
    }
}

// builtin.Src{ .file, .line, .func }：这个位置和正在查的函数
pub fn src_value(b: *Body, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const str = tt.slice(tt.u8_t(), true);
    const u = b.x.c.src();
    var line: u32 = 1;
    for ch in u.text[0..#min(s.begin as usize, u.text.len)] {
        if (ch == '\n') line += 1;
    }
    const func: []const u8 = if (b.func) |f| f.display else "";
    var fields: List(*hir.Expr) = .{};
    fields.push(b.al(), mk(b, str, s, .{ .str = u.path })).!;
    fields.push(b.al(), mk(b, tt.int_t(32, false, false), s, .{ .int = line as i512 })).!;
    fields.push(b.al(), mk(b, str, s, .{ .str = func })).!;
    return mk(b, tt.src_t(), s, .{ .struct_init = fields.to_owned_slice(b.al()).! });
}

// ---------------------------------------------------------------- 内建的第二组：原子、提示、类型自省、#compile_error

// 原子操作（syntax.md 第 11 节、std.md 第 3 节）：内存序、运算的名字是枚举字面量，或者编译期就知道的枚举值
// （std.core.atomic.Atomic 的方法收 comptime order: Order 转交进来）
fn member_name(b: *Body, n: *ast.Node, builtin_name: []const u8) []const u8 {
    if (n.data == .enum_lit) {
        if (b.x.c.w.opts.index != null) { // .acquire、.xchg：没有期望的类型时查不出是谁的成员，照内建的名字着色
            code_index.index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = n.span.end - n.data.enum_lit.len as u32, .end = n.span.end }, fmt.alloc_print(b.al(), $".{n.data.enum_lit} (#{builtin_name})").!, .enum_member, .{});
        }
        return n.data.enum_lit;
    }
    const c = ct_value(b, check(b, n, null));
    if (c.data == .int and c.ty.data == .enum_) {
        for m in c.ty.data.enum_.members.items {
            if (m.value as i512 == c.data.int) return m.name;
        }
    }
    return "";
}

fn order_of(b: *Body, n: *ast.Node, builtin_name: []const u8) ?u8 {
    const nm = member_name(b, n, builtin_name);
    for field, i in #fields(Order), [0..) {
        if (field.name == nm) return i as u8;
    }
    rep(b, "S002", n.span, $"a memory order is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst (known at compile time)");
    return null;
}

// *T：T 是 8 / 16 / 32 / 64 / 128 位的整数、bool、指针、枚举、浮点
fn atomic_target(b: *Body, name: []const u8, n: *ast.Node, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data != .pointer or p.ty.data.pointer.many) {
        rep(b, "S002", n.span, $"'#{name}' takes a pointer to the value ('&x'), found {tname(b, p.ty)}");
        return null;
    }
    if (write and p.ty.data.pointer.is_const) {
        rep(b, "S009", n.span, $"'#{name}' writes through a const pointer");
        return null;
    }
    const t = p.ty.data.pointer.elem;
    if (!hir.atomic_type(t)) {
        rep(b, "S002", n.span, $"atomics take integers of 8 / 16 / 32 / 64 / 128 bits, bool, pointers, enums and floats, found {tname(b, t)}");
        return null;
    }
    return p;
}

fn atomic_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) ?*hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const u8_t = tt.u8_t();
    if (name == "spin_hint") return if (takes(b, n, name, args.len, 0)) intrinsic(b, tt.void_t, s, .spin_hint, &.{}) else error_expr(b, s);
    if (name == "fence") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const o = order_of(b, args[0], name);
        if (o == null) return error_expr(b, s);
        if (o == 0) return bad_order(b, name, args[0], "can't be .relaxed (it would order nothing)");
        return intrinsic(b, tt.void_t, s, .fence, &.{mk(b, u8_t, s, .{ .int = o })});
    }
    if (name == "atomic_load") {
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], false);
        if (p == null) return error_expr(b, s);
        const o = order_of(b, args[1], name);
        if (o == null) return error_expr(b, s);
        if (o == 2 or o == 3) return bad_order(b, name, args[1], "can't be .release or .acq_rel (a load only acquires)");
        return intrinsic(b, p.ty.data.pointer.elem, s, .atomic_load, &.{ p, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_store") {
        if (!takes(b, n, name, args.len, 3)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true);
        if (p == null) return error_expr(b, s);
        const v = expr(b, args[1], p.ty.data.pointer.elem);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[2], name);
        if (o == null) return error_expr(b, s);
        if (o == 1 or o == 3) return bad_order(b, name, args[2], "can't be .acquire or .acq_rel (a store only releases)");
        return intrinsic(b, tt.void_t, s, .atomic_store, &.{ p, v, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_rmw") {
        if (!takes(b, n, name, args.len, 4)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true);
        if (p == null) return error_expr(b, s);
        const t = p.ty.data.pointer.elem;
        const opn = member_name(b, args[1], name);
        var op: ?u8 = null;
        for field, i in #fields(hir.Rmw), [0..) {
            if (field.name == opn) op = i as u8;
        }
        const k = op;
        if (k == null) {
            rep(b, "S002", args[1].span, $"the operation is one of .xchg, .add, .sub, .and_, .or_, .xor, .nand, .min, .max");
            return error_expr(b, s);
        }
        if (!hir.atomic_rmw_valid(k as hir.Rmw, t)) {
            const hint: []const u8 = if (k >= 3 and k <= 6) " (bit operations take integers and bool)" else "";
            return bad_order(b, name, args[1], fmt.alloc_print(b.al(), $"can't .{opn} a {tname(b, t)}{hint}").!);
        }
        const v = expr(b, args[2], t);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[3], name);
        if (o == null) return error_expr(b, s);
        return intrinsic(b, t, s, .atomic_rmw, &.{ p, v, mk(b, u8_t, s, .{ .int = k }), mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_cmpxchg" or name == "atomic_cmpxchg_weak") {
        if (!takes(b, n, name, args.len, 5)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true);
        if (p == null) return error_expr(b, s);
        const t = p.ty.data.pointer.elem;
        if (t.is_float()) return bad_order(b, name, args[0], "compares bits: use an integer of the same size (#bit_cast) for floats");
        const e = expr(b, args[1], t);
        const nv = expr(b, args[2], t);
        if (is_err(e.ty) or is_err(nv.ty)) return error_expr(b, s);
        const o1 = order_of(b, args[3], name);
        if (o1 == null) return error_expr(b, s);
        const o2 = order_of(b, args[4], name);
        if (o2 == null) return error_expr(b, s);
        if (o2 == 2 or o2 == 3) return bad_order(b, name, args[4], "failure order can't be .release or .acq_rel (a failed compare only loads)");
        const weak = mk(b, tt.bool_t, s, .{ .bool_ = name == "atomic_cmpxchg_weak" });
        return intrinsic(b, tt.optional(t), s, .cmpxchg, &.{ p, e, nv, mk(b, u8_t, s, .{ .int = o1 }), mk(b, u8_t, s, .{ .int = o2 }), weak });
    }
    return null;
}

fn bad_order(b: *Body, name: []const u8, n: *ast.Node, why: []const u8) *hir.Expr {
    rep(b, "S002", n.span, $"'#{name}' {why}");
    return error_expr(b, n.span);
}

// 编译期就知道的字符串（字面量、常量、f.name、洞都知道的插值字符串）；不知道时报 S019
pub fn ct_string(b: *Body, n: *ast.Node, what: []const u8) ?[]const u8 {
    if (n.data == .istring) return ct_istring(b, n.data.istring, what);
    const e = ct_value(b, check(b, n, null));
    if (e.data == .str) return e.data.str;
    if (is_err(e.ty)) return null;
    if (!types.is_string(e.ty)) {
        rep(b, "S002", n.span, $"{what} is a string ([]const u8), found {tname(b, e.ty)}");
    } else {
        rep(b, "S019", n.span, $"{what} must be known at compile time");
    }
    return null;
}

// 洞都是编译期就知道的插值字符串（$"no argument named '{p.name}'"）：拼成一个字符串常量；有不知道的洞时报 S019
pub fn ct_istring(b: *Body, parts: []ast.IStringPart, what: []const u8) ?[]const u8 {
    var out: List(u8) = .{};
    for part in parts {
        const hole = part.expr;
        if (hole == null) {
            out.append_slice(b.al(), part.text).!;
            continue;
        }
        const e = ct_value(b, check(b, hole, null));
        if (is_err(e.ty)) return null;
        switch (e.data) {
            .str => |x| out.append_slice(b.al(), x).!,
            .int => |x| out.append_slice(b.al(), fmt.alloc_print(b.al(), $"{x}").!).!,
            .bool_ => |x| out.append_slice(b.al(), if (x) "true" else "false").!,
            .type_value => |t| out.append_slice(b.al(), tname(b, t)).!,
            else => {
                rep(b, "S019", hole.span, $"{what} must be known at compile time, and this hole isn't");
                return null;
            },
        }
    }
    return out.to_owned_slice(b.al()).!;
}

// 类型自省（第五批）：都是检查时就知道的常量
fn type_query(b: *Body, name: []const u8, t: *Type, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    if (name == "type_kind") {
        const k: []const u8 = switch (t.data) {
            .void_ => "void",
            .noreturn => "noreturn",
            .bool_ => "bool",
            .int => "int",
            .float => "float",
            .pointer => "pointer",
            .slice => "slice",
            .array => "array",
            .struct_ => "struct_",
            .enum_ => "enum_",
            .union_ => "union_",
            .optional => "optional",
            .error_set => "error_set",
            .error_union => "error_union",
            .function => "function",
            .interface_ => "interface_",
            .closure => "closure",
            else => "type",
        };
        return enum_member(b, tt.type_kind_t(), k, s);
    }
    if (name == "elem") {
        const e: ?*Type = switch (t.data) {
            .pointer => |p| p.elem,
            .slice => |x| x.elem,
            .array => |x| x.elem,
            .optional => |x| x,
            .error_union => |x| x.payload,
            .vector => |x| x.elem, // 向量、矩阵的分量
            else => null,
        };
        if (e == null) {
            rep(b, "S002", s, $"#elem takes a pointer, slice, array, vector, matrix, optional or error union, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return type_value(b, e, s);
    }
    if (name == "return_type") { // #return_type(F)：函数类型（Fn(…) R、*fn (…) R）的 R
        var sig: ?*Type = null;
        if (t.data == .function) sig = t;
        if (t.data == .closure) sig = t.data.closure;
        if (t.data == .pointer and t.data.pointer.elem.data == .function) sig = t.data.pointer.elem;
        const f = sig;
        if (f == null) {
            rep(b, "S002", s, $"#return_type takes a function type ('Fn(…) R' or '*fn (…) R'), found {tname(b, t)}");
            return error_expr(b, s);
        }
        return type_value(b, f.data.function.ret, s);
    }
    if (name == "bits") {
        var bits: u32 = 0;
        if (types.int_repr(t)) |it| {
            bits = it.data.int.bits;
        } else if (t.is_float()) {
            bits = t.data.float.bits();
        } else if (t.is_decimal()) {
            bits = t.data.decimal.bits();
        } else if (t.is_fixed()) {
            bits = t.data.fixed.int.data.int.bits;
        } else if (t.data == .bool_) {
            bits = 1;
        } else {
            rep(b, "S002", s, $"#bits takes an integer, float, bool or enum, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return mk(b, tt.untyped_int_t, s, .{ .int = bits });
    }
    const it = types.int_repr(t);
    if (it == null) { // is_signed
        rep(b, "S002", s, $"#is_signed takes an integer, found {tname(b, t)}");
        return error_expr(b, s);
    }
    return mk(b, tt.bool_t, s, .{ .bool_ = it.data.int.is_signed });
}

// 第三组：协程句柄的底层内建（给 std.core.co 用）、#prefetch、#cpu_supports、#eval_quota、#Vector / #Matrix 当值
fn builtin3(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) ?*hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (name == "Vector" or name == "Matrix" or name == "Int" or name == "Fixed" or name == "GpuBuffer") return type_value(b, resolve_type(b.ctx(), n), s); // const F8 = #Vector(8, f32);、const U = #Int(.unsigned, 2 * #bits(T));
    // #Struct / #Union / #Enum(列表)：只在类型函数里；列表是 #StructField / #EnumField 的切片（或者指向数组的指针），解释器跑到时造
    if (name == "Struct" or name == "Union" or name == "Enum") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        if (!in_type_fn(b)) {
            rep(b, "S019", s, $"#{name} only works in type functions (functions that return 'type'): the type is named after the function's instance");
            return error_expr(b, s);
        }
        const list = check(b, args[0], null);
        if (is_err(list.ty)) return error_expr(b, s);
        const want = if (name == "Enum") tt.enum_field_t() else tt.struct_field_t();
        var elem: ?*Type = null;
        if (list.ty.data == .slice) elem = list.ty.data.slice.elem;
        if (list.ty.data == .pointer and !list.ty.data.pointer.many and list.ty.data.pointer.elem.data == .array) elem = list.ty.data.pointer.elem.data.array.elem;
        if (elem != want) {
            rep(b, "S002", args[0].span, $"#{name} takes a slice of {tname(b, want)} (or a pointer to an array of them), found {tname(b, list.ty)}");
            return error_expr(b, s);
        }
        const mt = mem.create(b.al(), hir.MakeType).!;
        const f = b.func.!;
        mt.* = .{ .make = if (name == "Struct") .struct_ else if (name == "Union") .union_ else .enum_, .list, .name = f.symbol, .display = f.display };
        return mk(b, tt.meta_t, s, .{ .make_type = mt });
    }
    // #coro_resume(h)、#coro_done(h)、#coro_destroy(h)、#coro_promise(h, T)（*T：生成器 yield 出的值放的地方）；h 是 async fn 给的句柄
    if (name == "coro_resume" or name == "coro_done" or name == "coro_destroy" or name == "coro_promise") {
        const promise = name == "coro_promise";
        if (!takes(b, n, name, args.len, if (promise) 2 else 1)) return error_expr(b, s);
        const h = expr(b, args[0], tt.pointer(tt.anyopaque(), false, false, false));
        if (is_err(h.ty)) return error_expr(b, s);
        if (promise) {
            const pt = resolve_type(b.ctx(), args[1]);
            if (is_err(pt)) return error_expr(b, s);
            return intrinsic(b, tt.pointer(pt, false, false, false), s, .coro_promise, &.{h});
        }
        const op: hir.Intr = if (name == "coro_resume") .coro_resume else if (name == "coro_done") .coro_done else .coro_destroy;
        return intrinsic(b, if (op == .coro_done) tt.bool_t else tt.void_t, s, op, &.{h});
    }
    // #prefetch(p) / #prefetch(p, .{ .rw = .write, .locality = 1 })：提示 CPU 先把 p 所在的缓存行读进来（只是提示）；locality 0～3
    if (name == "prefetch") {
        if (args.len < 1 or args.len > 2) {
            _ = takes(b, n, name, args.len, 1);
            return error_expr(b, s);
        }
        const p = check(b, args[0], null);
        if (is_err(p.ty)) return error_expr(b, s);
        var pt = p.ty;
        if (pt.data == .optional and pt.data.optional.data == .pointer) pt = pt.data.optional;
        if (pt.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#prefetch' takes a pointer, found {tname(b, p.ty)}");
            return error_expr(b, s);
        }
        var rw: i512 = 0;
        var locality: i512 = 3;
        if (args.len == 2) {
            const usage = "'#prefetch' options are '.{ .rw = .read or .write, .locality = 0 to 3 }'";
            if (args[1].data != .anon_init) {
                rep(b, "S010", args[1].span, $"{usage}");
                return error_expr(b, s);
            }
            for it in args[1].data.anon_init {
                const v = it.value;
                const el: []const u8 = if (v.data == .enum_lit) v.data.enum_lit else "";
                const k: ?i512 = if (it.name == "locality") const_int(ct_known(check(b, v, tt.u8_t()))) else null;
                if (it.name == "rw" and (el == "read" or el == "write")) {
                    rw = if (el == "write") 1 else 0;
                } else if (it.name == "locality" and k != null and k.! >= 0 and k.! <= 3) {
                    locality = k.!;
                } else {
                    rep(b, "S010", v.span, $"{usage}");
                    return error_expr(b, s);
                }
            }
        }
        return intrinsic(b, tt.void_t, s, .prefetch, &.{ p, mk(b, tt.u8_t(), s, .{ .int = rw }), mk(b, tt.u8_t(), s, .{ .int = locality }) });
    }
    if (name == "cpu_supports") { // #cpu_supports("avx2")：这台机器有没有（x86 读 __cpu_model，aarch64 问运行时）；--cpu 的档一定有的检查时就是 true
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
        if (a.data != .str) {
            if (!is_err(a.ty)) rep(b, "S019", args[0].span, $"'#cpu_supports' takes the feature's name as a string known at compile time");
            return error_expr(b, s);
        }
        const arch = b.x.c.w.opts.target.arch;
        if (!cpu_feature_known(arch, a.data.str)) {
            const names = switch (arch) {
                .x86_64, .i686 => "the names of clang's __builtin_cpu_supports: sse4.2, avx2, bmi2, avx512f, x86-64-v4 …",
                .aarch64 => "neon, aes, sha2, crc, lse, dotprod, sve, sve2, i8mm, bf16 …",
                .riscv64 => "m, a, f, d, c, v, zba, zbb, zbs …",
                .loongarch64 => "f, d, lsx, lasx, lbt, lvz, ual, frecipe …",
                .powerpc64le => "altivec, vsx, power8-vector, crypto, power9-vector, power10-vector, mma …",
                .s390x => "vector, vector-enhancements-1, vector-enhancements-2, miscellaneous-extensions-3, nnp-assist …",
                .mips64el => "mips64r2, mips64r6, msa, fp64, dsp, dspr2, crc, virt …",
                .armv7 => "neon, vfp4, d32, fp16, crc, aes, sha2 …",
                .spirv => "none: a GPU has no CPU features",
                .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => "thumb2, dsp, vfp4, fp-armv8, v8m, mve …",
            };
            rep(b, "S002", args[0].span, $"'{a.data.str}' isn't a CPU feature '#cpu_supports' knows on {b.x.c.w.opts.target.name()} ({names})");
            return error_expr(b, s);
        }
        if (cpu_level(b).features.contains(a.data.str)) return mk(b, tt.bool_t, s, .{ .bool_ = true }); // 这一档一定有：不用问
        return intrinsic(b, tt.bool_t, s, .cpu_supports, &.{a});
    }
    if (name == "eval_quota") { // #eval_quota(n)：这次编译期求值最多走 n 步（默认 500 万，同 Zig 的 @setEvalBranchQuota）；跑的时候什么都不做
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const v = expr(b, args[0], tt.usize_t());
        const c = ct_known(v);
        if (c.data != .int) {
            if (!is_err(v.ty)) rep(b, "S002", args[0].span, $"'#eval_quota' needs a number known at compile time");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.void_t, s, .eval_quota, &.{c});
    }
    return null;
}

// 只有一个架构有的内建（x86 的 AES-NI、MXCSR、__cpu_model；aarch64 的 FPCR）：目标不是它时报 S033，
// 不交给 LLVM（选不了指令时 LLVM 会中止整个进程）。分平台的代码写在 if (builtin.arch == "…") 里：编译期就定，另一支不查
fn arch_only(b: *Body, name: []const u8, arch: platform.Arch, at: ast.Span) bool {
    const t = b.x.c.w.opts.target;
    if (t.arch == arch or (arch == .x86_64 and t.is_x86())) return true; // x86 的内建 i686 上也有
    const want = (platform.Target{ .arch, .os = t.os }).arch_name();
    rep(b, "S033", at, $"'#{name}' is {want}-only, and the target is {t.name()} (put it under 'if (builtin.arch == \"{want}\")')");
    return false;
}

// 向量寄存器几位：CPU 档的（x86-64-v3 的 AVX2 是 256、v4 是 512、aarch64 的 NEON 是 128）；函数的特性里有 avx512f 是 512
fn vector_bits(b: *Body) u32 {
    const base = cpu_level(b).vector_bits;
    const f = b.func;
    if (f == null) return base;
    return if (f.target_features.index_of("+avx512f") != null) 512 else base;
}

// --cpu= 的档（没写是目标的默认档）
pub fn cpu_level(b: *Body) platform.Cpu {
    const o = b.x.c.w.opts;
    return o.cpu orelse platform.default_cpu(o.target);
}

// #cpu_supports、@target(.{ … }) 认的特性名：按架构
pub fn cpu_feature_known(arch: platform.Arch, name: []const u8) bool {
    return switch (arch) {
        .x86_64, .i686 => cpu_features[0..].contains(name),
        .aarch64 => arm_features[0..].contains(name),
        .riscv64 => riscv_features[0..].contains(name),
        .loongarch64 => loongarch_features[0..].contains(name),
        .powerpc64le => ppc_features[0..].contains(name),
        .s390x => s390x_features[0..].contains(name),
        .mips64el => mips_features[0..].contains(name),
        .armv7 => armv7_features[0..].contains(name),
        .spirv => false,
        .thumbv6m, .thumbv7m, .thumbv7em, .thumbv8m => cortex_m_features[0..].contains(name),
    };
}

// riscv64 的特性名（LLVM 的扩展名）：RV64GC 的检查时就折成 true（CPU 档里有）；别的跑的时候先当没有——
// 运行时还没问 Linux 的 riscv_hwprobe（移植中，plan.md“其他操作系统和 CPU 架构”一行记着）
pub const riscv_features = [_][]const u8{ "64bit", "m", "a", "f", "d", "c", "zicsr", "zifencei", "v", "zba", "zbb", "zbs", "zfh", "zicond" };
// loongarch64 的特性名（LLVM 的）：LA64 的基线检查时折成 true；别的（LSX、LASX……）跑的时候先当没有（同 riscv64，运行时还没读 HWCAP）
// powerpc64le 的特性名（LLVM 的）：POWER8 的检查时折成 true；更新的（POWER9 / 10）跑的时候先当没有（同 riscv64）
pub const ppc_features = [_][]const u8{ "64bit", "altivec", "vsx", "power8-vector", "power8-altivec", "crypto", "direct-move", "htm", "quadword-atomics", "power9-vector", "power9-altivec", "power10-vector", "mma", "paired-vector-memops" };
// s390x 的特性名（LLVM 的）：z13 的检查时折成 true；更新的（z14 起）跑的时候先当没有（同 riscv64）
pub const s390x_features = [_][]const u8{ "distinct-ops", "fp-extension", "high-word", "interlocked-access1", "load-store-on-cond", "population-count", "load-and-trap", "miscellaneous-extensions", "transactional-execution", "load-store-on-cond-2", "load-and-zero-rightmost-byte", "vector", "vector-enhancements-1", "vector-packed-decimal", "miscellaneous-extensions-2", "guarded-storage", "vector-enhancements-2", "miscellaneous-extensions-3", "deflate-conversion", "enhanced-sort", "nnp-assist", "miscellaneous-extensions-4", "vector-enhancements-3" };
// mips64el 的特性名（LLVM 的）：mips64r2 的检查时折成 true；别的跑的时候先当没有（同 riscv64）
// armv7 的特性名（LLVM 的）：Debian armhf 的基线（v7、vfp3、thumb2）检查时折成 true；NEON 这些跑的时候先当没有（同 riscv64，运行时还没读 HWCAP）
pub const armv7_features = [_][]const u8{ "v7", "vfp3", "thumb2", "vfp4", "d32", "neon", "fp16", "crc", "aes", "sha2", "mp", "virtualization" };
// Cortex-M：Thumb-2、DSP、浮点、ARMv8-M、Helium（M55 的 MVE）
const cortex_m_features = [_][]const u8{ "thumb2", "dsp", "vfp4", "fp-armv8", "v8m", "mve", "mve.fp" };
pub const mips_features = [_][]const u8{ "mips64r2", "mips64r5", "mips64r6", "msa", "fp64", "dsp", "dspr2", "dspr3", "crc", "virt", "ginv", "eva", "mt" };
pub const loongarch_features = [_][]const u8{ "64bit", "f", "d", "ual", "lsx", "lasx", "lbt", "lvz", "frecipe", "lam-bh", "lamcas", "ld-seq-sa", "div32", "scq" };

// aarch64 的特性在运行时的表里是第几个（runtime/basalt_rt.c 的 bs_cpu_has_arm 照同一个次序：Linux 读 AT_HWCAP、macOS 问 sysctl）
pub fn arm_feature_index(name: []const u8) ?u32 {
    for f, i in arm_features, [0..) {
        if (f == name) return i as u32;
    }
    return null;
}

// aarch64 的特性名（LLVM 函数多版本的叫法）；次序同运行时的表，改的时候两边一起改
pub const arm_features = [_][]const u8{
    "fp", "neon", "aes", "pmull", "sha1", "sha2", "crc", "lse", "fp16", "rdm", "jscvt", "fcma", "rcpc", "sha3", "sm4", "dotprod", "sve", "dit", "sb",
    "sve2", "i8mm", "bf16", "rng", "bti", "mte", "sme",
};

// 特性写进函数的 target-features（@target 的版本）时 LLVM 的叫法：aarch64 有几个不一样
pub fn llvm_feature(arch: platform.Arch, name: []const u8) []const u8 {
    if (arch != .aarch64) return name;
    if (name == "fp") return "fp-armv8";
    if (name == "fp16") return "fullfp16";
    if (name == "jscvt") return "jsconv";
    if (name == "fcma") return "complxnum";
    if (name == "pmull") return "aes";
    if (name == "sha1") return "sha2";
    return name;
}

// 特性在 __cpu_model / __cpu_features2 里是第几位（表的顺序就是 LLVM 的 ProcessorFeatures，同 getCpuSupportsMask）
pub fn cpu_feature_bit(name: []const u8) ?u32 {
    for f, i in cpu_features, [0..) {
        if (f == name) return i as u32;
    }
    return null;
}

// compiler-rt / libgcc 启动时填的 __cpu_model 认的特性名和 x86-64-v2 这些级别（LLVM 的 X86TargetParser.def，同 C++ 版）
const cpu_features = [_][]const u8{
    "cmov", "mmx", "popcnt", "sse", "sse2", "sse3", "ssse3", "sse4.1", "sse4.2", "avx", "avx2", "sse4a", "fma4", "xop", "fma", "avx512f", "bmi",
    "bmi2", "aes", "pclmul", "avx512vl", "avx512bw", "avx512dq", "avx512cd", "avx512vbmi", "avx512ifma", "avx512vpopcntdq", "avx512vbmi2", "gfni",
    "vpclmulqdq", "avx512vnni", "avx512bitalg", "avx512bf16", "avx512vp2intersect", "adx", "cldemote", "clflushopt", "clwb", "clzero", "cx16",
    "enqcmd", "f16c", "fsgsbase", "sahf", "64bit", "lwp", "lzcnt", "movbe", "movdir64b", "movdiri", "mwaitx", "pconfig", "pku", "prfchw", "ptwrite",
    "rdpid", "rdrnd", "rdseed", "rtm", "serialize", "sgx", "sha", "shstk", "tbm", "tsxldtrk", "vaes", "waitpkg", "wbnoinvd", "xsave", "xsavec",
    "xsaveopt", "xsaves", "amx-tile", "amx-int8", "amx-bf16", "uintr", "hreset", "kl", "widekl", "avxvnni", "avx512fp16", "x86-64", "x86-64-v2",
    "x86-64-v3", "x86-64-v4", "avxifma", "avxvnniint8", "avxneconvert", "cmpccxadd", "amx-fp16", "prefetchi", "raoint", "amx-complex", "avxvnniint16",
    "sm3", "sha512", "sm4", "apxf", "usermsr", "avx10.1", "avx10.2", "amx-avx512", "amx-fp8", "movrs", "amx-movrs", "avx512bmm",
};

fn builtin2(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node, expected: ?*Type) ?*hir.Expr {
    _ = expected;
    const s = n.span;
    const tt = b.tt();
    if (name.starts_with("atomic_") or name == "fence" or name == "spin_hint") return atomic_builtin(b, n, name, args);
    if (name == "gpu_id" or name == "gpu_barrier") return gpu_builtin(b, n, name, args); // GPU 的线程号、屏障（syntax.md 第 19.2 节）
    if (name == "type_kind" or name == "elem" or name == "bits" or name == "is_signed" or name == "return_type") { // 类型自省：编译期常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        if (is_err(t)) return error_expr(b, s);
        return type_query(b, name, t, s);
    }
    if (name == "expect" and args.len == 1) return expect_test(b, n, args[0]); // 两三个参数的是 llvm.expect 的提示
    if (name == "expect_snapshot") return expect_snapshot(b, n, args);
    if (name == "expect_error") return expect_error(b, n, args);
    if (name == "hash") { // #hash(x)：u64
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const x = check(b, args[0], null);
        if (is_err(x.ty)) return error_expr(b, s);
        if (x.ty.is_untyped()) {
            rep(b, "S006", args[0].span, $"'#hash' needs a typed value: write '{n_text(b, args[0].span)} as u64'");
            return error_expr(b, s);
        }
        const pre = new_block(b, s);
        const h = hash_of(b, x, s, pre);
        if (h == null) {
            rep(b, "S002", args[0].span, $"'#hash' can't hash {tname(b, x.ty)} (give it a 'hash' method or '@derive(.hash)')");
            return error_expr(b, s);
        }
        return with_pre(b, pre, h, s);
    }
    if (name == "TypeOf") { // #TypeOf(e)：e 的类型（不求值）；没有自己类型的字面量是错
        if (args.len != 1) {
            rep(b, "S010", s, $"'#TypeOf' takes one expression");
            return error_expr(b, s);
        }
        const e = check(b, args[0], null);
        if (is_err(e.ty)) return error_expr(b, s);
        if (e.ty.is_untyped()) {
            rep(b, "S006", args[0].span, $"this literal has no type of its own; write one, e.g. '1 as i32'");
            return error_expr(b, s);
        }
        return type_value(b, e.ty, s);
    }
    if (name == "attr" or name == "attrs") { // #attr(x, T)：x 上第一个 T 类型的库定义属性（?T）；#attrs(x, T)：全部（[N]T）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const want = resolve_type(b.ctx(), args[1]);
        if (is_err(want)) return error_expr(b, s);
        const list = udas_of(b, args[0]);
        if (list == null) return error_expr(b, s);
        var hits: List(*hir.Expr) = .{};
        for v in list {
            if (v.ty == want) hits.push(b.al(), v).!;
        }
        if (name == "attr") {
            const ot = tt.optional(want);
            if (hits.items.len == 0) return mk(b, ot, s, .opt_none);
            return coerce(b, hits.items[0], ot);
        }
        const k = hits.items.len;
        return mk(b, tt.array(want, k), s, .{ .array_init = hits.to_owned_slice(b.al()).! });
    }
    if (name == "fields") { // #fields(T)：字段 / 变体 / 成员的列表（编译期常量，反射循环 走它）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return fields_of(b, resolve_type(b.ctx(), args[0]), s, args[0].span);
    }
    if (name == "type_name") { // #type_name(T)：报错里的那个名字（Point、Partial(Style)、?u32）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        return if (is_err(t)) error_expr(b, s) else mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = tname(b, t) });
    }
    if (name == "has_default") { // #has_default(T, 名字)：结构体的这个字段写了默认值没有（编译期常量）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the name");
        if (nm == null) return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        const i = if (t.data == .struct_) t.data.struct_.field_index(nm) else null;
        const k = i;
        if (k == null) {
            rep(b, "S012", args[1].span, $"{tname(b, t)} has no field '{nm}'");
            return error_expr(b, s);
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = t.data.struct_.fields.items[k].default != null });
    }
    if (name == "field") { // #field(v, 名字)：v.名字，能读能写；v 是类型、模块时是 T.名字（里面的常量、函数、类型……，#decls 给的名字用它取）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        if (module_named(b.ctx(), args[0])) |m| {
            const mn = ct_string(b, args[1], "the name");
            if (mn == null) return error_expr(b, s);
            return module_member_value(b, m, args[0], mn, s, args[1].span, null);
        }
        const base = check(b, args[0], null);
        const nm = ct_string(b, args[1], "the name");
        if (nm == null) return error_expr(b, s);
        if (base.data == .type_value) return type_member_value(b, base.data.type_value, nm, s, args[1].span, null);
        return member_of(b, base, nm, s, args[1].span);
    }
    if (name == "decls") { // #decls(T) / #decls(模块)：类型里、模块里的声明（编译期常量，反射循环 走它；值用 #field(T, d.name) 取）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return decls_of(b, args[0], s);
    }
    if (name == "params") { // #params(f)：函数的参数（名字、类型、默认值、文档注释里 @param 那条）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return params_of(b, check(b, args[0], null), s, args[0].span);
    }
    if (name == "doc") { // #doc(x)：类型、函数的文档注释（#fields / #decls / #params 给的项带 .doc）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return doc_of(b, check(b, args[0], null), s, args[0].span);
    }
    if (name == "has_field") { // #has_field(T, 名字)：结构体的字段、联合的变体
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the name");
        if (nm == null) return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        var has = false;
        switch (t.data) {
            .struct_ => |si| has = si.field_index(nm) != null,
            .union_ => |ut| has = ut.variant_index(nm) != null,
            else => rep(b, "S002", args[0].span, $"#has_field takes a struct or a tagged union type, found {tname(b, t)}"),
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = has });
    }
    if (name == "has_method") { // #has_method(T, 名字)：类型上有没有这个函数（泛型的也算）；不是具名类型就是 false
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the name");
        if (nm == null) return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        var has = false;
        if (t.named()) |nd| {
            has = method_of(b.x.c.w, t, nm) != null or nd.generic_fns.contains(nm);
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = has });
    }
    if (name == "union_init") { // #union_init(T, 名字, 载荷)：按编译期的名字造联合的一个变体（没有载荷的不写第三个）
        if (args.len != 2 and args.len != 3) {
            rep(b, "S010", s, $"#union_init takes (T, \"variant\", payload), or (T, \"variant\") for a variant without one");
            return error_expr(b, s);
        }
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the variant's name");
        if (nm == null) return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        if (t.data != .union_ or t.data.union_.tag == null) {
            rep(b, "S002", args[0].span, $"#union_init takes a tagged union type, found {tname(b, t)}");
            return error_expr(b, s);
        }
        const ut = t.data.union_;
        const vi = ut.variant_index(nm);
        if (vi == null) {
            rep(b, "S012", args[1].span, $"{tname(b, t)} has no variant '{nm}'");
            return error_expr(b, s);
        }
        const pt = ut.variants.items[vi].payload;
        const empty = pt.data == .void_;
        if (empty != (args.len == 2)) {
            if (empty) {
                rep(b, "S010", s, $"variant '{nm}' has no payload: write #union_init(T, \"{nm}\")");
            } else {
                rep(b, "S010", s, $"variant '{nm}' needs a payload ({tname(b, pt)})");
            }
            return error_expr(b, s);
        }
        const payload = if (empty) null else expr(b, args[2], pt);
        return mk(b, t, s, .{ .union_init = .{ .variant = vi as u32, .payload } });
    }
    if (name == "offset_of") { // #offset_of(T, "字段")：C 的 offsetof（照生成时的布局算）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the field name");
        if (nm == null) return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        const i = if (t.data == .struct_ and t.data.struct_.backing == null) t.data.struct_.field_index(nm) else null;
        const k = i;
        if (k == null) {
            rep(b, "S012", s, $"#offset_of takes a struct type and the name of one of its fields ({tname(b, t)} has no field '{nm}')");
            return error_expr(b, s);
        }
        return mk(b, tt.usize_t(), s, .{ .int = types.field_offset(&b.tt().layout, t.data.struct_, k) as i512 });
    }
    if (name == "lanes") { // #lanes(T)：一个向量寄存器装几个 T（按目标的基线：AVX2 256 位、NEON 128 位；多版本的函数按各自的特性）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        if (is_err(t)) return error_expr(b, s);
        var bits: u32 = 0;
        if (types.int_repr(t)) |it| {
            bits = it.data.int.bits;
        } else if (t.is_float()) {
            bits = t.data.float.bits();
        }
        if (bits != 8 and bits != 16 and bits != 32 and bits != 64) {
            rep(b, "S002", s, $"#lanes takes an integer or float of 8, 16, 32 or 64 bits, found {tname(b, t)}");
            return error_expr(b, s);
        }
        return mk(b, tt.untyped_int_t, s, .{ .int = (vector_bits(b) / bits) as i512 });
    }
    if (name == "error_code") { // #error_code(e)：错误在全程序里的编号（u16）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const e = check(b, args[0], null);
        if (is_err(e.ty)) return error_expr(b, s);
        if (e.ty.data != .error_set) {
            rep(b, "S002", args[0].span, $"'#error_code' takes an error, found {tname(b, e.ty)}");
            return error_expr(b, s);
        }
        return mk(b, tt.int_t(16, false, false), s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
    }
    if (name == "const_cast") { // 去掉指针、切片的 const（表示一样）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        switch (a.ty.data) {
            .pointer => |p| return mk(b, tt.pointer_of(.{ .elem = p.elem, .is_const = false, .many = p.many, .zero_end = p.zero_end, .is_volatile = p.is_volatile }), s, .{ .cast = .{ .kind = .const_cast, .value = a } }),
            .slice => |sl| return mk(b, tt.slice_z(sl.elem, false, sl.zero_end), s, .{ .cast = .{ .kind = .const_cast, .value = a } }),
            else => {
                rep(b, "S002", args[0].span, $"'#const_cast' takes a pointer or a slice, found {tname(b, a.ty)}");
                return error_expr(b, s);
            },
        }
    }
    if (name == "asm") return inline_asm(b, n, args);
    if (name == "black_box") { // 值原样给回，但优化器不知道它是什么
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        // 要的类型知道时字面量按它定（const n: u32 = #black_box(97)）；不知道时要自己有类型
        const a = if (expected != null) (if (expected.is_untyped()) check(b, args[0], null) else expr(b, args[0], expected)) else check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.is_untyped()) {
            rep(b, "S026", args[0].span, $"'#black_box' needs a typed value: write '3 as i32', or give the result a type ('const n: u32 = #black_box(3)')");
            return error_expr(b, s);
        }
        return intrinsic(b, a.ty, s, .black_box, &.{a});
    }
    if (name == "likely" or name == "unlikely") { // #expect(c, true / false) 的简写
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = expr(b, args[0], tt.bool_t);
        return intrinsic(b, tt.bool_t, s, .expect, &.{ a, mk(b, tt.bool_t, s, .{ .bool_ = name == "likely" }) });
    }
    if (name == "unpredictable") { // 当分支的条件时跳转标 !unpredictable：后端少用跳转、多用 select / cmov
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.bool_t, s, .unpredictable, &.{expr(b, args[0], tt.bool_t)});
    }
    if (name == "branch_hint") { // 分支体的第一句：分支的结构查体以前认下了（body.bsl 的 branch_hint），这里只查实参和位置
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        _ = member_name(b, args[0], name); // 着色
        if (hint_named(args) == .none) rep(b, "S002", args[0].span, $"'#branch_hint' takes .likely, .unlikely, .cold or .unpredictable");
        if (!b.branch_hints.items.contains(n)) rep(b, "S002", s, $"'#branch_hint' goes first in the block of an if / else, a switch prong, a 'catch' or an 'orelse'");
        return mk(b, tt.void_t, s, .undef);
    }
    if (name == "expect" and args.len >= 2) { // #expect(x, v)、#expect(x, v, p)：x 多半是 v（一个参数的是测试里的 #expect）
        if (args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (a.ty.data != .bool_ and !a.ty.is_int()) {
            rep(b, "S002", args[0].span, $"'#expect' hints a bool or an integer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        const c = ct_value(b, expr(b, args[1], a.ty));
        if (!is_constant(c) and !is_err(c.ty)) rep(b, "S019", args[1].span, $"the expected value must be known at compile time");
        if (args.len == 3) {
            const p = ct_value(b, expr(b, args[2], tt.f64_t()));
            if (p.data != .float or p.data.float < 0 or p.data.float > 1) rep(b, "S019", args[2].span, $"the probability is a compile-time number between 0 and 1");
            return intrinsic(b, a.ty, s, .expect, &.{ a, c, p });
        }
        return intrinsic(b, a.ty, s, .expect, &.{ a, c });
    }
    if (name == "assume") { // 告诉优化器 c 成立（debug 档查）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .assume, &.{expr(b, args[0], tt.bool_t)});
    }
    if (name == "assume_aligned") { // 告诉优化器指针 p 按 n 字节对齐（debug 档查地址）
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        var p = check(b, args[0], null);
        if (is_err(p.ty)) return error_expr(b, s);
        if (p.ty.data == .slice) {
            const sl = p.ty.data.slice;
            p = mk_at(b, tt.pointer(sl.elem, sl.is_const, true, false), p.span, .{ .cast = .{ .kind = .slice_ptr, .value = p } });
        }
        if (p.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#assume_aligned' takes a pointer or a slice, found {tname(b, p.ty)}");
            return error_expr(b, s);
        }
        const k = const_int(ct_value(b, expr(b, args[1], tt.usize_t())));
        if (k == null or k.! <= 0 or (k.! & (k.! - 1)) != 0 or k.! > 4096) {
            rep(b, "S007", args[1].span, $"'#assume_aligned' takes a power of two up to 4096, known when compiling");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.void_t, s, .assume_aligned, &.{ p, mk(b, tt.usize_t(), args[1].span, .{ .int = k.! }) });
    }
    if (name == "trap" or name == "breakpoint") {
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return if (name == "trap") intrinsic(b, tt.noreturn_t, s, .trap, &.{}) else intrinsic(b, tt.void_t, s, .breakpoint, &.{});
    }
    if (name == "return_address" or name == "frame_address") {
        if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
        return intrinsic(b, tt.usize_t(), s, if (name == "return_address") .return_address else .frame_address, &.{});
    }
    if (name == "is_constant") { // 优化以后 x 是不是常量
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const a = check(b, args[0], null);
        if (is_err(a.ty)) return error_expr(b, s);
        if (is_constant(a)) return mk(b, tt.bool_t, s, .{ .bool_ = true });
        if (!a.ty.is_int() and !a.ty.is_float() and a.ty.data != .bool_ and a.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#is_constant' takes a number, a bool or a pointer, found {tname(b, a.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.bool_t, s, .is_constant, &.{a});
    }
    if (name == "read_mxcsr") { // x86 的 MXCSR（舍入方式、FTZ / DAZ……）：按线程的
        if (!takes(b, n, name, args.len, 0) or !arch_only(b, name, .x86_64, s)) return error_expr(b, s);
        return intrinsic(b, tt.int_t(32, false, false), s, .read_mxcsr, &.{});
    }
    if (name == "write_mxcsr") {
        if (!takes(b, n, name, args.len, 1) or !arch_only(b, name, .x86_64, s)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .write_mxcsr, &.{expr(b, args[0], tt.int_t(32, false, false))});
    }
    if (name == "read_fpcr") { // aarch64 的 FPCR（舍入方式、FZ……）：按线程的
        if (!takes(b, n, name, args.len, 0) or !arch_only(b, name, .aarch64, s)) return error_expr(b, s);
        return intrinsic(b, tt.int_t(64, false, false), s, .read_fpcr, &.{});
    }
    if (name == "write_fpcr") {
        if (!takes(b, n, name, args.len, 1) or !arch_only(b, name, .aarch64, s)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .write_fpcr, &.{expr(b, args[0], tt.int_t(64, false, false))});
    }
    if (name == "call") return call_builtin(b, n, args);
    if (name == "compile_error" or name == "compile_error_at") return compile_error(b, n, name, args);
    return null;
}

// #attr / #attrs 的 x：类型（声明上的）、函数、#fields 给的记录（#StructField / #EnumField 的 .attrs）；别的报错、是 null
fn udas_of(b: *Body, n: *ast.Node) ?[]*hir.Expr {
    const e = ct_known(check(b, n, null));
    if (is_err(e.ty)) return null;
    switch (e.data) {
        .type_value => |t| {
            const nd = t.named();
            if (nd == null) return &.{};
            types_ready(b, t);
            return nd.udas;
        },
        .fn_ref => |f| return f.udas,
        .make_closure => |m| return m.func.udas, // 函数名当值是 Fn（不带上下文的转接）
        .struct_init => |xs| {
            if (e.ty == b.tt().struct_field_t() and xs.len > 3) return attrs_list(b, xs[3]);
            if (e.ty == b.tt().enum_field_t() and xs.len > 2) return attrs_list(b, xs[2]);
        },
        else => {},
    }
    rep(b, "S002", n.span, $"#attr takes a type, a function, or a field from #fields, found {tname(b, e.ty)}");
    return null;
}

// 记录里的 .attrs：World.attr_sets 的编号（0 是没有）
fn attrs_list(b: *Body, e: *hir.Expr) []*hir.Expr {
    const sets = b.x.c.w.attr_sets.items;
    return switch (e.data) {
        .int => |i| if (i > 0 and i < (sets.len as i512)) sets[i as usize] else &.{},
        else => &.{},
    };
}

// 具名类型的属性要等它解析完（声明上的属性在 apply_type_attrs 里定）
fn types_ready(b: *Body, t: *Type) void {
    named_ready(b.x.c.w, t);
}

// 字段 / 成员的属性当记录的 .attrs：记进 World.attr_sets、给编号（没有属性是 0）
fn attrs_value(b: *Body, udas: []*hir.Expr, s: ast.Span) *hir.Expr {
    const w = b.x.c.w;
    var id: usize = 0;
    if (udas.len > 0) {
        if (w.attr_sets.items.len == 0) w.attr_sets.push(w.a, &.{}).!; // 下标 0 留给“没有”
        id = w.attr_sets.items.len;
        w.attr_sets.push(w.a, udas).!;
    }
    return mk(b, b.tt().int_t(32, false, false), s, .{ .int = id as i512 });
}

// #fields(T)：结构体的字段、联合的变体、元组的元素是 [N]#StructField，枚举的成员是 [N]#EnumField；都是常量。
// .default：字段写了默认值时就是它（按字段的类型；有没有用 #has_default 问）；.attrs：库定义的属性（#attr(f, T) 读）
fn fields_of(b: *Body, t: *Type, s: ast.Span, arg: ast.Span) *hir.Expr {
    const tt = b.tt();
    if (is_err(t)) return error_expr(b, s);
    const str_t = tt.slice(tt.u8_t(), true);
    var items: List(*hir.Expr) = .{};
    if (t.data == .enum_) {
        const ef = tt.enum_field_t();
        const unit = t.data.enum_.named.unit;
        for m in t.data.enum_.members.items {
            const xs = mem.alloc(b.al(), *hir.Expr, 4).!;
            xs[0] = mk(b, str_t, s, .{ .str = m.name });
            xs[1] = mk(b, tt.int_t(64, true, false), s, .{ .int = m.value as i512 });
            xs[2] = attrs_value(b, m.udas, s);
            xs[3] = str_value(b, if (m.span.end > 0) doc_text(b, unit, m.span.begin) else "", s);
            items.push(b.al(), mk(b, ef, s, .{ .struct_init = xs })).!;
        }
        const n = items.items.len;
        return mk(b, tt.array(ef, n), s, .{ .array_init = items.to_owned_slice(b.al()).! });
    }
    const sf = tt.struct_field_t();
    switch (t.data) {
        .struct_ => |si| { // 写出来的结构体：字段前面的文档注释（元组、编译器造的没有）
            const declared = !si.structural();
            for fd in si.fields.items { items.push(b.al(), field_item(b, sf, fd.name, fd.ty, fd.default, fd.udas, if (declared and fd.span.end > 0) doc_text(b, si.named.unit, fd.span.begin) else "", s)).!; }
        },
        .union_ => |ut| {
            for v in ut.variants.items { items.push(b.al(), field_item(b, sf, v.name, v.payload, null, v.udas, if (v.span.end > 0) doc_text(b, ut.named.unit, v.span.begin) else "", s)).!; }
        },
        else => {
            rep(b, "S002", arg, $"#fields takes a struct, a tagged union, an enum or a tuple type, found {tname(b, t)}");
            return error_expr(b, s);
        },
    }
    const n = items.items.len;
    return mk(b, tt.array(sf, n), s, .{ .array_init = items.to_owned_slice(b.al()).! });
}

fn field_item(b: *Body, sf: *Type, name: []const u8, ft: *Type, def: ?*hir.Expr, udas: []*hir.Expr, doc_str: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5).!;
    xs[0] = mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = name });
    xs[1] = type_value(b, ft, s);
    xs[2] = def orelse mk(b, tt.anyval_t, s, .undef);
    xs[3] = attrs_value(b, udas, s);
    xs[4] = str_value(b, doc_str, s);
    return mk(b, sf, s, .{ .struct_init = xs });
}

fn str_value(b: *Body, text: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
}

// 声明前面紧挨着的文档注释（第一段和正文，不带 @param 这些标签；没有是 ""）：unit 是声明所在的模块，begin 是声明里的一个位置
fn doc_text(b: *Body, unit: u32, begin: u32) []const u8 {
    const d = doc_comment(b, unit, begin);
    if (d == null) return "";
    return if (d.body.len == 0) d.summary else fmt.alloc_print(b.al(), $"{d.summary}\n\n{d.body}").!;
}

fn doc_comment(b: *Body, unit: u32, begin: u32) ?doc.DocComment {
    const w = b.x.c.w;
    if (unit >= w.prog.units.items.len) return null;
    var lines: LineIndex = undefined;
    if (w.doc_lines.get(unit)) |existing| lines = existing else {
        const l = LineIndex.init(w.a, w.prog.units.items[unit].text).!;
        w.doc_lines.put(w.a, unit, l).!;
        lines = l;
    }
    return doc.doc_before(b.al(), &lines, begin);
}

// #decls：类型里的声明按写的次序；模块的照它的名字表（别的模块只给 pub 的）
fn decls_of(b: *Body, arg: *ast.Node, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const w = b.x.c.w;
    const dt = tt.decl_t();
    var items: List(*hir.Expr) = .{};
    if (module_named(b.ctx(), arg)) |ms| {
        if (ms.unit >= w.mods.len) return error_expr(b, s);
        const m = &w.mods[ms.unit];
        const own = ms.unit == b.x.c.unit;
        for *sym in m.symbols.items {
            if (!own and !sym.is_pub) continue;
            const node = sym.decl;
            if (node == null) continue;
            var udas: []*hir.Expr = &.{};
            const kind: u8 = switch (sym.kind) {
                .fn_ => 0,
                .global => if (node.data == .var_decl and !node.data.var_decl.is_const) 2 else 1,
                .type => 3,
                else => continue,
            };
            if (sym.kind == .fn_ and !sym.generic) {
                resolve(m, sym);
                if (sym.func) |f| udas = f.udas;
            } else if (sym.kind == .type) {
                resolve(m, sym);
                if (sym.ty) |st| {
                    if (st.named()) |nd| udas = nd.udas;
                }
            }
            items.push(b.al(), decl_item(b, dt, sym.name, kind, sym.is_pub, udas, doc_text(b, ms.unit, node.span.begin), s)).!;
        }
        return mk(b, tt.array(dt, items.items.len), s, .{ .array_init = items.to_owned_slice(b.al()).! });
    }
    const t = resolve_type(b.ctx(), arg);
    if (is_err(t)) return error_expr(b, s);
    const nd = t.named();
    if (nd == null) {
        rep(b, "S002", arg.span, $"#decls takes a struct, an enum or a union type, or a module, found {tname(b, t)}");
        return error_expr(b, s);
    }
    named_ready(w, t);
    const decl = nd.decl;
    if (decl == null) return mk(b, tt.array(dt, 0), s, .{ .array_init = &.{} });
    if (decl.data != .container_type) return mk(b, tt.array(dt, 0), s, .{ .array_init = &.{} });
    for node in decl.data.container_type.decls {
        switch (node.data) {
            .fn_decl => |f| {
                var udas: []*hir.Expr = &.{};
                if (method_of(w, t, f.name)) |m| udas = m.udas;
                items.push(b.al(), decl_item(b, dt, f.name, 0, f.is_pub, udas, doc_text(b, nd.unit, node.span.begin), s)).!;
            },
            .var_decl => |v| {
                var kind: u8 = if (v.is_const) 1 else 2;
                var udas: []*hir.Expr = &.{};
                if (type_member(w, t, v.name)) |m| {
                    if (m.kind == .type) {
                        kind = 3;
                        if (m.ty) |mt| {
                            if (mt.named()) |mnd| udas = mnd.udas;
                        }
                    }
                }
                items.push(b.al(), decl_item(b, dt, v.name, kind, v.is_pub, udas, doc_text(b, nd.unit, node.span.begin), s)).!;
            },
            else => {},
        }
    }
    return mk(b, tt.array(dt, items.items.len), s, .{ .array_init = items.to_owned_slice(b.al()).! });
}

fn decl_item(b: *Body, dt: *Type, name: []const u8, kind: u8, is_pub: bool, udas: []*hir.Expr, doc_str: []const u8, s: ast.Span) *hir.Expr {
    const tt = b.tt();
    const xs = mem.alloc(b.al(), *hir.Expr, 5).!;
    xs[0] = str_value(b, name, s);
    xs[1] = mk(b, tt.decl_kind_t(), s, .{ .int = kind as i512 });
    xs[2] = mk(b, tt.bool_t, s, .{ .bool_ = is_pub });
    xs[3] = attrs_value(b, udas, s);
    xs[4] = str_value(b, doc_str, s);
    return mk(b, dt, s, .{ .struct_init = xs });
}

// #params(f)：f 是函数（名字、类型上的函数、函数值）
fn params_of(b: *Body, e: *hir.Expr, s: ast.Span, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    const f: *hir.Function = switch (e.data) {
        .fn_ref => |x| x,
        .make_closure => |m| m.func,
        else => {
            if (!is_err(e.ty)) rep(b, "S002", at, $"#params takes a function, found {tname(b, e.ty)}");
            return error_expr(b, s);
        },
    };
    const sig = f.ty;
    if (sig == null) return error_expr(b, s);
    const ps = sig.data.function.params;
    // 函数当值时拿到的可能是转接函数（Fn 的前面多一个上下文参数）：按声明的参数从后面对齐
    const off = if (ps.len > f.decl.params.len) ps.len - f.decl.params.len else 0;
    const pt = tt.param_t();
    const dc = doc_comment(b, f.unit, f.decl.name_span.begin);
    var items: List(*hir.Expr) = .{};
    for p, i in f.decl.params, [0..) {
        if (i + off >= ps.len) break;
        const xs = mem.alloc(b.al(), *hir.Expr, 4).!;
        xs[0] = str_value(b, p.name, s);
        xs[1] = type_value(b, ps[i + off], s);
        xs[2] = if (i < f.defaults.len and f.defaults[i] != null) f.defaults[i].! else mk(b, tt.anyval_t, s, .undef);
        xs[3] = str_value(b, if (dc != null) (if (dc.param(p.name)) |tag| tag.text else "") else "", s);
        items.push(b.al(), mk(b, pt, s, .{ .struct_init = xs })).!;
    }
    return mk(b, tt.array(pt, items.items.len), s, .{ .array_init = items.to_owned_slice(b.al()).! });
}

// #doc(x)：类型（声明上的）、函数的文档注释；#fields / #decls / #params 的项就是它的 .doc
fn doc_of(b: *Body, e: *hir.Expr, s: ast.Span, at: ast.Span) *hir.Expr {
    const tt = b.tt();
    switch (e.data) {
        .type_value => |t| {
            const nd = t.named();
            if (nd == null) return str_value(b, "", s);
            return str_value(b, doc_text(b, nd.unit, nd.name_span.begin), s);
        },
        .fn_ref => |f| return str_value(b, doc_text(b, f.unit, f.decl.name_span.begin), s),
        .make_closure => |m| return str_value(b, doc_text(b, m.func.unit, m.func.decl.name_span.begin), s),
        .struct_init => |xs| {
            if (e.ty == tt.struct_field_t() or e.ty == tt.decl_t()) return xs[4];
            if (e.ty == tt.enum_field_t() or e.ty == tt.param_t()) return xs[3];
        },
        else => {},
    }
    if (!is_err(e.ty)) rep(b, "S002", at, $"#doc takes a type, a function, or an item of #fields / #decls / #params, found {tname(b, e.ty)}");
    return error_expr(b, s);
}

// #expect 失败时返回 error.expect_failed，调用方显式处理。
fn expect_type(b: *Body) *Type {
    const tt = b.tt();
    b.x.c.w.note_error("expect_failed");
    return tt.error_union(tt.error_literal("expect_failed"), tt.void_t);
}

// #expect(cond)：cond 是一个比较时两边各算一次、存进隐藏变量，失败时打出两边的值
fn expect_test(b: *Body, n: *ast.Node, arg: *ast.Node) *hir.Expr {
    const s = n.span;
    const rt = expect_type(b);
    var c = expr(b, arg, b.tt().bool_t);
    if (is_err(c.ty)) return error_expr(b, s);
    const pre = new_block(b, s);
    const x = mem.create(b.al(), hir.Expect).!;
    x.* = .{ .ok = c, .text = n_text(b, arg.span) };
    // power assert：条件里能打出来的子表达式按算的先后存进隐藏变量，失败时一个个打出值（运行器的 expect_note；只在测试构建里有）
    var parts: List(Part) = .{};
    const notes = std_decl(b.x.c.w, "std.diag.runner", "expect_note") != null;
    if (c.data == .compare and types.expect_kind(c.data.compare.lhs.ty) != .plain) {
        const cmp = &c.data.compare;
        x.kind = types.expect_kind(cmp.lhs.ty);
        // 左边整个算完（存进隐藏变量）再碰右边：右边可能看左边改过的状态（reader.read(37) == text[37..reader.end()]）
        if (notes) cmp.lhs = hoist_parts(b, cmp.lhs, pre, &parts);
        cmp.lhs = hoist_side(b, cmp.lhs, pre);
        if (notes) cmp.rhs = hoist_parts(b, cmp.rhs, pre, &parts);
        cmp.rhs = hoist_side(b, cmp.rhs, pre);
        x.lhs = cmp.lhs;
        x.rhs = cmp.rhs;
        x.op = cmp.op;
    } else if (notes) {
        c = hoist_parts(b, c, pre, &parts);
    }
    x.ok = c;
    if (parts.items.len > 0) { // if (!ok) { expect_note("price * qty", t1); … }
        const ok = hoist_side(b, c, pre);
        x.ok = ok;
        const notes_blk = new_block(b, s);
        for pt in parts.items {
            const text = mk(b, b.tt().slice(b.tt().u8_t(), true), s, .{ .str = pt.text });
            notes_blk.stmts.push(b.al(), st(b, s, .{ .expr = call_std(b, "std.diag.runner", "expect_note", &.{}, &.{ text, pt.value }, b.at(s)) })).!;
        }
        const failed = mk(b, b.tt().bool_t, s, .{ .unary = .{ .op = .not, .operand = ok } });
        pre.stmts.push(b.al(), st(b, s, .{ .if_ = .{ .cond = failed, .then = st(b, s, .{ .block = notes_blk }), .otherwise = null } })).!;
    }
    const exit_value: *hir.Expr = stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = x }));
    parts.deinit(b.al());
    return exit_value;
}

const Part = struct { text: []const u8, value: *hir.Expr };

// 能在 #expect 的说明里打出来的值（插值认得的标量）
fn printable(t: *Type) bool {
    return t.is_int() or t.is_float() or t.is_decimal() or t.is_fixed() or t.data == .bool_ or t.data == .enum_ or t.data == .error_set or types.is_string(t);
}

// e 的子表达式（先下面的、从左往右，同算的先后）里能打出来的、不是常量的，存进隐藏变量、记进 parts；返回换好的 e。
// 先后不能变：兄弟里前面的一个留在原处、又不是纯的（里面有调用）时，后面的都不提前（不然它们先算了）；
// and / or 的右边不动（只在左边成立 / 不成立时才算，提前存会改掉短路）；e 本身不记（调用方处理）
fn hoist_parts(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *List(Part)) *hir.Expr {
    var blocked = false;
    switch (e.data) {
        .binary => |*x| {
            x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked);
            x.rhs = hoist_next(b, x.rhs, pre, parts, &blocked);
        },
        .compare => |*x| {
            x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked);
            x.rhs = hoist_next(b, x.rhs, pre, parts, &blocked);
        },
        .unary => |*x| x.operand = hoist_next(b, x.operand, pre, parts, &blocked),
        .cast => |*x| x.value = hoist_next(b, x.value, pre, parts, &blocked),
        .logical => |*x| x.lhs = hoist_next(b, x.lhs, pre, parts, &blocked),
        .call => |*x| {
            for *a in x.args { a.* = hoist_next(b, a.*, pre, parts, &blocked); }
        },
        else => {},
    }
    return e;
}

// 兄弟里的下一个：前面挡住了就照原样
fn hoist_next(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *List(Part), blocked: *bool) *hir.Expr {
    if (blocked.*) return e;
    const r = hoist_part(b, e, pre, parts);
    if (r.data != .local and !pure(r)) blocked.* = true;
    return r;
}

fn hoist_part(b: *Body, e: *hir.Expr, pre: *hir.Block, parts: *List(Part)) *hir.Expr {
    const inner = hoist_parts(b, e, pre, parts);
    if (!printable(inner.ty) or is_constant(inner) or parts.items.len >= 16) return inner;
    const at = n_span(b, inner);
    const text = n_text(b, at);
    const local = hoist_side(b, inner, pre);
    parts.push(b.al(), .{ .text, .value = local }).!;
    return local;
}

// 算它没有副作用、也不看会被改的状态以外的东西（里面没有调用）：后算先算一样、算两遍和算一遍一样（#expect 的子表达式、xs[^1] 的长度）
pub fn pure(e: *const hir.Expr) bool {
    return switch (e.data) {
        .int, .float, .float_bits, .rat, .bool_, .str, .local, .global, .type_value, .opt_none, .error_const, .fn_ref => true,
        .binary => |x| pure(x.lhs) and pure(x.rhs),
        .compare => |x| pure(x.lhs) and pure(x.rhs),
        .unary => |x| pure(x.operand),
        .cast => |x| pure(x.value),
        .field => |x| pure(x.base),
        .deref => |x| pure(x),
        else => false,
    };
}

fn hoist_side(b: *Body, side: *hir.Expr, pre: *hir.Block) *hir.Expr {
    const at = n_span(b, side);
    const l = hidden_local(b, "__expect", side.ty, at);
    pre.stmts.push(b.al(), var_stmt(b, at, l, side)).!;
    return local_ref(b, l, at);
}

// #expect_snapshot(v)：v 写成文字和存着的快照比（运行器的 expect_snapshot；只在测试构建里有）
fn expect_snapshot(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (!takes(b, n, "expect_snapshot", args.len, 1)) return error_expr(b, s);
    if (std_decl(b.x.c.w, "std.diag.runner", "expect_snapshot") == null) {
        b.x.c.err("S004", b.at(s), "#expect_snapshot only works in tests (basalt test)");
        return error_expr(b, s);
    }
    var v = check(b, args[0], null);
    if (is_err(v.ty)) return error_expr(b, s);
    if (v.ty.data == .untyped_int) v = coerce(b, v, tt.int_t(64, true, false));
    if (v.ty.data == .untyped_float) v = coerce(b, v, tt.f64_t());
    const u = b.x.c.src();
    var line: u32 = 1;
    for ch in u.text[0..#min(s.begin as usize, u.text.len)] {
        if (ch == '\n') line += 1;
    }
    const str = tt.slice(tt.u8_t(), true);
    const key = mk(b, str, s, .{ .str = u.key });
    const shown = mk(b, str, s, .{ .str = u.path });
    const ln = mk(b, tt.int_t(32, false, false), s, .{ .int = line as i512 });
    return call_std(b, "std.diag.runner", "expect_snapshot", &.{}, &.{ key, shown, ln, v }, b.at(s));
}

// #expect_error(error.x, e)：e 要是错误 x（没出错、是别的错误都算失败，打出拿到的）
fn expect_error(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (args.len != 2) {
        rep(b, "S010", s, $"#expect_error takes the expected error and an error union: '#expect_error(error.x, f())'");
        return error_expr(b, s);
    }
    const rt = expect_type(b);
    const e = check(b, args[1], null);
    if (e.ty.data == .union_ and e.ty.has_error_branch()) {
        const wanted = expr(b, args[0], e.ty);
        if (is_err(wanted.ty)) return error_expr(b, s);
        if (wanted.data != .union_init or wanted.data.union_init.payload == null or wanted.data.union_init.payload.!.ty.error_base == null) {
            rep(b, "S002", args[0].span, $"#expect_error needs a marked error member");
            return error_expr(b, s);
        }
        const init = wanted.data.union_init;
        const member = init.payload.!;
        const pre = new_block(b, s);
        const saved = hidden_local(b, "__tested", e.ty, args[1].span);
        pre.stmts.push(b.al(), var_stmt(b, args[1].span, saved, e)).!;
        const ref = local_ref(b, saved, args[1].span);
        const matches = tag_matches(b, ref, init.variant);
        const payload = mk(b, member.ty, s, .{ .payload = .{ .base = ref, .variant = init.variant, .checked = false } });
        const same = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .eq, .lhs = payload, .rhs = member } });
        const ok = mk(b, tt.bool_t, s, .{ .logical = .{ .is_and = true, .lhs = matches, .rhs = same } });
        const info = mem.create(b.al(), hir.Expect).!;
        // 只取静态成员的名字。动态期望值已经参与短路比较，报告失败时不能再求值。
        var name: []const u8 = "";
        if (member.data == .int) {
            for m in member.ty.data.enum_.members.items {
                if (m.value == member.data.int) { name = m.name; break; }
            }
        }
        info.* = .{ .ok, .text = n_text(b, args[0].span.to(args[1].span)), .marked = .{ .result = ref, .want = name } };
        return stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = info }));
    }
    if (args[0].data != .error_lit) {
        rep(b, "S002", args[0].span, $"the first argument of #expect_error is the expected error: 'error.x'");
        return error_expr(b, s);
    }
    const want = args[0].data.error_lit;
    if (e.ty.data != .error_union) {
        if (!is_err(e.ty)) rep(b, "S002", args[1].span, $"#expect_error needs an error union, found {tname(b, e.ty)}");
        return error_expr(b, s);
    }
    const eu = e.ty.data.error_union;
    if (!eu.set.data.error_set.has(want)) {
        rep(b, "S002", args[0].span, $"{tname(b, e.ty)} can't be error.{want}, so this always fails");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const tmp = hidden_local(b, "__res", e.ty, args[1].span);
    pre.stmts.push(b.al(), var_stmt(b, args[1].span, tmp, e)).!;
    const code = mk(b, eu.set, args[1].span, .{ .err_code = local_ref(b, tmp, args[1].span) });
    const got = coerce(b, code, tt.any_error()); // 没出错是 0
    b.x.c.w.note_error(want);
    const w = coerce(b, mk(b, tt.error_literal(want), args[0].span, .{ .error_const = want }), tt.any_error());
    const x = mem.create(b.al(), hir.Expect).!;
    x.* = .{ .ok = mk(b, tt.bool_t, s, .{ .compare = .{ .op = .eq, .lhs = got, .rhs = w } }), .kind = .error_union, .lhs = got, .rhs = w, .text = n_text(b, args[0].span.to(args[1].span)) };
    return stmt_expr(b, rt, s, pre, mk(b, rt, s, .{ .expect = x }));
}

// #hash(x)：u64（syntax.md 第 5.2 节）——整数、bool、枚举、指针、错误按 64 位混，浮点按 f64，字符串按字节，
// 元组和编译器造的结构体逐个字段混，具名类型调它的 hash(self) u64；别的给 null
fn hash_of(b: *Body, x: *hir.Expr, span: ast.Span, pre: *hir.Block) ?*hir.Expr {
    const tt = b.tt();
    const u64_t = tt.int_t(64, false, false);
    const t = x.ty;
    if (t.is_int() or t.data == .bool_ or t.data == .enum_ or t.data == .pointer or t.data == .error_set) return mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = x } });
    if (t.is_float()) return mk(b, u64_t, span, .{ .hash = .{ .kind = .f64_, .a = x } });
    if (t.is_decimal()) return mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = decimal_call(b, "normalize", &.{}, &.{x}, b.at(span)) } }); // 2.50 和 2.5 一样
    if (t.is_fixed()) return mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = mk_at(b, t.data.fixed.int, x.span, .{ .cast = .{ .kind = .reinterpret, .value = x } }) } });
    if (types.is_string(t)) return mk(b, u64_t, span, .{ .hash = .{ .kind = .bytes, .a = x } });
    if (t.data == .struct_ and t.data.struct_.structural()) {
        var bad: ?usize = null;
        return fields_hash(b, t, hoist(b, x, pre, "__hash"), span, pre, &bad);
    }
    if (t.named() != null) {
        named_ready(b.x.c.w, t); // 它的 @derive(.hash) 先生成
        const hf = method_of(b.x.c.w, t, "hash");
        if (hf == null) return null;
        const sig = hf.ty;
        if (sig == null) return null;
        if (sig.data.function.params.len != 1 or sig.data.function.ret != u64_t) return null;
        const self = self_value(b, x, sig.data.function.params[0], t, span, "hash");
        if (self == null) return null;
        const args = mem.alloc(b.al(), *hir.Expr, 1).!;
        args[0] = self;
        return mk(b, u64_t, span, .{ .call = .{ .callee = hf, .args } });
    }
    return null;
}

// 逐个字段混哈希：h = #hash(f0)，h = mix(h, #hash(f1))……；x 是 pure 的；字段不支持时 bad 记第几个、给 null
pub fn fields_hash(b: *Body, t: *Type, x: *hir.Expr, span: ast.Span, pre: *hir.Block, bad: *?usize) ?*hir.Expr {
    const u64_t = b.tt().int_t(64, false, false);
    var h: ?*hir.Expr = null;
    for fd, i in t.data.struct_.fields.items, [0..) {
        const fh = hash_of(b, mk(b, fd.ty, span, .{ .field = .{ .base = x, .index = i as u32 } }), span, pre);
        if (fh == null) {
            if (bad.* == null) bad.* = i;
            continue;
        }
        h = if (h) |prev| mk(b, u64_t, span, .{ .hash = .{ .kind = .mix, .a = prev, .b = fh } }) else fh;
    }
    if (bad.* != null) return null;
    return h orelse mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = mk(b, u64_t, span, .{ .int = 0 }) } });
}

// #call(f, args)：f 是 Fn / *fn 的值，args 是元组（或没写类型的结构体），按字段的顺序展开成实参（同 Zig 的 @call）
fn call_builtin(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    if (!takes(b, n, "call", args.len, 2)) return error_expr(b, s);
    const f = check(b, args[0], null);
    const t = check(b, args[1], null);
    if (is_err(f.ty) or is_err(t.ty)) return error_expr(b, s);
    var sig: ?*Type = null;
    var closure = false;
    if (f.ty.data == .closure) {
        sig = f.ty.data.closure;
        closure = true;
    } else if (f.ty.data == .pointer and f.ty.data.pointer.elem.data == .function) {
        sig = f.ty.data.pointer.elem;
    }
    const fs = sig;
    if (fs == null) {
        rep(b, "S011", args[0].span, $"'#call' calls a function value ('Fn(…) R' or '*fn (…) R'), found {tname(b, f.ty)}");
        return error_expr(b, s);
    }
    const params = fs.data.function.params;
    if (t.ty.data != .struct_ or t.ty.data.struct_.fields.items.len != params.len) {
        const plural = if (params.len == 1) "" else "s";
        rep(b, "S010", args[1].span, $"'#call' needs a tuple of {params.len} argument{plural}, found {tname(b, t.ty)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s); // 元组只算一次
    const tmp = hidden_local(b, "__args", t.ty, args[1].span);
    pre.stmts.push(b.al(), var_stmt(b, args[1].span, tmp, t)).!;
    const xs = mem.alloc(b.al(), *hir.Expr, params.len).!;
    for fld, i in t.ty.data.struct_.fields.items, [0..) {
        const field_e = mk(b, fld.ty, args[1].span, .{ .field = .{ .base = local_ref(b, tmp, args[1].span), .index = i as u32 } });
        xs[i] = coerce(b, field_e, params[i]);
        if (is_err(xs[i].ty)) return error_expr(b, s);
    }
    const cv = mem.create(b.al(), hir.CallValue).!;
    cv.* = .{ .callee = f, .lowered = if (closure) with_ctx(b, fs) else fs, .closure, .args = xs };
    return stmt_expr(b, fs.data.function.ret, s, pre, mk(b, fs.data.function.ret, s, .{ .call_value = cv }));
}

// #compile_error("…") / #compile_error_at(s, offset, "…")：查到就报（放在编译期就知道条件的 if 里，走不到的那支不查）；
// _at 报在字符串参数在调用处的那个字面量里的第几个字节。报了以后这个函数后面连带的错不再报（check_body 里去掉）
fn compile_error(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const at = name == "compile_error_at";
    if (!takes(b, n, name, args.len, if (at) 3 else 1)) return error_expr(b, s);
    // comptime { … } 和类型函数里：编译期跑到才报（消息可以是算出来的字符串；条件要调函数才知道的 if 查的时候剪不掉）
    if ((b.ct_block_depth != 0 or in_type_fn(b)) and !at) {
        const str_t = b.tt().slice(b.tt().u8_t(), true);
        var m: ?*hir.Expr = null;
        if (args[0].data == .istring) {
            if (ct_string(b, args[0], "the message")) |text| m = mk(b, str_t, args[0].span, .{ .str = text });
        } else {
            m = expr(b, args[0], str_t);
        }
        const msg = m;
        if (msg == null) return error_expr(b, s);
        return intrinsic(b, b.tt().noreturn_t, s, .compile_error, &.{msg});
    }
    var where = b.at(s);
    if (at) {
        const lit = ct_value(b, check(b, args[0], null));
        const off = const_int(ct_value(b, check(b, args[1], null)));
        if (lit.data != .str or off == null) {
            if (lit.data != .str) {
                rep(b, "S019", args[0].span, $"'#compile_error_at' points into a compile-time string (a 'comptime' string parameter)");
            } else {
                rep(b, "S019", args[1].span, $"the offset must be known at compile time");
            }
            return error_expr(b, s);
        }
        // 编辑器也检查未选中的分支，偏移可能是查找失败的哨兵值。先用原位宽界定范围再缩窄。
        where = lit.span;
        const room = (lit.span.end as i512) - (lit.span.begin as i512) - 1;
        if (off.! >= 0 and off.! < room) {
            const begin = lit.span.begin + 1 + (off.! as u32);
            where = .{ .unit = lit.span.unit, .begin, .end = begin + 1 };
        }
    }
    if (ct_string(b, args[if (at) 2 else 0], "the message")) |m| {
        b.x.c.err("S029", where, m);
        if (b.ct_error_mark == null) b.ct_error_mark = b.x.c.w.mark();
    }
    return error_expr(b, s);
}

// ---------------------------------------------------------------- 向量和矩阵（syntax.md 第 6.2、6.3 节；同 C++ 的 check/vectors.cpp）
// 运算符逐个分量（标量广播）、矩阵乘、比较得到 bool 向量、下标和分量（v.x、v.xyz）、as、#where 和向量的内建。
// 矩阵是按列主序的一串分量（同 clang 的 matrix_type）

const max_lanes: u64 = 256;

fn is_matrix(t: *const Type) bool {
    return t.data == .vector and t.data.vector.rows > 0;
}

fn cols_of(v: types.VectorInfo) u32 {
    return if (v.rows > 0) v.len / v.rows else v.len;
}

// 标量广播到每个分量：常量直接做成常量向量（全局变量的初值也能用），别的生成时是 insertelement + shufflevector
fn splat_value(b: *Body, x: *hir.Expr, vt: *Type, s: ast.Span) *hir.Expr {
    const n = vt.data.vector.len;
    if (is_constant(x)) {
        const xs = mem.alloc(b.al(), *hir.Expr, n).!;
        for *e in xs { e.* = x; }
        return mk(b, vt, s, .{ .array_init = xs });
    }
    return intrinsic(b, vt, s, .splat, &.{x});
}

// 和向量一起算的另一边：同样的向量照旧，标量（含没写类型的字面量）落到分量的类型上再广播
pub fn broadcast(b: *Body, x: *hir.Expr, vt: *Type) *hir.Expr {
    if (x.ty == vt or is_err(x.ty)) return x;
    if (x.ty.data == .vector) {
        const ns = tname_pair(b, vt, x.ty);
        rep(b, "S002", n_span(b, x), $"expected {ns[0]}, found {ns[1]}");
        return error_expr(b, n_span(b, x));
    }
    const c = coerce(b, x, vt.data.vector.elem);
    if (is_err(c.ty)) return c;
    return splat_value(b, c, vt, n_span(b, x));
}

// + - * / % 回绕、饱和、位运算、移位：逐个分量算，另一边是标量时广播；矩阵 × 矩阵、矩阵 × 向量、向量 × 矩阵是矩阵乘
pub fn vector_binary(b: *Body, op: hir.BinOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    var x = x0;
    var y = y0;
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const va = x.ty.data == .vector;
    const vb = y.ty.data == .vector;
    if (op == .mul and va and vb and (is_matrix(x.ty) or is_matrix(y.ty))) return mat_mul(b, x, y, s, op_span);
    const tt = b.tt();
    if (op == .shl or op == .shr or op == .shl_sat) {
        if (!va) {
            rep(b, "S002", op_span, $"a scalar isn't shifted by a vector; broadcast it first: '#splat({tname(b, y.ty)}, x)'");
            return error_expr(b, s);
        }
        const v = x.ty.data.vector;
        if (!arith_ok(b, op, v.elem, op_span)) return error_expr(b, s);
        // 位数：和左边的分量一样宽的无符号整数——标量广播，或者同样长的无符号整数向量
        const et = v.elem.data.int;
        const at = tt.vector(tt.int_t(et.bits, false, false), v.len, v.rows);
        if (vb) {
            const w = y.ty.data.vector;
            if (w.len != v.len or !w.elem.is_int() or w.elem.data.int.is_signed) {
                rep(b, "S002", n_span(b, y), $"the shift amount of {tname(b, x.ty)} is an unsigned integer or a {tname(b, tt.vector(at.data.vector.elem, v.len, 0))}, found {tname(b, y.ty)}");
                return error_expr(b, s);
            }
            if (y.ty != at) y = mk_at(b, at, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
        } else {
            y = shift_amount(b, y, v.elem, op == .shl_sat);
            if (is_err(y.ty)) return error_expr(b, s);
            const ae = at.data.vector.elem;
            if (y.data == .int) {
                y = mk_at(b, ae, y.span, .{ .int = y.data.int });
            } else if (y.ty != ae) {
                y = mk_at(b, ae, y.span, .{ .cast = .{ .kind = .int_resize, .value = y } });
            }
            y = splat_value(b, y, at, n_span(b, y));
        }
        return mk(b, x.ty, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
    }
    const vt = if (va) x.ty else y.ty;
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const bits = op == .band or op == .bor or op == .bxor;
    const elem = vt.data.vector.elem;
    if (!(bits and elem.data == .bool_) and !arith_ok(b, op, elem, op_span)) return error_expr(b, s);
    return mk(b, vt, s, .{ .binary = .{ .op, .lhs = x, .rhs = y } });
}

// 矩阵乘：#Matrix(R, K) × #Matrix(K, C) → #Matrix(R, C)；矩阵 × #Vector(K)（当一列）→ #Vector(R)；#Vector(R)（当一行）× 矩阵 → #Vector(C)
fn mat_mul(b: *Body, x: *hir.Expr, y: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    const va = x.ty.data.vector;
    const vb = y.ty.data.vector;
    const ar: u32 = if (va.rows > 0) va.rows else 1;
    const ak: u32 = if (va.rows > 0) cols_of(va) else va.len;
    const bk: u32 = if (vb.rows > 0) vb.rows else vb.len;
    const bc: u32 = if (vb.rows > 0) cols_of(vb) else 1;
    if (va.elem != vb.elem or ak != bk) {
        const why = if (va.elem != vb.elem) "the element types differ" else fmt.alloc_print(b.al(), $"{ak} columns against {bk} rows").!;
        rep(b, "S002", op_span, $"can't multiply {tname(b, x.ty)} by {tname(b, y.ty)}: {why}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    const rt = if (va.rows > 0 and vb.rows > 0) tt.vector(va.elem, ar * bc, ar) else tt.vector(va.elem, if (va.rows > 0) ar else bc, 0);
    return intrinsic(b, rt, s, .mat_mul, &.{ x, y });
}

// 向量的比较：逐个分量比，得到同样长的 bool 向量（掩码）；矩阵不比
pub fn vector_compare(b: *Body, c: hir.CmpOp, x0: *hir.Expr, y0: *hir.Expr, s: ast.Span, op_span: ast.Span) *hir.Expr {
    if (is_err(x0.ty) or is_err(y0.ty)) return error_expr(b, s);
    const vt = if (x0.ty.data == .vector) x0.ty else y0.ty;
    const x = broadcast(b, x0, vt);
    const y = broadcast(b, y0, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    const eq_ne = c == .eq or c == .ne;
    const elem = vt.data.vector.elem;
    if (is_matrix(vt) or !(elem.is_numeric() or (eq_ne and elem.data == .bool_))) {
        const hint = if (is_matrix(vt)) " (compare its elements, or convert it to a #Vector with 'as')" else "";
        rep(b, "S002", op_span, $"can't compare {tname(b, vt)}{hint}");
        return error_expr(b, s);
    }
    const tt = b.tt();
    return mk(b, tt.vector(tt.bool_t, vt.data.vector.len, 0), s, .{ .compare = .{ .op = c, .lhs = x, .rhs = y } });
}

// as：同样形状的向量之间逐个分量转（规则同标量的 as）；[N]T 和 #Vector(N, T) 互转；分量一样、个数一样的向量和矩阵互转
pub fn vector_cast(b: *Body, e: *hir.Expr, to: *Type, s: ast.Span) *hir.Expr {
    const from = e.ty;
    if (array_like(to, from) or array_like(from, to)) return mk(b, to, s, .{ .cast = .{ .kind = .array_vector, .value = e } });
    if (from.data == .vector and to.data == .vector and from.data.vector.len == to.data.vector.len) {
        const vf = from.data.vector;
        const vt = to.data.vector;
        if (vf.elem == vt.elem) return mk(b, to, s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
        if (vf.rows == vt.rows) {
            const fe = vf.elem;
            const te = vt.elem;
            if (fe.is_int() and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .int_resize, .value = e, .checked = !int_widens(fe, te) } });
            if (fe.is_int() and te.is_float()) return mk(b, to, s, .{ .cast = .{ .kind = .int_to_float, .value = e } });
            if (fe.is_float() and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .float_to_int, .value = e } });
            if (fe.is_float() and te.is_float()) return mk(b, to, s, .{ .cast = .{ .kind = .float_resize, .value = e } });
            if (fe.data == .bool_ and te.is_int()) return mk(b, to, s, .{ .cast = .{ .kind = .bool_to_int, .value = e } });
        }
    }
    const hint = if (to.data == .vector and from.data != .vector and from.data != .array) fmt.alloc_print(b.al(), $" (broadcast a scalar with '#splat({tname(b, to)}, x)')").! else "";
    rep(b, "S002", s, $"can't convert {tname(b, from)} to {tname(b, to)}{hint}");
    return error_expr(b, s);
}

// [N]T 和 #Vector(N, T)：按内存里的样子互转
fn array_like(a: *Type, v: *Type) bool {
    return a.data == .array and v.data == .vector and a.data.array.len == v.data.vector.len and a.data.array.elem == v.data.vector.elem;
}

// v.x、v.xyz、v.wzyx：分量按 x y z w 编号；一个字母是那个分量（是位置，能赋值），几个字母是 shufflevector 出来的新向量（只读）。
// 名字里有别的字母的不是分量：给 null，照旧报没有这个字段
pub fn swizzle(b: *Body, base: *hir.Expr, vt: *Type, name: []const u8, name_span: ast.Span, span: ast.Span) ?*hir.Expr {
    if (name.len == 0 or name.len > 4) return null;
    for ch in name {
        if (ch != 'x' and ch != 'y' and ch != 'z' and ch != 'w') return null;
    }
    const v = vt.data.vector;
    const tt = b.tt();
    const u32_t = tt.int_t(32, false, false);
    const idx = mem.alloc(b.al(), *hir.Expr, name.len).!;
    for ch, k in name, [0..) {
        const i: u32 = if (ch == 'w') 3 else ch - 'x';
        if (i >= v.len) {
            rep(b, "S012", name_span, $"'{name[k..k + 1]}' is lane {i}, but {tname(b, vt)} has {v.len} lanes");
            return error_expr(b, span);
        }
        idx[k] = mk(b, u32_t, name_span, .{ .int = i });
    }
    if (idx.len == 1) return mk(b, v.elem, span, .{ .index = .{ .base, .index = mk(b, tt.usize_t(), name_span, .{ .int = idx[0].data.int }), .checked = false } });
    const mask = mk(b, tt.array(u32_t, idx.len), name_span, .{ .array_init = idx });
    return intrinsic(b, tt.vector(v.elem, name.len as u32, 0), span, .shuffle, &.{ base, mask });
}

// v[i]：一个分量；矩阵 m[r, c]：第 r 行第 c 列，按列主序是第 c * R + r 个。常量下标编译期查；运行时的 debug 档查
pub fn vector_index(b: *Body, base: *hir.Expr, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    const vt = base.ty;
    const v = vt.data.vector;
    const want: usize = if (v.rows > 0) 2 else 1;
    if (1 + ix.more.len != want) {
        const msg = if (v.rows > 0) "a matrix takes a row and a column: 'm[r, c]'" else "a vector takes one index: 'v[i]'";
        rep(b, "S002", n.span, $"{msg}");
        return error_expr(b, n.span);
    }
    const tt = b.tt();
    if (v.rows == 0) {
        const i = lane_index(b, ix.index, v.len, "index", vt);
        if (is_err(i.ty)) return error_expr(b, n.span);
        return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = i, .checked = false } });
    }
    const r = lane_index(b, ix.index, v.rows, "row", vt);
    const c = lane_index(b, ix.more[0], cols_of(v), "column", vt);
    if (is_err(r.ty) or is_err(c.ty)) return error_expr(b, n.span);
    var flat: *hir.Expr = undefined;
    if (const_int(r) != null and const_int(c) != null) {
        flat = mk(b, tt.usize_t(), n.span, .{ .int = const_int(c).! * (v.rows as i512) + const_int(r).! });
    } else {
        const rows = mk(b, tt.usize_t(), n.span, .{ .int = v.rows as i512 });
        const scaled = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .mul_wrap, .lhs = c, .rhs = rows } });
        flat = mk(b, tt.usize_t(), n.span, .{ .binary = .{ .op = .add_wrap, .lhs = scaled, .rhs = r } });
    }
    return mk(b, v.elem, n.span, .{ .index = .{ .base, .index = flat, .checked = false } });
}

// 一个下标：常量查范围；运行时的包一层 bounds（debug 档查，值就是它自己）
fn lane_index(b: *Body, node: *ast.Node, limit: u32, what: []const u8, vt: *Type) *hir.Expr {
    const i = usize_index(b, node);
    if (is_err(i.ty)) return i;
    if (const_int(i)) |v| {
        if (v >= limit as i512) {
            rep(b, "S007", node.span, $"{what} {v} is out of bounds for {tname(b, vt)}");
            return error_expr(b, node.span);
        }
        return i;
    }
    const tt = b.tt();
    return intrinsic(b, tt.usize_t(), node.span, .bounds, &.{ i, mk(b, tt.usize_t(), node.span, .{ .int = limit as i512 }) });
}

// #where (m) { … } else { … }（同 Fortran 的 WHERE）：两个块都跑，块里给向量的赋值只写掩码是 true（else 块里是 false）的分量，
// 就是 v = #select(m, 新的, v)；套着的 #where 和外层的掩码与起来
pub const Mask = struct { local: *hir.Local, ty: *Type };

fn where_mask(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    if (args.len < 2 or args.len > 3 or args[1].data != .block or (args.len == 3 and args[2].data != .block)) {
        rep(b, "S002", s, $"'#where' takes a mask and a block: '#where (x < 0) {{ y = -x; }} else {{ y = x; }}'");
        return error_expr(b, s);
    }
    const m = check(b, args[0], null);
    if (is_err(m.ty)) return error_expr(b, s);
    const mt = m.ty;
    if (mt.data != .vector or mt.data.vector.rows > 0 or mt.data.vector.elem.data != .bool_) {
        rep(b, "S002", args[0].span, $"the mask of '#where' is a bool vector (a comparison of vectors), found {tname(b, mt)}");
        return error_expr(b, s);
    }
    if (b.masks.items.len > 0 and b.masks.items[^1].ty.data.vector.len != mt.data.vector.len) {
        rep(b, "S002", args[0].span, $"a '#where' inside another works on the same lanes ({b.masks.items[^1].ty.data.vector.len}), found {tname(b, mt)}");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const cond = hidden_local(b, "__where", mt, s);
    pre.stmts.push(b.al(), var_stmt(b, s, cond, m)).!;
    for blk, k in args[1..], [1..) {
        var mk_e = local_ref(b, cond, s);
        if (k == 2) mk_e = mk(b, mt, s, .{ .unary = .{ .op = .not, .operand = mk_e } });
        if (b.masks.items.len > 0) mk_e = mk(b, mt, s, .{ .binary = .{ .op = .band, .lhs = mk_e, .rhs = local_ref(b, b.masks.items[^1].local, s) } });
        const l = hidden_local(b, if (k == 1) "__where_then" else "__where_else", mt, s);
        pre.stmts.push(b.al(), var_stmt(b, s, l, mk_e)).!;
        b.masks.push(b.al(), .{ .local = l, .ty = mt }).!;
        pre.stmts.push(b.al(), branch(b, blk)).!;
        _ = b.masks.pop();
    }
    return stmt_expr(b, b.tt().void_t, s, pre, mk(b, b.tt().void_t, s, .undef));
}

// #where 的块里的赋值：v = x、v += x 都只写掩码里的分量（v = #select(m, 新的, v)）
pub fn masked_assign(b: *Body, n: *ast.Node, a: ast.Assign, lhs: *hir.Expr) ?*hir.Stmt {
    const top = b.masks.items[^1];
    const lanes = top.ty.data.vector.len;
    const vt = lhs.ty;
    if (vt.data != .vector or vt.data.vector.rows > 0 or vt.data.vector.len != lanes) {
        rep(b, "S002", a.lhs.span, $"inside '#where' an assignment goes to a vector of {lanes} lanes, found {tname(b, lhs.ty)}");
        return null;
    }
    if (lhs.data != .local and lhs.data != .global and lhs.data != .field) {
        rep(b, "S002", a.lhs.span, $"inside '#where' assign to a variable or a field (the old value is read back for the lanes that stay)");
        return null;
    }
    var v: *hir.Expr = undefined;
    if (a.op == .eq) {
        v = expr(b, a.rhs, vt);
    } else if (compound_op(a.op)) |op| {
        v = vector_binary(b, op, lhs, check(b, a.rhs, vt), n.span, n.span);
    } else {
        rep(b, "S002", n.span, $"'{tok_text(a.op)}' isn't a compound assignment");
        return null;
    }
    if (is_err(v.ty)) return null;
    const sel = intrinsic(b, vt, n.span, .select, &.{ local_ref(b, top.local, n.span), v, lhs });
    return st(b, n.span, .{ .assign = .{ .lhs, .rhs = sel } });
}

// 向量的内建（syntax.md 第 6.2、6.3 节的表）；不是向量的内建给 null
fn vector_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) ?*hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (name == "bitmask") { // #bitmask(m)：bool 向量的每个分量一位，第 i 个分量是第 i 位
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const m = vec_arg(b, name, args[0], 0);
        if (m == null) return error_expr(b, s);
        const mv = m.ty.data.vector;
        if (mv.elem.data != .bool_) {
            rep(b, "S002", args[0].span, $"'#bitmask' takes a bool vector (a comparison of vectors), found {tname(b, m.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.int_t(mv.len, false, false), s, .bitmask, &.{m});
    }
    if (name == "splat") { // #splat(V, x)：x 落到分量的类型上
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const vt = vec_type(b, name, args[0], -1);
        if (vt == null) return error_expr(b, s);
        const x = expr(b, args[1], vt.data.vector.elem);
        if (is_err(x.ty)) return error_expr(b, s);
        return splat_value(b, x, vt, s);
    }
    if (name == "load" or name == "load_aligned") { // #load(V, xs[i..])、#load(M, xs, .{ .stride = n })
        if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const vt = vec_type(b, name, args[0], -1);
        if (vt == null) return error_expr(b, s);
        const src = memory(b, args[1], vt.data.vector.elem, false);
        if (src == null) return error_expr(b, s);
        var xs: List(*hir.Expr) = .{};
        xs.push(b.al(), src).!;
        xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = if (name == "load_aligned") 1 else 0 })).!;
        if (args.len == 3 and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
        return intrinsic(b, vt, s, .vec_load, xs.to_owned_slice(b.al()).!);
    }
    if (name == "store" or name == "store_aligned") { // #store(ys[i..], v)、#store(ys, v, .{ .nontemporal = true })、#store(ys, m, .{ .stride = n })
        if (args.len < 2 or args.len > 3) return wrong_count(b, n, name, args.len, "2 or 3");
        const v = vec_arg(b, name, args[1], -1);
        if (v == null) return error_expr(b, s);
        const vt = v.ty;
        const dst = memory(b, args[0], vt.data.vector.elem, true);
        if (dst == null) return error_expr(b, s);
        // 向量的 .{ .nontemporal = true }：非时序存储，标志放在 aligned 那个常量的第 1 位
        var flags: i512 = if (name == "store_aligned") 1 else 0;
        if (args.len == 3 and !is_matrix(vt)) {
            const o = args[2];
            const ok = o.data == .anon_init and o.data.anon_init.len == 1 and o.data.anon_init[0].name == "nontemporal" and o.data.anon_init[0].value.data == .bool_lit;
            if (!ok) {
                rep(b, "S010", o.span, $"a vector's '#store' option is '.{{ .nontemporal = true }}' (a matrix takes '.{{ .stride = n }}')");
                return error_expr(b, s);
            }
            if (o.data.anon_init[0].value.data.bool_lit) flags |= 2;
        }
        var xs: List(*hir.Expr) = .{};
        xs.push(b.al(), dst).!;
        xs.push(b.al(), v).!;
        xs.push(b.al(), mk(b, tt.u8_t(), s, .{ .int = flags })).!;
        if (args.len == 3 and is_matrix(vt) and !stride(b, args[2], vt, &xs)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .vec_store, xs.to_owned_slice(b.al()).!);
    }
    if (name == "masked_load" or name == "masked_store" or name == "gather" or name == "scatter") return masked_memory(b, n, name, args);
    if (name == "shuffle") return shuffle(b, n, args);
    if (name == "where") return where_mask(b, n, args);
    if (name == "select") return select(b, n, args);
    if (reduce_op(name)) |op| { // 所有分量合成一个：add / mul / min / max（数），and / or / xor（整数、bool：全部、任一）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const v = vec_arg(b, name, args[0], -1);
        if (v == null) return error_expr(b, s);
        const e = v.ty.data.vector.elem;
        const bits = op == .reduce_and or op == .reduce_or or op == .reduce_xor;
        if (if (bits) !(e.is_int() or e.data == .bool_) else !e.is_numeric()) {
            const what = if (bits) "integer or bool" else "number";
            rep(b, "S002", args[0].span, $"'#{name}' takes {what} elements, found {tname(b, v.ty)}");
            return error_expr(b, s);
        }
        return intrinsic(b, e, s, op, &.{v});
    }
    if (name == "transpose") { // #transpose(m)：R × C → C × R
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const m = vec_arg(b, name, args[0], 1);
        if (m == null) return error_expr(b, s);
        const mv = m.ty.data.vector;
        return intrinsic(b, tt.vector(mv.elem, mv.len, cols_of(mv)), s, .transpose, &.{m});
    }
    if (name == "identity") { // #identity(M)：方阵的单位矩阵（常量）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const mt = vec_type(b, name, args[0], 1);
        if (mt == null) return error_expr(b, s);
        const mv = mt.data.vector;
        if (mv.rows != cols_of(mv)) {
            rep(b, "S002", args[0].span, $"'#identity' takes a square matrix, found {tname(b, mt)}");
            return error_expr(b, s);
        }
        const es = mem.alloc(b.al(), *hir.Expr, mv.len).!;
        for c in [0..cols_of(mv)) {
            for r in [0..mv.rows) {
                const one = r == c;
                es[c * mv.rows + r] = if (mv.elem.is_int()) mk(b, mv.elem, s, .{ .int = if (one) 1 else 0 }) else mk(b, mv.elem, s, .{ .float = if (one) 1.0 else 0.0 });
            }
        }
        return mk(b, mt, s, .{ .array_init = es });
    }
    return null;
}

fn wrong_count(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: []const u8) *hir.Expr {
    rep(b, "S010", n.span, $"'#{name}' takes {want} arguments, got {got}");
    return error_expr(b, n.span);
}

fn reduce_op(name: []const u8) ?hir.Intr {
    if (name == "reduce_add") return .reduce_add;
    if (name == "reduce_mul") return .reduce_mul;
    if (name == "reduce_min") return .reduce_min;
    if (name == "reduce_max") return .reduce_max;
    if (name == "reduce_and") return .reduce_and;
    if (name == "reduce_or") return .reduce_or;
    if (name == "reduce_xor") return .reduce_xor;
    return null;
}

// 类型实参：#Vector / #Matrix（matrix：-1 都行、0 只要向量、1 只要矩阵）
fn vec_type(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*Type {
    const t = resolve_type(b.ctx(), n);
    if (t.data == .vector and (matrix < 0 or is_matrix(t) == (matrix == 1))) return t;
    if (!is_err(t)) rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)} type, found {tname(b, t)}");
    return null;
}

fn vec_arg(b: *Body, name: []const u8, n: *ast.Node, matrix: i32) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.data == .vector and (matrix < 0 or is_matrix(e.ty) == (matrix == 1))) return e;
    rep(b, "S002", n.span, $"'#{name}' takes a {vec_what(matrix)}, found {tname(b, e.ty)}");
    return null;
}

fn vec_what(matrix: i32) []const u8 {
    return if (matrix == 1) "#Matrix" else if (matrix == 0) "#Vector" else "#Vector or #Matrix";
}

// 读写的内存：切片（[]T、*[N]T 也行，debug 档查长度够不够）或者 [*]T（不查）
fn memory(b: *Body, n: *ast.Node, elem: *Type, write: bool) ?*hir.Expr {
    const p = check(b, n, null);
    if (is_err(p.ty)) return null;
    if (p.ty.data == .pointer) {
        const pt = p.ty.data.pointer;
        if (pt.many and pt.elem == elem and (!write or !pt.is_const)) return p;
    }
    const sl = coerce(b, p, b.tt().slice(elem, !write));
    return if (is_err(sl.ty)) null else sl;
}

// 矩阵的 .{ .stride = n }：一列 R 个连着，列和列隔 n 个分量（n ≥ R）。编译期就知道的 n 现在查，不然 debug 档查
fn stride(b: *Body, opt: *ast.Node, vt: *Type, out: *List(*hir.Expr)) bool {
    const usage = "a matrix's '#load' / '#store' options are '.{ .stride = n }' (elements from one column to the next, at least the row count)";
    const ok = opt.data == .anon_init and opt.data.anon_init.len == 1 and opt.data.anon_init[0].name == "stride";
    if (!is_matrix(vt) or !ok) {
        const msg = if (is_matrix(vt)) usage else "only a #Matrix takes '#load' / '#store' options ('.{ .stride = n }')";
        rep(b, "S010", opt.span, $"{msg}");
        return false;
    }
    const value = opt.data.anon_init[0].value;
    const n = expr(b, value, b.tt().usize_t());
    if (is_err(n.ty)) return false;
    const rows = vt.data.vector.rows;
    if (const_int(ct_value(b, n))) |c| {
        if (c < rows as i512) {
            rep(b, "S007", value.span, $"the stride {c} is shorter than a column ({rows} rows)");
            return false;
        }
    }
    out.push(b.al(), n).!;
    return true;
}

// 带 mask 的读写、按下标散着读写：mask 是 #Vector(N, bool)，是的分量才碰内存；读的时候不是的分量取补的值（不写是 0）
fn masked_memory(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const load = name == "masked_load" or name == "gather";
    const scattered = name == "gather" or name == "scatter";
    // masked_load(V, xs, mask[, 补]) / masked_store(ys, v, mask) / gather(V, xs, idx[, mask[, 补]]) / scatter(ys, idx, v[, mask])
    const hi: usize = if (name == "masked_load") 4 else if (name == "masked_store") 3 else if (name == "gather") 5 else 4;
    if (args.len < 3 or args.len > hi) {
        const want = if (hi == 3) "3" else fmt.alloc_print(b.al(), $"3 or {hi}").!;
        return wrong_count(b, n, name, args.len, want);
    }
    var vt: *Type = undefined;
    var val: ?*hir.Expr = null;
    if (load) {
        const found_vt = vec_type(b, name, args[0], 0);
        if (found_vt == null) return error_expr(b, s);
        vt = found_vt;
    } else {
        const found_val = vec_arg(b, name, args[if (scattered) 2 else 1], 0);
        if (found_val == null) return error_expr(b, s);
        val = found_val;
        vt = val.!.ty;
    }
    const elem = vt.data.vector.elem;
    if (elem.data == .bool_ or (elem.is_int() and elem.data.int.bits % 8 != 0)) {
        rep(b, "S002", s, $"'#{name}' takes vectors of floats or whole-byte integers, found {tname(b, vt)}");
        return error_expr(b, s);
    }
    const mem_e = memory(b, args[if (load) 1 else 0], elem, !load);
    if (mem_e == null) return error_expr(b, s);
    var idx: ?*hir.Expr = null;
    if (scattered) {
        const at: usize = if (load) 2 else 1;
        const found_idx = vec_arg(b, name, args[at], 0);
        if (found_idx == null) return error_expr(b, s);
        idx = found_idx;
        const iv = idx.!.ty.data.vector;
        if (!iv.elem.is_int() or iv.len != vt.data.vector.len) {
            rep(b, "S002", args[at].span, $"the indices of '#{name}' are a #Vector({vt.data.vector.len}, integer), found {tname(b, idx.!.ty)}");
            return error_expr(b, s);
        }
    }
    const mask_at: usize = if (scattered) 3 else 2;
    const mt = tt.vector(tt.bool_t, vt.data.vector.len, 0);
    const mask = if (mask_at < args.len) expr(b, args[mask_at], mt) else splat_value(b, mk(b, tt.bool_t, s, .{ .bool_ = true }), mt, s);
    if (is_err(mask.ty)) return error_expr(b, s);
    if (!load) {
        if (scattered) return intrinsic(b, tt.void_t, s, .scatter, &.{ mem_e, idx.!, val.!, mask });
        return intrinsic(b, tt.void_t, s, .masked_store, &.{ mem_e, val.!, mask });
    }
    const fill = if (mask_at + 1 < args.len) expr(b, args[mask_at + 1], vt) else zero_value(b, vt, s);
    if (is_err(fill.ty)) return error_expr(b, s);
    if (scattered) return intrinsic(b, vt, s, .gather, &.{ mem_e, idx.!, mask, fill });
    return intrinsic(b, vt, s, .masked_load, &.{ mem_e, mask, fill });
}

// #shuffle(a, .{ 3, 2, 1, 0 }) / #shuffle(a, b, mask)：b 的分量接在 a 后面编号（同 LLVM 的 shufflevector）
fn shuffle(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (args.len < 2 or args.len > 3) return wrong_count(b, n, "shuffle", args.len, "2 or 3");
    const a = vec_arg(b, "shuffle", args[0], 0);
    if (a == null) return error_expr(b, s);
    const vt = a.ty;
    var xs: List(*hir.Expr) = .{};
    xs.push(b.al(), a).!;
    if (args.len == 3) {
        const c = expr(b, args[1], vt);
        if (is_err(c.ty)) return error_expr(b, s);
        xs.push(b.al(), c).!;
    }
    const limit: i512 = (vt.data.vector.len as i512) * (if (args.len == 3) 2 else 1);
    const mn = args[^1];
    const u32_t = tt.int_t(32, false, false);
    var idx: List(*hir.Expr) = .{};
    var parts: List(*hir.Expr) = .{};
    if (mn.data == .anon_init) {
        for it in mn.data.anon_init { parts.push(b.al(), check(b, it.value, u32_t)).!; }
    } else {
        const arr = ct_value(b, check(b, mn, null));
        if (arr.data != .array_init) {
            rep(b, "S002", mn.span, $"the mask of '#shuffle' is a constant list of indices: '.{{ 3, 2, 1, 0 }}'");
            const outcome: *hir.Expr = error_expr(b, s);
            parts.deinit(b.al());
            return outcome;
        }
        for e in arr.data.array_init { parts.push(b.al(), e).!; }
    }
    for e in parts.items {
        const at = if (mn.data == .anon_init) n_span(b, e) else mn.span;
        const v = const_int(ct_value(b, e));
        if (v == null) {
            rep(b, "S007", at, $"the indices of '#shuffle' are constants");
            const outcome: *hir.Expr = error_expr(b, s);
            parts.deinit(b.al());
            return outcome;
        }
        if (v < 0 or v >= limit) {
            rep(b, "S007", at, $"shuffle index {v} is out of range (0..{limit - 1})");
            const outcome: *hir.Expr = error_expr(b, s);
            parts.deinit(b.al());
            return outcome;
        }
        idx.push(b.al(), mk(b, u32_t, at, .{ .int = v })).!;
    }
    if (idx.items.len == 0 or idx.items.len > max_lanes) {
        rep(b, "S007", mn.span, $"'#shuffle' picks 1 to 256 elements");
        const outcome: *hir.Expr = error_expr(b, s);
        parts.deinit(b.al());
        return outcome;
    }
    const count = idx.items.len;
    xs.push(b.al(), mk(b, tt.array(u32_t, count), mn.span, .{ .array_init = idx.to_owned_slice(b.al()).! })).!;
    const outcome: *hir.Expr = intrinsic(b, tt.vector(vt.data.vector.elem, count as u32, 0), s, .shuffle, xs.to_owned_slice(b.al()).!);
    parts.deinit(b.al());
    return outcome;
}

// #select(mask, a, b)：mask 为 true 的分量取 a 的，别的取 b 的（标量广播）
fn select(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (!takes(b, n, "select", args.len, 3)) return error_expr(b, s);
    const m = vec_arg(b, "select", args[0], 0);
    if (m == null) return error_expr(b, s);
    const mv = m.ty.data.vector;
    if (mv.elem.data != .bool_) {
        rep(b, "S002", args[0].span, $"the mask of '#select' is a bool vector (a comparison of vectors), found {tname(b, m.ty)}");
        return error_expr(b, s);
    }
    var x = check(b, args[1], null);
    var y = check(b, args[2], null);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    var vt: *Type = undefined;
    if (x.ty.data == .vector) {
        vt = x.ty;
    } else if (y.ty.data == .vector) {
        vt = y.ty;
    } else { // 两边都是标量：照有类型的那边造向量
        const e = if (!x.ty.is_untyped()) x.ty else if (!y.ty.is_untyped()) y.ty else {
            rep(b, "S006", s, $"give one of the literals a type before '#select': '{n_text(b, args[1].span)} as f32'");
            return error_expr(b, s);
        };
        if (!e.is_int() and !e.is_float() and e.data != .bool_) {
            rep(b, "S002", args[1].span, $"'#select' picks integers, floats or bool, found {tname(b, e)}");
            return error_expr(b, s);
        }
        vt = tt.vector(e, mv.len, 0);
    }
    if (is_matrix(vt) or vt.data.vector.len != mv.len) {
        rep(b, "S002", s, $"'#select' needs vectors as long as the mask ({mv.len}), found {tname(b, vt)}");
        return error_expr(b, s);
    }
    x = broadcast(b, x, vt);
    y = broadcast(b, y, vt);
    if (is_err(x.ty) or is_err(y.ty)) return error_expr(b, s);
    return intrinsic(b, vt, s, .select, &.{ m, x, y });
}
