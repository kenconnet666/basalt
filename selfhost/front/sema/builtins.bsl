//*
内建（syntax.md 第 11 节的表）：总表和派发，编译期、转换、控制和提示这些内建，几处共用的小函数。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.{Nearest, same_loosely};
import std.io;
import std.core.collections.{List};
import basalt.syntax.ast;
import basalt.syntax.zig;
import .hir;
import .types;
import .code_index;
import .spelling;
import .phrasebook;
import .from_zig;

pub fn intrinsic(b: *Body, ty: *Type, span: ast.Span, op: hir.Intr, args: []const *hir.Expr) *hir.Expr {
    return mk(b, ty, span, .{ .intrinsic = .{ .op, .args = mem.dupe(b.al(), *hir.Expr, args) } });
}

// 一个内建：名字、几个参数、谁来查
pub const Builtin = struct {
    name: []const u8,
    run: *fn (*const Site) *hir.Expr,
    args: ?u8 = null, // 参数的个数（派发时查）；null：run 自己查（个数不定的）
    op: ?hir.Intr = null, // 几个共用一个 run、只差指令的：各自的指令
};

// 一处内建的调用
pub const Site = struct {
    b: *Body,
    n: *ast.Node,
    bc: ast.BuiltinCall,
    name: []const u8,
    args: []*ast.Node,
    expected: ?*Type,
    op: ?hir.Intr,
};

