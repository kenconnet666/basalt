//*
内建（syntax.md 第 11 节的表，同 C++ 的 check/meta.cpp、vectors.cpp）：常用的一组、原子和提示和类型自省、向量和矩阵。
*//

import std.core.mem;
import std.core.atomic.{Order};
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .code_index;
import basalt.platform.target as platform;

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
            if (b.x.c.w.opts.index != null and it.name.len != 0) code_index.index_builtin(b.x.c, b.at(it.name_span), fmt.alloc_print(b.al(), $".{it.name} (#asm: {asm_option_doc(it.name)})"), .field, .{}); // LSP：选项名着色、悬停
            if (it.name == "out") { // .{ "=r", u32 }
                const pair = asm_pair(b, v, usage) ?? return error_expr(b, s);
                if (!pair.c.starts_with("=")) {
                    rep(b, "S010", pair.c_span, $"an output's constraint starts with '=': '=r', '={{r0}}'");
                    return error_expr(b, s);
                }
                out = resolve_type(b.ctx(), pair.v);
                if (is_err(out)) return error_expr(b, s);
                if (!asm_operand_ok(out)) {
                    rep(b, "S002", pair.v.span, $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, out)}");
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
                            rep(b, "S025", pair.v.span, $"a '@naked' function's '#asm' inputs are functions or constants: its parameters are still in the registers the calling convention put them in");
                            return error_expr(b, s);
                        }
                    }
                    if (a.ty.is_untyped()) {
                        rep(b, "S026", pair.v.span, $"an '#asm' input needs a typed value: write '3 as u32'");
                        return error_expr(b, s);
                    }
                    if (!asm_operand_ok(a.ty)) {
                        rep(b, "S002", pair.v.span, $"an '#asm' operand is an integer, a float, a pointer or a vector, found {tname(b, a.ty)}");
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
                        if (!is_err(c.ty)) rep(b, "S019", x.value.span, $"a clobber is a string known at compile time: \"memory\", \"cc\", \"r0\"");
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
    return mk(b, out, s, .{ .asm = .{ .template, .constraints, .args = ins.to_owned_slice(b.al()), .side_effects = !no_effects } });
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
                rep(b, "S010", span, $"'#asm': the template uses operand {k}, there are {operands} (outputs first, then inputs)");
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

pub fn intrinsic(b: *Body, ty: *Type, span: ast.Span, op: hir.Intr, args: []const *hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .intrinsic = .{ .op, .args = mem.dupe(b.al(), *hir.Expr, args) } });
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
    "TypeOf", "Item", "type_name", "type_kind", "size_of", "align_of", "offset_of", "bits", "is_signed", "is_anon", "elem", "fields", "field",
    "has_field", "union_init", "has_method", "has_decl", "has_default", "return_type", "is_constant", "zero", "tag_name", "error_name", "src",
    "compile_error", "compile_error_at", "eval_quota", "error_code", "embed_file", "gpu_module", "Struct", "Union", "Enum", "StructField", "EnumField", "hash",
    "attr", "attrs", "decls", "params", "doc", "Decl", "DeclKind", "Param", "parts", "hole", "Part", "write",
    // 运算和转换
    "checked_add", "checked_sub", "checked_mul", "ctz", "clz", "pop_count", "min", "max", "abs", "bit_reverse", "byte_swap",
    "rotl", "rotr", "deposit_bits", "extract_bits", "clmul", "aes_round", "aes_last_round", "aes_inv_round", "aes_inv_last_round", "aes_inv_mix",
    "aes_keygen_assist", "bitmask", "trunc", "bit_cast", "int_from_ptr", "ptr_from_int", "const_cast", "sqrt", "floor", "ceil", "round", "fma",
    "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "exp", "exp2", "log", "log2", "log10", "pow", "cpu_supports", "lanes", "read_mxcsr",
    "write_mxcsr", "read_fpcr", "write_fpcr", "wasm_memory_size", "wasm_memory_grow", "black_box", "asm", "GpuBuffer", "GpuTexture", "GpuSampler", "gpu_sample", "gpu_load", "gpu_sample_level", "gpu_id", "gpu_barrier", "gpu_vertex_index", "gpu_instance_index", "gpu_frag_coord", "gpu_set_position",
    // 控制、测试、调试
    "expect", "expect_error", "expect_snapshot", "likely", "unlikely", "unpredictable", "branch_hint", "assume", "assume_aligned", "trap", "breakpoint", "panic", "tail", "prefetch", "where",
    "return_address", "frame_address", "call", "write",
    // 原子
    "atomic_load", "atomic_store", "atomic_rmw", "atomic_cmpxchg", "atomic_cmpxchg_weak", "fence", "spin_hint",
    // 闭包和协程
    "fn_box", "fn_free",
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
                if (w.opts.index != null) code_index.index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = x.span.end - x.data.enum_lit.len as u32, .end = x.span.end }, fmt.alloc_print(b.al(), $".{x.data.enum_lit} (#{bc.name})"), .enum_member, .{});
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
        if (name == "tag_name" and a.ty.data == .enum_literal) { // 枚举字面量：名字（编译期里它的值就是名字的字节）
            if (a.data == .str) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = a.data.str });
            return mk(b, tt.slice(tt.u8_t(), true), s, .{ .cast = .{ .kind = .slice_to_const, .value = a } }); // 表示一样
        }
        if (name == "error_name") {
            if (a.ty.data == .error_set) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .error_name = a });
            rep(b, "S002", args[0].span, $"'#error_name' takes an error, found {tname(b, a.ty)}");
            return error_expr(b, s);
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
            const xy = decimal_pair(b, a, c, s) ?? return error_expr(b, s);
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
        const a = int_arg(b, name, args[0]) ?? return error_expr(b, s);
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
        const a = int_arg(b, name, args[0]) ?? return error_expr(b, s);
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
        const a = int_arg(b, name, args[0]) ?? return error_expr(b, s);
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
        const a = int_arg(b, name, args[0]) ?? return error_expr(b, s);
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
        const path = io.path.sibling(b.al(), b.x.c.src().path, rel); // 相对源文件；绝对路径照用
        const text = io.read_file(io.blocking(), b.al(), path) catch |e| {
            rep(b, "S004", args[0].span, $"cannot read '{path}': {#error_name(e)}");
            return error_expr(b, s);
        };
        b.x.c.w.embedded.append_slice(b.x.c.w.a, &.{ path, text });
        return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
    }
    if (name == "gpu_module") { // #gpu_module("k.bsl") / #gpu_module("k.bsl", "amdgcn-amdhsa")：那个模块按 spirv-vulkan（或写的目标）编成的 .spv / .hsaco 的字节（syntax.md 第 19.2 节：构建时编、嵌进程序）
        if (args.len != 1 and args.len != 2) {
            rep(b, "S010", n.span, $"'#gpu_module' takes 1 or 2 arguments, got {args.len}");
            return error_expr(b, s);
        }
        var gpu_target: []const u8 = "spirv-vulkan";
        if (args.len == 2) {
            const te = ct_known(expr(b, args[1], tt.slice(tt.u8_t(), true)));
            if (is_err(te.ty)) return error_expr(b, s);
            if (te.data != .str) {
                rep(b, "S019", args[1].span, $"the target must be known at compile time");
                return error_expr(b, s);
            }
            const known = platform.parse(te.data.str) ?? {
                rep(b, "S004", args[1].span, $"unknown target '{te.data.str}'");
                return error_expr(b, s);
            };
            if (!known.is_gpu()) {
                rep(b, "S033", args[1].span, $"'{te.data.str}' is not a GPU target");
                return error_expr(b, s);
            }
            gpu_target = te.data.str;
        }
        const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
        if (is_err(pe.ty)) return error_expr(b, s);
        if (pe.data != .str) {
            rep(b, "S019", args[0].span, $"the path must be known at compile time");
            return error_expr(b, s);
        }
        const path = io.path.sibling(b.al(), b.x.c.src().path, pe.data.str); // 相对源文件；绝对路径照用
        if (!io.exists(io.blocking(), path)) {
            rep(b, "S004", args[0].span, $"cannot read '{path}'");
            return error_expr(b, s);
        }
        const hook = b.x.c.w.opts.gpu_build;
        if (hook == null) return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = "" }); // LSP 的分析：不编（计算核的文件自己按包的 "target" 查）
        const spv = hook.f(hook.ctx, path, gpu_target, b.x.c.w.a);
        if (spv == null) {
            rep(b, "S004", args[0].span, $"the GPU module '{pe.data.str}' doesn't build (its errors are above)");
            return error_expr(b, s);
        }
        b.x.c.w.embedded.append_slice(b.x.c.w.a, &.{ path, spv }); // 计算核改了，宿主跟着重新生成（同 #embed_file）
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
        // f80 的值只有 80 位，存的时候补到几个字节由目标定（x86_64 是 16、i686 是 12）：和 80 位的整数互转按位数算
        if (from != to and !x87_bits(a.ty, t) and !x87_bits(t, a.ty)) {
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
    const which: []const u8 = if (args[0].data == .enum_lit) member_name(b, args[0], name) else "";
    const op: hir.Intr = if (which == "global") .gpu_global_id else if (which == "local") .gpu_local_id else if (which == "group") .gpu_group_id else if (which == "groups") .gpu_num_groups else {
        rep(b, "S002", args[0].span, $"'#gpu_id' takes .global, .local, .group or .groups");
        return error_expr(b, s);
    };
    return intrinsic(b, tt.vector(tt.int_t(32, false, false), 3, 0), s, op, &.{});
}

