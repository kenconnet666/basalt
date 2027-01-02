// 整数、浮点、目标的 CPU 的内建（syntax.md 第 11 节；总表在 builtins.bsl）

import std.core.fmt;
import std.core.mem;
import basalt.syntax.ast;
import .hir;
import .types;
import basalt.platform.target as platform;
import basalt.platform.cpu_features.{cpu_feature_known};

pub fn on_arith(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const floats = name == "min" or name == "max";
    if (floats and args.len != 2) { // #max(x, y, z) 是 #max(#max(x, y), z)
        if (args.len < 2) {
            const t = if (args.len == 1) as_type_name(b.ctx(), args[0]) else null;
            if (t != null and (t.is_int() or t.is_float())) { // #max(u32)：这个类型装得下的最大的数
                const new = fmt.alloc_print(b.al(), $"num.{name}_of({tname(b, t)})");
                rep(
                    b, "S010", s,
                    $"'#{name}' picks among values; the {if (name == "max") "largest" else "smallest"} {tname(b, t)} is '{new}' (import std.core.math.num)"
                );
                fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), s, new);
                return error_expr(b, s);
            }
            const many = if (args.len == 1 and t == null) check(b, args[0], null).ty else b.tt().void_t;
            const how = if (many.data == .slice or many.data == .array)
                fmt.alloc_print(
                    b.al(),
                    $": the {if (name == "max") "largest" else "smallest"} of the items is '{n_text(b, args[0].span)}.{name}()'"
                )
                else "";
            rep(b, "S010", s, $"'#{name}' takes two values or more, got {args.len}{how}");
            return error_expr(b, s);
        }
        const inner = mem.new(b.al(), ast.Node{
            .span = .{ .begin = s.begin, .end = args[args.len - 2].span.end },
            .data = .{ .builtin_call = .{ .name, .args = args[0 .. args.len - 1] } }
        });
        const pair = mem.dupe(b.al(), *ast.Node, &.{ inner, args[args.len - 1] });
        const outer = Site{ .b, .n, .bc = site.bc, .name, .args = pair, .expected = site.expected, .op = site.op };
        return on_arith(&outer);
    }
    if (!takes(b, n, name, args.len, 2)) return error_expr(b, s);
    // 几支都是字面量的 if（#min(w, if (big) 48 else 96)）自己没有类型：先查另一边，照它的落
    const late = branches_literal(args[0]) and !branches_literal(args[1])
        or shape_only(args[0]) and !shape_only(args[1]);
    const first = check(b, args[if (late) 1 else 0], null);
    const other = args[if (late) 0 else 1];
    const lands = branches_literal(other) and (first.ty.is_int() or first.ty.is_float())
        or shape_only(other) and floats and is_ordered(first.ty);
    const second = check(b, other, if (lands) first.ty else null);
    var a = if (late) second else first;
    var c = if (late) first else second;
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
    if (floats and is_ordered(a.ty)) return larger(b, a, c, name == "min", s);
    const et = if (floats) types.scalar_of(a.ty) else a.ty; // #checked_* 给 ?T，只接标量
    if (!et.is_int() and !(floats and et.is_float())) {
        const what = if (floats) "numbers" else "integers";
        const more = if (a.ty.data == .optional) " (it may be null: give a default with '??', '(x ?? 0)')"
            else if (a.ty.data == .error_union) " (it may be an error: put 'try' in front, or 'catch' a value)"
            else if (floats and a.ty.named() != null and a.ty.data != .interface_)
            ": it has no '<' to pick by; '@derive(.order)' on it gives one" else "";
        rep(b, "S002", s, $"'#{name}' takes {what}, found {tname(b, a.ty)}{more}");
        if (floats and a.ty.named() != null) derive_fix(b, a.ty, ".order");
        return error_expr(b, s);
    }
    if (floats) return intrinsic(b, a.ty, s, if (name == "min") .min else .max, &.{ a, c });
    const op: hir.Intr = if (name == "checked_add") .checked_add
        else if (name == "checked_sub") .checked_sub
        else .checked_mul;
    return intrinsic(b, tt.optional(a.ty), s, op, &.{ a, c });
}

// 自己定了先后的类型（日期、版本号、写了 @derive(.order) 的）、元组
fn is_ordered(t: *Type) bool {
    if (t.data == .struct_ and t.data.struct_.structural()) return true;
    const nd = t.named() ?? return false;
    return nd.ops.contains("operator<");
}

// .king、.{ 3, "a" }、.from_secs(2)：自己没有类型，照另一边的落
fn shape_only(n: *ast.Node) bool {
    if (n.data is .call c) return c.callee.data == .enum_lit;
    return n.data == .enum_lit or n.data == .anon_init;
}