// 全部的内建（syntax.md 第 11 节的表）：派发、LSP 的补全都从这里来，加一个只加一行。
// 处理函数按管的事分文件：整数、浮点、CPU 在 builtin_num.bsl，原子在 builtin_atomic.bsl，向量在 vectors.bsl，GPU 在 builtin_gpu.bsl，
// #asm 在 inline_asm.bsl，类型自省和反射在 reflect.bsl，别的在这个文件
pub const builtins = [_]Builtin{
    // 类型和编译期
    .{ .name = "TypeOf", .run = on_type_of },
    .{ .name = "Item", .run = on_item, .args = 1 },
    .{ .name = "type_name", .run = on_type_name, .args = 1 },
    .{ .name = "type_kind", .run = on_type_kind, .args = 1 },
    .{ .name = "size_of", .run = on_size_of, .args = 1 },
    .{ .name = "align_of", .run = on_size_of, .args = 1 },
    .{ .name = "offset_of", .run = on_offset_of, .args = 2 },
    .{ .name = "bits", .run = on_bits, .args = 1 },
    .{ .name = "is_signed", .run = on_is_signed, .args = 1 },
    .{ .name = "is_packed", .run = on_is_packed, .args = 1 },
    .{ .name = "is_anon", .run = on_is_anon, .args = 1 },
    .{ .name = "is_tagged", .run = on_is_tagged, .args = 1 },
    .{ .name = "elem", .run = on_elem, .args = 1 },
    .{ .name = "return_type", .run = on_return_type, .args = 1 },
    .{ .name = "is_constant", .run = on_is_constant, .args = 1 },
    .{ .name = "zero", .run = on_zero },
    .{ .name = "tag_name", .run = on_name, .args = 1 },
    .{ .name = "tag", .run = on_tag, .args = 1 },
    .{ .name = "error_name", .run = on_name, .args = 1 },
    .{ .name = "error_code", .run = on_error_code, .args = 1 },
    .{ .name = "src", .run = on_src, .args = 0 },
    .{ .name = "compile_error", .run = compile_error },
    .{ .name = "compile_error_at", .run = compile_error },
    .{ .name = "eval_quota", .run = on_eval_quota, .args = 1 },
    .{ .name = "embed_file", .run = on_embed_file, .args = 1 },
    .{ .name = "gpu_module", .run = on_gpu_module },
    .{ .name = "hash", .run = on_hash, .args = 1 },
    // 反射和造类型
    .{ .name = "fields", .run = on_fields, .args = 1 },
    .{ .name = "field", .run = on_field, .args = 2 },
    .{ .name = "has_field", .run = on_has_field, .args = 2 },
    .{ .name = "has_method", .run = on_has_method, .args = 2 },
    .{ .name = "has_decl", .run = on_has_decl, .args = 2 },
    .{ .name = "has_default", .run = on_has_default, .args = 2 },
    .{ .name = "union_init", .run = on_union_init },
    .{ .name = "attr", .run = on_attr, .args = 2 },
    .{ .name = "attrs", .run = on_attr, .args = 2 },
    .{ .name = "decls", .run = on_decls, .args = 1 },
    .{ .name = "params", .run = on_params, .args = 1 },
    .{ .name = "doc", .run = on_doc, .args = 1 },
    .{ .name = "Struct", .run = on_make_type },
    .{ .name = "Union", .run = on_make_type },
    .{ .name = "Enum", .run = on_make_type },
    .{ .name = "attr_set", .run = on_attr_set },
    // 只当类型写的
    .{ .name = "StructField", .run = on_type },
    .{ .name = "EnumField", .run = on_type },
    .{ .name = "Decl", .run = on_type },
    .{ .name = "DeclKind", .run = on_type },
    .{ .name = "Param", .run = on_type },
    .{ .name = "Part", .run = on_type },
    .{ .name = "Vector", .run = on_type },
    .{ .name = "Matrix", .run = on_type },
    .{ .name = "Int", .run = on_type },
    .{ .name = "Fixed", .run = on_type },
    .{ .name = "GpuBuffer", .run = on_type },
    .{ .name = "GpuTexture", .run = on_type },
    .{ .name = "GpuSampler", .run = on_type },
    // 插值字符串
    .{ .name = "write", .run = write_interp },
    .{ .name = "parts", .run = parts_interp },
    .{ .name = "hole", .run = hole_interp },
    // 整数
    .{ .name = "min", .run = on_arith },
    .{ .name = "max", .run = on_arith },
    .{ .name = "checked_add", .run = on_arith },
    .{ .name = "checked_sub", .run = on_arith },
    .{ .name = "checked_mul", .run = on_arith },
    .{ .name = "abs", .run = on_abs, .args = 1 },
    .{ .name = "ctz", .run = on_bit_count, .args = 1 },
    .{ .name = "clz", .run = on_bit_count, .args = 1 },
    .{ .name = "pop_count", .run = on_bit_count, .args = 1 },
    .{ .name = "bit_reverse", .run = on_bit_order, .args = 1 },
    .{ .name = "byte_swap", .run = on_bit_order, .args = 1 },
    .{ .name = "rotl", .run = on_rotate, .args = 2 },
    .{ .name = "rotr", .run = on_rotate, .args = 2 },
    .{ .name = "deposit_bits", .run = on_bit_fields },
    .{ .name = "extract_bits", .run = on_bit_fields },
    .{ .name = "clmul", .run = on_bit_fields },
    .{ .name = "aes_round", .run = on_aes, .args = 2, .op = .aes_round },
    .{ .name = "aes_last_round", .run = on_aes, .args = 2, .op = .aes_last_round },
    .{ .name = "aes_inv_round", .run = on_aes, .args = 2, .op = .aes_inv_round },
    .{ .name = "aes_inv_last_round", .run = on_aes, .args = 2, .op = .aes_inv_last_round },
    .{ .name = "aes_inv_mix", .run = on_aes, .args = 1, .op = .aes_inv_mix },
    .{ .name = "aes_keygen_assist", .run = on_aes, .args = 2, .op = .aes_keygen_assist },
    // 浮点
    .{ .name = "trunc", .run = on_trunc, .op = .trunc },
    .{ .name = "sqrt", .run = float_math, .args = 1, .op = .sqrt },
    .{ .name = "floor", .run = float_math, .args = 1, .op = .floor },
    .{ .name = "ceil", .run = float_math, .args = 1, .op = .ceil },
    .{ .name = "round", .run = float_math, .args = 1, .op = .round },
    .{ .name = "round_even", .run = float_math, .args = 1, .op = .round_even },
    .{ .name = "copy_sign", .run = float_math, .args = 2, .op = .copy_sign },
    .{ .name = "fma", .run = float_math, .args = 3, .op = .fma },
    .{ .name = "sin", .run = float_math, .args = 1, .op = .sin },
    .{ .name = "cos", .run = float_math, .args = 1, .op = .cos },
    .{ .name = "tan", .run = float_math, .args = 1, .op = .tan },
    .{ .name = "asin", .run = float_math, .args = 1, .op = .asin },
    .{ .name = "acos", .run = float_math, .args = 1, .op = .acos },
    .{ .name = "atan", .run = float_math, .args = 1, .op = .atan },
    .{ .name = "atan2", .run = float_math, .args = 2, .op = .atan2 },
    .{ .name = "exp", .run = float_math, .args = 1, .op = .exp },
    .{ .name = "exp2", .run = float_math, .args = 1, .op = .exp2 },
    .{ .name = "log", .run = float_math, .args = 1, .op = .log },
    .{ .name = "log2", .run = float_math, .args = 1, .op = .log2 },
    .{ .name = "log10", .run = float_math, .args = 1, .op = .log10 },
    .{ .name = "pow", .run = float_math, .args = 2, .op = .pow },
    // 转换
    .{ .name = "bit_cast", .run = on_bit_cast, .args = 2 },
    .{ .name = "int_from_ptr", .run = on_int_from_ptr, .args = 1 },
    .{ .name = "ptr_from_int", .run = on_ptr_from_int, .args = 2 },
    .{ .name = "const_cast", .run = on_const_cast, .args = 1 },
    .{ .name = "volatile_cast", .run = on_const_cast, .args = 1 },
    // 目标的 CPU
    .{ .name = "cpu_supports", .run = on_cpu_supports, .args = 1 },
    .{ .name = "lanes", .run = on_lanes, .args = 1 },
    .{ .name = "read_mxcsr", .run = on_read_mxcsr },
    .{ .name = "write_mxcsr", .run = on_write_mxcsr },
    .{ .name = "read_fpcr", .run = on_read_fpcr },
    .{ .name = "write_fpcr", .run = on_write_fpcr },
    .{ .name = "wasm_memory_size", .run = on_wasm_memory_size },
    .{ .name = "wasm_memory_grow", .run = on_wasm_memory_size },
    .{ .name = "asm", .run = inline_asm },
    // 控制、提示、测试
    .{ .name = "call", .run = call_builtin, .args = 2 },
    .{ .name = "tail", .run = on_tail },
    .{ .name = "panic", .run = on_panic, .args = 1 },
    .{ .name = "trap", .run = on_trap, .args = 0 },
    .{ .name = "breakpoint", .run = on_trap, .args = 0 },
    .{ .name = "expect", .run = on_expect },
    .{ .name = "expect_error", .run = expect_error },
    .{ .name = "expect_snapshot", .run = expect_snapshot, .args = 1 },
    .{ .name = "likely", .run = on_likely, .args = 1 },
    .{ .name = "unlikely", .run = on_likely, .args = 1 },
    .{ .name = "unpredictable", .run = on_unpredictable, .args = 1 },
    .{ .name = "branch_hint", .run = on_branch_hint, .args = 1 },
    .{ .name = "assume", .run = on_assume, .args = 1 },
    .{ .name = "assume_aligned", .run = on_assume_aligned, .args = 2 },
    .{ .name = "black_box", .run = on_black_box, .args = 1 },
    .{ .name = "prefetch", .run = on_prefetch },
    .{ .name = "return_address", .run = on_return_address, .args = 0 },
    .{ .name = "frame_address", .run = on_return_address, .args = 0 },
    // 原子
    .{ .name = "atomic_load", .run = on_atomic_load, .args = 2 },
    .{ .name = "atomic_store", .run = on_atomic_store, .args = 3 },
    .{ .name = "atomic_rmw", .run = on_atomic_rmw, .args = 4 },
    .{ .name = "atomic_cmpxchg", .run = on_atomic_cmpxchg, .args = 5 },
    .{ .name = "atomic_cmpxchg_weak", .run = on_atomic_cmpxchg, .args = 5 },
    .{ .name = "fence", .run = on_fence, .args = 1 },
    .{ .name = "spin_hint", .run = on_spin_hint },
    // 闭包
    .{ .name = "fn_box", .run = fn_box },
    .{ .name = "fn_free", .run = fn_free },
    .{ .name = "hot_moves", .run = on_hot_moves, .args = 1 },
    // 向量和矩阵
    .{ .name = "splat", .run = on_splat },
    .{ .name = "load", .run = on_vec_load },
    .{ .name = "load_aligned", .run = on_vec_load },
    .{ .name = "store", .run = on_vec_store },
    .{ .name = "store_aligned", .run = on_vec_store },
    .{ .name = "masked_load", .run = masked_memory },
    .{ .name = "masked_store", .run = masked_memory },
    .{ .name = "gather", .run = masked_memory },
    .{ .name = "scatter", .run = masked_memory },
    .{ .name = "shuffle", .run = shuffle },
    .{ .name = "select", .run = select, .args = 3 },
    .{ .name = "where", .run = where_mask },
    .{ .name = "bitmask", .run = on_bitmask, .args = 1 },
    .{ .name = "reduce_add", .run = on_reduce, .args = 1, .op = .reduce_add },
    .{ .name = "reduce_mul", .run = on_reduce, .args = 1, .op = .reduce_mul },
    .{ .name = "reduce_min", .run = on_reduce, .args = 1, .op = .reduce_min },
    .{ .name = "reduce_max", .run = on_reduce, .args = 1, .op = .reduce_max },
    .{ .name = "reduce_and", .run = on_reduce, .args = 1, .op = .reduce_and },
    .{ .name = "reduce_or", .run = on_reduce, .args = 1, .op = .reduce_or },
    .{ .name = "reduce_xor", .run = on_reduce, .args = 1, .op = .reduce_xor },
    .{ .name = "transpose", .run = on_transpose, .args = 1 },
    .{ .name = "identity", .run = on_identity, .args = 1 },
    // GPU
    .{ .name = "gpu_id", .run = gpu_builtin },
    .{ .name = "gpu_barrier", .run = gpu_builtin },
    .{ .name = "gpu_sample", .run = gpu_sample_builtin },
    .{ .name = "gpu_sample_level", .run = gpu_sample_builtin },
    .{ .name = "gpu_load", .run = gpu_load_builtin, .args = 3 },
    .{ .name = "gpu_vertex_index", .run = gpu_stage_builtin },
    .{ .name = "gpu_instance_index", .run = gpu_stage_builtin },
    .{ .name = "gpu_frag_coord", .run = gpu_stage_builtin },
    .{ .name = "gpu_set_position", .run = gpu_stage_builtin },
    .{ .name = "gpu_ddx", .run = gpu_stage_builtin },
    .{ .name = "gpu_ddy", .run = gpu_stage_builtin },
    .{ .name = "gpu_discard", .run = gpu_stage_builtin },
};