// 纹理坐标的类型：1D 是标量，2D 是二维向量，3D 和 2D 数组是三维向量（数组的第三个分量是层）
fn tex_coord_type(b: *Body, comp: *Type, dim: u8) *Type {
    if (dim == 3) return comp;
    return b.tt().vector(comp, if (dim == 0) 2 else 3, 0);
}

// #gpu_sample(tex, samp, uv)：隐式 LOD 的采样（@fragment 里），#gpu_sample_level(tex, samp, uv, lod)：指定 LOD；
// tex 是 gpu.Texture2D(f32)、samp 是 gpu.Sampler、uv 是 #Vector(2, f32)、lod 是 f32；结果是 #Vector(4, f32)
fn gpu_sample_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const level = name == "gpu_sample_level";
    if (!takes(b, n, name, args.len, if (level) 4 else 3)) return error_expr(b, s);
    const vec4 = tt.vector(tt.float_t(.f32), 4, 0);
    const tex = expr(b, args[0], null);
    if (is_err(tex.ty)) return error_expr(b, s);
    if (tex.ty.data != .gpu_tex or tex.ty.data.gpu_tex.elem == null) {
        rep(b, "S002", args[0].span, $"the first argument of '#{name}' is a texture (gpu.Texture2D(f32) …), found {tname(b, tex.ty)}");
        return error_expr(b, s);
    }
    if (!tex.ty.data.gpu_tex.elem.!.is_float()) {
        rep(b, "S002", args[0].span, $"an integer texture can't be sampled (no filtering): read it with gpu.load(tex, coord, lod)");
        return error_expr(b, s);
    }
    const samp = expr(b, args[1], tt.gpu_tex(null, 0));
    // 坐标：2D 是 #Vector(2, f32)；3D、2D 数组是 #Vector(3, f32)（数组的第三个是层）
    const uv = expr(b, args[2], tex_coord_type(b, tt.float_t(.f32), tex.ty.data.gpu_tex.dim));
    if (level) {
        const lod = expr(b, args[3], tt.float_t(.f32));
        return intrinsic(b, vec4, s, .gpu_sample_level, &.{ tex, samp, uv, lod });
    }
    return intrinsic(b, vec4, s, .gpu_sample, &.{ tex, samp, uv });
}