// #max(best, card)：照它的 < 挑（用例 run/max_ordered；原来只收数，日期这些要写 if）；一样大的给前一个
fn larger(b: *Body, x0: *hir.Expr, y0: *hir.Expr, least: bool, span: ast.Span) *hir.Expr {
    const pre = new_block(b, span);
    const x = hoist(b, x0, pre, "__x");
    const y = hoist(b, y0, pre, "__y");
    const other = value_lt(b, if (least) y else x, if (least) x else y, span) ?? {
        rep(b, "S002", span, $"{tname(b, x0.ty)} has no '<' to pick by: one of its parts has no order");
        return error_expr(b, span);
    };
    const r = mk(b, x0.ty, span, .{ .if_expr = .{ .cond = other, .then = y, .otherwise = x } });
    return with_pre(b, pre, r, span);
}

/// 每一支都是字面量的 if（一层层套着也算）：自己没有类型，要写在外面
pub fn branches_literal(n: *ast.Node) bool {
    if (n.data != .if_expr) return false;
    const i = n.data.if_expr;
    const other = i.otherwise ?? return false;
    return (literal_tree(i.then) or branches_literal(i.then)) and (literal_tree(other) or branches_literal(other));
}

// 结果是 u32；向量的逐个分量数，结果还是那样的向量（几位的分量都装得下自己有几位）
pub fn on_bit_count(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const a = ints_arg(b, name, args[0]) ?? return error_expr(b, s);
    const op: hir.Intr = if (name == "ctz") .ctz else if (name == "clz") .clz else .pop_count;
    return intrinsic(b, if (a.ty.data == .vector) a.ty else tt.int_t(32, false, false), s, op, &.{a});
}