pub fn builtin_named(name: []const u8) ?*const Builtin {
    for *x in builtins {
        if (x.name == name) return x;
    }
    return null;
}

/// 同 builtin_named，只差大小写、下划线的也算（Sqrt、popCount）
pub fn builtin_loosely(name: []const u8) ?*const Builtin {
    for *x in builtins { if (same_loosely(x.name, name)) return x; }
    return null;
}

pub fn builtin_call(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    const e = run_builtin(b, n, bc, expected);
    // LSP：出错的内建常是一个实参不对就返回了、后面的没查（占位的实例里最常见）：实参都试查一遍，里面的名字照样着色、能跳
    const w = b.x.c.w;
    if ((w.opts.index != null or w.opts.probe != null) and is_err(e.ty)) {
        for x in bc.args {
            if (x.data == .enum_lit) { // .xchg、.acquire：没有期望的类型时查不出是谁的成员，照内建的名字着色
                if (w.opts.index != null)
                    code_index.index_builtin(
                        b.x.c,
                        .{ .unit = b.x.c.unit, .begin = x.span.end - x.data.enum_lit.len as u32, .end = x.span.end },
                        fmt.alloc_print(b.al(), $".{x.data.enum_lit} (#{bc.name})"),
                        .enum_member,
                        .{}
                    );
            } else {
                shadow_expr(b, x);
            }
        }
    }
    return e;
}

// 上一条报的内建换个名字（连 # 一起）：只差名字、实参照旧的
fn offer_name(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, own: []const u8) void {
    const end = n.span.begin + bc.name.len as u32 + 1;
    fix(b, fmt.alloc_print(b.al(), $"write '{own}'"), .{ .begin = n.span.begin, .end }, own);
}

// 原子地加、减、或……：这里都是 #atomic_rmw(p, .add, v, 序)。说了是 true
fn atomic_alias(b: *Body, n: *ast.Node, bc: ast.BuiltinCall) bool {
    var op = bc.name.strip_prefix("atomic_") ?? return false;
    op = op.strip_prefix("fetch_") ?? op;
    const own = switch (op) {
        "add", "sub", "xor", "min", "max", "nand" => op,
        "or" => "or_",
        "and" => "and_",
        "xchg", "swap", "exchange" => "xchg",
        "inc", "increment" => "add",
        "dec", "decrement" => "sub",
        else => return false,
    };
    const one = op.starts_with("inc") or op.starts_with("dec"); // 没有加多少
    const al = b.al();
    const part: Fn(usize, []const u8) []const u8 = |i, other| =>
        if (i < bc.args.len) n_text(b, bc.args[i].span) else other;
    const order = part(if (one) 1 else 2, ".seq_cst");
    const new = fmt.alloc_print(al, $"#atomic_rmw({part(0, "p")}, .{own}, {if (one) "1" else part(1, "v")}, {order})");
    rep(b, "S001", n.span, $"unknown builtin '#{bc.name}': write '{new}' (it gives the value from before)");
    if (bc.args.len != 0) fix(b, fmt.alloc_print(al, $"write '{new}'"), n.span, new);
    return true;
}