// #gpu_load(tex, coord, lod)：按整数坐标取一个像素（不用采样器，不插值）：tex 是 gpu.Texture2D(f32 / i32 / u32) 这些、coord 是 #Vector(2, i32)
//（3D 和 2D 数组是 #Vector(3, i32)，数组的第三个是层）、lod 是 i32；结果是 #Vector(4, 纹理的分量类型)
fn gpu_load_builtin(b: *Body, n: *ast.Node, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    if (!takes(b, n, "gpu_load", args.len, 3)) return error_expr(b, s);
    const tex = expr(b, args[0], null);
    if (is_err(tex.ty)) return error_expr(b, s);
    if (tex.ty.data != .gpu_tex or tex.ty.data.gpu_tex.elem == null) {
        rep(b, "S002", args[0].span, $"the first argument of '#gpu_load' is a texture (gpu.Texture2D(f32) …), found {tname(b, tex.ty)}");
        return error_expr(b, s);
    }
    if (tex.ty.data.gpu_tex.dim == 4) {
        rep(b, "S002", args[0].span, "'#gpu_load' can't read a cube texture (SPIR-V's OpImageFetch and WGSL's textureLoad don't take cubes): use gpu.sample");
        return error_expr(b, s);
    }
    const coord = expr(b, args[1], tex_coord_type(b, tt.int_t(32, true, false), tex.ty.data.gpu_tex.dim));
    const lod = expr(b, args[2], tt.int_t(32, true, false));
    return intrinsic(b, tt.vector(tex.ty.data.gpu_tex.elem.!, 4, 0), s, .gpu_load, &.{ tex, coord, lod }); // 像素是纹理的分量类型（f32、i32、u32）的四元组
}

