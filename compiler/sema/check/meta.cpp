// 编译期（syntax.md 第 16 节）：comptime 求值（comptime.cpp 解释 HIR）、内建、反射、inline for、类型函数、#expect
#include "sema/check/checker.h"
#include "test.h"

namespace bs::sema {

// 一段源码的原文（按位置所在的文件：别的模块贴进来的 inline fn 里也对）
std::string Checker::source_text(Span s) const {
    StringRef text = s.file ? StringRef(D.sources().get(s.file).text) : StringRef(mod_.src->text);
    return text.slice(s.begin, s.end).str();
}

Span Checker::text_before(Span s, StringRef what) const {
    StringRef text = s.file ? StringRef(D.sources().get(s.file).text) : StringRef(mod_.src->text);
    u32 i = std::min<u32>(s.begin, (u32)text.size());
    while (i > 0 && llvm::isSpace(text[i - 1])) i--;
    if (i < what.size() || text.substr(i - what.size(), what.size()) != what) return {};
    return {s.file ? s.file : mod_.src->id, i - (u32)what.size(), i};
}

Type *Checker::expect_type() {
    note_error("expect_failed");
    return T.error_union(T.error_literal("expect_failed"), T.void_t());
}

// 打值用哪个运行时函数：整数（枚举按标签）、浮点、bool、字符串、错误、指针；别的只打原文
hir::ExpectKind Checker::expect_kind(const Type *t) {
    if (IntType *it = int_repr(t); it && it->bits <= 64) return it->is_signed ? hir::ExpectKind::i64 : hir::ExpectKind::u64;
    if (t->is_float()) return hir::ExpectKind::f64;
    if (t->kind == TK::bool_) return hir::ExpectKind::bool_;
    if (is_string(t)) return hir::ExpectKind::str;
    if (isa<ErrorSetType>(t)) return hir::ExpectKind::error;
    if (isa<PointerType>(t)) return hir::ExpectKind::ptr;
    return hir::ExpectKind::plain;
}

// #expect(cond)：cond 是一个比较时两边各算一次、存进隐藏变量，失败时打出两边的值（syntax.md 第 18 节）
hir::Expr *Checker::expect(const BuiltinCall *b) {
    Type *rt = expect_type();
    const Node *arg = b->args[0];
    hir::Expr *c = expr(arg, T.bool_t());
    if (c->type->kind == TK::error) return error_expr(b->span);
    auto *pre = P.make<hir::Block>(b->span);
    auto *x = P.make<hir::Expect>(rt, b->span, c, source_text(arg->span));
    if (auto *cmp = dyn_cast<hir::Compare>(c); cmp && expect_kind(cmp->lhs->type) != hir::ExpectKind::plain) {
        auto hoist = [&](hir::Expr *&side) {
            hir::Local *l = hidden_local("__expect", side->type, side->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(side->span, l, side));
            side = P.make<hir::LocalRef>(side->span, l);
            return side;
        };
        x->kind = expect_kind(cmp->lhs->type);
        x->lhs = hoist(cmp->lhs);
        x->rhs = hoist(cmp->rhs);
        x->op = cmp->op;
    }
    return P.make<hir::StmtExpr>(rt, b->span, pre, x);
}

// #expect_error(error.x, e)：e 要是错误 x（没出错、是别的错误都算失败，打出拿到的）
hir::Expr *Checker::expect_error(const BuiltinCall *b) {
    if (b->args.size() != 2) {
        D.error("S010", b->span, "#expect_error takes the expected error and an error union: '#expect_error(error.x, f())'");
        return error_expr(b->span);
    }
    auto *want = dyn_cast<ErrorLit>(b->args[0]);
    if (!want) {
        D.error("S002", b->args[0]->span, "the first argument of #expect_error is the expected error: 'error.x'");
        return error_expr(b->span);
    }
    Type *rt = expect_type();
    note_error(want->name);
    hir::Expr *e = check(b->args[1], nullptr);
    auto *eu = dyn_cast<ErrorUnionType>(e->type);
    if (!eu) {
        if (e->type->kind != TK::error) D.error("S002", b->args[1]->span, "#expect_error needs an error union, found " + type_name(e->type));
        return error_expr(b->span);
    }
    if (!eu->set->any && !eu->set->has(want->name)) {
        D.error("S002", want->span, type_name(eu) + " can't be error." + want->name + ", so this always fails");
        return error_expr(b->span);
    }
    auto *pre = P.make<hir::Block>(b->span);
    hir::Local *tmp = hidden_local("__res", eu, e->span, false);
    pre->stmts.push_back(P.make<hir::VarStmt>(e->span, tmp, e));
    hir::Expr *got = coerce(P.make<hir::ErrCode>(eu->set, e->span, P.make<hir::LocalRef>(e->span, tmp)), T.any_error()); // 没出错是 0
    hir::Expr *w = coerce(P.make<hir::ErrorConst>(T.error_literal(want->name), want->span, want->name.str()), T.any_error());
    auto *x = P.make<hir::Expect>(rt, b->span, P.make<hir::Compare>(T.bool_t(), b->span, hir::CmpOp::eq, got, w),
                                  source_text(b->args[0]->span.to(b->args[1]->span)));
    x->kind = hir::ExpectKind::error_union;
    x->lhs = got;
    x->rhs = w;
    return P.make<hir::StmtExpr>(rt, b->span, pre, x);
}

ComptimeHooks Checker::hooks() {
    ComptimeHooks h;
    h.ensure_body = [this](hir::Function *fn) { return ensure_body(fn); };
    h.const_local = [this](const hir::Local *l) -> hir::Expr * { return const_inits_.lookup(l); };
    return h;
}

// 不写 comptime 也在编译期算的（全局常量的初值、数组的长度）：算不了不报错，给空
hir::Expr *Checker::fold(hir::Expr *e, Span at) { return comptime_eval(P, T, D, hooks(), e, at, /*quiet=*/true); }

// 表达式里有没有调函数（直接调、经函数值、经接口；全局常量的初值、&.{ … } 的元素要调函数得写 comptime）：每个子表达式都看
bool Checker::calls_function(const hir::Expr *e) {
    if (isa<hir::Call>(e) || isa<hir::CallValue>(e) || isa<hir::IfaceCall>(e)) return true;
    bool found = false;
    hir::for_each_child(e, [&](const hir::Expr *c) { found = found || calls_function(c); });
    return found;
}

// 编译期调到的函数：还没查函数体的先查（存下、查完换回正在查的东西）
bool Checker::ensure_body(hir::Function *fn) {
    if (fn->body) return true;
    if (!fn->decl || !fn->decl->body || fn->is_extern) return false;
    if (fn->module != unit_) return W.mods[fn->module]->ensure_body(fn);
    Suspended away = suspend();
    check_body(fn);
    resume(away);
    return fn->body != nullptr;
}

// 把正在干的（一个函数体的状态、绑定、lambda 和贴入的层）存起来、清空；resume 换回去
Checker::Suspended Checker::suspend() {
    Suspended s{save_body(), env_, cur_struct_, self_type_, iface_ctx_, quiet_warnings_, ct_error_mark_, emit_unit_, std::move(frames_), std::move(pastes_)};
    frames_.clear();
    pastes_.clear();
    ct_error_mark_ = SIZE_MAX;
    emit_unit_ = unit_;
    return s;
}

void Checker::resume(Suspended &s) {
    frames_ = std::move(s.frames);
    pastes_ = std::move(s.pastes);
    env_ = s.env, cur_struct_ = s.cur_struct, self_type_ = s.self_type, iface_ctx_ = s.iface_ctx, quiet_warnings_ = s.quiet_warnings;
    ct_error_mark_ = s.ct_error_mark;
    emit_unit_ = s.emit_unit;
    restore_body(s.body);
}

hir::Expr *Checker::builtin(const BuiltinCall *b, Type *expected) {
    hir::Expr *e = builtin_inner(b, expected);
    // LSP：出错的内建常是一个实参不对就返回了、后面的没查（占位的实例里最常见）：实参都试查一遍，里面的名字照样着色、能跳
    if ((W.opts.index || W.opts.probe) && e->type->kind == TK::error)
        for (const Node *a : b->args) {
            if (auto *el = dyn_cast<EnumLit>(a)) // .xchg、.acquire：没有期望的类型时查不出是谁的成员，照内建的名字着色
                index_builtin(Span{el->span.file, el->span.end - (u32)el->name.size(), el->span.end}, "." + el->name.str() + " (#" + b->name.str() + ")", SymbolKind::enum_member);
            else shadow_expr(a);
        }
    return e;
}

hir::Expr *Checker::builtin_inner(const BuiltinCall *b, Type *expected) {
    Span s = b->span;
    StringRef name = b->name;
    llvm::ArrayRef<Node *> args = b->args;
    auto takes = [&](size_t n) {
        if (args.size() == n) return true;
        D.error("S010", s, "'#" + name + "' takes " + std::to_string(n) + (n == 1 ? " argument" : " arguments") + ", got " + std::to_string(args.size()));
        return false;
    };
    auto str = [&](std::string v) { return P.make<hir::StrConst>(T.slice(T.u8_t(), true), s, std::move(v)); };
    if (name == "expect" && args.size() == 1) return expect(b); // 两三个参数的是 llvm.expect 的提示（内建第四批）
    if (name == "write") return write_interp(b);                 // #write(w, s)：插值字符串展开成一串写入
    if (name == "fn_box") return fn_box(b, expected);           // #fn_box(a, [x] |e| …)：要存起来的 lambda
    if (name == "fn_free") return fn_free(b);
    if (name == "expect_error") return expect_error(b);
    if (name == "TypeOf") return type_value(type_of_expr(b), s); // 类型当值（类型函数、f.type == #TypeOf(x)）
    if (name == "Vector" || name == "Matrix") return type_value(vector_type(b), s); // const F8 = #Vector(8, f32);
    if (name == "error_name") { // #error_name(e)：错误的名字（[]const u8）
        if (!takes(1)) return error_expr(s);
        hir::Expr *e = check(args[0], nullptr);
        if (e->type->kind == TK::error) return error_expr(s);
        if (!isa<ErrorSetType>(e->type)) {
            D.error("S002", args[0]->span, "'#error_name' takes an error, found " + type_name(e->type));
            return error_expr(s);
        }
        return P.make<hir::ErrorName>(T.slice(T.u8_t(), true), s, e);
    }
    if (name == "eval_quota") { // #eval_quota(n)：这次编译期求值最多走 n 步（默认 500 万，同 Zig 的 @setEvalBranchQuota）；跑的时候什么都不做
        if (!takes(1)) return error_expr(s);
        hir::Expr *n = expr(args[0], T.usize());
        auto *c = dyn_cast<hir::IntConst>(ct_known(n));
        if (!c) {
            if (n->type->kind != TK::error) D.error("S002", args[0]->span, "'#eval_quota' needs a number known at compile time");
            return error_expr(s);
        }
        return P.make<hir::Intrinsic>(T.void_t(), s, hir::Intr::eval_quota, std::vector<hir::Expr *>{c});
    }
    if (name == "error_code") { // #error_code(e)：错误在全程序里的编号（u16，同 C 那边的 BS_ERR_名字）；给 C 的钩子、日志用
        if (!takes(1)) return error_expr(s);
        hir::Expr *e = check(args[0], nullptr);
        if (e->type->kind == TK::error) return error_expr(s);
        if (!isa<ErrorSetType>(e->type)) {
            D.error("S002", args[0]->span, "'#error_code' takes an error, found " + type_name(e->type));
            return error_expr(s);
        }
        return P.make<hir::Cast>(T.int_t(16, false), s, hir::CastKind::reinterpret, e, false); // 错误集在 IR 里就是 i16 的编号
    }
    if (name == "hash") { // #hash(x)：u64（syntax.md 第 5.2 节）
        if (!takes(1)) return error_expr(s);
        hir::Expr *x = check(args[0], nullptr);
        if (x->type->kind == TK::error) return error_expr(s);
        if (x->type->is_untyped()) {
            D.error("S006", args[0]->span, "'#hash' needs a typed value: write '" + source_text(args[0]->span) + " as u64'");
            return error_expr(s);
        }
        auto *pre = P.make<hir::Block>(s);
        hir::Expr *h = hash_of(x, s, pre);
        if (!h) {
            D.error("S002", args[0]->span, "'#hash' can't hash " + type_name(x->type) + " (give it a 'hash' method or '@derive(.hash)')");
            return error_expr(s);
        }
        return with_pre(pre, h);
    }
    if (name == "size_of" || name == "align_of") { // #size_of(T)：生成时照 DataLayout 填常量
        if (!takes(1)) return error_expr(s);
        return P.make<hir::SizeOf>(T.usize(), s, resolve_type(args[0]), name == "align_of");
    }
    if (args.empty() && name == "StructField") return type_value(struct_field_type(), s);
    if (args.empty() && name == "EnumField") return type_value(T.enum_field_t(), s);
    if (name == "fields") return takes(1) ? fields_of(resolve_type(args[0]), s, args[0]->span) : error_expr(s);
    if (name == "zero") return takes(1) ? zero_value(resolve_type(args[0]), s) : error_expr(s);
    // #lanes(T)：正在查的函数的目标上一个向量寄存器装几个 T（编译期常量，syntax.md 第 6.2 节）：默认的 x86-64-v3（AVX2）256 位、
    // 特性里有 avx512f 的 512 位；多版本的函数（@target(.{ … })）每个版本各算各的，贴进去的 inline fn 按贴到的函数算
    if (name == "lanes") {
        if (!takes(1)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        if (t->kind == TK::error) return error_expr(s);
        unsigned bits = 0;
        if (IntType *it = int_repr(t)) bits = it->bits;
        else if (auto *ft = dyn_cast<FloatType>(t)) bits = ft->bits;
        if (bits != 8 && bits != 16 && bits != 32 && bits != 64) {
            D.error("S002", s, "#lanes takes an integer or float of 8, 16, 32 or 64 bits, found " + type_name(t));
            return error_expr(s);
        }
        return P.make<hir::IntConst>(T.untyped_int(), s, APInt(hir::kConstBits, vector_bits() / bits));
    }
    if (name == "type_kind" || name == "elem" || name == "bits" || name == "is_signed" || name == "return_type") { // 类型自省：编译期常量
        if (!takes(1)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        if (t->kind == TK::error) return error_expr(s);
        return type_query(name, t, s);
    }
    if (name == "has_default") { // #has_default(T, 名字)：结构体的这个字段写了默认值没有（编译期常量）
        if (!takes(2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        const hir::StrConst *nm = ct_string(args[1], "the name");
        auto *st = dyn_cast<StructType>(t);
        if (!nm || t->kind == TK::error) return error_expr(s);
        if (st)
            if (auto *nt = dyn_cast<NamedType>(st)) resolve_named(nt);
        int i = st ? st->field_index(nm->value) : -1;
        if (i < 0) {
            D.error("S012", args[1]->span, type_name(t) + " has no field '" + nm->value + "'");
            return error_expr(s);
        }
        return P.make<hir::BoolConst>(T.bool_t(), s, st->fields[(size_t)i].default_value != nullptr);
    }
    if (name == "type_name") { // #type_name(T)：报错里的那个名字（Point、Partial(Style)、?u32）
        if (!takes(1)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        return t->kind == TK::error ? error_expr(s) : (hir::Expr *)str(type_name(t));
    }
    if (name == "field") { // #field(v, 名字)：v.名字，能读能写
        if (!takes(2)) return error_expr(s);
        hir::Expr *base = check(args[0], nullptr);
        const hir::StrConst *nm = ct_string(args[1], "the name");
        return nm ? member_of(base, nm->value, s, args[1]->span) : error_expr(s);
    }
    if (name == "has_field") { // #has_field(T, 名字)：结构体的字段、联合的变体
        if (!takes(2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        const hir::StrConst *nm = ct_string(args[1], "the name");
        if (t->kind == TK::error || !nm) return error_expr(s);
        bool has = false;
        if (auto *st = dyn_cast<StructType>(t)) has = st->field_index(nm->value) >= 0;
        else if (auto *ut = dyn_cast<UnionType>(t)) has = ut->variant_index(nm->value) >= 0;
        else D.error("S002", args[0]->span, "#has_field takes a struct or a tagged union type, found " + type_name(t));
        return P.make<hir::BoolConst>(T.bool_t(), s, has);
    }
    if (name == "union_init") { // #union_init(T, 名字, 载荷)：按编译期的名字造联合的一个变体（同 Zig 的 @unionInit；没有载荷的不写第三个）
        if (args.size() != 2 && args.size() != 3) {
            D.error("S010", s, "#union_init takes (T, \"variant\", payload), or (T, \"variant\") for a variant without one");
            return error_expr(s);
        }
        Type *t = resolve_type(args[0]);
        const hir::StrConst *nm = ct_string(args[1], "the variant's name");
        if (t->kind == TK::error || !nm) return error_expr(s);
        auto *ut = dyn_cast<UnionType>(t);
        if (!ut || !ut->tag) {
            D.error("S002", args[0]->span, "#union_init takes a tagged union type, found " + type_name(t));
            return error_expr(s);
        }
        int vi = ut->variant_index(nm->value);
        if (vi < 0) {
            D.error("S012", args[1]->span, type_name(t) + " has no variant '" + nm->value + "'");
            return error_expr(s);
        }
        Type *pt = ut->variants[(size_t)vi].payload;
        bool empty = !pt || pt->kind == TK::void_;
        if (empty != (args.size() == 2)) {
            D.error("S010", s, empty ? "variant '" + nm->value + "' has no payload: write #union_init(T, \"" + nm->value + "\")" : "variant '" + nm->value + "' needs a payload (" + type_name(pt) + ")");
            return error_expr(s);
        }
        hir::Expr *payload = empty ? nullptr : expr(args[2], pt);
        return P.make<hir::UnionInit>(ut, s, (unsigned)vi, payload);
    }
    if (name == "has_method") { // #has_method(T, 名字)：类型上有没有这个函数（泛型的也算）；不是具名类型就是 false（泛型代码里什么类型都可能传进来）
        if (!takes(2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        const hir::StrConst *nm = ct_string(args[1], "the name");
        if (t->kind == TK::error || !nm) return error_expr(s);
        bool has = false;
        if (auto *nt = dyn_cast<NamedType>(t)) {
            resolve_named(nt);
            has = nt->methods.count(nm->value) || generic_method(nt, nm->value);
        }
        return P.make<hir::BoolConst>(T.bool_t(), s, has);
    }
    if (name == "offset_of") { // #offset_of(T, "字段")：C 的 offsetof（照生成时的布局算）
        if (!takes(2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        const hir::StrConst *nm = ct_string(args[1], "the field name");
        if (t->kind == TK::error || !nm) return error_expr(s);
        auto *st = dyn_cast<StructType>(t);
        int i = st && !st->backing ? st->field_index(nm->value) : -1;
        if (i < 0) {
            D.error("S012", s, "#offset_of takes a struct type and the name of one of its fields (" + type_name(t) + " has no field '" + nm->value + "')");
            return error_expr(s);
        }
        return P.make<hir::IntConst>(T.usize(), s, APInt(64, field_offset(st, (size_t)i)));
    }
    if (name == "embed_file") { // #embed_file("路径")：文件的内容当字符串常量（相对这个 .bsl 所在的文件夹）
        if (!takes(1)) return error_expr(s);
        const hir::StrConst *p = ct_string(args[0], "the path");
        if (!p) return error_expr(s);
        llvm::SmallString<256> path(p->value);
        if (!llvm::sys::path::is_absolute(path)) {
            path = llvm::sys::path::parent_path(D.sources().get(s.file).path);
            llvm::sys::path::append(path, p->value);
        }
        auto buf = llvm::MemoryBuffer::getFile(path, /*IsText=*/false, /*RequiresNullTerminator=*/false);
        if (!buf) {
            D.error("S004", args[0]->span, "cannot read '" + std::string(path) + "': " + buf.getError().message());
            return error_expr(s);
        }
        return str((*buf)->getBuffer().str());
    }
    if (name == "Struct" || name == "Union" || name == "Enum") {
        if (!takes(1)) return error_expr(s);
        return make_type(b, name == "Struct" ? hir::MakeKind::struct_ : name == "Union" ? hir::MakeKind::union_ : hir::MakeKind::enum_);
    }
    if (hir::Expr *e = ir_builtin(b)) return e;
    D.error("S001", s, "unknown builtin '#" + name + "' (the builtins are listed in syntax.md section 11)");
    return error_expr(s);
}

// 要生成特别的 IR 的内建（syntax.md 第 11 节的表）：查好参数，做成 Intrinsic（生成在 emit_ir、编译期在 comptime.cpp）；不认识的返回空
hir::Expr *Checker::ir_builtin(const BuiltinCall *b) {
    Span s = b->span;
    StringRef name = b->name;
    llvm::ArrayRef<Node *> args = b->args;
    auto takes = [&](size_t lo, size_t hi) {
        if (args.size() >= lo && args.size() <= hi) return true;
        std::string n = lo == hi ? std::to_string(lo) : std::to_string(lo) + " or " + std::to_string(hi);
        D.error("S010", s, "'#" + name + "' takes " + n + (hi == 1 ? " argument" : " arguments") + ", got " + std::to_string(args.size()));
        return false;
    };
    if (hir::Expr *v = vector_builtin(b)) return v; // #splat / #load / #shuffle / #reduce_* …
    auto make = [&](Type *t, hir::Intr op, std::vector<hir::Expr *> xs) -> hir::Expr * { return P.make<hir::Intrinsic>(t, s, op, std::move(xs)); };
    // 整数的实参：要有类型（结果的位宽看它）
    auto int_arg = [&](const Node *n) -> hir::Expr * {
        hir::Expr *e = check(n, nullptr);
        if (e->type->kind == TK::error) return nullptr;
        if (e->type->is_untyped()) {
            D.error("S006", n->span, "give the literal a type before '#" + name + "': '" + source_text(n->span) + " as u32'");
            return nullptr;
        }
        if (!isa<IntType>(e->type)) {
            D.error("S002", n->span, "'#" + name + "' takes an integer, found " + type_name(e->type));
            return nullptr;
        }
        return e;
    };
    // 两个数落到同一个类型上（#min、#checked_add）；#min / #max 也接向量（逐个分量，另一边是标量时广播）
    auto pair = [&](hir::Expr *&a, hir::Expr *&c, bool floats) {
        if (!takes(2, 2)) return false;
        a = check(args[0], nullptr);
        c = check(args[1], nullptr);
        if (auto *vt = dyn_cast<VectorType>(a->type); vt && floats) c = broadcast(c, vt);
        else if (auto *vt = dyn_cast<VectorType>(c->type); vt && floats) a = broadcast(a, vt);
        if (!unify(a, c, s)) return false;
        if (a->type->is_untyped()) {
            D.error("S006", s, "give one of the literals a type before '#" + name + "': '" + source_text(args[0]->span) + " as i32'");
            return false;
        }
        Type *et = floats ? scalar_of(a->type) : a->type; // #checked_* 给 ?T，只接标量
        if (!isa<IntType>(et) && !(floats && et->is_float())) {
            D.error("S002", s, "'#" + name + "' takes " + (floats ? "numbers" : "integers") + ", found " + type_name(a->type));
            return false;
        }
        return true;
    };
    hir::Expr *a = nullptr, *c = nullptr;
    if (name == "checked_add" || name == "checked_sub" || name == "checked_mul") { // ?T：溢出时是 null
        if (!pair(a, c, false)) return error_expr(s);
        hir::Intr op = name == "checked_add" ? hir::Intr::checked_add : name == "checked_sub" ? hir::Intr::checked_sub : hir::Intr::checked_mul;
        return make(T.optional(a->type), op, {a, c});
    }
    if (name == "min" || name == "max") {
        if (!pair(a, c, true)) return error_expr(s);
        return make(a->type, name == "min" ? hir::Intr::min : hir::Intr::max, {a, c});
    }
    if (name == "ctz" || name == "clz" || name == "pop_count") { // 结果是 u32
        if (!takes(1, 1) || !(a = int_arg(args[0]))) return error_expr(s);
        return make(T.int_t(32, false), name == "ctz" ? hir::Intr::ctz : name == "clz" ? hir::Intr::clz : hir::Intr::pop_count, {a});
    }
    if (name == "bit_reverse" || name == "byte_swap") {
        if (!takes(1, 1) || !(a = int_arg(args[0]))) return error_expr(s);
        unsigned bits = cast<IntType>(a->type)->bits;
        if (name == "byte_swap" && (bits % 8 || bits < 16)) {
            D.error("S002", args[0]->span, "'#byte_swap' takes whole bytes (16, 32, 64 bits …), found " + type_name(a->type));
            return error_expr(s);
        }
        return make(a->type, name == "bit_reverse" ? hir::Intr::bit_reverse : hir::Intr::byte_swap, {a});
    }
    if (name == "deposit_bits" || name == "extract_bits") { // #deposit_bits(x, mask)：x 的低位依次放进 mask 置位的地方（pdep）；#extract_bits 反过来（pext）
        if (!takes(2, 2) || !(a = int_arg(args[0]))) return error_expr(s);
        unsigned bits = cast<IntType>(a->type)->bits;
        if (cast<IntType>(a->type)->is_signed || (bits != 32 && bits != 64)) {
            D.error("S002", args[0]->span, "'#" + name.str() + "' takes u32 or u64, found " + type_name(a->type));
            return error_expr(s);
        }
        c = expr(args[1], a->type);
        if (c->type->kind == TK::error) return error_expr(s);
        return make(a->type, name == "deposit_bits" ? hir::Intr::deposit_bits : hir::Intr::extract_bits, {a, c});
    }
    if (name == "clmul") { // #clmul(a, b)：无进位乘（GF(2) 上的多项式乘法）的低位；要全部的乘积先扩宽（u64 → u128）
        if (!takes(2, 2) || !(a = int_arg(args[0]))) return error_expr(s);
        if (cast<IntType>(a->type)->is_signed) {
            D.error("S002", args[0]->span, "'#clmul' takes unsigned integers, found " + type_name(a->type));
            return error_expr(s);
        }
        c = expr(args[1], a->type);
        if (c->type->kind == TK::error) return error_expr(s);
        return make(a->type, hir::Intr::clmul, {a, c});
    }
    if (name.starts_with("aes_")) { // x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的 / 逆 MixColumns / 密钥扩展的辅助，都是 #Vector(2, u64)
        static const std::pair<StringRef, hir::Intr> ops[] = {{"aes_round", hir::Intr::aes_round}, {"aes_last_round", hir::Intr::aes_last_round},
            {"aes_inv_round", hir::Intr::aes_inv_round}, {"aes_inv_last_round", hir::Intr::aes_inv_last_round},
            {"aes_inv_mix", hir::Intr::aes_inv_mix}, {"aes_keygen_assist", hir::Intr::aes_keygen_assist}};
        for (auto [n, op] : ops) {
            if (name != n) continue;
            bool one = op == hir::Intr::aes_inv_mix;
            if (!takes(one ? 1 : 2, one ? 1 : 2)) return error_expr(s);
            Type *block = T.vector(T.int_t(64, false), 2);
            std::vector<hir::Expr *> xs = {expr(args[0], block)};
            if (op == hir::Intr::aes_keygen_assist) {
                hir::Expr *rcon = expr(args[1], T.int_t(8, false));
                if (!isa<hir::IntConst>(rcon)) {
                    D.error("S002", args[1]->span, "'#aes_keygen_assist' needs a constant round constant");
                    return error_expr(s);
                }
                xs.push_back(rcon);
            } else if (!one) {
                xs.push_back(expr(args[1], block));
            }
            for (hir::Expr *x : xs)
                if (x->type->kind == TK::error) return error_expr(s);
            return make(block, op, std::move(xs));
        }
    }
    if (name == "rotl" || name == "rotr") { // 位数按 x 的位宽取模
        if (!takes(2, 2) || !(a = int_arg(args[0]))) return error_expr(s);
        c = check(args[1], nullptr);
        if (c->type->is_untyped()) c = coerce(c, a->type);
        else if (isa<IntType>(c->type)) c = P.make<hir::Cast>(a->type, c->span, hir::CastKind::int_resize, c, false);
        else if (c->type->kind != TK::error) D.error("S002", args[1]->span, "the amount of '#" + name + "' is an integer, found " + type_name(c->type));
        if (c->type->kind == TK::error) return error_expr(s);
        return make(a->type, name == "rotl" ? hir::Intr::rotl : hir::Intr::rotr, {a, c});
    }
    if (name == "abs") {
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (a->type->is_untyped() || !scalar_of(a->type)->is_numeric()) {
            D.error(a->type->is_untyped() ? "S006" : "S002", args[0]->span, a->type->is_untyped() ? "give the literal a type before '#abs'" : "'#abs' takes a number, found " + type_name(a->type));
            return error_expr(s);
        }
        return make(a->type, hir::Intr::abs, {a});
    }
    if (name.starts_with("atomic_") || name == "fence" || name == "spin_hint") return atomic_builtin(b);
    if (name == "call") { // #call(f, args)：f 是 Fn / *fn 的值，args 是元组（或没写类型的结构体），按字段的顺序展开成实参（同 Zig 的 @call）
        if (!takes(2, 2)) return error_expr(s);
        hir::Expr *f = check(args[0], nullptr);
        hir::Expr *t = check(args[1], nullptr);
        if (f->type->kind == TK::error || t->type->kind == TK::error) return error_expr(s);
        FnType *sig = nullptr;
        bool closure = false;
        if (auto *ct = dyn_cast<ClosureType>(f->type)) sig = ct->sig, closure = true;
        else if (auto *pt = dyn_cast<PointerType>(f->type); pt && isa<FnType>(pt->elem)) sig = cast<FnType>(pt->elem);
        if (!sig) {
            D.error("S011", args[0]->span, "'#call' calls a function value ('Fn(…) R' or '*fn (…) R'), found " + type_name(f->type));
            return error_expr(s);
        }
        auto *st = dyn_cast<StructType>(t->type);
        if (!st || st->fields.size() != sig->params.size()) {
            D.error("S010", args[1]->span, "'#call' needs a tuple of " + std::to_string(sig->params.size()) + " argument" + (sig->params.size() == 1 ? "" : "s") + ", found " + type_name(t->type));
            return error_expr(s);
        }
        auto *pre = P.make<hir::Block>(s); // 元组只算一次
        hir::Local *tmp = hidden_local("__args", t->type, t->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(t->span, tmp, t));
        std::vector<hir::Expr *> xs;
        for (size_t i = 0; i < st->fields.size(); i++) {
            hir::Expr *field = P.make<hir::FieldRef>(st->fields[i].type, t->span, P.make<hir::LocalRef>(t->span, tmp), (unsigned)i);
            hir::Expr *c = coerce(field, sig->params[i]);
            if (c->type->kind == TK::error) return error_expr(s);
            xs.push_back(c);
        }
        if (!closure) P.c_fn_plans.try_emplace(sig, nullptr);
        hir::Expr *call = P.make<hir::CallValue>(sig->ret, s, f, closure ? with_ctx(sig) : sig, closure, std::move(xs));
        return P.make<hir::StmtExpr>(call->type, s, pre, call);
    }
    // 协程句柄的底层内建（给 std.core.co 的 Gen(T) 用，syntax.md 第 19.1 节）：#coro_resume(h)、#coro_done(h)、#coro_destroy(h)、
    // #coro_promise(h, T)（*T：生成器 yield 出的值放的地方）；h 是 async fn 给的句柄
    if (name == "coro_resume" || name == "coro_done" || name == "coro_destroy" || name == "coro_promise") {
        bool promise = name == "coro_promise";
        if (!takes(promise ? 2 : 1, promise ? 2 : 1)) return error_expr(s);
        hir::Expr *h = expr(args[0], T.pointer(T.anyopaque(), false));
        if (h->type->kind == TK::error) return error_expr(s);
        if (promise) {
            Type *pt = resolve_type(args[1]);
            if (pt->kind == TK::error) return error_expr(s);
            return make(T.pointer(pt, false), hir::Intr::coro_promise, {h});
        }
        hir::Intr op = name == "coro_resume" ? hir::Intr::coro_resume : name == "coro_done" ? hir::Intr::coro_done : hir::Intr::coro_destroy;
        return make(op == hir::Intr::coro_done ? T.bool_t() : T.void_t(), op, {h});
    }
    // #prefetch(p) / #prefetch(p, .{ .rw = .write, .locality = 1 })：提示 CPU 先把 p 所在的缓存行读进来（llvm.prefetch，只是提示）；
    // locality 0～3：越大越往离 CPU 近的缓存放（默认 3）
    if (name == "prefetch") {
        if (!takes(1, 2)) return error_expr(s);
        hir::Expr *p = check(args[0], nullptr);
        if (p->type->kind == TK::error) return error_expr(s);
        Type *pt = p->type;
        if (auto *o = dyn_cast<OptionalType>(pt); o && o->is_pointer()) pt = o->elem;
        if (!isa<PointerType>(pt)) {
            D.error("S002", args[0]->span, "'#prefetch' takes a pointer, found " + type_name(p->type));
            return error_expr(s);
        }
        unsigned rw = 0, locality = 3;
        if (args.size() == 2) {
            auto *ai = dyn_cast<AnonInit>(args[1]);
            const char *usage = "'#prefetch' options are '.{ .rw = .read or .write, .locality = 0 to 3 }'";
            if (!ai) {
                D.error("S010", args[1]->span, usage);
                return error_expr(s);
            }
            for (const InitItem &it : ai->items) {
                auto *el = dyn_cast<EnumLit>(it.value);
                std::optional<APInt> v = it.name == "locality" ? const_int(ct_known(check(it.value, T.u8_t()))) : std::nullopt;
                if (it.name == "rw" && el && (el->name == "read" || el->name == "write")) rw = el->name == "write";
                else if (it.name == "locality" && v && v->ule(3)) locality = (unsigned)v->getZExtValue();
                else {
                    D.error("S010", it.value->span, usage);
                    return error_expr(s);
                }
            }
        }
        auto u8c = [&](unsigned v) { return P.make<hir::IntConst>(T.u8_t(), s, APInt(8, v)); };
        return make(T.void_t(), hir::Intr::prefetch, {p, u8c(rw), u8c(locality)});
    }
    // 浮点的 #sqrt / #floor / #ceil / #trunc / #round（远离 0 的四舍五入）/ #fma(a, b, c)（a * b + c 只舍入一次）、
    // 初等函数 #sin #cos #tan #asin #acos #atan #atan2(y, x) #exp #exp2 #log #log2 #log10 #pow(x, y)：
    // 没写类型的字面量是 f64；整数要先 as 成浮点（不偷偷转）。#trunc(T, x) 两个参数的是整数截断（另一个内建）
    static const llvm::StringMap<std::pair<hir::Intr, unsigned>> float_fns = {
        {"sqrt", {hir::Intr::sqrt, 1}}, {"floor", {hir::Intr::floor, 1}}, {"ceil", {hir::Intr::ceil, 1}}, {"round", {hir::Intr::round, 1}},
        {"fma", {hir::Intr::fma, 3}},   {"sin", {hir::Intr::sin, 1}},     {"cos", {hir::Intr::cos, 1}},   {"tan", {hir::Intr::tan, 1}},
        {"asin", {hir::Intr::asin, 1}}, {"acos", {hir::Intr::acos, 1}},   {"atan", {hir::Intr::atan, 1}}, {"atan2", {hir::Intr::atan2, 2}},
        {"exp", {hir::Intr::exp, 1}},   {"exp2", {hir::Intr::exp2, 1}},   {"log", {hir::Intr::log, 1}},   {"log2", {hir::Intr::log2, 1}},
        {"log10", {hir::Intr::log10, 1}}, {"pow", {hir::Intr::pow, 2}},
    };
    auto ff = float_fns.find(name);
    if (ff != float_fns.end() || (name == "trunc" && args.size() == 1)) {
        size_t n = ff != float_fns.end() ? ff->second.second : 1;
        if (!takes(n, n)) return error_expr(s);
        std::vector<hir::Expr *> xs;
        Type *ft = nullptr;
        for (size_t i = 0; i < n; i++) {
            hir::Expr *x = check(args[i], ft);
            if (x->type->kind == TK::error) return error_expr(s);
            if (!ft && (x->type->kind == TK::untyped_float || x->type->kind == TK::untyped_int)) x = coerce(x, T.float_t(64));
            if (!ft && !scalar_of(x->type)->is_float()) {
                D.error("S002", args[i]->span, "'#" + name + "' takes a float, found " + type_name(x->type) + " (convert with 'as f64')");
                return error_expr(s);
            }
            if (!ft) ft = x->type;
            x = isa<VectorType>(ft) ? broadcast(x, cast<VectorType>(ft)) : coerce(x, ft); // 向量：逐个分量，标量广播
            if (x->type->kind == TK::error) return error_expr(s);
            xs.push_back(x);
        }
        return make(ft, ff != float_fns.end() ? ff->second.first : hir::Intr::trunc, std::move(xs));
    }
    // #cpu_supports("avx2")：运行时这台机器有没有这个特性（同 clang 的 __builtin_cpu_supports；名字编译期查：
    // X86TargetParser.def 里 compiler-rt / libgcc 认的特性和 x86-64-v2 这些级别）
    if (name == "cpu_supports") {
        if (!takes(1, 1)) return error_expr(s);
        a = ct_known(expr(args[0], T.slice(T.u8_t(), true)));
        auto *sc = dyn_cast<hir::StrConst>(a);
        if (!sc) {
            if (a->type->kind != TK::error) D.error("S019", args[0]->span, "'#cpu_supports' takes the feature's name as a string known at compile time");
            return error_expr(s);
        }
        if (!cpu_feature_known(sc->value)) {
            D.error("S002", args[0]->span, "'" + sc->value + "' isn't a CPU feature '#cpu_supports' knows (the names of clang's __builtin_cpu_supports: sse4.2, avx2, bmi2, avx512f, x86-64-v4 …)");
            return error_expr(s);
        }
        return make(T.bool_t(), hir::Intr::cpu_supports, {a});
    }
    // #black_box(x)：值原样给回，但优化器不知道它是什么（基准测试、要真算一遍的地方；同 Rust 的 std::hint::black_box、Zig 的 doNotOptimizeAway）
    if (name == "black_box") {
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (a->type->kind == TK::untyped_int || a->type->kind == TK::untyped_float) {
            D.error("S026", args[0]->span, "'#black_box' needs a typed value: write '3 as i32'");
            return error_expr(s);
        }
        return make(a->type, hir::Intr::black_box, {coerce(a, a->type)});
    }
    if (name == "read_mxcsr") { // x86 的 MXCSR（舍入方式、FTZ / DAZ……）：按线程的
        if (!takes(0, 0)) return error_expr(s);
        return make(T.int_t(32, false), hir::Intr::read_mxcsr, {});
    }
    if (name == "write_mxcsr") {
        if (!takes(1, 1)) return error_expr(s);
        return make(T.void_t(), hir::Intr::write_mxcsr, {expr(args[0], T.int_t(32, false))});
    }
    if (name == "likely" || name == "unlikely") { // #expect(c, true / false) 的简写
        if (!takes(1, 1)) return error_expr(s);
        a = expr(args[0], T.bool_t());
        return make(T.bool_t(), hir::Intr::expect, {a, P.make<hir::BoolConst>(T.bool_t(), s, name == "likely")});
    }
    if (name == "expect") { // #expect(x, v)、#expect(x, v, p)：x 多半是 v（一个参数的是测试里的 #expect）
        if (!takes(2, 3)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (a->type->kind != TK::bool_ && !isa<IntType>(a->type)) {
            D.error("S002", args[0]->span, "'#expect' hints a bool or an integer, found " + type_name(a->type));
            return error_expr(s);
        }
        c = ct_known(expr(args[1], a->type));
        if (!is_constant(c) && c->type->kind != TK::error) D.error("S019", args[1]->span, "the expected value must be known at compile time");
        std::vector<hir::Expr *> xs{a, c};
        if (args.size() == 3) {
            hir::Expr *p = ct_known(expr(args[2], T.float_t(64)));
            auto *f = dyn_cast<hir::FloatConst>(p);
            if (!f || f->value < 0 || f->value > 1) D.error("S019", args[2]->span, "the probability is a compile-time number between 0 and 1");
            xs.push_back(p);
        }
        return make(a->type, hir::Intr::expect, std::move(xs));
    }
    if (name == "const_cast") { // 去掉指针、切片的 const（表示一样）
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (auto *p = dyn_cast<PointerType>(a->type)) return P.make<hir::Cast>(T.pointer(p->elem, false, p->many, p->zero_end), s, hir::CastKind::ptr_cast, a, false);
        if (auto *sl = dyn_cast<SliceType>(a->type)) return P.make<hir::Cast>(T.slice(sl->elem, false, sl->zero_end), s, hir::CastKind::ptr_cast, a, false);
        D.error("S002", args[0]->span, "'#const_cast' takes a pointer or a slice, found " + type_name(a->type));
        return error_expr(s);
    }
    if (name == "int_from_ptr") {
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (!isa<PointerType>(a->type)) {
            D.error("S002", args[0]->span, "'#int_from_ptr' takes a pointer, found " + type_name(a->type));
            return error_expr(s);
        }
        return make(T.usize(), hir::Intr::int_from_ptr, {a});
    }
    if (name == "ptr_from_int") {
        if (!takes(2, 2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        a = expr(args[1], T.usize());
        if (t->kind == TK::error || a->type->kind == TK::error) return error_expr(s);
        if (!isa<PointerType>(t)) {
            D.error("S002", args[0]->span, "'#ptr_from_int' makes a pointer type, found " + type_name(t));
            return error_expr(s);
        }
        return make(t, hir::Intr::ptr_from_int, {a});
    }
    if (name == "trunc") { // #trunc(T, x)：截掉高位，不查
        if (!takes(2, 2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        a = check(args[1], nullptr);
        if (t->kind == TK::error || a->type->kind == TK::error) return error_expr(s);
        auto *to = dyn_cast<IntType>(t);
        if (!to) {
            D.error("S002", args[0]->span, "'#trunc' makes an integer type, found " + type_name(t));
            return error_expr(s);
        }
        if (auto *k = dyn_cast<hir::IntConst>(a); k && a->type->is_untyped()) return P.make<hir::IntConst>(t, s, k->value.trunc(to->bits));
        auto *from = dyn_cast<IntType>(a->type);
        if (!from || from->bits < to->bits) {
            D.error("S002", args[1]->span, from ? "'#trunc' makes an integer narrower; " + type_name(a->type) + " is already narrower than " + type_name(t) + " (widen with 'as')"
                                                : "'#trunc' takes an integer, found " + type_name(a->type));
            return error_expr(s);
        }
        return P.make<hir::Cast>(t, s, hir::CastKind::int_resize, a, false);
    }
    if (name == "bit_cast") { // 按位重新解释：大小要一样
        if (!takes(2, 2)) return error_expr(s);
        Type *t = resolve_type(args[0]);
        a = check(args[1], nullptr);
        if (t->kind == TK::error || a->type->kind == TK::error) return error_expr(s);
        if (a->type->is_untyped()) {
            D.error("S006", args[1]->span, "give the literal a type before #bit_cast: '" + source_text(args[1]->span) + " as u32'");
            return error_expr(s);
        }
        if (comptime_only(t) || comptime_only(a->type) || t->kind == TK::void_ || t->kind == TK::noreturn) {
            D.error("S012", s, "#bit_cast needs types with a known size, found " + type_name(a->type) + " → " + type_name(t));
            return error_expr(s);
        }
        u64 from = type_size(a->type), to = type_size(t);
        if (from != to) {
            D.error("S012", s, "#bit_cast needs the same size: " + type_name(a->type) + " is " + std::to_string(from) + " bytes, " + type_name(t) + " is " + std::to_string(to));
            return error_expr(s);
        }
        if (a->type == t) return a;
        return make(t, hir::Intr::bit_cast, {a});
    }
    if (name == "assume") { // 告诉优化器 c 成立（debug 档查）
        if (!takes(1, 1)) return error_expr(s);
        return make(T.void_t(), hir::Intr::assume, {expr(args[0], T.bool_t())});
    }
    if (name == "assume_aligned") { // 告诉优化器指针 p 按 n 字节对齐（syntax.md 第 6.2 节；debug 档查地址）
        if (!takes(2, 2)) return error_expr(s);
        hir::Expr *p = check(args[0], nullptr);
        if (p->type->kind == TK::error) return error_expr(s);
        if (auto *st = dyn_cast<SliceType>(p->type)) p = P.make<hir::Cast>(T.pointer(st->elem, st->is_const, true), p->span, hir::CastKind::slice_ptr, p, false);
        if (!isa<PointerType>(p->type)) {
            D.error("S002", args[0]->span, "'#assume_aligned' takes a pointer or a slice, found " + type_name(p->type));
            return error_expr(s);
        }
        auto n = const_int(ct_known(expr(args[1], T.usize())));
        if (!n || !n->isPowerOf2() || n->ugt(4096)) {
            D.error("S007", args[1]->span, "'#assume_aligned' takes a power of two up to 4096, known when compiling");
            return error_expr(s);
        }
        return make(T.void_t(), hir::Intr::assume_aligned, {p, P.make<hir::IntConst>(T.usize(), args[1]->span, n->zextOrTrunc(64))});
    }
    if (name == "trap" || name == "breakpoint") {
        if (!takes(0, 0)) return error_expr(s);
        return name == "trap" ? make(T.noreturn_t(), hir::Intr::trap, {}) : make(T.void_t(), hir::Intr::breakpoint, {});
    }
    if (name == "return_address" || name == "frame_address") {
        if (!takes(0, 0)) return error_expr(s);
        return make(T.usize(), name == "return_address" ? hir::Intr::return_address : hir::Intr::frame_address, {});
    }
    if (name == "is_constant") { // 优化以后 x 是不是常量
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (is_constant(a)) return P.make<hir::BoolConst>(T.bool_t(), s, true);
        if (!isa<IntType>(a->type) && !a->type->is_float() && a->type->kind != TK::bool_ && !isa<PointerType>(a->type)) {
            D.error("S002", args[0]->span, "'#is_constant' takes a number, a bool or a pointer, found " + type_name(a->type));
            return error_expr(s);
        }
        return make(T.bool_t(), hir::Intr::is_constant, {a});
    }
    if (name == "panic") { // 打消息和调用栈、结束
        if (!takes(1, 1)) return error_expr(s);
        return make(T.noreturn_t(), hir::Intr::panic, {expr(args[0], T.slice(T.u8_t(), true))});
    }
    if (name == "tag_name") { // 枚举成员、联合标签的名字
        if (!takes(1, 1)) return error_expr(s);
        a = check(args[0], nullptr);
        if (a->type->kind == TK::error) return error_expr(s);
        if (auto *ut = dyn_cast<UnionType>(a->type)) a = P.make<hir::TagOf>(ut->tag, a->span, a);
        if (auto *et = dyn_cast<EnumType>(a->type); et && !et->flags) return P.make<hir::EnumName>(T.slice(T.u8_t(), true), s, a);
        D.error("S002", args[0]->span, "'#tag_name' takes an enum or a tagged union, found " + type_name(a->type));
        return error_expr(s);
    }
    if (name == "src") { // 写它的地方：builtin.Src{ .file, .line, .func }
        if (!takes(0, 0)) return error_expr(s);
        return src_value(s);
    }
    if (name == "compile_error" || name == "compile_error_at") {
        // 查到就报（放在编译期就知道条件的 if 里，走不到的那支不查）；_at 报在字符串参数在调用处的那个字面量里的第几个字节
        // （中间有转义时会偏）。报了以后这个函数后面连带的错不再报（check_body 里去掉）
        bool at = name == "compile_error_at";
        if (!takes(at ? 3 : 1, at ? 3 : 1)) return error_expr(s);
        // comptime { … } 和类型函数里：编译期跑到才报（消息可以是算出来的字符串；类型函数里条件要调函数才知道的 if，
        // 比如 if (mem.eql(a, b)) #compile_error(…)，查的时候剪不掉）
        if ((ct_block_depth_ || in_type_fn()) && !at) {
            hir::Expr *m = isa<IString>(args[0]) ? (hir::Expr *)ct_string(args[0], "the message") : expr(args[0], T.slice(T.u8_t(), true));
            if (!m) return P.make<hir::Undef>(T.error(), s);
            return P.make<hir::Intrinsic>(T.noreturn_t(), s, hir::Intr::compile_error, std::vector<hir::Expr *>{m});
        }
        Span where = s;
        if (at) {
            auto *lit = dyn_cast<hir::StrConst>(ct_known(check(args[0], nullptr)));
            std::optional<APInt> off = const_int(ct_known(check(args[1], nullptr)));
            if (!lit || !off) {
                D.error("S019", args[!lit ? 0 : 1]->span, !lit ? "'#compile_error_at' points into a compile-time string (a 'comptime' string parameter)" : "the offset must be known at compile time");
                return P.make<hir::Undef>(T.error(), s);
            }
            u32 b = lit->span.begin + 1 + (u32)off->getZExtValue(); // 跳过开头的引号
            where = lit->span;
            if (b < lit->span.end) where = Span{lit->span.file, b, b + 1};
        }
        if (const hir::StrConst *m = ct_string(args[at ? 2 : 0], "the message")) {
            D.error("S029", where, m->value);
            if (ct_error_mark_ == SIZE_MAX) ct_error_mark_ = D.count();
        }
        return P.make<hir::Undef>(T.error(), s);
    }
    return nullptr;
}

// #TypeOf(e)：e 的类型，不求值（查一遍只拿类型，生成的东西丢掉；里面写错的照报）。没有自己类型的字面量是错
Type *Checker::type_of_expr(const BuiltinCall *b) {
    if (W.opts.decls_only) return T.error(); // 只解析声明：不查表达式
    if (b->args.size() != 1) {
        D.error("S010", b->span, "'#TypeOf' takes one expression");
        return T.error();
    }
    size_t fns = P.functions.size();
    hir::Expr *e = check(b->args[0], nullptr);
    drop_trial_fns(fns);
    if (e->type->is_untyped()) {
        D.error("S006", b->args[0]->span, "this literal has no type of its own; write one, e.g. '1 as i32'");
        return T.error();
    }
    return e->type;
}

// 类型自省（自己定的，第五批：按类型分开写的泛型代码要它们，std.core.json、schema.of(T)），都是检查时就知道的常量：
// #type_kind(T) 是 #TypeKind 的成员（if (#type_kind(T) == .int) 只查走得到的那支）；#elem(T) 是指针、切片、数组、可选的元素 /
// 错误联合的值的类型；#bits(T) 是整数、浮点、枚举（标签）的位宽；#is_signed(T) 是整数有没有符号
hir::Expr *Checker::type_query(StringRef name, Type *t, Span s) {
    if (name == "type_kind") {
        const char *k = "type";
        switch (t->kind) {
        case TK::void_: k = "void"; break;
        case TK::noreturn: k = "noreturn"; break;
        case TK::bool_: k = "bool"; break;
        case TK::int_: k = "int"; break;
        case TK::float_: k = "float"; break;
        case TK::pointer: k = "pointer"; break;
        case TK::slice: k = "slice"; break;
        case TK::array: k = "array"; break;
        case TK::struct_: k = "struct_"; break;
        case TK::enum_: k = "enum_"; break;
        case TK::union_: k = "union_"; break;
        case TK::optional: k = "optional"; break;
        case TK::error_set: k = "error_set"; break;
        case TK::error_union: k = "error_union"; break;
        case TK::function: k = "function"; break;
        case TK::interface_: k = "interface_"; break;
        case TK::closure: k = "closure"; break;
        default: break;
        }
        return enum_member(T.type_kind_t(), k, s);
    }
    if (name == "elem") {
        Type *e = nullptr;
        if (auto *p = dyn_cast<PointerType>(t)) e = p->elem;
        else if (auto *sl = dyn_cast<SliceType>(t)) e = sl->elem;
        else if (auto *a = dyn_cast<ArrayType>(t)) e = a->elem;
        else if (auto *o = dyn_cast<OptionalType>(t)) e = o->elem;
        else if (auto *eu = dyn_cast<ErrorUnionType>(t)) e = eu->payload;
        if (!e) {
            D.error("S002", s, "#elem takes a pointer, slice, array, optional or error union, found " + type_name(t));
            return error_expr(s);
        }
        return type_value(e, s);
    }
    if (name == "return_type") { // #return_type(F)：函数类型（Fn(…) R、*fn (…) R）的 R
        FnType *sig = dyn_cast<FnType>(t);
        if (auto *ct = dyn_cast<ClosureType>(t)) sig = ct->sig;
        if (auto *p = dyn_cast<PointerType>(t)) sig = dyn_cast<FnType>(p->elem);
        if (!sig) {
            D.error("S002", s, "#return_type takes a function type ('Fn(…) R' or '*fn (…) R'), found " + type_name(t));
            return error_expr(s);
        }
        return type_value(sig->ret, s);
    }
    if (name == "bits") {
        unsigned bits = 0;
        if (IntType *it = int_repr(t)) bits = it->bits;
        else if (auto *ft = dyn_cast<FloatType>(t)) bits = ft->bits;
        else if (t->kind == TK::bool_) bits = 1;
        else {
            D.error("S002", s, "#bits takes an integer, float, bool or enum, found " + type_name(t));
            return error_expr(s);
        }
        return P.make<hir::IntConst>(T.untyped_int(), s, APInt(hir::kConstBits, bits));
    }
    IntType *it = int_repr(t); // is_signed
    if (!it) {
        D.error("S002", s, "#is_signed takes an integer, found " + type_name(t));
        return error_expr(s);
    }
    return P.make<hir::BoolConst>(T.bool_t(), s, it->is_signed);
}

// #zero(T)：全 0 的值（自己定的，第六批；泛型的字段默认值要它，std.core.atomic.Atomic(T) 的 .{}）——整数、浮点的 0，false，null，
// 有 0 这个成员的枚举，这些组成的结构体 / 数组；非空的指针、切片、联合、Fn 这些全 0 不是合法的值（或者还没有常量的写法），报错
hir::Expr *Checker::zero_value(Type *t, Span s) {
    if (t->kind == TK::error) return error_expr(s);
    if (auto *it = dyn_cast<IntType>(t)) return P.make<hir::IntConst>(t, s, APInt(it->bits, 0));
    if (t->is_float()) return P.make<hir::FloatConst>(t, s, 0.0);
    if (t->kind == TK::bool_) return P.make<hir::BoolConst>(t, s, false);
    if (auto *ot = dyn_cast<OptionalType>(t)) return P.make<hir::OptNone>(ot, s);
    if (auto *et = dyn_cast<EnumType>(t)) {
        for (const EnumMember &m : et->members)
            if (m.value.isZero()) return P.make<hir::IntConst>(et, s, m.value);
        D.error("S002", s, "#zero(" + type_name(t) + "): the enum has no member with the value 0");
        return error_expr(s);
    }
    if (auto *st = dyn_cast<StructType>(t); st && !st->backing) {
        std::vector<hir::Expr *> fs;
        for (const StructField &f : st->fields) {
            hir::Expr *z = zero_value(f.type, s);
            if (z->type->kind == TK::error) return z;
            fs.push_back(z);
        }
        return P.make<hir::StructInit>(t, s, std::move(fs));
    }
    if (auto *at = dyn_cast<ArrayType>(t)) {
        std::vector<hir::Expr *> es;
        for (u64 i = 0; i < at->len; i++) {
            hir::Expr *z = zero_value(at->elem, s);
            if (z->type->kind == TK::error) return z;
            es.push_back(z);
        }
        return P.make<hir::ArrayInit>(t, s, std::move(es));
    }
    if (auto *vt = dyn_cast<VectorType>(t)) {
        hir::Expr *z = zero_value(vt->elem, s);
        return z->type->kind == TK::error ? z : splat(z, vt, s);
    }
    if (t->kind == TK::void_) return P.make<hir::Undef>(T.void_t(), s); // void 只有一个值（按编译档选成 void 的字段：#zero(Owner)）
    D.error("S002", s, "#zero(" + type_name(t) + "): all zero bits isn't a valid value of this type (pointers, slices, unions and functions)");
    return error_expr(s);
}

// 类型当值（类型是 type，只在编译期有）
hir::Expr *Checker::type_value(Type *t, Span s) {
    if (!t || t->kind == TK::error) return error_expr(s);
    return P.make<hir::TypeValue>(T.meta_t(), s, t);
}

// 当类型用的值（f.type、inline for 的捕获、类型函数的结果）：要检查时就知道
Type *Checker::type_of_value(hir::Expr *e, Span at) {
    e = ct_known(e);
    if (e->type->kind == TK::error) return T.error();
    if (auto *tv = dyn_cast<hir::TypeValue>(e)) return tv->of;
    if (e->type->kind == TK::meta) D.error("S019", at, "this type must be known while checking (a 'type' variable of a type function can't be used as a type)");
    else D.error("S018", at, "a type was expected here, found a value of type " + type_name(e->type));
    return T.error();
}

// 原子操作（std.md 第 2.3 节）。自己定的：收 *T（同 Zig），不做 #Atomic(T) 类型——IR 里原子是读写指令上的、不是类型上的，
// std.core.atomic.Atomic(T) 包一层。内存序写全名（.relaxed .acquire .release .acq_rel .seq_cst），不合法的组合编译期报：
// load 不能 .release / .acq_rel，store 不能 .acquire / .acq_rel，cmpxchg 失败的序不能带 release，fence 不能 .relaxed
hir::Expr *Checker::atomic_builtin(const BuiltinCall *b) {
    Span s = b->span;
    StringRef name = b->name;
    llvm::ArrayRef<Node *> args = b->args;
    auto argc = [&](size_t n) {
        if (args.size() == n) return true;
        D.error("S010", s, "'#" + name + "' takes " + std::to_string(n) + (n == 1 ? " argument" : " arguments") + ", got " + std::to_string(args.size()));
        return false;
    };
    auto u8c = [&](unsigned v) -> hir::Expr * { return P.make<hir::IntConst>(T.int_t(8, false), s, APInt(8, v)); };
    enum { relaxed, acquire, release, acq_rel, seq_cst };
    // 内存序、运算的名字：枚举字面量（.acquire），或者编译期就知道的枚举值（std.core.atomic.Atomic 的方法收 comptime order: Order 转交进来）
    auto member_name = [&](const Node *n) -> std::string {
        if (auto *el = dyn_cast<EnumLit>(n)) {
            index_builtin(Span{el->span.file, el->span.end - (u32)el->name.size(), el->span.end}, "." + el->name.str() + " (#" + name.str() + ")", SymbolKind::enum_member);
            return el->name.str();
        }
        if (auto *c = dyn_cast<hir::IntConst>(ct_known(check(n, nullptr))))
            if (auto *et = dyn_cast<EnumType>(c->type))
                for (const EnumMember &m : et->members)
                    if (m.value == c->value) return m.name;
        return "";
    };
    auto order = [&](const Node *n, int &out) {
        static const char *names[] = {"relaxed", "acquire", "release", "acq_rel", "seq_cst"};
        std::string nm = member_name(n);
        for (int i = 0; i < 5; i++)
            if (nm == names[i]) return out = i, true;
        D.error("S002", n->span, "a memory order is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst (known at compile time)");
        return false;
    };
    auto bad_order = [&](const Node *n, const char *why) {
        D.error("S002", n->span, std::string("'#") + name.str() + "' " + why);
        return error_expr(s);
    };
    // *T：T 是 8 / 16 / 32 / 64 / 128 位的整数、bool、指针、枚举、浮点
    auto target = [&](const Node *n, bool write, Type *&elem) -> hir::Expr * {
        hir::Expr *p = check(n, nullptr);
        if (p->type->kind == TK::error) return nullptr;
        auto *pt = dyn_cast<PointerType>(p->type);
        if (!pt || pt->many) {
            D.error("S002", n->span, "'#" + name + "' takes a pointer to the value ('&x'), found " + type_name(p->type));
            return nullptr;
        }
        if (write && pt->is_const) {
            D.error("S009", n->span, "'#" + name + "' writes through a const pointer");
            return nullptr;
        }
        Type *t = pt->elem;
        bool ok = t->kind == TK::bool_ || isa<PointerType>(t) || isa<EnumType>(t) || t->is_float() || (isa<OptionalType>(t) && cast<OptionalType>(t)->is_pointer());
        if (auto *it = dyn_cast<IntType>(t)) ok = it->bits == 8 || it->bits == 16 || it->bits == 32 || it->bits == 64 || it->bits == 128;
        if (!ok) {
            D.error("S002", n->span, "atomics take integers of 8 / 16 / 32 / 64 / 128 bits, bool, pointers, enums and floats, found " + type_name(t));
            return nullptr;
        }
        elem = t;
        return p;
    };
    Type *t = nullptr;
    int o1 = 0, o2 = 0;
    if (name == "spin_hint") return argc(0) ? P.make<hir::Intrinsic>(T.void_t(), s, hir::Intr::spin_hint, std::vector<hir::Expr *>{}) : error_expr(s);
    if (name == "fence") {
        if (!argc(1) || !order(args[0], o1)) return error_expr(s);
        if (o1 == relaxed) return bad_order(args[0], "can't be .relaxed (it would order nothing)");
        return P.make<hir::Intrinsic>(T.void_t(), s, hir::Intr::fence, std::vector<hir::Expr *>{u8c((unsigned)o1)});
    }
    if (name == "atomic_load") {
        if (!argc(2)) return error_expr(s);
        hir::Expr *p = target(args[0], false, t);
        if (!p || !order(args[1], o1)) return error_expr(s);
        if (o1 == release || o1 == acq_rel) return bad_order(args[1], "can't be .release or .acq_rel (a load only acquires)");
        return P.make<hir::Intrinsic>(t, s, hir::Intr::atomic_load, std::vector<hir::Expr *>{p, u8c((unsigned)o1)});
    }
    if (name == "atomic_store") {
        if (!argc(3)) return error_expr(s);
        hir::Expr *p = target(args[0], true, t);
        if (!p) return error_expr(s);
        hir::Expr *v = expr(args[1], t);
        if (v->type->kind == TK::error || !order(args[2], o1)) return error_expr(s);
        if (o1 == acquire || o1 == acq_rel) return bad_order(args[2], "can't be .acquire or .acq_rel (a store only releases)");
        return P.make<hir::Intrinsic>(T.void_t(), s, hir::Intr::atomic_store, std::vector<hir::Expr *>{p, v, u8c((unsigned)o1)});
    }
    if (name == "atomic_rmw") {
        if (!argc(4)) return error_expr(s);
        hir::Expr *p = target(args[0], true, t);
        if (!p) return error_expr(s);
        static const char *ops[] = {"xchg", "add", "sub", "and_", "or_", "xor", "nand", "min", "max"}; // and / or 是关键字，同 #TypeKind 的 struct_ 加 _
        int op = -1;
        std::string opn = member_name(args[1]);
        for (int i = 0; i < 9; i++)
            if (opn == ops[i]) op = i;
        if (op < 0) {
            D.error("S002", args[1]->span, "the operation is one of .xchg, .add, .sub, .and_, .or_, .xor, .nand, .min, .max");
            return error_expr(s);
        }
        bool numeric = isa<IntType>(t) || t->is_float();
        bool bits = isa<IntType>(t) || t->kind == TK::bool_;
        if ((op == 1 || op == 2 || op == 7 || op == 8) && !numeric) return bad_order(args[1], ("can't ." + std::string(ops[op]) + " a " + type_name(t)).c_str());
        if (op >= 3 && op <= 6 && !bits) return bad_order(args[1], ("can't ." + std::string(ops[op]) + " a " + type_name(t) + " (bit operations take integers and bool)").c_str());
        hir::Expr *v = expr(args[2], t);
        if (v->type->kind == TK::error || !order(args[3], o1)) return error_expr(s);
        return P.make<hir::Intrinsic>(t, s, hir::Intr::atomic_rmw, std::vector<hir::Expr *>{p, u8c((unsigned)op), v, u8c((unsigned)o1)});
    }
    if (name == "atomic_cmpxchg" || name == "atomic_cmpxchg_weak") {
        if (!argc(5)) return error_expr(s);
        hir::Expr *p = target(args[0], true, t);
        if (!p) return error_expr(s);
        if (t->is_float()) return bad_order(args[0], "compares bits: use an integer of the same size (#bit_cast) for floats");
        hir::Expr *e = expr(args[1], t), *n = expr(args[2], t);
        if (e->type->kind == TK::error || n->type->kind == TK::error || !order(args[3], o1) || !order(args[4], o2)) return error_expr(s);
        if (o2 == release || o2 == acq_rel) return bad_order(args[4], "failure order can't be .release or .acq_rel (a failed compare only loads)");
        return P.make<hir::Intrinsic>(T.optional(t), s, hir::Intr::cmpxchg,
                                      std::vector<hir::Expr *>{p, e, n, u8c((unsigned)o1), u8c((unsigned)o2), P.make<hir::BoolConst>(T.bool_t(), s, name == "atomic_cmpxchg_weak")});
    }
    D.error("S001", s, "unknown builtin '#" + name + "' (the builtins are listed in syntax.md section 11)");
    return error_expr(s);
}

Type *Checker::value_type(const Node *n) {
    if (W.opts.decls_only) return T.error(); // 只解析声明：类型的值要编译期求值，不算（全局变量还没类型）
    return type_of_value(check(n, nullptr), n->span);
}

bool Checker::in_type_fn() const { return cur_fn_ && cur_fn_->type && cur_fn_->type->ret->kind == TK::meta; }

// 编译期就知道的值折成常量（常量、类型、inline for 的捕获、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；
// 不知道的原样返回，不报错
hir::Expr *Checker::ct_known(hir::Expr *e) {
    if (is_constant(e) || !ct_leaves(e)) return e;
    hir::Expr *r = fold(e, e->span);
    return r ? r : e;
}

bool Checker::ct_leaves(const hir::Expr *e) {
    switch (e->kind) {
    case hir::EK::local: return const_inits_.count(cast<hir::LocalRef>(e)->local);
    case hir::EK::global: {
        const hir::Global *g = cast<hir::GlobalRef>(e)->global;
        return !g->is_mut && g->init && is_constant(g->init);
    }
    case hir::EK::binary: return ct_leaves(cast<hir::Binary>(e)->lhs) && ct_leaves(cast<hir::Binary>(e)->rhs);
    case hir::EK::compare: return ct_leaves(cast<hir::Compare>(e)->lhs) && ct_leaves(cast<hir::Compare>(e)->rhs);
    case hir::EK::logical: return ct_leaves(cast<hir::Logical>(e)->lhs) && ct_leaves(cast<hir::Logical>(e)->rhs);
    case hir::EK::unary: return ct_leaves(cast<hir::Unary>(e)->operand);
    case hir::EK::cast: return ct_leaves(cast<hir::Cast>(e)->value);
    case hir::EK::field: return ct_leaves(cast<hir::FieldRef>(e)->base);
    case hir::EK::index: return ct_leaves(cast<hir::IndexRef>(e)->base) && ct_leaves(cast<hir::IndexRef>(e)->index);
    case hir::EK::len: return ct_leaves(cast<hir::Len>(e)->base);
    case hir::EK::size_of: return true; // #size_of / #align_of：照生成时的布局算（comptime { if (#size_of(T) != 16) #compile_error(…); }）
    case hir::EK::struct_init: // .{ .x = -1e30, … }：字段都算得出就整个折掉
        for (const hir::Expr *f : cast<hir::StructInit>(e)->fields)
            if (!ct_leaves(f)) return false;
        return true;
    case hir::EK::array_init:
        for (const hir::Expr *x : cast<hir::ArrayInit>(e)->elems)
            if (!ct_leaves(x)) return false;
        return true;
    case hir::EK::opt_wrap: return ct_leaves(cast<hir::OptWrap>(e)->value);
    default: return is_constant(e);
    }
}

// 编译期就知道的字符串（字面量、常量、f.name）；不知道时报 S019
const hir::StrConst *Checker::ct_string(const Node *n, StringRef what) {
    if (auto *is = dyn_cast<IString>(n)) return ct_istring(is, what);
    hir::Expr *e = ct_known(check(n, nullptr));
    if (auto *sc = dyn_cast<hir::StrConst>(e)) return sc;
    if (e->type->kind == TK::error) return nullptr;
    if (!is_string(e->type)) D.error("S002", n->span, what + " is a string ([]const u8), found " + type_name(e->type));
    else D.error("S019", n->span, what + " must be known at compile time");
    return nullptr;
}

// 洞都是编译期就知道的插值字符串（$"no argument named '{p.name}'"）：拼成一个字符串常量；有不知道的洞时报 S019
const hir::StrConst *Checker::ct_istring(const IString *is, StringRef what) {
    std::string out;
    for (const IStringPart &part : is->parts) {
        if (!part.expr) {
            out += part.text.str();
            continue;
        }
        hir::Expr *e = ct_known(check(part.expr, nullptr));
        if (e->type->kind == TK::error) return nullptr;
        if (auto *sc = dyn_cast<hir::StrConst>(e)) out += sc->value;
        else if (auto *ic = dyn_cast<hir::IntConst>(e)) out += llvm::toString(ic->value, 10, !int_repr(e->type) || int_repr(e->type)->is_signed);
        else if (auto *bc = dyn_cast<hir::BoolConst>(e)) out += bc->value ? "true" : "false";
        else if (auto *tv = dyn_cast<hir::TypeValue>(e)) out += type_name(tv->of);
        else {
            D.error("S019", part.expr->span, what + " must be known at compile time, and this hole isn't");
            return nullptr;
        }
    }
    return P.make<hir::StrConst>(T.slice(T.u8_t(), true), is->span, std::move(out));
}

// #StructField：.default 不写就是没有默认值（反射的记录在 TypeTable 里，默认值是 HIR，在这里补）
StructType *Checker::struct_field_type() {
    StructType *sf = T.struct_field_t();
    if (!sf->fields[2].default_value) sf->fields[2].default_value = P.make<hir::Undef>(T.anyval_t(), Span{});
    return sf;
}

// #fields(T)：结构体的字段、联合的变体、元组的元素是 [N]#StructField，枚举的成员是 [N]#EnumField；都是常量
hir::Expr *Checker::fields_of(Type *t, Span s, Span arg) {
    if (t->kind == TK::error) return error_expr(s);
    auto str = [&](const std::string &v) { return P.make<hir::StrConst>(T.slice(T.u8_t(), true), s, v); };
    std::vector<hir::Expr *> items;
    if (auto *et = dyn_cast<EnumType>(t)) {
        StructType *ef = T.enum_field_t();
        for (const EnumMember &m : et->members) {
            APInt v = et->tag->is_signed ? m.value.sextOrTrunc(64) : m.value.zextOrTrunc(64);
            items.push_back(P.make<hir::StructInit>(ef, s, std::vector<hir::Expr *>{str(m.name), P.make<hir::IntConst>(T.int_t(64, true), s, v)}));
        }
        return P.make<hir::ArrayInit>(T.array(ef, items.size()), s, std::move(items));
    }
    StructType *sf = struct_field_type();
    // .default：字段写了默认值时就是它（按字段的类型，#field(v, f.name) = f.default 能用；有没有用 #has_default 问）
    auto item = [&](const std::string &name, Type *ft, hir::Expr *def) {
        return P.make<hir::StructInit>(sf, s, std::vector<hir::Expr *>{str(name), type_value(ft, s), def ? def : P.make<hir::Undef>(T.anyval_t(), s)});
    };
    if (auto *st = dyn_cast<StructType>(t)) {
        if (auto *nt = dyn_cast<NamedType>(st)) resolve_named(nt);
        for (const StructField &f : st->fields) items.push_back(item(f.name, f.type, f.default_value));
    } else if (auto *ut = dyn_cast<UnionType>(t)) {
        resolve_named(ut);
        for (const UnionVariant &v : ut->variants) items.push_back(item(v.name, v.payload, nullptr));
    } else {
        D.error("S002", arg, "#fields takes a struct, a tagged union, an enum or a tuple type, found " + type_name(t));
        return error_expr(s);
    }
    return P.make<hir::ArrayInit>(T.array(sf, items.size()), s, std::move(items));
}

// 序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；常量的元素捕获成编译期的常量，
// 不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个（用到时才包只转一圈的循环）
hir::Stmt *Checker::inline_for(const For *f) {
    auto *outer = P.make<hir::Block>(f->span);
    if (f->captures.size() != f->operands.size() && !f->captures.empty())
        D.error("S010", f->span, "for has " + std::to_string(f->operands.size()) + " sequences but " + std::to_string(f->captures.size()) + " captures");
    std::vector<std::vector<hir::Expr *>> seqs(f->operands.size());
    std::vector<Type *> elem_types(f->operands.size(), T.error()); // 元素的类型（一遍都不转时 LSP 试查体用）
    std::vector<std::optional<APInt>> open(f->operands.size()); // lo..：长度跟着别的
    std::optional<size_t> n;
    bool ok = true;
    for (size_t k = 0; k < f->operands.size(); k++) {
        const Node *op = f->operands[k];
        if (auto *r = dyn_cast<Range>(op)) {
            hir::Expr *lo = ct_known(check(r->lo, nullptr)), *hi = r->hi ? ct_known(check(r->hi, nullptr)) : nullptr;
            std::optional<APInt> a = const_int(lo), z = hi ? const_int(hi) : std::nullopt;
            if (!a || (hi && !z)) {
                if (lo->type->kind != TK::error && (!hi || hi->type->kind != TK::error))
                    D.error("S019", r->span, "an 'inline for' range must be known at compile time");
                ok = false;
                continue;
            }
            Type *t = f->operands.size() == 1 && !lo->type->is_untyped() ? lo->type : T.usize();
            auto *it = dyn_cast<IntType>(t);
            if (!it) {
                D.error("S002", r->span, "a range needs integers, found " + type_name(t));
                ok = false;
                continue;
            }
            APInt from = to128(*a, lo->type);
            if (!hi) {
                open[k] = from;
                continue;
            }
            APInt to = to128(*z, hi->type) + (r->inclusive ? 1 : 0);
            for (APInt v = from; v.slt(to); ++v) seqs[k].push_back(P.make<hir::IntConst>(t, r->span, it->is_signed ? v.sextOrTrunc(it->bits) : v.zextOrTrunc(it->bits)));
        } else {
            hir::Expr *e = check(op, nullptr);
            if (auto *at = dyn_cast<ArrayType>(e->type)) elem_types[k] = at->elem;
            else if (auto *sl = dyn_cast<SliceType>(e->type)) elem_types[k] = sl->elem;
            if (e->type->kind == TK::error || !elements_of(e, op->span, outer, seqs[k])) {
                ok = false;
                continue;
            }
        }
        if (!n) n = seqs[k].size();
        else if (*n != seqs[k].size()) {
            D.error("S010", op->span, "the sequences of this 'inline for' have different lengths (" + std::to_string(*n) + " and " + std::to_string(seqs[k].size()) + ")");
            ok = false;
        }
    }
    if (ok && !n) {
        D.error("S002", f->span, "an unbounded range (lo..) needs a sequence beside it for the length");
        ok = false;
    }
    if (!ok) return outer;
    for (size_t k = 0; k < open.size(); k++)
        if (open[k])
            for (size_t i = 0; i < *n; i++) seqs[k].push_back(P.make<hir::IntConst>(T.usize(), f->operands[k]->span, (*open[k] + i).trunc(64)));
    if (*n == 0) { // 一遍都不转（空的 #fields、占位的类型）：体不查，LSP 照样试查一遍要里面的名字
        std::vector<std::pair<const Capture *, Type *>> caps0;
        for (size_t k = 0; k < f->captures.size(); k++) caps0.push_back({&f->captures[k], k < elem_types.size() ? elem_types[k] : T.error()});
        shadow_check(f->body, caps0);
    }
    auto *all = P.make<hir::WhileStmt>(f->span); // break 的去处
    all->once = true;
    auto *group = P.make<hir::Block>(f->span);
    bool used_break = false;
    std::vector<std::vector<hir::Local *>> caps(f->captures.size());
    size_t first_diag = D.count();
    for (size_t i = 0; i < *n; i++) {
        auto *iter = P.make<hir::WhileStmt>(f->body->span); // continue 的去处
        iter->once = true;
        auto *body = P.make<hir::Block>(f->body->span);
        scopes_.emplace_back();
        for (size_t k = 0; k < f->captures.size() && k < seqs.size(); k++)
            if (hir::Local *l = bind_inline_capture(f->captures[k], seqs[k][i], body)) caps[k].push_back(l);
        loops_.push_back({f->label, all, false});
        loops_.back().iter = iter;
        hir::Stmt *inner = branch(f->body);
        LoopEntry e = loops_.back();
        loops_.pop_back();
        scopes_.pop_back();
        if (inner) body->stmts.push_back(inner);
        used_break = used_break || e.used_break;
        if (e.used_cont) {
            iter->body = body;
            group->stmts.push_back(iter);
        } else {
            group->stmts.push_back(body);
        }
    }
    D.dedupe(first_diag); // 同一个错每遍都报的只留一条
    for (auto &ls : caps) { // 捕获在哪一遍用到就算用到了（S103；编译期的 if 可能只在有的一遍里用）
        bool used = llvm::any_of(ls, [](const hir::Local *l) { return l->used; });
        for (hir::Local *l : ls) l->used = used;
    }
    if (used_break) {
        all->body = group;
        outer->stmts.push_back(all);
    } else {
        outer->stmts.push_back(group);
    }
    return outer;
}

// inline for 的一个序列拆成元素：常量的数组 / 元组 / 字符串取出各个常量；变量的数组 / 元组（长度知道）存进隐藏变量、按下标取
bool Checker::elements_of(hir::Expr *e, Span at, hir::Block *pre, std::vector<hir::Expr *> &out) {
    Type *t = e->type;
    if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
        e = P.make<hir::Deref>(p->elem, e->span, e);
        t = p->elem;
    }
    e = ct_known(e);
    if (auto *s = dyn_cast<hir::StrConst>(e)) {
        for (char c : s->value) out.push_back(P.make<hir::IntConst>(T.u8_t(), at, APInt(8, (u8)c)));
        return true;
    }
    if (auto *a = dyn_cast<hir::ArrayInit>(e); a && is_constant(a)) {
        out = a->elems;
        return true;
    }
    if (auto *cs = dyn_cast<hir::ConstSlice>(e)) { // 编译期算出来的切片（plan.params）
        out = cast<hir::ArrayInit>(cs->array)->elems;
        return true;
    }
    if (auto *si = dyn_cast<hir::StructInit>(e); si && cast<StructType>(si->type)->is_tuple() && is_constant(si)) {
        out = si->fields;
        return true;
    }
    if (auto *arr = dyn_cast<ArrayType>(t)) {
        hir::Expr *base = hoist(e, pre, "__seq");
        for (u64 i = 0; i < arr->len; i++) out.push_back(P.make<hir::IndexRef>(arr->elem, at, base, P.make<hir::IntConst>(T.usize(), at, APInt(64, i)), false));
        return true;
    }
    if (auto *st = dyn_cast<StructType>(t); st && st->is_tuple()) {
        hir::Expr *base = hoist(e, pre, "__seq");
        for (size_t i = 0; i < st->fields.size(); i++) out.push_back(P.make<hir::FieldRef>(st->fields[i].type, at, base, (unsigned)i));
        return true;
    }
    D.error("S019", at, "'inline for' needs a sequence known at compile time (an array, a tuple, a string constant, #fields(T) or lo..hi), found " + type_name(t));
    return false;
}

// 一遍的捕获：常量登记成编译期的值（用到的地方直接是它，不生成变量），别的照普通的捕获；返回登记的变量（S103 要合并看）
hir::Local *Checker::bind_inline_capture(const Capture &c, hir::Expr *v, hir::Block *into) {
    if (c.by_ref) {
        if (!is_place(v)) {
            D.error("S016", c.span, "this element has no address (it's a compile-time constant)");
            declare_failed(c);
            return nullptr;
        }
        v = addr_of(v, c.span);
    }
    if (c.destructure || c.name == "_" || !(is_constant(v) && !c.by_ref)) {
        bind_capture(c, v, into);
        return c.destructure || c.name == "_" ? nullptr : find_local(c.name);
    }
    hir::Local *l = declare_local(c.name, c.span, v->type, false);
    ct_values_[l] = v;
    return l;
}

// Partial / geo.Partial：类型函数（返回 type 的函数）；不是返回空，不报错
Symbol *Checker::type_fn_symbol(const Node *n) {
    Symbol *s = nullptr;
    if (auto *id = dyn_cast<Ident>(n)) {
        if (find_local(id->name) || bound(id->name)) return nullptr;
        s = lookup_symbol(id->name, id->span);
    } else if (auto *f = dyn_cast<Field>(n)) {
        if (Symbol *m = module_named(f->base)) s = module_member(*m, f->base, f->name, f->name_span, true);
    }
    return s && s->kind == Symbol::Kind::fn && s->generic && is_type_kw(cast<FnDecl>(s->decl)->ret) ? s : nullptr;
}

// 类型函数的实例在检查时跑一遍（comptime.cpp），得到类型；同一个实例只跑一次（记在实例所在的模块里，各模块拿到同一个类型）；
// 类型函数自己不生成
hir::Expr *Checker::type_fn_result(hir::Function *inst, Span at) {
    auto &home = *W.mods[inst->module];
    if (auto it = home.type_fn_results_.find(inst); it != home.type_fn_results_.end()) return type_value(it->second, at);
    if (!inst->type->params.empty()) {
        D.error("S005", at, "a type function runs at compile time, so its parameters must be too: write 'T: type' or 'comptime n: usize' ('" + inst->display + "')");
        return error_expr(at);
    }
    if (!home.making_types_.insert(inst).second) {
        D.error("S028", at, "'" + inst->display + "' needs its own result while making it (a type function can't use itself)");
        return error_expr(at);
    }
    inst->comptime_only = true;
    hir::Expr *r = comptime_eval(P, T, D, hooks(), P.make<hir::Call>(T.meta_t(), at, inst, std::vector<hir::Expr *>{}), at);
    home.making_types_.erase(inst);
    auto *tv = dyn_cast_or_null<hir::TypeValue>(r);
    Type *t = tv ? tv->of : T.error();
    home.type_fn_results_[inst] = t;
    return type_value(t, at);
}

// #Struct / #Union / #Enum(列表)：只在类型函数里；列表是 #StructField / #EnumField 的切片（或者指向数组的指针），
// 解释器跑到时造（名字是类型函数的实例名）
hir::Expr *Checker::make_type(const BuiltinCall *b, hir::MakeKind k) {
    if (!in_type_fn()) {
        D.error("S019", b->span, "#" + b->name + " only works in type functions (functions that return 'type'): the type is named after the function's instance");
        return error_expr(b->span);
    }
    hir::Expr *list = check(b->args[0], nullptr);
    if (list->type->kind == TK::error) return error_expr(b->span);
    Type *want = k == hir::MakeKind::enum_ ? (Type *)T.enum_field_t() : struct_field_type();
    Type *elem = nullptr;
    if (auto *sl = dyn_cast<SliceType>(list->type)) elem = sl->elem;
    else if (auto *p = dyn_cast<PointerType>(list->type); p && !p->many && isa<ArrayType>(p->elem)) elem = cast<ArrayType>(p->elem)->elem;
    if (elem != want) {
        D.error("S002", b->args[0]->span, "#" + b->name + " takes a slice of " + type_name(want) + " (or a pointer to an array of them), found " + type_name(list->type));
        return error_expr(b->span);
    }
    return P.make<hir::MakeType>(T.meta_t(), b->span, k, list, cur_fn_->symbol, cur_fn_->display);
}

// ------------------------------------------------------------ comptime var、comptime { … }

// 类型函数以外的 comptime var / comptime const：只在编译期有，值记在 ct_values_（读到的地方直接是常量），不生成；
// 改它的地方在检查时就算（comptime_assign）。类型、#fields 的项这些只在编译期有的值也能放
hir::Stmt *Checker::comptime_local(const VarDecl *v) {
    Type *t = v->type ? resolve_type(v->type) : nullptr;
    hir::Expr *init = nullptr;
    if (!v->value) {
        D.error("S019", v->name_span, "a comptime var needs an initial value (write '= undefined' to fill it in later)");
    } else if (isa<UndefinedLit>(v->value)) {
        if (!t) D.error("S006", v->value->span, "'undefined' needs a type: write 'comptime var x: T = undefined;'");
        else init = P.make<hir::Undef>(t, v->value->span);
    } else {
        init = expr(v->value, t);
        if (!t) {
            t = init->type;
            if (t->is_untyped()) {
                D.error("S006", v->value->span, "this literal has no type to land on; write it: 'comptime var " + v->name.str() + ": usize = …'");
                t = T.error();
            }
        }
    }
    if (!t) t = T.error();
    hir::Local *l = declare_local(v->name, v->name_span, t, !v->is_const);
    hir::Expr *c = nullptr;
    if (init && t->kind != TK::error && init->type->kind != TK::error)
        c = is_constant(init) ? init : comptime_eval(P, T, D, hooks(), init, v->value->span);
    ct_values_[l] = c ? c : error_expr(v->span); // 算不了：读到的地方不再连带报错
    if (l->is_mut) ct_vars_[l] = runtime_depth_;
    return P.make<hir::Block>(v->span);
}

// 改 comptime var（x = …、x += …、x.f = …、x[i] = …）：照常查这句（x 当普通的局部变量），和 x 现在的值一起交给 comptime.cpp 跑，
// 结果记回去。运行时的循环 / 分支 / lambda 里改是错：跑几次、走不走运行时才知道（inline for、编译期就知道的 if 不算）
hir::Stmt *Checker::comptime_assign(const Assign *a, hir::Local *l) {
    if (runtime_depth_ > ct_vars_.lookup(l)) {
        D.error("S028", a->span, "'" + l->name + "' is a comptime var: it changes only where the code runs at compile time, not inside a runtime loop, branch or lambda "
                                 "(use 'inline for', an 'if' known at compile time, or a 'comptime { … }' block)");
        return P.make<hir::Block>(a->span);
    }
    hir::Expr *old = ct_values_.lookup(l);
    ct_values_.erase(l);
    size_t errs = D.errors();
    hir::Stmt *s = assign(a);
    hir::Expr *now = nullptr;
    if (D.errors() == errs && old->type->kind != TK::error) {
        auto *pre = P.make<hir::Block>(a->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(a->span, l, old));
        pre->stmts.push_back(s);
        now = comptime_eval(P, T, D, hooks(), P.make<hir::StmtExpr>(l->type, a->span, pre, P.make<hir::LocalRef>(a->span, l)), a->span);
    }
    ct_values_[l] = now ? now : old;
    return P.make<hir::Block>(a->span);
}

// comptime { … }（函数里）：块里的代码全在编译期跑（循环、分支在这里也是编译期跑），不生成代码。看得见的 comptime var
// 在块里是普通的变量：求值时先按现在的值声明，跑完把新值记回去；读运行时的局部变量是错（S028）；return / 外面的 break 不能跳出
hir::Stmt *Checker::comptime_block(const Block *b, Span at) {
    std::vector<std::pair<hir::Local *, hir::Expr *>> vars;
    for (auto &[l, depth] : ct_vars_)
        if (hir::Expr *v = ct_values_.lookup(l); v && find_local(l->name) == l) vars.push_back({l, v});
    for (auto &[l, v] : vars) ct_values_.erase(l);
    auto outer_loops = std::move(loops_);
    loops_.clear();
    ++ct_block_depth_;
    size_t errs = D.errors();
    hir::Block *body = block(b);
    --ct_block_depth_;
    loops_ = std::move(outer_loops);
    hir::Expr *r = nullptr;
    if (D.errors() == errs && llvm::none_of(vars, [](auto &x) { return x.second->type->kind == TK::error; })) {
        auto *pre = P.make<hir::Block>(at);
        std::vector<Type *> ts;
        std::vector<hir::Expr *> outs;
        for (auto &[l, v] : vars) {
            pre->stmts.push_back(P.make<hir::VarStmt>(at, l, v));
            ts.push_back(l->type);
            outs.push_back(P.make<hir::LocalRef>(at, l));
        }
        pre->stmts.push_back(body);
        hir::Expr *e = nullptr;
        if (vars.empty()) e = P.make<hir::StmtExpr>(T.void_t(), at, pre, P.make<hir::Undef>(T.void_t(), at));
        else e = P.make<hir::StmtExpr>(T.tuple(ts), at, pre, P.make<hir::StructInit>(T.tuple(ts), at, std::move(outs)));
        r = comptime_eval(P, T, D, hooks(), e, at);
    }
    auto *si = dyn_cast_or_null<hir::StructInit>(r);
    for (size_t i = 0; i < vars.size(); i++) ct_values_[vars[i].first] = si && i < si->fields.size() ? si->fields[i] : vars[i].second;
    return P.make<hir::Block>(at);
}

// 顶层的 comptime { … }：一个编译期跑一次的函数（不生成；断言布局、查编译期算的表对不对用），模块的函数体都查完以后跑
void Checker::new_comptime_block(const Comptime *c) {
    auto *fn = P.make<hir::Function>();
    fn->span = c->span;
    fn->module = unit_;
    fn->comptime_only = true;
    fn->display = "comptime block";
    fn->symbol = prefix_ + ".comptime." + std::to_string(ct_blocks_.size() + 1);
    fn->type = T.function(std::vector<Type *>{}, T.void_t());
    P.functions.push_back(fn);
    ct_blocks_.push_back({fn, c});
}

void Checker::run_comptime_block(hir::Function *fn, const Comptime *c) {
    body_errors_ = D.errors();
    cur_fn_ = fn;
    cur_struct_ = nullptr;
    scopes_.clear();
    scopes_.emplace_back();
    auto *b = cast<Block>(c->value);
    auto *body = P.make<hir::Block>(b->span);
    ++ct_block_depth_;
    push_stmts(body, b->stmts);
    --ct_block_depth_;
    fn->body = body;
    finish_body(fn, b->span, fn->display);
    if (D.errors() != body_errors_) return;
    comptime_eval(P, T, D, hooks(), P.make<hir::StmtExpr>(T.void_t(), c->span, body, P.make<hir::Undef>(T.void_t(), c->span)), c->span);
}

// compiler-rt / libgcc 启动时填的 __cpu_model 认的特性名和 x86-64-v2 这些级别（X86TargetParser.def）
bool Checker::cpu_feature_known(StringRef name) {
    static const char *const features[] = {
#define X86_FEATURE_COMPAT(ENUM, STR, PRIORITY, ABI_VALUE) STR,
#define X86_MICROARCH_LEVEL(ENUM, STR, PRIORITY, ABI_VALUE) STR,
#include <llvm/TargetParser/X86TargetParser.def>
    };
    return llvm::is_contained(features, name);
}

unsigned Checker::vector_bits() const {
    return cur_fn_ && StringRef(cur_fn_->target_features).contains("+avx512f") ? 512 : 256;
}

} // namespace bs::sema

llvm::ArrayRef<bs::StringRef> bs::builtin_names() {
    // 按 syntax.md 第 11 节的表和检查器的分派（meta.cpp 的 builtin / ir_builtin、vectors.cpp、types.cpp、stmts.cpp 的 #tail）
    static const StringRef all[] = {
        // 类型和编译期
        "TypeOf", "type_name", "type_kind", "size_of", "align_of", "offset_of", "bits", "is_signed", "elem", "fields", "field",
        "has_field", "union_init", "has_method", "has_default", "return_type", "is_constant", "zero", "tag_name", "error_name", "src",
        "compile_error", "compile_error_at", "eval_quota", "error_code", "embed_file", "Struct", "Union", "Enum", "StructField", "EnumField", "hash",
        // 运算和转换
        "checked_add", "checked_sub", "checked_mul", "ctz", "clz", "pop_count", "min", "max", "abs", "bit_reverse", "byte_swap",
        "rotl", "rotr", "deposit_bits", "extract_bits", "clmul", "aes_round", "aes_last_round", "aes_inv_round", "aes_inv_last_round", "aes_inv_mix", "aes_keygen_assist", "bitmask", "trunc", "bit_cast", "int_from_ptr", "ptr_from_int", "const_cast", "sqrt", "floor", "ceil", "round", "fma",
        "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "exp", "exp2", "log", "log2", "log10", "pow", "cpu_supports", "lanes", "read_mxcsr", "write_mxcsr", "black_box",
        // 控制、测试、调试
        "expect", "expect_error", "likely", "unlikely", "assume", "assume_aligned", "trap", "breakpoint", "panic", "tail", "prefetch", "where",
        "return_address", "frame_address", "call", "write",
        // 原子
        "atomic_load", "atomic_store", "atomic_rmw", "atomic_cmpxchg", "atomic_cmpxchg_weak", "fence", "spin_hint",
        // 闭包和协程
        "fn_box", "fn_free", "coro_resume", "coro_destroy", "coro_done", "coro_promise",
        // 向量和矩阵
        "Vector", "Matrix", "splat", "load", "load_aligned", "store", "store_aligned", "shuffle", "select", "reduce_add",
        "reduce_mul", "reduce_min", "reduce_max", "reduce_and", "reduce_or", "reduce_xor", "masked_load", "masked_store", "gather",
        "scatter", "transpose", "identity",
    };
    return all;
}

namespace bs {

// 表里的每个内建检查器都认得：空着参数写一遍，可以报参数不对，不能报“不认识的内建”（#tail 只在 return 后面）
TEST("内建的名字表：表里的检查器都认得") {
    for (StringRef name : builtin_names()) {
        std::string text = name == "tail" ? "fn g() u32 { return 1; } fn f() u32 { return #tail g(); }" : "fn f() void { _ = #" + name.str() + "(); }";
        Sources s;
        const SourceFile &f = s.add("t.bsl", text);
        Diags d(s);
        AstArena a;
        Module m = parse(f, lex(f, d), a, d);
        TypeTable t;
        check(m, "t", t, d);
        for (const Diag &x : d.all())
            if (StringRef(x.message).contains("unknown builtin")) {
                std::fprintf(stderr, "  #%s: %s\n", name.str().c_str(), x.message.c_str());
                CHECK(false);
            }
    }
    Sources s;
    const SourceFile &f = s.add("t.bsl", "fn f() void { _ = #no_such_builtin(); }");
    Diags d(s);
    AstArena a;
    Module m = parse(f, lex(f, d), a, d);
    TypeTable t;
    check(m, "t", t, d);
    CHECK(d.all().size() == 1 && StringRef(d.all()[0].message).contains("unknown builtin"));
}


} // namespace bs