fn run_builtin(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, expected: ?*Type) *hir.Expr {
    if (bc.name[0] == '@') return from_zig.zig_cast(b, n, bc, expected); // @intCast(x)
    const x = builtin_named(bc.name) ?? {
        // 拼写上像哪个内建（#sizeof、#bitCast、#embed）；不然看是不是别的语言里的内建，说这里怎么写
        var near = Nearest.to(bc.name);
        for *known in builtins { near.offer(known.name); }
        const like = near.pick();
        if (atomic_alias(b, n, bc)) { // #atomic_add(&n, 1, .release)（Zig、C 的 atomic_fetch_add）
        } else if (phrasebook.test_check(b, n.span, b.at(n.span), bc.args, bc.name)) { // #expect_eq(a, b)
        } else if (like.len != 0 and near.distance == 0) {
            rep(b, "S001", n.span, $"unknown builtin '#{bc.name}'; did you mean '#{like}'?");
            offer_name(b, n, bc, fmt.alloc_print(b.al(), $"#{like}"));
        } else if (phrasebook.builtin_elsewhere(bc.name)) |how| {
            rep(b, "S001", n.span, $"unknown builtin '#{bc.name}': {how}");
            if (phrasebook.limit_name(bc.name)) |own| offer_name(b, n, bc, own); // #max_int(u32) → num.max_of(u32)
            if (bc.args.len == 2 and how.starts_with("a conversion is written") and names_type(b, bc.args[0])) {
                // #enum_from_int(Op, x)、#int_cast(u8, x) → (x as Op)
                const new = fmt.alloc_print(
                    b.al(), $"({zig.operand(b.al(), n_text(b, bc.args[1].span))} as {n_text(b, bc.args[0].span)})"
                );
                fix(b, fmt.alloc_print(b.al(), $"write '{new}'"), n.span, new);
            }
        } else if (like.len != 0) {
            rep(b, "S001", n.span, $"unknown builtin '#{bc.name}'; did you mean '#{like}'?");
        } else if (spelling.in_mem(b.x.c.w, bc.name)) |own| { // #as_bytes(&x)：在 std.core.mem 里
            rep(
                b, "S001", n.span,
                $"unknown builtin '#{bc.name}': it's a function, 'mem.{own}(…)' (import std.core.mem)"
            );
            offer_name(b, n, bc, fmt.alloc_print(b.al(), $"mem.{own}"));
        } else {
            rep(b, "S001", n.span, $"unknown builtin '#{bc.name}' (the builtins are listed in syntax.md section 11)");
        }
        return error_expr(b, n.span);
    };
    if (x.args) |want| {
        if (!takes(b, n, bc.name, bc.args.len, want)) return error_expr(b, n.span);
    }
    const site = Site{ .b, .n, .bc, .name = bc.name, .args = bc.args, .expected, .op = x.op };
    return x.run(&site);
}

// #size_of(T)：生成时照 DataLayout 填常量
fn on_size_of(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    return mk(b, tt.usize_t(), s, .{ .size_of = .{
        .of = resolve_type(b.ctx(), args[0]),
        .align = name == "align_of"
    } });
}

// #zero(T)；#zero：这里要什么类型就是什么类型的
fn on_zero(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    if (args.len > 1) return wrong_count(b, site.n, site.name, args.len, "0 or 1");
    const t = if (args.len == 1) resolve_type(b.ctx(), args[0])
        else site.expected ?? return untyped_fill(b, s, "#zero", "#zero(T)");
    return zero_value(b, t, s);
}

// 打消息和调用栈、结束
fn on_panic(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const msg = if (args[0].data == .istring) panic_words(b, args[0]) else expr(b, args[0], tt.slice(tt.u8_t(), true));
    return intrinsic(b, tt.noreturn_t, s, .panic, &.{msg});
}

// #panic($"… {v}")：洞都是编译期知道的就是一个常量；有运行时的，停下的那一刻写进 std.core.fmt 给每个线程留的一小块（不分配）
fn panic_words(b: *Body, n: *ast.Node) *hir.Expr {
    const writes = if (std_decl(b.x.c.w, "std.core.fmt.print", "panic_text")) |s| s.func else null;
    if (writes == null or checks_clean(b, n)) return expr(b, n, b.tt().slice(b.tt().u8_t(), true));
    return paste_call(b, n, writes, null, .{ .callee = n, .args = mem.dupe(b.al(), *ast.Node, &.{n}) }, &.{});
}

// #tag(v)：带标签的联合现在是哪个变体，一个枚举值（能比、能当下标的 as usize）
fn on_tag(site: *const Site) *hir.Expr {
    const b = site.b;
    const a = check(b, site.args[0], null);
    if (is_err(a.ty)) return error_expr(b, site.n.span);
    if (a.ty.data == .union_) {
        if (a.ty.data.union_.tag) |t| return mk(b, t, site.n.span, .{ .tag_of = a });
    }
    rep(b, "S002", site.args[0].span, $"'#tag' takes a tagged union, found {tname(b, a.ty)}");
    return error_expr(b, site.n.span);
}