// 图形着色器的内建（std.gpu 包着它们）：#gpu_vertex_index() / #gpu_instance_index() 是 u32（@vertex 里），#gpu_frag_coord() 是 #Vector(4, f32)
//（@fragment 里：窗口坐标），#gpu_set_position(v) 写 @vertex 的裁剪空间位置（#Vector(4, f32)）
fn gpu_stage_builtin(b: *Body, n: *ast.Node, name: []const u8, args: []*ast.Node) *hir.Expr {
    const s = n.span;
    const tt = b.tt();
    const vec4 = tt.vector(tt.float_t(.f32), 4, 0);
    if (name == "gpu_set_position") {
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        return intrinsic(b, tt.void_t, s, .gpu_set_position, &.{expr(b, args[0], vec4)});
    }
    if (!takes(b, n, name, args.len, 0)) return error_expr(b, s);
    if (name == "gpu_frag_coord") return intrinsic(b, vec4, s, .gpu_frag_coord, &.{});
    return intrinsic(b, tt.int_t(32, false, false), s, if (name == "gpu_vertex_index") .gpu_vertex_index else .gpu_instance_index, &.{});
}

// 浮点的数学函数：名字 → 内建、几个参数
const FloatFn = struct { name: []const u8, op: hir.Intr, arity: u32 };

// f 是 f80、i 是 80 位的整数
fn x87_bits(f: *Type, i: *Type) bool {
    return f.data == .float and f.data.float == .f80 and i.data == .int and i.data.int.bits == 80;
}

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
    if (op == .fma) b.x.c.w.fma_needed = true; // 没有融合乘加指令的目标上调 fma / fmaf（不链 C 库时 std/crt/libm/quad.bsl 给）
    if (!takes(b, n, name, args.len, arity)) return error_expr(b, s);
    var xs = List(*hir.Expr).init(b.al());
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
            // f128 的这些都是调 sqrtf128 / sinl 这类（LLVM 不自己展开）：不链 C 库时 std/crt/libm/quad.bsl 给（platform.Target.crt_quad_math），
            // 链 C 库时要 C 库有（has_quad_math：glibc、bionic）。不链 C 库时 f80 的在 std/crt/libm/x87*.bsl（fmal 也是）
            const t = b.x.c.w.opts.target;
            const quad = if (b.x.c.w.opts.nocrt) t.crt_quad_math() else t.has_quad_math();
            if (types.scalar_of(x.ty).data.float == .f128) {
                if (!quad) {
                    const instead = if (t.is_x86()) "f80 or f64" else "f64";
                    rep(b, "S002", arg.span, $"'#{name}' on f128 calls the C library's {name}f128, which {t.no_quad_math()} doesn't have (x86_64's glibc does); compute in {instead}");
                    return error_expr(b, s);
                }
                b.x.c.w.quad_needed = true;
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
        xs.push(x);
    }
    return intrinsic(b, ft.!, s, op, xs.to_owned_slice());
}