pub fn on_abs(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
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

pub fn on_bit_order(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const a = ints_arg(b, name, args[0]) ?? return error_expr(b, s);
    const bits = types.scalar_of(a.ty).data.int.bits;
    if (name == "byte_swap" and (bits % 8 != 0 or bits < 16 or a.ty.data == .vector and bits % 16 != 0)) {
        rep(b, "S002", args[0].span, $"'#byte_swap' takes whole bytes (16, 32, 64 bits …), found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    return intrinsic(b, a.ty, s, if (name == "bit_reverse") .bit_reverse else .byte_swap, &.{a});
}

pub fn on_bit_fields(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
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

// 位数按 x 的位宽取模
pub fn on_rotate(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const a = ints_arg(b, name, args[0]) ?? return error_expr(b, s);
    var c = check(b, args[1], null);
    if (a.ty.data == .vector) { // 每个分量转一样多，或者各转各的
        c = broadcast(b, if (c.ty.is_int()) mk_at(b, a.ty.data.vector.elem, c.span, .{
            .cast = .{ .kind = .int_resize, .value = c }
        }) else c, a.ty);
    } else if (c.ty.is_untyped()) {
        c = coerce(b, c, a.ty);
    } else if (c.ty.is_int()) {
        c = mk_at(b, a.ty, c.span, .{ .cast = .{ .kind = .int_resize, .value = c } });
    } else if (!is_err(c.ty)) {
        rep(b, "S002", args[1].span, $"the amount of '#{name}' is an integer, found {tname(b, c.ty)}");
    }
    if (is_err(c.ty)) return error_expr(b, s);
    return intrinsic(b, a.ty, s, if (name == "rotl") .rotl else .rotr, &.{ a, c });
}

// #cpu_supports("avx2")：这台机器有没有（x86 读 __cpu_model，aarch64 问运行时）；--cpu 的档一定有的检查时就是 true
pub fn on_cpu_supports(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const a = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
    if (a.data != .str) {
        if (!is_err(a.ty))
            rep(b, "S019", args[0].span, $"'#cpu_supports' takes the feature's name as a string known at compile time");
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
        rep(
            b, "S002", args[0].span,
            $"'{a.data.str}' isn't a CPU feature '#cpu_supports' knows on {b.x.c.w.opts.target.name()} ({names})"
        );
        return error_expr(b, s);
    }
    if (cpu_level(b).features.contains(a.data.str)) return mk(b, tt.bool_t, s, .{ .bool_ = true }); // 这一档一定有：不用问
    return intrinsic(b, tt.bool_t, s, .cpu_supports, &.{a});
}

// #lanes(T)：一个向量寄存器装几个 T（按目标的基线：AVX2 256 位、NEON 128 位；多版本的函数按各自的特性）
pub fn on_lanes(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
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

// x86 的 MXCSR（舍入方式、FTZ / DAZ……）：按线程的
pub fn on_read_mxcsr(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (!takes(b, n, name, args.len, 0) or !arch_only(b, name, .x86_64, s)) return error_expr(b, s);
    return intrinsic(b, tt.int_t(32, false, false), s, .read_mxcsr, &.{});
}

pub fn on_write_mxcsr(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (!takes(b, n, name, args.len, 1) or !arch_only(b, name, .x86_64, s)) return error_expr(b, s);
    return intrinsic(b, tt.void_t, s, .write_mxcsr, &.{expr(b, args[0], tt.int_t(32, false, false))});
}

// aarch64 的 FPCR（舍入方式、FZ……）：按线程的
pub fn on_read_fpcr(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (!takes(b, n, name, args.len, 0) or !arch_only(b, name, .aarch64, s)) return error_expr(b, s);
    return intrinsic(b, tt.int_t(64, false, false), s, .read_fpcr, &.{});
}

pub fn on_write_fpcr(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (!takes(b, n, name, args.len, 1) or !arch_only(b, name, .aarch64, s)) return error_expr(b, s);
    return intrinsic(b, tt.void_t, s, .write_fpcr, &.{expr(b, args[0], tt.int_t(64, false, false))});
}

// AES 的一轮（x86 的 AES-NI、ARMv8 的加密扩展）：两个 128 位的块，#aes_inv_mix 只有一个
pub fn on_aes(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const o = site.op.!;
    const target = b.x.c.w.opts.target;
    if (!target.is_x86() and target.arch != .aarch64) { // riscv64 的标量加密扩展（Zkn）不在 RV64GC 里、LoongArch 没有
        rep(
            b, "S033", n.span,
            $"'#{name}' needs AES instructions (x86 AES-NI or the ARMv8 crypto extension), and the target is {target.name()}"
        );
        return error_expr(b, s);
    }
    const one = o == .aes_inv_mix;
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

// #trunc(T, x)：截掉整数的高位，不查；一个参数的 #trunc(x) 是浮点向零取整
pub fn on_trunc(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    if (args.len == 1) return float_math(site);
    if (args.len != 2) return wrong_count(b, n, name, args.len, "1 or 2");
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
            rep(
                b, "S002", args[1].span,
                $"'#trunc' makes an integer narrower; {tname(b, a.ty)} is already narrower than {tname(b, t)} (widen with 'as')"
            );
        } else {
            rep(b, "S002", args[1].span, $"'#trunc' takes an integer, found {tname(b, a.ty)}");
        }
        return error_expr(b, s);
    }
    return mk(b, t, s, .{ .cast = .{ .kind = .int_resize, .value = a } });
}

// 浮点的数学函数：第一个参数定类型（字面量当 f64），后面的落到它上面
pub fn float_math(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const op = site.op ?? hir.Intr.trunc; // #trunc(x)：表上两种写法是一项
    if (op == .fma) b.x.c.w.fma_needed = true; // 没有融合乘加指令的目标上调 fma / fmaf（不链 C 库时 std/crt/libm/quad.bsl 给）
    const xs = mem.alloc(b.al(), *hir.Expr, args.len);
    // 照头一个定了类型的实参来：#pow(0.5, x) 的 0.5 跟着 x 是 f32；都没定的是 f64
    var done: usize = 0; // 前面这么多个查过了
    var lead: usize = 0;
    while (done < args.len) {
        xs[done] = check(b, args[done], null);
        done += 1;
        if (is_err(xs[done - 1].ty)) return error_expr(b, s);
        if (xs[done - 1].ty.is_untyped()) continue;
        lead = done - 1;
        break;
    }
    if (xs[lead].ty.data == .untyped_float or xs[lead].ty.data == .untyped_int)
        xs[lead] = coerce(b, xs[lead], b.tt().f64_t());
    const ft = xs[lead].ty;
    if (!float_fits(site, args[lead].span, ft)) return error_expr(b, s);
    for *x, i in xs, [0..) {
        if (i >= done) x.* = check(b, args[i], ft);
        if (is_err(x.*.ty)) return error_expr(b, s);
        x.* = if (ft.data == .vector) broadcast(b, x.*, ft) else coerce(b, x.*, ft); // 向量：逐个分量，标量广播
        if (is_err(x.*.ty)) return error_expr(b, s);
    }
    return intrinsic(b, ft, s, op, xs);
}

// 这个内建在这个目标上算不算得了 ft；算不了的说为什么
fn float_fits(site: *const Site, at: ast.Span, ft: *Type) bool {
    const b = site.b;
    const name = site.name;
    if (!types.scalar_of(ft).is_float()) {
        const own: ?[]const u8 = if (ft.data != .decimal) null
            else if (name == "round") "x.round_to(0)"
            else if (name == "floor") "x.floor_to(0)"
            else if (name == "ceil") "x.ceil_to(0)"
            else null;
        const instead = if (own) |x| fmt.alloc_print(
            b.al(), $"a decimal has '{x}' (2 keeps two digits after the point)"
        )
            else "convert with 'as f64'";
        rep(b, "S002", at, $"'#{name}' takes a float, found {tname(b, ft)} ({instead})");
        return false;
    }
    if (site.op == .copy_sign) return true; // 只动符号位，哪里都是几条整数指令
    // f128 的这些都是调 sqrtf128 / sinl 这类（LLVM 不自己展开）：不链 C 库时 std/crt/libm/quad.bsl 给（platform.Target.crt_quad_math），
    // 链 C 库时要 C 库有（has_quad_math：glibc、bionic）。不链 C 库时 f80 的在 std/crt/libm/x87*.bsl（fmal 也是）
    const t = b.x.c.w.opts.target;
    const quad = if (b.x.c.w.opts.nocrt) t.crt_quad_math() else t.has_quad_math();
    if (types.scalar_of(ft).data.float == .f128) {
        if (!quad) {
            const instead = if (t.is_x86()) "f80 or f64" else "f64";
            rep(
                b, "S002", at,
                $"'#{name}' on f128 calls the C library's {if (site.op == .round_even) "trunc" else name}f128, which {t.no_quad_math()} doesn't have (x86_64's glibc does); compute in {instead}"
            );
            return false;
        }
        b.x.c.w.quad_needed = true;
    }
    // f80 的（x87 自己有的 sqrt 以外）调 C 库的 floorl / sinl 这类：long double 不是 x87 的目标上（安卓 x86_64）算错
    if (t.is_x86() and !t.x87_long_double() and types.scalar_of(ft).data.float == .f80 and name != "sqrt") {
        rep(
            b, "S002", at,
            $"'#{name}' on f80 calls the C library's {name}l, whose long double on {t.name()} is binary128, not x87's 80 bits; compute in f64 or f128"
        );
        return false;
    }
    return true;
}

// 位运算一类内建的整数实参
pub fn int_arg(b: *Body, name: []const u8, n: *ast.Node) ?*hir.Expr {
    return whole_arg(b, name, n, false);
}

// 整数的向量也收（逐个分量算的那几个：转动、反转）
fn ints_arg(b: *Body, name: []const u8, n: *ast.Node) ?*hir.Expr {
    return whole_arg(b, name, n, true);
}

fn whole_arg(b: *Body, name: []const u8, n: *ast.Node, vectors: bool) ?*hir.Expr {
    const e = check(b, n, null);
    if (is_err(e.ty)) return null;
    if (e.ty.is_untyped()) {
        rep(b, "S006", n.span, $"give the literal a type before '#{name}': '{n_text(b, n.span)} as u32'");
        return null;
    }
    if (vectors and e.ty.data == .vector and e.ty.data.vector.elem.is_int()) return e;
    if (!e.ty.is_int()) {
        rep(b, "S002", n.span, $"'#{name}' takes an integer, found {tname(b, e.ty)}");
        return null;
    }
    return e;
}

// 截到整数类型的位宽（有符号的按有符号解释）
pub fn wrap_int(v: i512, t: *const Type) i512 {
    const i = t.data.int;
    if (i.bits >= 512) return v;
    const full = (1 as i512) << (i.bits as u9);
    var r = v & (full - 1);
    if (i.is_signed and r >= full >> 1) r -= full;
    return r;
}

// 只有一个架构有的内建（x86 的 AES-NI、MXCSR、__cpu_model；aarch64 的 FPCR）：目标不是它时报 S033，
// 不交给 LLVM（选不了指令时 LLVM 会中止整个进程）。分平台的代码写在 if (builtin.arch == "…") 里：编译期就定，另一支不查
pub fn arch_only(b: *Body, name: []const u8, arch: platform.Arch, at: ast.Span) bool {
    const t = b.x.c.w.opts.target;
    if (t.arch == arch or (arch == .x86_64 and t.is_x86())) return true; // x86 的内建 i686 上也有
    const want = (platform.Target{ .arch, .os = t.os }).arch_name();
    rep(
        b, "S033", at,
        $"'#{name}' is {want}-only, and the target is {t.name()} (put it under 'if (builtin.arch == \"{want}\")')"
    );
    return false;
}

// 向量寄存器几位：CPU 档的（x86-64-v3 的 AVX2 是 256、v4 是 512、aarch64 的 NEON 是 128）；函数的特性里有 avx512f 是 512
pub fn vector_bits(b: *Body) u32 {
    const base = cpu_level(b).vector_bits;
    const f = b.func ?? return base;
    return if (f.target_features.index_of("+avx512f") != null) 512 else base;
}

// --cpu= 的档（没写是目标的默认档）
pub fn cpu_level(b: *Body) platform.Cpu {
    const o = b.x.c.w.opts;
    return o.cpu ?? platform.default_cpu(o.target);
}