fn on_name(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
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

// 写它的地方：builtin.Src{ .file, .line, .func }
fn on_src(site: *const Site) *hir.Expr {
    const b = site.b;
    const s = site.n.span;
    return src_value(b, s);
}

// #embed_file("路径")：文件的内容当字符串常量（相对这个 .bsl 所在的文件夹）
fn on_embed_file(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const pe = ct_known(expr(b, args[0], tt.slice(tt.u8_t(), true)));
    if (is_err(pe.ty)) return error_expr(b, s);
    if (pe.data != .str) {
        rep(b, "S019", args[0].span, $"the path must be known at compile time");
        return error_expr(b, s);
    }
    const rel = pe.data.str;
    const path = io.path.sibling(b.al(), b.x.c.src().path, rel); // 相对源文件；绝对路径照用
    const text = io.read_file(io.blocking(), b.al(), path) catch |e| {
        b.x.c.w.embedded.push(b.x.c.w.a, .{ .path, .failed = true });
        rep(b, "S004", args[0].span, $"cannot read '{path}': {#error_name(e)}");
        return error_expr(b, s);
    };
    b.x.c.w.embedded.push(b.x.c.w.a, .{ .path, .data = text });
    return mk(b, tt.slice(tt.u8_t(), true), s, .{ .str = text });
}

fn on_int_from_ptr(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const a = check(b, args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (a.ty.any_pointer() == null) { // 可空的：空的是 0
        const how: []const u8 = if (a.data == .fn_ref) ": a function's address is its function pointer's, 'f as *fn (…) …'"
            else "";
        rep(b, "S002", args[0].span, $"'#int_from_ptr' takes a pointer, found {tname(b, a.ty)}{how}");
        return error_expr(b, s);
    }
    return address_of(b, a, s);
}

/// 指针的地址当一个数
pub fn address_of(b: *Body, p: *hir.Expr, at: ast.Span) *hir.Expr {
    return intrinsic(b, b.tt().usize_t(), at, .int_from_ptr, &.{p});
}

fn on_ptr_from_int(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const t = resolve_type(b.ctx(), args[0]);
    const a = expr(b, args[1], tt.usize_t());
    if (is_err(t) or is_err(a.ty)) return error_expr(b, s);
    if (t.any_pointer() == null) { // 可空的：0 是 null
        rep(b, "S002", args[0].span, $"'#ptr_from_int' makes a pointer type, found {tname(b, t)}");
        return error_expr(b, s);
    }
    return intrinsic(b, t, s, .ptr_from_int, &.{a});
}

// 按位重新解释：大小要一样
fn on_bit_cast(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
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

// #prefetch(p) / #prefetch(p, .{ .rw = .write, .locality = 1 })：提示 CPU 先把 p 所在的缓存行读进来（只是提示）；locality 0～3
fn on_prefetch(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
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
    return intrinsic(b, tt.void_t, s, .prefetch, &.{
        p,
        mk(b, tt.u8_t(), s, .{ .int = rw }),
        mk(b, tt.u8_t(), s, .{ .int = locality })
    });
}

// #eval_quota(n)：这次编译期求值最多走 n 步（默认 500 万，同 Zig 的 @setEvalBranchQuota）；跑的时候什么都不做
fn on_eval_quota(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const v = expr(b, args[0], tt.usize_t());
    const c = ct_known(v);
    if (c.data != .int) {
        if (!is_err(v.ty)) rep(b, "S002", args[0].span, $"'#eval_quota' needs a number known at compile time");
        return error_expr(b, s);
    }
    return intrinsic(b, tt.void_t, s, .eval_quota, &.{c});
}

// #hash(x)：u64
fn on_hash(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const x = check(b, args[0], null);
    if (is_err(x.ty)) return error_expr(b, s);
    if (x.ty.is_untyped()) {
        rep(b, "S006", args[0].span, $"'#hash' needs a typed value: write '{n_text(b, args[0].span)} as u64'");
        return error_expr(b, s);
    }
    const pre = new_block(b, s);
    const h = hash_of(b, x, s, pre);
    if (h == null) {
        const bad = unhashable(b, x.ty, s);
        const part = if (bad == x.ty) "" else fmt.alloc_print(b.al(), $", a part of {tname(b, x.ty)}");
        const why = withheld(b, bad, "hash");
        rep(
            b, "S002", args[0].span,
            if (why.len != 0) $"'#hash' can't hash {tname(b, bad)}{part}: {why}"
            else $"'#hash' can't hash {tname(b, bad)}{part} (give it a 'hash' method or '@derive(.hash)')"
        );
        if (bad.data == .struct_) derive_fix(b, bad, ".hash"); // HashMap 的键：相等的那条另报
        return error_expr(b, s);
    }
    return with_pre(b, pre, h, s);
}

// 算不出哈希的到底是里头哪一种类型：元组的一格、数组的元素、可空的里头
fn unhashable(b: *Body, t: *Type, s: ast.Span) *Type {
    const within: Fn(*Type) ?*Type = |x| => if (hash_of(
        b, mk(b, x, s, .undef), s, new_block(b, s)
    ) == null) unhashable(b, x, s)
        else null;
    switch (t.data) {
        .array => |v| return within(v.elem) ?? t,
        .slice => |v| return within(v.elem) ?? t,
        .optional => |v| return within(v) ?? t,
        .struct_ => |v| if (v.structural()) for fd in v.fields.items { if (within(fd.ty)) |bad| return bad; },
        else => {}
    }
    return t;
}

// #error_code(e)：错误在全程序里的编号（u16）
fn on_error_code(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const e = check(b, args[0], null);
    if (is_err(e.ty)) return error_expr(b, s);
    if (e.ty.data != .error_set) {
        rep(b, "S002", args[0].span, $"'#error_code' takes an error, found {tname(b, e.ty)}");
        return error_expr(b, s);
    }
    return mk(b, tt.int_t(16, false, false), s, .{ .cast = .{ .kind = .reinterpret, .value = e } });
}

// 去掉指针、切片的 const（表示一样）
fn on_const_cast(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const a = check(b, args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    const volatile_too = site.name == "volatile_cast"; // 去掉的是 volatile，const 照旧
    if (a.ty.any_pointer()) |p| { // 可空的还是可空的
        const plain = tt.pointer_of(.{
            .elem = p.elem, .is_const = volatile_too and p.is_const, .many = p.many, .zero_end = p.zero_end,
            .is_volatile = !volatile_too and p.is_volatile
        });
        return mk(b, if (a.ty.data == .optional) tt.optional(plain) else plain, s, .{ .cast = .{
            .kind = .const_cast,
            .value = a
        } });
    }
    switch (a.ty.data) {
        .slice => |sl| if (!volatile_too) return mk(b, tt.slice_z(sl.elem, false, sl.zero_end), s, .{ .cast = .{
            .kind = .const_cast,
            .value = a
        } }),
        else => {},
    }
    rep(
        b, "S002", args[0].span,
        $"'#{site.name}' takes a pointer{if (volatile_too) "" else " or a slice"}, found {tname(b, a.ty)}"
    );
    return error_expr(b, s);
}

// 值原样给回，但优化器不知道它是什么
// #hot_moves(T)：T 的布局变了程序自己搬（界面组件的状态、属性）：basalt run --hot 改了它的字段照样装补丁；不留下代码
fn on_hot_moves(site: *const Site) *hir.Expr {
    const b = site.b;
    const t = resolve_type(b.ctx(), site.args[0]);
    if (is_err(t)) return error_expr(b, site.n.span);
    if (t.named()) |nd| b.x.c.w.hot_moves.put(b.x.c.w.a, nd.name, true);
    return mk(b, b.tt().void_t, site.n.span, .undef);
}

fn on_black_box(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const expected = site.expected;
    const s = site.n.span;
    // 要的类型只用来定字面量（const n: u32 = #black_box(97)）；自己有类型的值不照它转：`#black_box(e) as i32` 里 i32 是
    // 转换的目标、不是对 e 的要求（原来在这里就报 expected i32, found E），要不要转、能不能转由外面那一层管
    var want: ?*Type = null;
    if (expected) |t| { if (!t.is_untyped()) want = t; }
    var a = check(b, args[0], want);
    if (is_err(a.ty)) return error_expr(b, s);
    if (a.ty.is_untyped() and want != null) a = coerce(b, a, want);
    if (is_err(a.ty)) return error_expr(b, s);
    if (a.ty.is_untyped()) {
        rep(
            b, "S026", args[0].span,
            $"'#black_box' needs a typed value: write '3 as i32', or give the result a type ('const n: u32 = #black_box(3)')"
        );
        return error_expr(b, s);
    }
    return intrinsic(b, a.ty, s, .black_box, &.{a});
}

// #expect(c, true / false) 的简写
fn on_likely(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const a = expr(b, args[0], tt.bool_t);
    return intrinsic(b, tt.bool_t, s, .expect, &.{ a, mk(b, tt.bool_t, s, .{ .bool_ = name == "likely" }) });
}

// 当分支的条件时跳转标 !unpredictable：后端少用跳转、多用 select / cmov
fn on_unpredictable(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    return intrinsic(b, tt.bool_t, s, .unpredictable, &.{expr(b, args[0], tt.bool_t)});
}

// 分支体的第一句：分支的结构查体以前认下了（statements.bsl 的 branch_hint），这里只查实参和位置
fn on_branch_hint(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    _ = member_name(b, args[0], name); // 着色
    if (hint_named(args) == .none)
        rep(b, "S002", args[0].span, $"'#branch_hint' takes .likely, .unlikely, .cold or .unpredictable");
    if (!b.branch_hints.items.contains(n))
        rep(
            b, "S002", s,
            $"'#branch_hint' goes first in the block of an if / else, a switch prong, a 'catch' or an '??'"
        );
    return mk(b, tt.void_t, s, .undef);
}

// 告诉优化器 c 成立（debug 档查）
fn on_assume(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    return intrinsic(b, tt.void_t, s, .assume, &.{expr(b, args[0], tt.bool_t)});
}

// 告诉优化器指针 p 按 n 字节对齐（debug 档查地址）
fn on_assume_aligned(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    var p = check(b, args[0], null);
    if (is_err(p.ty)) return error_expr(b, s);
    if (p.ty.data is .slice sl) {
        p = mk_at(b, tt.pointer(sl.elem, sl.is_const, true, false), p.span, .{ .cast = .{
            .kind = .slice_ptr,
            .value = p
        } });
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

fn on_trap(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const s = site.n.span;
    const tt = b.tt();
    return if (name == "trap") intrinsic(b, tt.noreturn_t, s, .trap, &.{})
        else intrinsic(b, tt.void_t, s, .breakpoint, &.{});
}

fn on_return_address(site: *const Site) *hir.Expr {
    const b = site.b;
    const name = site.name;
    const s = site.n.span;
    const tt = b.tt();
    return intrinsic(b, tt.usize_t(), s, if (name == "return_address") .return_address else .frame_address, &.{});
}

// 优化以后 x 是不是常量
fn on_is_constant(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const a = check(b, args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (is_constant(a)) return mk(b, tt.bool_t, s, .{ .bool_ = true });
    if (!a.ty.is_int() and !a.ty.is_float() and a.ty.data != .bool_ and a.ty.data != .pointer) {
        rep(b, "S002", args[0].span, $"'#is_constant' takes a number, a bool or a pointer, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    return intrinsic(b, tt.bool_t, s, .is_constant, &.{a});
}

// WebAssembly 的线性内存（64 KiB 一页）：现在有几页、多要 n 页（返回原来的页数，要不到是 usize 的最大值）——没有 C 库时的堆
fn on_wasm_memory_size(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    const grow = name == "wasm_memory_grow";
    if (!takes(b, n, name, args.len, if (grow) 1 else 0)) return error_expr(b, s);
    if (!b.x.c.w.opts.target.is_wasm()) {
        rep(b, "S033", s, $"'#{name}' exists only on WebAssembly");
        return error_expr(b, s);
    }
    if (grow) return intrinsic(b, tt.usize_t(), s, .wasm_memory_grow, &.{expr(b, args[0], tt.usize_t())});
    return intrinsic(b, tt.usize_t(), s, .wasm_memory_size, &.{});
}

// #expect(条件)：测试里的断言；#expect(x, v)、#expect(x, v, p)：告诉优化器 x 多半是 v（概率 p）
fn on_expect(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const tt = b.tt();
    if (args.len == 1) return expect_test(b, n, args[0]);
    if (args.len < 1 or args.len > 3) return wrong_count(b, n, name, args.len, "1 to 3");
    const a = check(b, args[0], null);
    if (is_err(a.ty)) return error_expr(b, s);
    if (a.ty.data != .bool_ and !a.ty.is_int()) {
        rep(b, "S002", args[0].span, $"'#expect' hints a bool or an integer, found {tname(b, a.ty)}");
        return error_expr(b, s);
    }
    const c = ct_value(b, expr(b, args[1], a.ty));
    if (!is_constant(c) and !is_err(c.ty))
        rep(b, "S019", args[1].span, $"the expected value must be known at compile time");
    if (args.len == 3) {
        const p = ct_value(b, expr(b, args[2], tt.f64_t()));
        if (p.data != .float or p.data.float < 0 or p.data.float > 1)
            rep(b, "S019", args[2].span, $"the probability is a compile-time number between 0 and 1");
        return intrinsic(b, a.ty, s, .expect, &.{ a, c, p });
    }
    return intrinsic(b, a.ty, s, .expect, &.{ a, c });
}

// 只能写成 return #tail f(x)：那里直接认下（statements.bsl 的 tail_return），走到这儿的都写错了地方
fn on_tail(site: *const Site) *hir.Expr {
    rep(site.b, "S010", site.n.span, $"'#tail' goes right after return: return #tail f(x)");
    return error_expr(site.b, site.n.span);
}

// f 是 f80、i 是 80 位的整数
fn x87_bits(f: *Type, i: *Type) bool {
    return f.data == .float and f.data.float == .f80 and i.data == .int and i.data.int.bits == 80;
}

pub fn takes(b: *Body, n: *ast.Node, name: []const u8, got: usize, want: usize) bool {
    if (got == want) return true;
    const word = if (want == 1) "argument" else "arguments";
    const digits = if (got == 2 and name in .{ "round", "floor", "ceil", "trunc" })
        ": two digits after the point are '{x:.2}' in a string, and '#round(x * 100) / 100' as a number" else "";
    rep(b, "S010", n.span, $"'#{name}' takes {want} {word}, got {got}{digits}");
    return false;
}

// #zero(T)：全 0 的值（结构体、数组、联合这些是那一步）
// 每个元素都是 x 的数组：放的是同一个节点，生成时一次填完（llvm/body.bsl 的 fill_array）
pub fn filled_array(b: *Body, x: *hir.Expr, t: *Type, s: ast.Span) *hir.Expr {
    const es = mem.alloc(b.al(), *hir.Expr, t.data.array.len as usize);
    for *e in es { e.* = x; }
    return mk(b, t, s, .{ .array_init = es });
}

// #zero、#splat(x) 没写类型，这里又看不出要什么类型
pub fn untyped_fill(b: *Body, s: ast.Span, short: []const u8, full: []const u8) *hir.Expr {
    rep(b, "S002", s, $"'{short}' takes the type of the place it goes to, and there is none here: write '{full}'");
    return error_expr(b, s);
}

pub fn zero_value(b: *Body, t: *Type, s: ast.Span) *hir.Expr {
    switch (t.data) {
        .error_ => return error_expr(b, s),
        .int => return mk(b, t, s, .{ .int = 0 }),
        .float => return mk(b, t, s, .{ .float = 0 }),
        .bool_ => return mk(b, t, s, .{ .bool_ = false }),
        .optional => return mk(b, t, s, .opt_none),
        .decimal => return coerce(b, mk(b, b.tt().untyped_int_t, s, .{ .int = 0 }), t), // 写成 0 的那个，不是全零的位（那个的指数最小）
        .enum_ => |et| {
            for m in et.members.items {
                if (m.value == 0) return mk(b, t, s, .{ .int = 0 });
            }
            rep(b, "S002", s, $"#zero({tname(b, t)}): the enum has no member with the value 0");
            return error_expr(b, s);
        },
        .struct_ => |si| {
            if (si.backing) |under| { // packed struct：底下那个整数是 0（枚举的字段得有值是 0 的成员）
                for f in si.fields.items {
                    const z = zero_value(b, f.ty, s);
                    if (is_err(z.ty)) return z;
                }
                const w = b.tt().int_t(under.data.int.bits, false, false);
                return mk(b, t, s, .{ .cast = .{ .kind = .reinterpret, .value = mk(b, w, s, .{ .int = 0 }) } });
            }
            const fs = mem.alloc(b.al(), *hir.Expr, si.fields.items.len);
            for f, i in si.fields.items, [0..) {
                fs[i] = zero_value(b, f.ty, s);
                if (is_err(fs[i].ty)) return fs[i];
            }
            return mk(b, t, s, .{ .struct_init = fs });
        },
        .array => |at| {
            const z = zero_value(b, at.elem, s);
            return if (is_err(z.ty)) z else filled_array(b, z, t, s);
        },
        .vector => |v| {
            const z = zero_value(b, v.elem, s);
            return if (is_err(z.ty)) z else splat_value(b, z, t, s);
        },
        .void_ => return mk(b, b.tt().void_t, s, .undef), // void 只有一个值（按编译档选成 void 的字段：#zero(Owner)）
        else => {
            rep(
                b, "S002", s,
                $"#zero({tname(b, t)}): all zero bits isn't a valid value of this type (pointers, slices, unions and functions)"
            );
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

// 原子操作（syntax.md 第 11 节、std.md 第 3 节）：内存序、运算的名字是枚举字面量，或者编译期就知道的枚举值
// （std.core.atomic.Atomic 的方法收 comptime order: Order 转交进来）
pub fn member_name(b: *Body, n: *ast.Node, builtin_name: []const u8) []const u8 {
    if (n.data == .enum_lit) {
        if (b.x.c.w.opts.index != null) { // .acquire、.xchg：没有期望的类型时查不出是谁的成员，照内建的名字着色
            code_index.index_builtin(
                b.x.c,
                .{ .unit = b.x.c.unit, .begin = n.span.end - n.data.enum_lit.len as u32, .end = n.span.end },
                fmt.alloc_print(b.al(), $".{n.data.enum_lit} (#{builtin_name})"),
                .enum_member,
                .{}
            );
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
        if (char_in_hole(b, hole, part.spec)) return null;
        var e = ct_value(b, check(b, hole, null));
        if (is_err(e.ty)) return null;
        // comptime $"{f(4)} bytes"：整段写了 comptime，洞里调的函数也是现在就算（同单写 comptime f(4)）
        if (b.computing and !e.ty.is_untyped() and !is_constant(e))
            e = ct_eval(b, e, b.at(hole.span), false) ?? return null;
        const ps = parse_spec(b, &part) ?? return null;
        if (ps.pattern != null and own_format(b, e.ty) == null) { bad_spec(b, &part); return null; }
        if (!hole_text(b, e, ps, part.span, &out)) {
            rep(b, "S019", hole.span, $"{what} must be known at compile time, and this hole isn't");
            return null;
        }
    }
    return out.to_owned_slice();
}

// #call(f, args)：f 是 Fn / *fn 的值，args 是元组（或没写类型的结构体），按字段的顺序展开成实参（同 Zig 的 @call）
pub fn call_builtin(site: *const Site) *hir.Expr {
    const b = site.b;
    const args = site.args;
    const s = site.n.span;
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
        rep(
            b, "S011", args[0].span,
            $"'#call' calls a function value ('Fn(…) R' or '*fn (…) R'), found {tname(b, f.ty)}"
        );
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
        const field_e = mk(b, fld.ty, args[1].span, .{ .field = .{
            .base = local_ref(b, tmp, args[1].span),
            .index = i as u32
        } });
        xs[i] = coerce(b, field_e, params[i]);
        if (is_err(xs[i].ty)) return error_expr(b, s);
    }
    const cv = mem.create(b.al(), hir.CallValue);
    cv.* = .{ .callee = f, .lowered = if (closure) with_ctx(b, fs) else fs, .closure, .args = xs };
    return stmt_expr(b, fs.data.function.ret, s, pre, mk(b, fs.data.function.ret, s, .{ .call_value = cv }));
}

// #compile_error("…") / #compile_error_at(s, offset, "…")：查到就报（放在编译期就知道条件的 if 里，走不到的那支不查）；
// _at 报在字符串参数在调用处的那个字面量里的第几个字节。报了以后这个函数后面连带的错不再报（check_body 里去掉）
pub fn compile_error(site: *const Site) *hir.Expr {
    const b = site.b;
    const n = site.n;
    const name = site.name;
    const args = site.args;
    const s = site.n.span;
    const at = name == "compile_error_at";
    if (!takes(b, n, name, args.len, if (at) 3 else 1)) return error_expr(b, s);
    // 只在编译期跑的代码里：跑到才报（消息可以是算出来的字符串；条件要调函数才知道的 if 查的时候剪不掉）
    if (at_compile_time(b) and !at) {
        const msg = expr(b, args[0], b.tt().slice(b.tt().u8_t(), true));
        if (is_err(msg.ty)) return msg;
        return intrinsic(b, b.tt().noreturn_t, s, .compile_error, &.{msg});
    }
    var where = b.at(s);
    if (at) {
        const lit = ct_value(b, check(b, args[0], null));
        const off = const_int(ct_value(b, check(b, args[1], null)));
        if (lit.data != .str or off == null) {
            if (lit.data != .str) {
                rep(
                    b, "S019", args[0].span,
                    $"'#compile_error_at' points into a compile-time string (a 'comptime' string parameter)"
                );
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

// #hash(x)：u64（syntax.md 第 5.2 节）——整数、bool、枚举、指针、错误按 64 位混，浮点按 f64，字符串按字节，
// 元组和编译器造的结构体逐个字段混，具名类型调它的 hash(self) u64；别的给 null
pub fn hash_of(b: *Body, x: *hir.Expr, span: ast.Span, pre: *hir.Block) ?*hir.Expr {
    const tt = b.tt();
    const u64_t = tt.int_t(64, false, false);
    const t = x.ty;
    if (t.is_int() or t.data == .bool_ or t.data == .enum_ or t.data == .pointer or t.data == .error_set)
        return mk(b, u64_t, span, .{ .hash = .{ .kind = .u64_, .a = x } });
    if (t.is_float()) return mk(b, u64_t, span, .{ .hash = .{ .kind = .f64_, .a = x } });
    if (t.is_decimal())
        return mk(b, u64_t, span, .{ .hash = .{
            .kind = .u64_,
            .a = decimal_call(b, "normalize", &.{}, &.{x}, b.at(span))
        } }); // 2.50 和 2.5 一样
    if (t.is_fixed())
        return mk(b, u64_t, span, .{ .hash = .{
            .kind = .u64_,
            .a = mk_at(b, t.data.fixed.int, x.span, .{ .cast = .{ .kind = .reinterpret, .value = x } })
        } });
    if (types.is_string(t)) return mk(b, u64_t, span, .{ .hash = .{ .kind = .bytes, .a = x } });
    if (t.data == .union_ and t.data.union_.choice) {
        var bad: ?usize = null;
        return variants_hash(b, t, hoist(b, x, pre, "__hash"), span, &bad);
    }
    if (t.data == .array) { // 当切片算：[3]i32 能当 HashMap 的键
        if (hash_of(b, mk(b, t.data.array.elem, span, .undef), span, new_block(b, span)) == null) return null;
        return hash_of(b, array_slice(b, steady(b, x, pre, "__hash"), span), span, pre);
    }
    if (t.data == .vector) { // 逐个分量混在一起（F3 能当 HashMap 的键、放进 @derive(.hash) 的结构体）
        const v = t.data.vector;
        const base = hoist(b, x, pre, "__hash_vec");
        var h: ?*hir.Expr = null;
        for i in [0..v.len) {
            const lane = mk(b, v.elem, span, .{ .index = .{
                .base, .index = mk(b, tt.usize_t(), span, .{ .int = i as i512 }), .checked = false
            } });
            const one = hash_of(b, lane, span, pre) ?? return null;
            h = if (h) |prev| mk(b, u64_t, span, .{ .hash = .{ .kind = .mix, .a = prev, .b = one } }) else one;
        }
        return h;
    }
    if (t.data == .slice) { // 长度和逐个元素的混在一起
        if (hash_of(b, mk(b, t.data.slice.elem, span, .undef), span, new_block(b, span)) == null) return null;
        return slice_helper(b, "hash", &.{x}, span);
    }
    if (t.data == .optional and !t.is_optional_pointer()) { // 没有值的是 0；值的哈希只在有值时算
        const o = hoist(b, x, pre, "__hash_opt");
        const v = mk(b, t.data.optional, span, .{ .opt_value = .{ .opt = o, .checked = false } });
        const inner = new_block(b, span);
        const h = hash_of(b, v, span, inner) ?? return null;
        return mk(b, u64_t, span, .{ .if_expr = .{
            .cond = mk(b, tt.bool_t, span, .{ .opt_has = o }),
            .then = with_pre(b, inner, h, span),
            .otherwise = mk(b, u64_t, span, .{ .int = 0 })
        } });
    }
    if (t.data == .struct_ and t.data.struct_.structural()) {
        var bad: ?usize = null;
        return fields_hash(b, t, hoist(b, x, pre, "__hash"), span, pre, &bad);
    }
    if (t.named()) |nd| {
        named_ready(b.x.c.w, t); // 它的 @derive(.hash) 先生成
        const hf = method_of(b.x.c.w, t, "hash") ?? {
            // packed struct 不写也有：'==' 本来就是整个整数比（自己写了 '==' 的照自己的来，得配一个 hash）
            if (!packed_struct(t) or nd.ops.contains("operator==")) return null;
            return hash_of(b, to_bits(b, x, bits_type(b, t)), span, pre);
        };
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