pub fn takes(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: usize) bool {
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
pub fn zero_value(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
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
            const fs = mem.alloc(b.al(), *hir.Expr, si.fields.items.len);
            for f, i in si.fields.items, [0..) {
                fs[i] = zero_value(b, f.ty, s);
                if (is_err(fs[i].ty)) return fs[i];
            }
            return mk(b, t, s, .{ .struct_init = fs });
        },
        .array => |at| {
            const es = mem.alloc(b.al(), *hir.Expr, at.len as usize);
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
    var fields = List(*hir.Expr).init(b.al());
    fields.push(mk(b, str, s, .{ .str = u.path }));
    fields.push(mk(b, tt.int_t(32, false, false), s, .{ .int = line as i512 }));
    fields.push(mk(b, str, s, .{ .str = func }));
    return mk(b, tt.src_t(), s, .{ .struct_init = fields.to_owned_slice() });
}

// ---------------------------------------------------------------- 内建的第二组：原子、提示、类型自省、#compile_error

// 原子操作（syntax.md 第 11 节、std.md 第 3 节）：内存序、运算的名字是枚举字面量，或者编译期就知道的枚举值
// （std.core.atomic.Atomic 的方法收 comptime order: Order 转交进来）
fn member_name(b: *Body, n: *ast.Node, builtin_name: []const u8) []const u8 {
    if (n.data == .enum_lit) {
        if (b.x.c.w.opts.index != null) { // .acquire、.xchg：没有期望的类型时查不出是谁的成员，照内建的名字着色
            code_index.index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = n.span.end - n.data.enum_lit.len as u32, .end = n.span.end }, fmt.alloc_print(b.al(), $".{n.data.enum_lit} (#{builtin_name})"), .enum_member, .{});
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
        const o = order_of(b, args[0], name) ?? return error_expr(b, s);
        if (o == 0) return bad_order(b, name, args[0], "can't be .relaxed (it would order nothing)");
        return intrinsic(b, tt.void_t, s, .fence, &.{mk(b, u8_t, s, .{ .int = o })});
    }
    if (name == "atomic_load") {
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], false) ?? return error_expr(b, s);
        const o = order_of(b, args[1], name) ?? return error_expr(b, s);
        if (o == 2 or o == 3) return bad_order(b, name, args[1], "can't be .release or .acq_rel (a load only acquires)");
        return intrinsic(b, p.ty.data.pointer.elem, s, .atomic_load, &.{ p, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_store") {
        if (!takes(b, n, name, args.len, 3)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
        const v = expr(b, args[1], p.ty.data.pointer.elem);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[2], name) ?? return error_expr(b, s);
        if (o == 1 or o == 3) return bad_order(b, name, args[2], "can't be .acquire or .acq_rel (a store only releases)");
        return intrinsic(b, tt.void_t, s, .atomic_store, &.{ p, v, mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_rmw") {
        if (!takes(b, n, name, args.len, 4)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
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
            return bad_order(b, name, args[1], fmt.alloc_print(b.al(), $"can't .{opn} a {tname(b, t)}{hint}"));
        }
        const v = expr(b, args[2], t);
        if (is_err(v.ty)) return error_expr(b, s);
        const o = order_of(b, args[3], name) ?? return error_expr(b, s);
        return intrinsic(b, t, s, .atomic_rmw, &.{ p, v, mk(b, u8_t, s, .{ .int = k }), mk(b, u8_t, s, .{ .int = o }) });
    }
    if (name == "atomic_cmpxchg" or name == "atomic_cmpxchg_weak") {
        if (!takes(b, n, name, args.len, 5)) return error_expr(b, s);
        const p = atomic_target(b, name, args[0], true) ?? return error_expr(b, s);
        const t = p.ty.data.pointer.elem;
        if (t.is_float()) return bad_order(b, name, args[0], "compares bits: use an integer of the same size (#bit_cast) for floats");
        const e = expr(b, args[1], t);
        const nv = expr(b, args[2], t);
        if (is_err(e.ty) or is_err(nv.ty)) return error_expr(b, s);
        const o1 = order_of(b, args[3], name) ?? return error_expr(b, s);
        const o2 = order_of(b, args[4], name) ?? return error_expr(b, s);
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
    var out = List(u8).init(b.al());
    for part in parts {
        const hole = part.expr;
        if (hole == null) {
            out.append_slice(part.text);
            continue;
        }
        const e = ct_value(b, check(b, hole, null));
        if (is_err(e.ty)) return null;
        switch (e.data) {
            .str => |x| out.append_slice(x),
            .int => |x| out.append_slice(fmt.alloc_print(b.al(), $"{x}")),
            .bool_ => |x| out.append_slice(if (x) "true" else "false"),
            .type_value => |t| out.append_slice(tname(b, t)),
            else => {
                rep(b, "S019", hole.span, $"{what} must be known at compile time, and this hole isn't");
                return null;
            },
        }
    }
    return out.to_owned_slice();
}

// 类型自省（第五批）：都是检查时就知道的常量
// 序列、迭代器、容器的元素类型（#Item）：切片、数组取元素；指针先解引用；类型自己声明了 `pub const Item` 的（co.Generator、Plan、查询值）用它；
// 带 next() 的取它返回的 ?T 里的 T；带 iter() 的容器先取迭代器；List / RawList 取 items 的元素。认不出给 null
fn item_type(b: *Body, t: *Type, depth: u32) ?*Type {
    if (depth > 8) return null;
    switch (t.data) {
        .slice => |x| return x.elem,
        .array => |x| return x.elem,
        .pointer => |p| return item_type(b, p.elem, depth + 1),
        else => {},
    }
    if (t.named() == null) return null;
    const w = b.x.c.w;
    if (type_member(w, t, "Item")) |m| {
        if (m.kind == .type) return m.ty;
    }
    if (method_of(w, t, "next")) |f| {
        const sig = f.ty ?? return null;
        if (sig.data == .function and sig.data.function.ret.data == .optional) return sig.data.function.ret.data.optional;
        return null;
    }
    if (method_of(w, t, "iter")) |f| {
        const sig = f.ty ?? return null;
        if (sig.data == .function) return item_type(b, sig.data.function.ret, depth + 1);
        return null;
    }
    if (t.data == .struct_) {
        if (t.data.struct_.field_index("items")) |i| return item_type(b, t.data.struct_.fields.items[i].ty, depth + 1);
    }
    return null;
}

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
            .gpu_tex => |g| g.elem, // 纹理的分量类型（采样器没有）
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
    if (name == "is_anon") { // #is_anon(T)：编译器造的结构体（没写类型的结构体字面量、元组）；别的类型都是 false
        return mk(b, tt.bool_t, s, .{ .bool_ = t.data == .struct_ and t.data.struct_.shape != .declared });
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
    if (name == "Vector" or name == "Matrix" or name == "Int" or name == "Fixed" or name == "GpuBuffer" or name == "GpuTexture" or name == "GpuSampler") return type_value(b, resolve_type(b.ctx(), n), s); // const F8 = #Vector(8, f32);、const U = #Int(.unsigned, 2 * #bits(T));
    // #attr_set(.{ 属性的值, … })：一组库定义的属性（编译期跑的代码里造），给编号——#StructField 的 .attrs、#Struct 的第二个参数收它；
    // 第二个参数（可选）是已有的一组的编号：在它后面接着加（按条件一个个加属性）。
    // 类型函数按构建链造实体时用（basalt-query 的 query.Entity：col.i64().pk() → Pk 属性）
    if (name == "attr_set") {
        if (args.len != 2 and !takes(b, n, name, args.len, 1)) return error_expr(b, s);
        if (!in_type_fn(b) and b.ct_block_depth == 0) {
            rep(b, "S019", s, $"#attr_set only works in code run while compiling (type functions, comptime {{ … }})");
            return error_expr(b, s);
        }
        const v = check(b, args[0], null);
        if (is_err(v.ty)) return error_expr(b, s);
        if (v.ty.data != .struct_) {
            rep(b, "S002", args[0].span, $"#attr_set takes the attribute values as .{{ a, b, … }}");
            return error_expr(b, s);
        }
        const base = if (args.len == 2) coerce(b, check(b, args[1], tt.int_t(32, false, false)), tt.int_t(32, false, false)) else mk(b, tt.int_t(32, false, false), s, .{ .int = 0 });
        if (is_err(base.ty)) return error_expr(b, s);
        const xs = mem.dupe(b.al(), *hir.Expr, &.{ v, base });
        return mk(b, tt.int_t(32, false, false), s, .{ .intrinsic = .{ .op = .attr_set, .args = xs } });
    }
    // #Struct / #Union / #Enum(列表)：只在类型函数里；列表是 #StructField / #EnumField 的切片（或者指向数组的指针），解释器跑到时造。
    // #Struct 的第二个参数（可选）是类型上的属性（#attr_set 给的编号）
    if (name == "Struct" or name == "Union" or name == "Enum") {
        if (!(name == "Struct" and args.len == 2) and !takes(b, n, name, args.len, 1)) return error_expr(b, s);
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
        const mt = mem.create(b.al(), hir.MakeType);
        const f = b.func.!;
        mt.* = .{ .make = if (name == "Struct") .struct_ else if (name == "Union") .union_ else .enum_, .list, .name = f.symbol, .display = f.display, .name_span = f.decl.name_span };
        if (args.len == 2) {
            const at = coerce(b, check(b, args[1], tt.int_t(32, false, false)), tt.int_t(32, false, false));
            if (is_err(at.ty)) return error_expr(b, s);
            mt.attrs = at;
        }
        return mk(b, tt.meta_t, s, .{ .make_type = mt });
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
                } else if (it.name == "locality" and k != null and k >= 0 and k <= 3) {
                    locality = k;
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
                .amdgcn => "(none: the GPU's features come from --cpu=gfx…)",
                .wasm32, .wasm64 => "simd128, relaxed-simd, bulk-memory, sign-ext, nontrapping-fptoint, multivalue, reference-types, tail-call …",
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
    const f = b.func ?? return base;
    return if (f.target_features.index_of("+avx512f") != null) 512 else base;
}

// --cpu= 的档（没写是目标的默认档）
pub fn cpu_level(b: *Body) platform.Cpu {
    const o = b.x.c.w.opts;
    return o.cpu ?? platform.default_cpu(o.target);
}

// wasm 的特性（LLVM 的 WebAssembly 后端认的名字；运行时 #cpu_supports 查不了：wasm 里没有 cpuid，按编的时候定）
const wasm_features = [_][]const u8{ "simd128", "relaxed-simd", "bulk-memory", "sign-ext", "nontrapping-fptoint", "multivalue", "reference-types", "mutable-globals", "tail-call", "extended-const", "atomics", "exception-handling", "multimemory" };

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
        .wasm32, .wasm64 => wasm_features[0..].contains(name),
        .spirv, .amdgcn => false,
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

// aarch64 的特性在运行时的表里是第几个（std/sys/cpu.bsl 的 bs_cpu_has_arm 照同一个次序：Linux 读 AT_HWCAP、macOS 问 sysctl）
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
    if (name == "gpu_sample" or name == "gpu_sample_level") return gpu_sample_builtin(b, n, name, args); // 纹理采样
    if (name == "gpu_load") return gpu_load_builtin(b, n, args); // 纹理按整数坐标取像素
    if (name == "gpu_vertex_index" or name == "gpu_instance_index" or name == "gpu_frag_coord" or name == "gpu_set_position") return gpu_stage_builtin(b, n, name, args); // 图形着色器的内建输入、输出
    if (name == "type_kind" or name == "elem" or name == "bits" or name == "is_signed" or name == "is_anon" or name == "return_type") { // 类型自省：编译期常量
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
    if (name == "Item") { // #Item(x)：序列 / 迭代器 / 容器 / 查询值 / 计划的元素类型；x 是值或者类型（同 std.core.collections.seq.Item）
        if (!takes(b, n, name, args.len, 1)) return error_expr(b, s);
        const e = check(b, args[0], null);
        if (is_err(e.ty)) return error_expr(b, s);
        const t = if (e.data == .type_value) e.data.type_value else e.ty;
        const item = item_type(b, t, 0) ?? {
            rep(b, "S002", args[0].span, $"#Item takes a slice, an array, an iterator (next()), a container (iter(), or an 'items' slice) or a type with 'pub const Item', found {tname(b, t)}");
            return error_expr(b, s);
        };
        return type_value(b, item, s);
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
        const list = udas_of(b, args[0]) ?? return error_expr(b, s);
        var hits = List(*hir.Expr).init(b.al());
        for v in list {
            if (v.ty == want) hits.push(v);
        }
        if (name == "attr") {
            const ot = tt.optional(want);
            if (hits.items.len == 0) return mk(b, ot, s, .opt_none);
            return coerce(b, hits.items[0], ot);
        }
        const k = hits.items.len;
        return mk(b, tt.array(want, k), s, .{ .array_init = hits.to_owned_slice() });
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
        const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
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
            const mn = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
            return module_member_value(b, m, args[0], mn, s, args[1].span, null);
        }
        const base = check(b, args[0], null);
        const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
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
        const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        var has = false;
        switch (t.data) {
            .struct_ => |si| has = si.field_index(nm) != null,
            .union_ => |ut| has = ut.variant_index(nm) != null,
            else => rep(b, "S002", args[0].span, $"#has_field takes a struct or a tagged union type, found {tname(b, t)}"),
        }
        return mk(b, tt.bool_t, s, .{ .bool_ = has });
    }
    if (name == "has_decl") { // #has_decl(T, 名字)：类型里有没有这个常量 / 类型声明（pub const 名字 = …）；不是具名类型就是 false。ORM 按它看实体写没写 relations
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
        if (is_err(t)) return error_expr(b, s);
        return mk(b, tt.bool_t, s, .{ .bool_ = t.named() != null and type_member(b.x.c.w, t, nm) != null });
    }
    if (name == "has_method") { // #has_method(T, 名字)：类型上有没有这个函数（泛型的也算）；不是具名类型就是 false
        if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
        const t = resolve_type(b.ctx(), args[0]);
        const nm = ct_string(b, args[1], "the name") ?? return error_expr(b, s);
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
        const nm = ct_string(b, args[1], "the variant's name") ?? return error_expr(b, s);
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
        const nm = ct_string(b, args[1], "the field name") ?? return error_expr(b, s);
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
        if (!b.branch_hints.items.contains(n)) rep(b, "S002", s, $"'#branch_hint' goes first in the block of an if / else, a switch prong, a 'catch' or an '??'");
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
        if (p.ty.data is .slice sl) {
            p = mk_at(b, tt.pointer(sl.elem, sl.is_const, true, false), p.span, .{ .cast = .{ .kind = .slice_ptr, .value = p } });
        }
        if (p.ty.data != .pointer) {
            rep(b, "S002", args[0].span, $"'#assume_aligned' takes a pointer or a slice, found {tname(b, p.ty)}");
            return error_expr(b, s);
        }
        const k = const_int(ct_value(b, expr(b, args[1], tt.usize_t())));
        if (k == null or k <= 0 or (k & (k - 1)) != 0 or k > 4096) {
            rep(b, "S007", args[1].span, $"'#assume_aligned' takes a power of two up to 4096, known when compiling");
            return error_expr(b, s);
        }
        return intrinsic(b, tt.void_t, s, .assume_aligned, &.{ p, mk(b, tt.usize_t(), args[1].span, .{ .int = k }) });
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
    // WebAssembly 的线性内存（64 KiB 一页）：现在有几页、多要 n 页（返回原来的页数，要不到是 usize 的最大值）——没有 C 库时的堆
    if (name == "wasm_memory_size" or name == "wasm_memory_grow") {
        const grow = name == "wasm_memory_grow";
        if (!takes(b, n, name, args.len, if (grow) 1 else 0)) return error_expr(b, s);
        if (!b.x.c.w.opts.target.is_wasm()) {
            rep(b, "S033", s, $"'#{name}' exists only on WebAssembly");
            return error_expr(b, s);
        }
        if (grow) return intrinsic(b, tt.usize_t(), s, .wasm_memory_grow, &.{expr(b, args[0], tt.usize_t())});
        return intrinsic(b, tt.usize_t(), s, .wasm_memory_size, &.{});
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
        const hf = method_of(b.x.c.w, t, "hash") ?? return null;
        const sig = hf.ty ?? return null;
        if (sig.data.function.params.len != 1 or sig.data.function.ret != u64_t) return null;
        const self = self_value(b, x, sig.data.function.params[0], t, span, "hash") ?? return null;
        const args = mem.alloc(b.al(), *hir.Expr, 1);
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
    return h ?? mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = mk(b, u64_t, span, .{ .int = 0 }) } });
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
    pre.stmts.push(b.al(), var_stmt(b, args[1].span, tmp, t));
    const xs = mem.alloc(b.al(), *hir.Expr, params.len);
    for fld, i in t.ty.data.struct_.fields.items, [0..) {
        const field_e = mk(b, fld.ty, args[1].span, .{ .field = .{ .base = local_ref(b, tmp, args[1].span), .index = i as u32 } });
        xs[i] = coerce(b, field_e, params[i]);
        if (is_err(xs[i].ty)) return error_expr(b, s);
    }
    const cv = mem.create(b.al(), hir.CallValue);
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
        const msg = m ?? return error_expr(b, s);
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
        if (off >= 0 and off < room) {
            const begin = lit.span.begin + 1 + (off as u32);
            where = .{ .unit = lit.span.unit, .begin, .end = begin + 1 };
        }
    }
    if (ct_string(b, args[if (at) 2 else 0], "the message")) |m| {
        b.x.c.err("S029", where, m);
        if (b.ct_error_mark == null) b.ct_error_mark = b.x.c.w.mark();
    }
    return error_expr(b, s);
}
