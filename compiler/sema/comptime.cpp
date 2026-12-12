// 编译期求值（syntax.md 第 16 节）：检查时直接解释查好的 HIR（树形的，和生成 IR 用的是同一份）。
//   值：整数（APInt，按类型的位宽；枚举是成员的值、联合的标签是标签枚举的值）、浮点、bool、错误（按名字：编号检查完才定）、
//   复合值（结构体、数组、元组；可选、错误联合、联合都是两项：有没有 / 错误 / 标签，和载荷）、指针 / 切片（指着某个格子）。
//   格子都在 arena 上不挪；复合值只有一个主人：存进格子、放进别的复合值时整个拷一份，读出来可以共用。
//   出错（除以 0、越界、调 extern、读运行时的变量、步数超限……）报在 comptime 那里，note 指出在哪、经过哪些调用。
//   整数运算同运行时（第 2.2 节：溢出是错、+% 回绕、除以 0 是错），as 装不下是错。
#include "sema/comptime.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/ProgramStack.h>

#include <cmath>
#include <deque>
#include <set>

namespace bs {
namespace {

using llvm::APInt;
using llvm::cast;
using llvm::dyn_cast;
using llvm::isa;

constexpr u64 kStepLimit = 5'000'000;
constexpr unsigned kDepthLimit = 200;

enum class CK : u8 { undef, void_, int_, float_, bool_, err, agg, ptr, slice, type };

constexpr u64 no_room = ~0ull; // 不知道后面还有几个格子（单个值的地址这类）

struct CtVal {
    CtVal() {} // APInt 的默认构造是 explicit：要一个普通的，{} 才能用
    CK kind = CK::undef;
    APInt i;                          // int_
    double f = 0;                     // float_
    bool b = false;                   // bool_
    const std::string *err = nullptr; // err：错误的名字；为空是"没错"（错误联合的第 0 项）
    CtVal *items = nullptr;           // agg：items[len]；ptr：指着的格子；slice：第一个元素
    u64 len = 0;
    u64 room = no_room;               // slice / ptr：从 items 到底子（数组的格子）结尾还有几个；[*]T 的下标、切片查界用
    Type *ty = nullptr;               // type：这个值就是一个类型
};

enum class Flow : u8 { normal, brk, cont, ret };

class Interp {
public:
    Interp(hir::Program &P, TypeTable &T, Diags &D, const ComptimeHooks &h, Span at, bool quiet) : P(P), T(T), D(D), hooks_(h), at_(at), quiet_(quiet) {
        frames_.emplace_back(); // 最外面：comptime 表达式自己的隐藏变量放这里
    }

    hir::Expr *run(hir::Expr *e) {
        CtVal v = eval(e);
        if (failed_) return nullptr;
        if (flow_ != Flow::normal) {
            fail(e->span, "it leaves the expression with 'return', 'break' or 'continue'");
            return nullptr;
        }
        hir::Expr *r = to_hir(v, e->type, at_);
        return failed_ ? nullptr : r;
    }

private:
    struct Frame {
        const hir::Function *fn = nullptr;
        Span call;
        llvm::DenseMap<const hir::Local *, CtVal *> locals;
        std::vector<const hir::DeferStmt *> defers;
        CtVal ret;
        CtVal cur_err; // errdefer |e| 的 e
    };

    // ------------------------------------------------------------ 出错、步数

    void fail(Span where, const std::string &msg) {
        if (failed_) return;
        failed_ = true;
        if (quiet_) return;
        // 出事的地方在求值的这段里（comptime rt + 1 的 rt、comptime { … } 里的一句）：直接报在那里
        bool inside = where.file == at_.file && where.begin >= at_.begin && where.end <= at_.end && where.end > where.begin;
        D.error("S028", inside ? where : at_, "this can't be computed at compile time: " + msg);
        if (!inside && (where.file != at_.file || where.begin != at_.begin)) D.note(where, "here");
        for (auto it = frames_.rbegin(); it != frames_.rend(); ++it)
            if (it->fn) D.note(it->call, "in the call to '" + it->fn->display + "'");
    }
    bool tick(Span s) {
        if (++steps_ <= limit_) return true;
        fail(s, "it takes more than " + std::to_string(limit_) + " steps (an endless loop? if it really needs more, raise the limit with #eval_quota(n))");
        return false;
    }
    bool stop() const { return failed_ || flow_ != Flow::normal; }
    Flow take_flow() {
        Flow f = flow_;
        flow_ = Flow::normal;
        return f;
    }
    Frame &frame() { return frames_.back(); }

    // ------------------------------------------------------------ 值

    CtVal *cells(u64 n) {
        blocks_.emplace_back(n ? n : 1);
        return blocks_.back().data();
    }
    const std::string *name(StringRef s) { return &*names_.insert(s.str()).first; }

    static unsigned width(const Type *t) {
        if (IntType *it = int_repr(t)) return it->bits;
        if (auto *s = dyn_cast<StructType>(t); s && s->backing) return s->backing->bits;
        return hir::kConstBits; // 没落地的常量
    }
    static bool is_signed(const Type *t) {
        if (IntType *it = int_repr(t)) return it->is_signed;
        if (auto *s = dyn_cast<StructType>(t); s && s->backing) return false;
        return true; // 没落地的
    }
    static APInt fit(const APInt &v, const Type *t) {
        unsigned w = width(t);
        if (v.getBitWidth() == w) return v;
        return is_signed(t) ? v.sextOrTrunc(w) : v.zextOrTrunc(w);
    }
    CtVal mk_int(const Type *t, const APInt &v) {
        CtVal x;
        x.kind = CK::int_;
        x.i = fit(v, t);
        return x;
    }
    static CtVal mk_bool(bool b) {
        CtVal x;
        x.kind = CK::bool_;
        x.b = b;
        return x;
    }
    static CtVal mk_float(double f) {
        CtVal x;
        x.kind = CK::float_;
        x.f = f;
        return x;
    }
    static CtVal mk_void() {
        CtVal x;
        x.kind = CK::void_;
        return x;
    }
    static CtVal mk_type(Type *t) {
        CtVal x;
        x.kind = CK::type;
        x.ty = t;
        return x;
    }
    static std::string bytes_of(const CtVal &v) {
        std::string s;
        for (u64 i = 0; i < v.len; i++) s.push_back((char)v.items[i].i.getZExtValue());
        return s;
    }
    CtVal mk_err(const std::string *n) {
        CtVal x;
        x.kind = CK::err;
        x.err = n;
        return x;
    }
    CtVal agg(u64 n) {
        CtVal x;
        x.kind = CK::agg;
        x.items = cells(n);
        x.len = n;
        return x;
    }
    // 向量、矩阵在编译期就是一串分量（同数组）：逐个分量算；标量的一边当每个分量都是它
    template <class F> CtVal lanes(u64 n, F f) {
        CtVal x = agg(n);
        for (u64 i = 0; i < n; i++) {
            x.items[i] = f(i);
            if (stop()) return {};
        }
        return x;
    }
    static const CtVal &lane(const CtVal &v, u64 i) { return v.kind == CK::agg && i < v.len ? v.items[i] : v; }
    CtVal agg2(CtVal a, CtVal b) {
        CtVal x = agg(2);
        x.items[0] = std::move(a);
        x.items[1] = std::move(b);
        return x;
    }
    CtVal str(StringRef s) {
        CtVal x;
        x.kind = CK::slice;
        x.items = cells(s.size());
        x.len = x.room = s.size();
        for (size_t i = 0; i < s.size(); i++) {
            x.items[i].kind = CK::int_;
            x.items[i].i = APInt(8, (u8)s[i]);
        }
        return x;
    }
    // 复合值整个拷一份（存进格子、放进别的复合值时）
    CtVal copy(const CtVal &v) {
        if (v.kind != CK::agg) return v;
        CtVal x = agg(v.len);
        for (u64 i = 0; i < v.len; i++) x.items[i] = copy(v.items[i]);
        return x;
    }
    // 没初始化的值：复合值也要有样子（之后按字段、元素写）
    CtVal undef_of(const Type *t) {
        if (auto *s = dyn_cast<StructType>(t); s && !s->backing) {
            CtVal x = agg(s->fields.size());
            for (size_t i = 0; i < s->fields.size(); i++) x.items[i] = undef_of(s->fields[i].type);
            return x;
        }
        if (auto *a = dyn_cast<ArrayType>(t)) {
            CtVal x = agg(a->len);
            for (u64 i = 0; i < a->len; i++) x.items[i] = undef_of(a->elem);
            return x;
        }
        if ((isa<OptionalType>(t) && !cast<OptionalType>(t)->is_pointer()) || isa<ErrorUnionType>(t) || isa<UnionType>(t)) return agg2(CtVal{}, CtVal{});
        return CtVal{};
    }
    bool need(const CtVal &v, CK k, Span s) {
        if (v.kind == k) return true;
        if (v.kind == CK::undef) fail(s, "it uses a value that was never set ('undefined')");
        else fail(s, "unexpected value (a compiler bug)");
        return false;
    }

    // ------------------------------------------------------------ 位置

    CtVal *place(hir::Expr *e) {
        if (stop() || !tick(e->span)) return nullptr;
        switch (e->kind) {
        case hir::EK::local: {
            auto *l = cast<hir::LocalRef>(e)->local;
            if (auto it = frame().locals.find(l); it != frame().locals.end()) return it->second;
            if (frames_.size() == 1 || frame().fn == nullptr)
                if (hir::Expr *init = hooks_.const_local(l)) { // 外层函数里初值是常量的 const
                    CtVal *c = cells(1);
                    *c = copy(eval(init));
                    return stop() ? nullptr : c;
                }
            fail(e->span, "'" + l->name + "' is only known at run time");
            return nullptr;
        }
        case hir::EK::global: {
            hir::Global *g = cast<hir::GlobalRef>(e)->global;
            if (g->is_mut) {
                fail(e->span, "'" + g->name + "' is a 'var' (only known at run time)");
                return nullptr;
            }
            if (auto it = globals_.find(g); it != globals_.end()) return it->second;
            if (!g->init) {
                fail(e->span, "'" + g->name + "' isn't known at compile time");
                return nullptr;
            }
            CtVal *c = cells(1);
            *c = copy(eval(g->init));
            if (stop()) return nullptr;
            globals_[g] = c;
            return c;
        }
        case hir::EK::field: {
            auto *f = cast<hir::FieldRef>(e);
            CtVal *b = place(f->base);
            if (!b || !need(*b, CK::agg, e->span)) return nullptr;
            return &b->items[f->index];
        }
        case hir::EK::index: {
            auto *x = cast<hir::IndexRef>(e);
            CtVal *base = nullptr;
            u64 len = 0;
            bool bounded = true;
            if (isa<ArrayType>(x->base->type)) {
                CtVal *b = place(x->base);
                if (!b || !need(*b, CK::agg, e->span)) return nullptr;
                base = b->items, len = b->len;
            } else {
                CtVal v = eval(x->base);
                if (stop()) return nullptr;
                if (v.kind == CK::slice) base = v.items, len = v.len;
                else if (v.kind == CK::ptr) { // [*]T：知道底子后面还有几个时查界
                    base = v.items;
                    if (v.room == no_room) bounded = false;
                    else len = v.room;
                }
                else if (!need(v, CK::slice, e->span)) return nullptr;
            }
            CtVal i = eval(x->index);
            if (stop() || !need(i, CK::int_, e->span)) return nullptr;
            u64 k = i.i.getLimitedValue();
            if (bounded && k >= len) {
                fail(e->span, "index " + std::to_string(k) + " is out of bounds (length " + std::to_string(len) + ")");
                return nullptr;
            }
            if (!base) {
                fail(e->span, "it indexes a null pointer");
                return nullptr;
            }
            return &base[k];
        }
        case hir::EK::deref: {
            CtVal p = eval(cast<hir::Deref>(e)->ptr);
            if (stop() || !need(p, CK::ptr, e->span)) return nullptr;
            if (!p.items) fail(e->span, "it dereferences a null pointer");
            return p.items;
        }
        case hir::EK::payload: {
            auto *pr = cast<hir::PayloadRef>(e);
            CtVal *b = place(pr->base);
            if (!b || !need(*b, CK::agg, e->span)) return nullptr;
            auto *ut = cast<UnionType>(pr->base->type);
            if (pr->checked && b->items[0].kind == CK::int_ && b->items[0].i != fit(ut->tag->members[pr->variant].value, ut->tag)) {
                fail(e->span, "it reads the union variant '" + ut->variants[pr->variant].name + "', which isn't the active one");
                return nullptr;
            }
            return &b->items[1];
        }
        case hir::EK::opt_value: {
            auto *ov = cast<hir::OptValue>(e);
            if (cast<OptionalType>(ov->opt->type)->is_pointer()) break; // 可以为空的指针：值就是它
            CtVal *b = place(ov->opt);
            if (!b || !need(*b, CK::agg, e->span)) return nullptr;
            if (ov->checked && !(b->items[0].kind == CK::bool_ && b->items[0].b)) {
                fail(e->span, "it unwraps an empty optional ('.?')");
                return nullptr;
            }
            return &b->items[1];
        }
        case hir::EK::err_value: {
            CtVal *b = place(cast<hir::ErrValue>(e)->eu);
            if (!b || !need(*b, CK::agg, e->span)) return nullptr;
            return &b->items[1];
        }
        case hir::EK::stmt_expr: {
            auto *x = cast<hir::StmtExpr>(e);
            Flow f = exec(x->body);
            if (failed_) return nullptr;
            if (f != Flow::normal) {
                flow_ = f;
                return nullptr;
            }
            return place(x->value);
        }
        default: break;
        }
        // 不是位置的值（字段、下标取在临时值上）：算进一个临时的格子
        CtVal v = eval(e);
        if (stop()) return nullptr;
        CtVal *c = cells(1);
        *c = copy(v);
        return c;
    }

    // ------------------------------------------------------------ 表达式

    CtVal eval(hir::Expr *e) {
        if (stop() || !tick(e->span)) return {};
        switch (e->kind) {
        case hir::EK::int_const: return mk_int(e->type, cast<hir::IntConst>(e)->value);
        case hir::EK::float_const: return mk_float(cast<hir::FloatConst>(e)->value);
        case hir::EK::bool_const: return mk_bool(cast<hir::BoolConst>(e)->value);
        case hir::EK::str_const: return str(cast<hir::StrConst>(e)->value);
        case hir::EK::undef: return e->type->kind == TK::void_ || e->type->kind == TK::noreturn ? mk_void() : undef_of(e->type);
        case hir::EK::local: case hir::EK::global: case hir::EK::field: case hir::EK::index: case hir::EK::deref: case hir::EK::payload:
        case hir::EK::err_value: {
            CtVal *p = place(e);
            return p ? *p : CtVal{};
        }
        case hir::EK::opt_value: {
            auto *ov = cast<hir::OptValue>(e);
            if (cast<OptionalType>(ov->opt->type)->is_pointer()) {
                CtVal p = eval(ov->opt);
                if (!stop() && ov->checked && !p.items) fail(e->span, "it unwraps a null pointer ('.?')");
                return p;
            }
            CtVal *p = place(e);
            return p ? *p : CtVal{};
        }
        case hir::EK::slice: return slice(cast<hir::SliceOf>(e));
        case hir::EK::len: {
            auto *l = cast<hir::Len>(e);
            if (auto *a = dyn_cast<ArrayType>(l->base->type)) return mk_int(e->type, APInt(64, a->len));
            CtVal v = eval(l->base);
            if (stop() || !need(v, CK::slice, e->span)) return {};
            return mk_int(e->type, APInt(64, v.len));
        }
        case hir::EK::addr_of: {
            CtVal *p = place(cast<hir::AddrOf>(e)->place);
            if (!p) return {};
            CtVal x;
            x.kind = CK::ptr;
            x.items = p;
            return x;
        }
        case hir::EK::call: return call(cast<hir::Call>(e));
        case hir::EK::binary: {
            auto *b = cast<hir::Binary>(e);
            CtVal l = eval(b->lhs);
            CtVal r = eval(b->rhs);
            if (stop()) return {};
            if (auto *vt = dyn_cast<VectorType>(e->type)) return lanes(vt->len, [&](u64 i) { return binop(b->op, vt->elem, lane(l, i), lane(r, i), e->span); });
            return binop(b->op, e->type, l, r, e->span);
        }
        case hir::EK::unary: return unary(cast<hir::Unary>(e));
        case hir::EK::compare: return compare(cast<hir::Compare>(e));
        case hir::EK::logical: {
            auto *l = cast<hir::Logical>(e);
            CtVal a = eval(l->lhs);
            if (stop() || !need(a, CK::bool_, e->span)) return {};
            if (l->is_and ? !a.b : a.b) return a; // 短路
            CtVal b = eval(l->rhs);
            if (stop() || !need(b, CK::bool_, e->span)) return {};
            return b;
        }
        case hir::EK::cast: return cast_value(cast<hir::Cast>(e));
        case hir::EK::struct_init: {
            auto *s = cast<hir::StructInit>(e);
            if (auto *st = dyn_cast<StructType>(e->type); st && st->backing) break; // packed struct 的字面量检查时就展开了
            CtVal x = agg(s->fields.size());
            for (size_t i = 0; i < s->fields.size(); i++) {
                x.items[i] = copy(eval(s->fields[i]));
                if (stop()) return {};
            }
            return x;
        }
        case hir::EK::array_init: {
            auto *a = cast<hir::ArrayInit>(e);
            CtVal x = agg(a->elems.size());
            for (size_t i = 0; i < a->elems.size(); i++) {
                x.items[i] = copy(eval(a->elems[i]));
                if (stop()) return {};
            }
            return x;
        }
        case hir::EK::if_expr: {
            auto *i = cast<hir::IfExpr>(e);
            CtVal c = eval(i->cond);
            if (stop() || !need(c, CK::bool_, e->span)) return {};
            return eval(c.b ? i->then : i->otherwise);
        }
        case hir::EK::tag_of: {
            CtVal *b = place(cast<hir::TagOf>(e)->base);
            if (!b || !need(*b, CK::agg, e->span)) return {};
            return b->items[0];
        }
        case hir::EK::union_init: {
            auto *u = cast<hir::UnionInit>(e);
            auto *ut = cast<UnionType>(e->type);
            CtVal tag = mk_int(ut->tag, ut->tag->members[u->variant].value);
            CtVal payload = u->payload ? copy(eval(u->payload)) : mk_void();
            if (stop()) return {};
            return agg2(tag, payload);
        }
        case hir::EK::stmt_expr: {
            auto *x = cast<hir::StmtExpr>(e);
            Flow f = exec(x->body);
            if (failed_) return {};
            if (f != Flow::normal) {
                flow_ = f; // 表达式里的 return / break：交给外面的语句
                return {};
            }
            return eval(x->value);
        }
        case hir::EK::opt_wrap: {
            CtVal v = eval(cast<hir::OptWrap>(e)->value);
            if (stop()) return {};
            if (cast<OptionalType>(e->type)->is_pointer()) return v;
            return agg2(mk_bool(true), copy(v));
        }
        case hir::EK::opt_none: {
            if (cast<OptionalType>(e->type)->is_pointer()) {
                CtVal x;
                x.kind = CK::ptr;
                return x;
            }
            return agg2(mk_bool(false), CtVal{});
        }
        case hir::EK::opt_has: {
            auto *h = cast<hir::OptHas>(e);
            CtVal o = eval(h->opt);
            if (stop()) return {};
            if (cast<OptionalType>(h->opt->type)->is_pointer()) return mk_bool(o.items != nullptr);
            if (!need(o, CK::agg, e->span)) return {};
            return mk_bool(o.items[0].kind == CK::bool_ && o.items[0].b);
        }
        case hir::EK::error_const: return mk_err(name(cast<hir::ErrorConst>(e)->name));
        case hir::EK::err_wrap_ok: {
            auto *w = cast<hir::ErrWrapOk>(e);
            CtVal v = w->value ? copy(eval(w->value)) : mk_void();
            if (stop()) return {};
            return agg2(mk_err(nullptr), v);
        }
        case hir::EK::err_wrap_err: {
            CtVal c = eval(cast<hir::ErrWrapErr>(e)->code);
            if (stop() || !need(c, CK::err, e->span)) return {};
            return agg2(c, CtVal{});
        }
        case hir::EK::err_is_err: {
            CtVal v = eval(cast<hir::ErrIsErr>(e)->eu);
            if (stop() || !need(v, CK::agg, e->span)) return {};
            return mk_bool(v.items[0].err != nullptr);
        }
        case hir::EK::err_code: {
            CtVal v = eval(cast<hir::ErrCode>(e)->eu);
            if (stop() || !need(v, CK::agg, e->span)) return {};
            return v.items[0];
        }
        case hir::EK::current_error: return frame().cur_err;
        case hir::EK::size_of: {
            auto *s = cast<hir::SizeOf>(e);
            return mk_int(e->type, APInt(64, s->align ? type_align(s->of) : type_size(s->of)));
        }
        case hir::EK::error_name: {
            CtVal v = eval(cast<hir::ErrorName>(e)->code);
            if (stop() || !need(v, CK::err, e->span)) return {};
            return str(v.err ? *v.err : "");
        }
        case hir::EK::type_value: return mk_type(cast<hir::TypeValue>(e)->of);
        case hir::EK::intrinsic: return intrinsic(cast<hir::Intrinsic>(e));
        case hir::EK::await_: fail(e->span, "tasks only run at run time"); return {};
        case hir::EK::const_slice: { // 常量数组放进格子、切片指着它
            CtVal *arr = cells(1);
            *arr = copy(eval(cast<hir::ConstSlice>(e)->array));
            if (stop()) return {};
            CtVal x;
            x.kind = CK::slice;
            x.items = arr->items;
            x.len = x.room = arr->len;
            return x;
        }
        case hir::EK::make_type: return make_type(cast<hir::MakeType>(e));
        case hir::EK::enum_name: {
            auto *en = cast<hir::EnumName>(e);
            CtVal v = eval(en->value);
            if (stop() || !need(v, CK::int_, e->span)) return {};
            auto *et = cast<EnumType>(en->value->type);
            for (const EnumMember &m : et->members)
                if (fit(m.value, et) == fit(v.i, et)) return str(m.name);
            return str("?");
        }
        case hir::EK::expect: fail(e->span, "'#expect' only runs in tests"); return {};
        case hir::EK::make_iface: case hir::EK::iface_call: fail(e->span, "it calls through an interface value"); return {};
        case hir::EK::make_closure: case hir::EK::call_value: case hir::EK::fn_ref: fail(e->span, "it calls through an 'Fn' or a function pointer"); return {};
        case hir::EK::hash: fail(e->span, "'#hash' depends on the hash seed of the running program"); return {};
        }
        fail(e->span, "this kind of expression isn't supported at compile time yet");
        return {};
    }

    CtVal slice(hir::SliceOf *s) {
        CtVal *base = nullptr;
        u64 len = 0, room = 0; // len：能切到哪（hi 的上限）；room：底子从 base 起还有几个
        const Type *bt = s->base->type;
        if (isa<ArrayType>(bt)) {
            CtVal *b = place(s->base);
            if (!b || !need(*b, CK::agg, s->span)) return {};
            base = b->items, len = room = b->len;
        } else {
            CtVal v = eval(s->base);
            if (stop()) return {};
            auto *pt = dyn_cast<PointerType>(bt);
            if (v.kind == CK::slice) {
                base = v.items, len = v.len, room = v.room == no_room ? v.len : v.room;
            } else if (v.kind == CK::ptr && pt && pt->many) { // [*]T：切多少由 room 定（s.ptr[0..n] 在底子的范围里就行）
                if (v.room == no_room) {
                    fail(s->span, "slicing this [*]T at compile time: it isn't known how much memory is behind it");
                    return {};
                }
                base = v.items, len = room = v.room;
            } else if (v.kind == CK::ptr && v.items && v.items->kind == CK::agg) {
                base = v.items->items, len = room = v.items->len; // *[N]T
            } else if (!need(v, CK::slice, s->span)) {
                return {};
            }
        }
        CtVal lo = eval(s->lo);
        CtVal hi = s->hi ? eval(s->hi) : mk_int(T.usize(), APInt(64, len));
        if (stop() || !need(lo, CK::int_, s->span) || !need(hi, CK::int_, s->span)) return {};
        u64 a = lo.i.getLimitedValue(), b = hi.i.getLimitedValue();
        if (a > b || b > len) {
            fail(s->span, "the slice [" + std::to_string(a) + ".." + std::to_string(b) + "] is out of bounds (length " + std::to_string(len) + ")");
            return {};
        }
        CtVal x;
        x.kind = CK::slice;
        x.items = base ? base + a : nullptr;
        x.len = b - a;
        x.room = room - a;
        return x;
    }

    CtVal binop(hir::BinOp op, const Type *t, const CtVal &l, const CtVal &r, Span s) {
        if (l.kind == CK::undef || r.kind == CK::undef) {
            fail(s, "it uses a value that was never set ('undefined')");
            return {};
        }
        if (l.kind == CK::bool_ && r.kind == CK::bool_) { // bool 向量的 & | ^
            if (op == hir::BinOp::band) return mk_bool(l.b && r.b);
            if (op == hir::BinOp::bor) return mk_bool(l.b || r.b);
            if (op == hir::BinOp::bxor) return mk_bool(l.b != r.b);
        }
        if (l.kind == CK::float_) {
            double x = l.f, y = r.f, z = 0;
            switch (op) {
            case hir::BinOp::add: z = x + y; break;
            case hir::BinOp::sub: z = x - y; break;
            case hir::BinOp::mul: z = x * y; break;
            case hir::BinOp::div: z = x / y; break;
            default: fail(s, "unsupported float operation"); return {};
            }
            if (auto *ft = dyn_cast<FloatType>(t); ft && ft->bits == 32) z = (float)z;
            return mk_float(z);
        }
        if (!need(l, CK::int_, s) || !need(r, CK::int_, s)) return {};
        bool sg = is_signed(t);
        unsigned w = width(t);
        APInt x = fit(l.i, t);
        bool ov = false;
        APInt z;
        // 移位的位数是另一个类型：按它的数值算
        if (op == hir::BinOp::shl || op == hir::BinOp::shr || op == hir::BinOp::shl_sat) {
            u64 n = r.i.getLimitedValue();
            if (op == hir::BinOp::shl_sat) {
                if (n >= w) z = x.isZero() ? x : sg ? (x.isNegative() ? APInt::getSignedMinValue(w) : APInt::getSignedMaxValue(w)) : APInt::getMaxValue(w);
                else z = sg ? x.sshl_sat((unsigned)n) : x.ushl_sat((unsigned)n);
                return mk_int(t, z);
            }
            if (n >= w) {
                fail(s, "the shift amount " + std::to_string(n) + " is too large for " + type_name(t));
                return {};
            }
            z = op == hir::BinOp::shl ? x.shl((unsigned)n) : sg ? x.ashr((unsigned)n) : x.lshr((unsigned)n);
            return mk_int(t, z);
        }
        APInt y = fit(r.i, t);
        switch (op) {
        case hir::BinOp::add: z = sg ? x.sadd_ov(y, ov) : x.uadd_ov(y, ov); break;
        case hir::BinOp::sub: z = sg ? x.ssub_ov(y, ov) : x.usub_ov(y, ov); break;
        case hir::BinOp::mul: z = sg ? x.smul_ov(y, ov) : x.umul_ov(y, ov); break;
        case hir::BinOp::add_wrap: z = x + y; break;
        case hir::BinOp::sub_wrap: z = x - y; break;
        case hir::BinOp::mul_wrap: z = x * y; break;
        case hir::BinOp::add_sat: z = sg ? x.sadd_sat(y) : x.uadd_sat(y); break;
        case hir::BinOp::sub_sat: z = sg ? x.ssub_sat(y) : x.usub_sat(y); break;
        case hir::BinOp::mul_sat: z = sg ? x.smul_sat(y) : x.umul_sat(y); break;
        case hir::BinOp::div: case hir::BinOp::rem:
            if (y.isZero()) {
                fail(s, "division by zero");
                return {};
            }
            if (sg && x.isMinSignedValue() && y.isAllOnes()) z = op == hir::BinOp::div ? x : APInt(w, 0); // INT_MIN / -1 回绕（第 2.2 节）
            else if (op == hir::BinOp::div) z = sg ? x.sdiv(y) : x.udiv(y);
            else z = sg ? x.srem(y) : x.urem(y);
            break;
        case hir::BinOp::band: z = x & y; break;
        case hir::BinOp::bor: z = x | y; break;
        case hir::BinOp::bxor: z = x ^ y; break;
        default: break;
        }
        if (ov) {
            fail(s, "integer overflow in " + type_name(t));
            return {};
        }
        return mk_int(t, z);
    }

    CtVal unary(hir::Unary *u) {
        CtVal v = eval(u->operand);
        if (stop()) return {};
        if (auto *vt = dyn_cast<VectorType>(u->type)) return lanes(vt->len, [&](u64 i) { return unary_value(u->op, vt->elem, lane(v, i), u->span); });
        return unary_value(u->op, u->type, v, u->span);
    }
    CtVal unary_value(hir::UnOp op, const Type *t, const CtVal &v, Span s) {
        switch (op) {
        case hir::UnOp::not_:
            if (!need(v, CK::bool_, s)) return {};
            return mk_bool(!v.b);
        case hir::UnOp::bnot:
            if (v.kind == CK::bool_) return mk_bool(!v.b);
            if (!need(v, CK::int_, s)) return {};
            return mk_int(t, ~fit(v.i, t));
        case hir::UnOp::neg: case hir::UnOp::neg_wrap:
            if (v.kind == CK::float_) return mk_float(-v.f);
            if (!need(v, CK::int_, s)) return {};
            if (op == hir::UnOp::neg && is_signed(t) && fit(v.i, t).isMinSignedValue()) {
                fail(s, "integer overflow in " + type_name(t));
                return {};
            }
            return mk_int(t, -fit(v.i, t));
        }
        return {};
    }

    static bool bytes_equal(const CtVal &a, const CtVal &b) {
        if (a.len != b.len) return false;
        for (u64 i = 0; i < a.len; i++)
            if (a.items[i].i != b.items[i].i) return false;
        return true;
    }
    CtVal compare(hir::Compare *c) {
        CtVal l = eval(c->lhs);
        CtVal r = eval(c->rhs);
        if (stop()) return {};
        if (auto *vt = dyn_cast<VectorType>(c->lhs->type)) // 向量的比较：bool 向量
            return lanes(vt->len, [&](u64 i) { return compare_values(c->op, vt->elem, lane(l, i), lane(r, i), c->span); });
        return compare_values(c->op, c->lhs->type, l, r, c->span);
    }
    CtVal compare_values(hir::CmpOp op, const Type *t, CtVal l, CtVal r, Span s) {
        if (l.kind == CK::undef || r.kind == CK::undef) {
            fail(s, "it uses a value that was never set ('undefined')");
            return {};
        }
        bool eq = op == hir::CmpOp::eq, ne = op == hir::CmpOp::ne;
        if (l.kind == CK::type) return mk_bool((l.ty == r.ty) == eq); // f.type == i32
        if (l.kind == CK::bool_ && (eq || ne)) return mk_bool((l.b == r.b) == eq);
        if (l.kind == CK::err) return mk_bool((l.err == r.err) == eq);
        if (l.kind == CK::ptr) return mk_bool((l.items == r.items) == eq);
        if (l.kind == CK::slice) return mk_bool(bytes_equal(l, r) == eq); // 字符串比内容
        if (l.kind == CK::float_) {
            double x = l.f, y = r.f;
            switch (op) {
            case hir::CmpOp::eq: return mk_bool(x == y);
            case hir::CmpOp::ne: return mk_bool(x != y);
            case hir::CmpOp::lt: return mk_bool(x < y);
            case hir::CmpOp::le: return mk_bool(x <= y);
            case hir::CmpOp::gt: return mk_bool(x > y);
            case hir::CmpOp::ge: return mk_bool(x >= y);
            }
        }
        if (l.kind == CK::bool_) { // 按整数比（@derive(.order) 的 bool）
            l = mk_int(T.u8_t(), APInt(8, l.b)), r = mk_int(T.u8_t(), APInt(8, r.b));
            return compare_ints(op, l.i, r.i, false);
        }
        if (!need(l, CK::int_, s) || !need(r, CK::int_, s)) return {};
        return compare_ints(op, fit(l.i, t), fit(r.i, t), is_signed(t));
    }
    static CtVal compare_ints(hir::CmpOp op, const APInt &x, const APInt &y, bool sg) {
        switch (op) {
        case hir::CmpOp::eq: return mk_bool(x == y);
        case hir::CmpOp::ne: return mk_bool(x != y);
        case hir::CmpOp::lt: return mk_bool(sg ? x.slt(y) : x.ult(y));
        case hir::CmpOp::le: return mk_bool(sg ? x.sle(y) : x.ule(y));
        case hir::CmpOp::gt: return mk_bool(sg ? x.sgt(y) : x.ugt(y));
        case hir::CmpOp::ge: return mk_bool(sg ? x.sge(y) : x.uge(y));
        }
        return {};
    }

    CtVal cast_value(hir::Cast *c) {
        CtVal v = eval(c->value);
        if (stop()) return {};
        const Type *from = c->value->type, *to = c->type;
        if (c->cast == hir::CastKind::array_vector || (c->cast == hir::CastKind::reinterpret && isa<VectorType>(to))) return v; // 表示一样
        if (auto *vt = dyn_cast<VectorType>(to)) {
            const Type *fe = scalar_of(const_cast<Type *>(from));
            return lanes(vt->len, [&](u64 i) { return convert(c, lane(v, i), fe, vt->elem); });
        }
        return convert(c, v, from, to);
    }
    CtVal convert(hir::Cast *c, CtVal v, const Type *from, const Type *to) {
        switch (c->cast) {
        case hir::CastKind::int_resize: case hir::CastKind::int_to_enum: {
            if (!need(v, CK::int_, c->span)) return {};
            // 先得到准确的数值（比两边、没落地的常量都宽一位的有符号数），再看装不装得下
            const unsigned X = std::max({hir::kConstBits, width(from), width(to)}) + 1;
            APInt exact = is_signed(from) ? fit(v.i, from).sext(X) : fit(v.i, from).zext(X);
            unsigned w = width(to);
            bool sg = is_signed(to);
            APInt lo = sg ? APInt::getSignedMinValue(w).sext(X) : APInt(X, 0), hi = sg ? APInt::getSignedMaxValue(w).sext(X) : APInt::getMaxValue(w).zext(X);
            if (c->checked && (exact.slt(lo) || exact.sgt(hi))) {
                fail(c->span, "the value " + llvm::toString(exact, 10, true) + " doesn't fit in " + type_name(to));
                return {};
            }
            if (c->cast == hir::CastKind::int_to_enum && c->checked)
                if (auto *et = dyn_cast<EnumType>(to)) {
                    APInt t = exact.trunc(w);
                    if (llvm::none_of(et->members, [&](const EnumMember &m) { return m.value == t; })) {
                        fail(c->span, llvm::toString(exact, 10, true) + " isn't a value of a member of " + type_name(to));
                        return {};
                    }
                }
            return mk_int(to, exact.trunc(w));
        }
        case hir::CastKind::int_to_float: {
            if (!need(v, CK::int_, c->span)) return {};
            double d = is_signed(from) ? fit(v.i, from).signedRoundToDouble() : fit(v.i, from).roundToDouble();
            if (cast<FloatType>(to)->bits == 32) d = (float)d;
            return mk_float(d);
        }
        case hir::CastKind::float_to_int: {
            if (!need(v, CK::float_, c->span)) return {};
            unsigned w = width(to);
            bool sg = is_signed(to);
            double d = std::trunc(v.f);
            if (std::isnan(d)) return mk_int(to, APInt(w, 0)); // 饱和、NaN 变 0（同 llvm.fptosi.sat）
            APInt lo = sg ? APInt::getSignedMinValue(w) : APInt(w, 0), hi = sg ? APInt::getSignedMaxValue(w) : APInt::getMaxValue(w);
            double dlo = sg ? lo.signedRoundToDouble() : lo.roundToDouble(), dhi = sg ? hi.signedRoundToDouble() : hi.roundToDouble();
            if (d <= dlo) return mk_int(to, lo);
            if (d >= dhi) return mk_int(to, hi);
            return mk_int(to, APInt(w, (u64)(sg ? (u64)(int64_t)d : (u64)d), sg));
        }
        case hir::CastKind::float_resize: {
            if (!need(v, CK::float_, c->span)) return {};
            return mk_float(cast<FloatType>(to)->bits == 32 ? (double)(float)v.f : v.f);
        }
        case hir::CastKind::bool_to_int:
            if (!need(v, CK::bool_, c->span)) return {};
            return mk_int(to, APInt(width(to), v.b));
        case hir::CastKind::array_vector: return v; // 数组 ↔ 向量：表示一样（cast_value 里已经原样给了）
        case hir::CastKind::array_ptr_to_slice: {
            if (!need(v, CK::ptr, c->span)) return {};
            CtVal x;
            x.kind = CK::slice;
            if (v.items) x.items = v.items->items, x.len = x.room = v.items->len;
            return x;
        }
        case hir::CastKind::reinterpret:
            if (v.kind == CK::int_) return mk_int(to, v.i);
            return v;
        case hir::CastKind::slice_to_const: case hir::CastKind::ptr_cast: case hir::CastKind::error_set: return v;
        case hir::CastKind::closure_ctx: fail(c->span, "an 'Fn' only exists at run time"); return {};
        case hir::CastKind::slice_ptr: // s.ptr：指着第一个元素的格子，记着底子后面还有几个（再切片、下标时查界）
            if (!need(v, CK::slice, c->span)) return {};
            if (v.room == no_room) v.room = v.len;
            v.kind = CK::ptr;
            return v;
        }
        return v;
    }

    // ------------------------------------------------------------ 内建（hir::Intrinsic）：算得了的照生成时的意思算，碰外部的（指针、地址、trap）报 S028

    CtVal intrinsic(hir::Intrinsic *x) {
        std::vector<CtVal> v;
        for (hir::Expr *a : x->args) {
            v.push_back(eval(a));
            if (stop()) return {};
        }
        const Type *t0 = x->args.empty() ? nullptr : x->args[0]->type;
        if (auto r = vector_intrinsic(x, v)) return *r;
        if (auto *vt = dyn_cast<VectorType>(x->type)) { // 逐个分量的（#min、#sqrt、#fma……）：每个分量当标量算一遍
            const Type *e0 = t0 ? scalar_of(const_cast<Type *>(t0)) : nullptr;
            return lanes(vt->len, [&](u64 i) {
                std::vector<CtVal> one;
                for (const CtVal &a : v) one.push_back(lane(a, i));
                return scalar_intrinsic(x, one, e0, vt->elem);
            });
        }
        return scalar_intrinsic(x, v, t0, x->type);
    }

    // 向量、矩阵专有的内建：#splat、#shuffle、#select、#reduce_*、#transpose、矩阵乘；读写内存的（#load……）只在运行时
    std::optional<CtVal> vector_intrinsic(hir::Intrinsic *x, std::vector<CtVal> &v) {
        auto *rt = dyn_cast<VectorType>(x->type);
        switch (x->op) {
        case hir::Intr::splat: return lanes(rt->len, [&](u64) { return copy(v[0]); });
        case hir::Intr::bitmask: { // bool 向量 → 每个分量一位
            APInt bits(std::max(1u, (unsigned)v[0].len), 0);
            for (u64 i = 0; i < v[0].len; i++)
                if (v[0].items[i].kind == CK::bool_ && v[0].items[i].b) bits.setBit((unsigned)i);
            return mk_int(x->type, bits);
        }
        case hir::Intr::select:
            return lanes(rt->len, [&](u64 i) {
                const CtVal &m = lane(v[0], i);
                if (!need(m, CK::bool_, x->span)) return CtVal{};
                return copy(m.b ? lane(v[1], i) : lane(v[2], i));
            });
        case hir::Intr::shuffle: { // {a, [b], 下标}：下标在 a、b 接起来的里面数
            const CtVal &idx = v.back();
            u64 na = v[0].len;
            return lanes(rt->len, [&](u64 i) {
                u64 k = idx.items[i].i.getZExtValue();
                return copy(k < na ? v[0].items[k] : v[1].items[k - na]);
            });
        }
        case hir::Intr::transpose: { // 列主序：R×C 的 (r, c) 在 r + c·R，转置后在 c + r·C
            auto *mt = cast<VectorType>(x->args[0]->type);
            u32 rows = mt->rows, cols = mt->cols();
            return lanes(rt->len, [&](u64 i) { return copy(v[0].items[(i / cols) + (i % cols) * rows]); });
        }
        case hir::Intr::mat_mul: { // 结果的 (r, c) = Σ a(r, k) · b(k, c)；向量在右边当一列、在左边当一行；整数回绕
            auto *va = cast<VectorType>(x->args[0]->type);
            u32 ar = va->is_matrix() ? va->rows : 1, ak = va->is_matrix() ? va->cols() : va->len;
            const Type *et = va->elem;
            bool fl = et->is_float();
            hir::BinOp mul = fl ? hir::BinOp::mul : hir::BinOp::mul_wrap, add = fl ? hir::BinOp::add : hir::BinOp::add_wrap;
            auto at = [&](const CtVal &m, u32 r, u32 c, u32 rows) -> const CtVal & { return m.items[r + c * rows]; };
            return lanes(rt->len, [&](u64 i) {
                u32 r = va->is_matrix() ? (u32)(i % ar) : 0, c = va->is_matrix() ? (u32)(i / ar) : (u32)i;
                CtVal sum = binop(mul, et, at(v[0], r, 0, ar), at(v[1], 0, c, ak), x->span);
                for (u32 k = 1; k < ak && !stop(); k++) sum = binop(add, et, sum, binop(mul, et, at(v[0], r, k, ar), at(v[1], k, c, ak), x->span), x->span);
                return sum;
            });
        }
        case hir::Intr::reduce_add: case hir::Intr::reduce_mul: case hir::Intr::reduce_min: case hir::Intr::reduce_max:
        case hir::Intr::reduce_and: case hir::Intr::reduce_or: case hir::Intr::reduce_xor: {
            const Type *et = cast<VectorType>(x->args[0]->type)->elem;
            bool fl = et->is_float();
            CtVal acc = copy(v[0].items[0]);
            for (u64 i = 1; i < v[0].len && !stop(); i++) {
                const CtVal &y = v[0].items[i];
                switch (x->op) {
                case hir::Intr::reduce_add: acc = binop(fl ? hir::BinOp::add : hir::BinOp::add_wrap, et, acc, y, x->span); break;
                case hir::Intr::reduce_mul: acc = binop(fl ? hir::BinOp::mul : hir::BinOp::mul_wrap, et, acc, y, x->span); break;
                case hir::Intr::reduce_and: acc = binop(hir::BinOp::band, et, acc, y, x->span); break;
                case hir::Intr::reduce_or: acc = binop(hir::BinOp::bor, et, acc, y, x->span); break;
                case hir::Intr::reduce_xor: acc = binop(hir::BinOp::bxor, et, acc, y, x->span); break;
                default: { // min / max：同 #min / #max（浮点的 NaN 让给另一个）
                    std::vector<CtVal> two{acc, y};
                    hir::Intrinsic mm(x->type, x->span, x->op == hir::Intr::reduce_min ? hir::Intr::min : hir::Intr::max, {});
                    acc = scalar_intrinsic(&mm, two, et, et);
                }
                }
            }
            return acc;
        }
        case hir::Intr::vec_load: case hir::Intr::vec_store: case hir::Intr::masked_load: case hir::Intr::masked_store:
        case hir::Intr::gather: case hir::Intr::scatter:
            fail(x->span, "reading and writing memory as vectors only happens at run time");
            return CtVal{};
        default: return std::nullopt;
        }
    }

    // 标量的内建：t0 是第一个实参的类型，rt 是结果的类型（向量逐个分量算时是分量的类型）
    CtVal scalar_intrinsic(hir::Intrinsic *x, std::vector<CtVal> &v, const Type *t0, const Type *rt) {
        auto ints = [&] {
            for (const CtVal &c : v)
                if (!need(c, CK::int_, x->span)) return false;
            return true;
        };
        switch (x->op) {
        case hir::Intr::bounds: // 矩阵 m[r, c] 的行、列
            if (!ints()) return {};
            if (v[0].i.zextOrTrunc(64).uge(v[1].i.zextOrTrunc(64))) {
                fail(x->span, "index out of bounds");
                return {};
            }
            return v[0];
        case hir::Intr::checked_add: case hir::Intr::checked_sub: case hir::Intr::checked_mul: {
            if (!ints()) return {};
            APInt a = fit(v[0].i, t0), b = fit(v[1].i, t0), r;
            bool sg = is_signed(t0), ov = false;
            if (x->op == hir::Intr::checked_add) r = sg ? a.sadd_ov(b, ov) : a.uadd_ov(b, ov);
            else if (x->op == hir::Intr::checked_sub) r = sg ? a.ssub_ov(b, ov) : a.usub_ov(b, ov);
            else r = sg ? a.smul_ov(b, ov) : a.umul_ov(b, ov);
            return ov ? agg2(mk_bool(false), CtVal{}) : agg2(mk_bool(true), mk_int(t0, r));
        }
        case hir::Intr::ctz: case hir::Intr::clz: case hir::Intr::pop_count: {
            if (!ints()) return {};
            APInt a = fit(v[0].i, t0);
            unsigned n = x->op == hir::Intr::ctz ? a.countr_zero() : x->op == hir::Intr::clz ? a.countl_zero() : a.popcount();
            return mk_int(rt, APInt(32, n));
        }
        case hir::Intr::min: case hir::Intr::max: {
            bool mn = x->op == hir::Intr::min;
            if (v[0].kind == CK::float_ && v[1].kind == CK::float_) {
                double a = v[0].f, b = v[1].f;
                if (std::isnan(a)) return mk_float(b);
                if (std::isnan(b)) return mk_float(a);
                return mk_float(mn ? std::min(a, b) : std::max(a, b));
            }
            if (!ints()) return {};
            APInt a = fit(v[0].i, t0), b = fit(v[1].i, t0);
            bool lt = is_signed(t0) ? a.slt(b) : a.ult(b);
            return mk_int(t0, lt == mn ? a : b);
        }
        case hir::Intr::abs:
            if (v[0].kind == CK::float_) return mk_float(std::fabs(v[0].f));
            if (!ints()) return {};
            return mk_int(t0, is_signed(t0) ? fit(v[0].i, t0).abs() : fit(v[0].i, t0));
        case hir::Intr::sqrt: case hir::Intr::floor: case hir::Intr::ceil: case hir::Intr::trunc: case hir::Intr::round: case hir::Intr::fma: {
            if (v[0].kind != CK::float_) return {};
            bool f32 = t0->kind == TK::float_ && cast<FloatType>(t0)->bits == 32; // f32 按 f32 算（fma 在 f64 里算再舍入会差一点）
            double a = v[0].f;
            switch (x->op) {
            case hir::Intr::sqrt: return mk_float(f32 ? (double)std::sqrt((float)a) : std::sqrt(a));
            case hir::Intr::floor: return mk_float(std::floor(a));
            case hir::Intr::ceil: return mk_float(std::ceil(a));
            case hir::Intr::trunc: return mk_float(std::trunc(a));
            case hir::Intr::round: return mk_float(std::round(a));
            default:
                if (v[1].kind != CK::float_ || v[2].kind != CK::float_) return {};
                return mk_float(f32 ? (double)std::fma((float)a, (float)v[1].f, (float)v[2].f) : std::fma(a, v[1].f, v[2].f));
            }
        }
        case hir::Intr::sin: case hir::Intr::cos: case hir::Intr::tan: case hir::Intr::asin: case hir::Intr::acos: case hir::Intr::atan:
        case hir::Intr::exp: case hir::Intr::exp2: case hir::Intr::log: case hir::Intr::log2: case hir::Intr::log10:
        case hir::Intr::atan2: case hir::Intr::pow: {
            // 编译期按 C++ 的 <cmath> 算；f32 的按 f32 的版本（和运行时 libm 的 sinf 一样只差舍入）
            if (v[0].kind != CK::float_) return {};
            bool f32 = t0->kind == TK::float_ && cast<FloatType>(t0)->bits == 32;
            double a = v[0].f, b = v.size() > 1 && v[1].kind == CK::float_ ? v[1].f : 0;
            float af = (float)a, bf = (float)b;
            switch (x->op) {
            case hir::Intr::sin: return mk_float(f32 ? (double)std::sin(af) : std::sin(a));
            case hir::Intr::cos: return mk_float(f32 ? (double)std::cos(af) : std::cos(a));
            case hir::Intr::tan: return mk_float(f32 ? (double)std::tan(af) : std::tan(a));
            case hir::Intr::asin: return mk_float(f32 ? (double)std::asin(af) : std::asin(a));
            case hir::Intr::acos: return mk_float(f32 ? (double)std::acos(af) : std::acos(a));
            case hir::Intr::atan: return mk_float(f32 ? (double)std::atan(af) : std::atan(a));
            case hir::Intr::exp: return mk_float(f32 ? (double)std::exp(af) : std::exp(a));
            case hir::Intr::exp2: return mk_float(f32 ? (double)std::exp2(af) : std::exp2(a));
            case hir::Intr::log: return mk_float(f32 ? (double)std::log(af) : std::log(a));
            case hir::Intr::log2: return mk_float(f32 ? (double)std::log2(af) : std::log2(a));
            case hir::Intr::log10: return mk_float(f32 ? (double)std::log10(af) : std::log10(a));
            case hir::Intr::atan2: return mk_float(f32 ? (double)std::atan2(af, bf) : std::atan2(a, b));
            default: return mk_float(f32 ? (double)std::pow(af, bf) : std::pow(a, b));
            }
        }
        case hir::Intr::bit_reverse: return ints() ? mk_int(t0, fit(v[0].i, t0).reverseBits()) : CtVal{};
        case hir::Intr::byte_swap: return ints() ? mk_int(t0, fit(v[0].i, t0).byteSwap()) : CtVal{};
        case hir::Intr::deposit_bits: case hir::Intr::extract_bits: { // 逐位：pdep 把 x 的低位依次放进 mask 的置位处，pext 反过来
            if (!ints()) return {};
            APInt src = fit(v[0].i, t0), mask = fit(v[1].i, t0), out(src.getBitWidth(), 0);
            unsigned k = 0;
            for (unsigned b = 0; b < mask.getBitWidth(); b++) {
                if (!mask[b]) continue;
                if (x->op == hir::Intr::deposit_bits) {
                    if (src[k]) out.setBit(b);
                } else if (src[b]) {
                    out.setBit(k);
                }
                k++;
            }
            return mk_int(t0, out);
        }
        case hir::Intr::clmul: { // 逐位：a 的第 i 位是 1 就把 b << i 异或进来（只留类型的位宽）
            if (!ints()) return {};
            APInt a = fit(v[0].i, t0), b = fit(v[1].i, t0), out(a.getBitWidth(), 0);
            for (unsigned i = 0; i < a.getBitWidth(); i++)
                if (a[i]) out ^= b.shl(i);
            return mk_int(t0, out);
        }
        case hir::Intr::rotl: case hir::Intr::rotr: {
            if (!ints()) return {};
            APInt a = fit(v[0].i, t0);
            unsigned n = (unsigned)(fit(v[1].i, t0).getZExtValue() % a.getBitWidth());
            return mk_int(t0, x->op == hir::Intr::rotl ? a.rotl(n) : a.rotr(n));
        }
        case hir::Intr::expect: case hir::Intr::black_box: return v[0]; // 提示不改值；编译期没有优化器可以瞒
        case hir::Intr::bit_cast: {
            // 标量之间（整数 ↔ 浮点、整数 ↔ 整数）；结构体这些要按字节排，编译期算不了
            const Type *to = rt;
            APInt bits;
            if (v[0].kind == CK::float_) bits = cast<FloatType>(t0)->bits == 32 ? APInt::floatToBits((float)v[0].f) : APInt::doubleToBits(v[0].f);
            else if (v[0].kind == CK::int_ && int_repr(t0)) bits = fit(v[0].i, t0);
            else break;
            if (auto *ft = dyn_cast<FloatType>(to)) return mk_float(ft->bits == 32 ? (double)bits.bitsToFloat() : bits.bitsToDouble());
            if (int_repr(to)) return mk_int(to, bits);
            break;
        }
        case hir::Intr::panic:
            fail(x->span, "it panics: " + (v[0].kind == CK::slice ? bytes_of(v[0]) : std::string("?")));
            return {};
        case hir::Intr::panic_error:
            fail(x->span, "'.!' got error." + (v[0].kind == CK::slice ? bytes_of(v[0]) : std::string("?")));
            return {};
        case hir::Intr::eval_quota:
            if (v[0].kind == CK::int_) limit_ = std::max(limit_, v[0].i.getLimitedValue());
            return mk_void();
        case hir::Intr::compile_error: // comptime { … } 里跑到的 #compile_error：报在它那里（S029）
            if (!failed_ && !quiet_) {
                D.error("S029", x->span, v[0].kind == CK::slice ? bytes_of(v[0]) : std::string("?"));
                for (auto it = frames_.rbegin(); it != frames_.rend(); ++it)
                    if (it->fn) D.note(it->call, "in the call to '" + it->fn->display + "'");
            }
            failed_ = true;
            return {};
        default: break;
        }
        fail(x->span, "this builtin touches the machine (pointers, addresses, traps or a layout in memory), so it only runs at run time");
        return {};
    }

    // ------------------------------------------------------------ 类型函数里造类型（syntax.md 第 16.2 节）

    // #Struct / #Union / #Enum：照 #StructField / #EnumField 的列表造；名字是类型函数的实例名
    CtVal make_type(hir::MakeType *m) {
        CtVal list = eval(m->list);
        if (stop()) return {};
        CtVal *items = nullptr;
        u64 n = 0;
        if (list.kind == CK::slice) items = list.items, n = list.len;
        else if (list.kind == CK::ptr && list.items && list.items->kind == CK::agg) items = list.items->items, n = list.items->len;
        else if (!need(list, CK::slice, m->span)) return {};
        std::set<std::string> seen;
        auto field_name = [&](const CtVal &f, const char *what) -> std::string {
            std::string nm = f.items[0].kind == CK::slice ? bytes_of(f.items[0]) : "";
            if (nm.empty()) fail(m->span, std::string("a ") + what + " has no name");
            else if (!seen.insert(nm).second) fail(m->span, std::string(what) + " name '" + nm + "' is used twice");
            return nm;
        };
        switch (m->make) {
        case hir::MakeKind::struct_: {
            std::vector<StructField> fields;
            bool positional = n > 0; // 字段名正好是 "0"…"n-1"、都没有默认值（照着 #fields(元组) 造的）：造元组
            for (u64 i = 0; i < n && !failed_; i++) {
                const CtVal &f = items[i];
                if (!need(f, CK::agg, m->span)) return {};
                std::string nm = field_name(f, "field");
                if (failed_) return {};
                if (f.items[1].kind != CK::type) {
                    fail(m->span, "field '" + nm + "' has no type");
                    return {};
                }
                Type *ft = f.items[1].ty;
                hir::Expr *def = f.len > 2 && f.items[2].kind != CK::undef ? to_hir(f.items[2], ft, m->span) : nullptr; // .default
                positional = positional && nm == std::to_string(i) && !def;
                fields.push_back({nm, ft, def, m->span, nullptr});
            }
            if (positional) { // 同 .{ a, b } 的类型：按位置解构、元素一样就是同一个类型（std 的 io.all 的结果要它）
                std::vector<Type *> elems;
                for (const StructField &f : fields) elems.push_back(f.type);
                return mk_type(T.tuple(elems));
            }
            StructType *st = T.new_struct();
            st->name = m->name, st->display = m->display, st->span = m->span;
            st->fields = std::move(fields);
            st->state = NamedType::State::resolved;
            P.structs.push_back(st);
            return mk_type(st);
        }
        case hir::MakeKind::enum_: {
            EnumType *et = T.new_enum();
            et->name = m->name, et->display = m->display, et->span = m->span;
            APInt lo(128, 0), hi(128, 0);
            for (u64 i = 0; i < n && !failed_; i++) {
                const CtVal &f = items[i];
                if (!need(f, CK::agg, m->span)) return {};
                std::string nm = field_name(f, "member");
                if (failed_ || !need(f.items[1], CK::int_, m->span)) return {};
                APInt v = f.items[1].i.sextOrTrunc(128);
                for (const EnumMember &x : et->members)
                    if (x.value == v) {
                        fail(m->span, "members '" + x.name + "' and '" + nm + "' have the same value (" + llvm::toString(v, 10, true) + ")");
                        return {};
                    }
                et->members.push_back({nm, v, m->span, nullptr});
                if (v.slt(lo)) lo = v;
                if (v.sgt(hi)) hi = v;
            }
            bool sg = lo.isNegative();
            for (u16 bits : {8, 16, 32, 64}) {
                et->tag = T.int_t(bits, sg);
                APInt mn = sg ? APInt::getSignedMinValue(bits).sext(128) : APInt(128, 0), mx = sg ? APInt::getSignedMaxValue(bits).sext(128) : APInt::getMaxValue(bits).zext(128);
                if (lo.sge(mn) && hi.sle(mx)) break;
            }
            for (EnumMember &x : et->members) x.value = x.value.trunc(et->tag->bits);
            et->state = NamedType::State::resolved;
            return mk_type(et);
        }
        case hir::MakeKind::union_: {
            UnionType *ut = T.new_union();
            ut->name = m->name, ut->display = m->display, ut->span = m->span;
            EnumType *tag = T.new_enum();
            tag->name = m->name + ".Tag", tag->display = m->display + ".Tag", tag->span = m->span;
            tag->tag = T.int_t(n <= 0x100 ? 8 : n <= 0x10000 ? 16 : 32, false);
            for (u64 i = 0; i < n && !failed_; i++) {
                const CtVal &f = items[i];
                if (!need(f, CK::agg, m->span)) return {};
                std::string nm = field_name(f, "variant");
                if (failed_) return {};
                Type *pt = f.items[1].kind == CK::type ? f.items[1].ty : T.void_t();
                ut->variants.push_back({nm, pt, m->span});
                tag->members.push_back({nm, APInt(tag->tag->bits, i), m->span, nullptr});
            }
            tag->state = NamedType::State::resolved;
            ut->tag = tag;
            ut->state = NamedType::State::resolved;
            return mk_type(ut);
        }
        }
        return {};
    }

    // ------------------------------------------------------------ 调用

    CtVal call(hir::Call *c) {
        hir::Function *fn = c->callee;
        if (fn->is_extern) {
            fail(c->span, "it calls the extern (C) function '" + fn->display + "'");
            return {};
        }
        std::vector<CtVal> args;
        for (hir::Expr *a : c->args) {
            args.push_back(copy(eval(a)));
            if (stop()) return {};
        }
        if (!fn->versions.empty()) fn = fn->versions.back(); // 多版本的分派：编译期跑默认的版本
        if (!hooks_.ensure_body(fn) || !fn->body) {
            fail(c->span, "'" + fn->display + "' has no body that can run (it has errors, or it's external)");
            return {};
        }
        fn->ct_called = true;
        if (fn->has_errors) { // 查函数体时报过错：不跑，也不连带再报
            failed_ = true;
            return {};
        }
        if (frames_.size() > kDepthLimit) {
            fail(c->span, "calls nest deeper than " + std::to_string(kDepthLimit) + " levels (endless recursion?)");
            return {};
        }
        frames_.emplace_back();
        Frame &fr = frames_.back();
        fr.fn = fn;
        fr.call = c->span;
        fr.ret = mk_void();
        for (size_t i = 0; i < fn->params.size() && i < args.size(); i++) {
            CtVal *cell = cells(1);
            *cell = std::move(args[i]);
            fr.locals[fn->params[i]] = cell;
        }
        Flow f = exec_body(fn->body);
        CtVal r = frames_.back().ret;
        frames_.pop_back();
        if (failed_) return {};
        (void)f;
        return r;
    }

    // 函数体：调用套得深、这段栈快用完时换一个新的栈接着跑（同 clang 的 runWithSufficientStackSpace；
    // Windows 主线程的栈只有 1 MB，debug 版的解释器一层调用就要几十 KB）
    Flow exec_body(hir::Stmt *body) {
        intptr_t used = (intptr_t)(stack_base_ - llvm::getStackPointer());
        if (used < (intptr_t)stack_room_) return exec(body);
        uintptr_t base = stack_base_;
        size_t room = stack_room_;
        Flow f = Flow::normal;
        llvm::runOnNewStack(kNewStack, [&] {
            stack_base_ = llvm::getStackPointer();
            stack_room_ = kNewStack - (1u << 20);
            f = exec(body);
        });
        stack_base_ = base, stack_room_ = room;
        return f;
    }

    // ------------------------------------------------------------ 语句

    Flow exec(hir::Stmt *s) {
        if (failed_ || !tick(s->span)) return Flow::normal;
        switch (s->kind) {
        case hir::SK::expr:
            eval(cast<hir::ExprStmt>(s)->expr);
            return take_flow();
        case hir::SK::var: {
            auto *v = cast<hir::VarStmt>(s);
            CtVal init = v->init ? copy(eval(v->init)) : undef_of(v->local->type);
            if (stop()) return take_flow();
            CtVal *cell = cells(1);
            *cell = std::move(init);
            frame().locals[v->local] = cell;
            return Flow::normal;
        }
        case hir::SK::assign: {
            auto *a = cast<hir::AssignStmt>(s);
            CtVal r = eval(a->rhs);
            CtVal *p = stop() ? nullptr : place(a->lhs);
            if (!p) return take_flow();
            *p = copy(r);
            return Flow::normal;
        }
        case hir::SK::compound_assign: {
            auto *a = cast<hir::CompoundAssign>(s);
            CtVal *p = place(a->lhs);
            if (!p) return take_flow();
            CtVal r = eval(a->rhs);
            if (stop()) return take_flow();
            CtVal z = binop(a->op, a->lhs->type, *p, r, s->span);
            if (failed_) return Flow::normal;
            *p = z;
            return Flow::normal;
        }
        case hir::SK::block: return block(cast<hir::Block>(s));
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            CtVal c = eval(i->cond);
            if (stop()) return take_flow();
            if (!need(c, CK::bool_, s->span)) return Flow::normal;
            if (c.b) return exec(i->then);
            return i->otherwise ? exec(i->otherwise) : Flow::normal;
        }
        case hir::SK::while_: return loop(cast<hir::WhileStmt>(s));
        case hir::SK::break_: {
            auto *b = cast<hir::BreakStmt>(s);
            target_ = b->target;
            break_err_ = b->path != hir::ErrPath::ok;
            if (b->code) frame().cur_err = eval(b->code);
            return Flow::brk;
        }
        case hir::SK::continue_: target_ = cast<hir::ContinueStmt>(s)->target; return Flow::cont;
        case hir::SK::return_: {
            auto *r = cast<hir::ReturnStmt>(s);
            CtVal v = r->value ? copy(eval(r->value)) : mk_void();
            if (stop()) return take_flow(); // 值里面又 return 了（x orelse return 0）
            frame().ret = std::move(v);
            return Flow::ret;
        }
        case hir::SK::defer: frame().defers.push_back(cast<hir::DeferStmt>(s)); return Flow::normal;
        case hir::SK::unreachable: fail(s->span, "it reaches 'unreachable'"); return Flow::normal;
        case hir::SK::yield: fail(s->span, "generators only run at run time"); return Flow::normal;
        case hir::SK::same_len: {
            auto *x = cast<hir::SameLenStmt>(s);
            CtVal a = eval(x->a), b = eval(x->b);
            if (stop()) return take_flow();
            if (a.kind == CK::int_ && b.kind == CK::int_ && a.i.getLimitedValue() != b.i.getLimitedValue()) fail(s->span, "the sequences of the 'for' have different lengths");
            return Flow::normal;
        }
        case hir::SK::switch_: return switch_stmt(cast<hir::SwitchStmt>(s));
        case hir::SK::err_trace: return Flow::normal;
        }
        return Flow::normal;
    }

    Flow block(hir::Block *b) {
        size_t mark = frame().defers.size();
        Flow f = Flow::normal;
        for (hir::Stmt *s : b->stmts) {
            f = exec(s);
            if (failed_ || f != Flow::normal) break;
        }
        return run_defers(mark, f);
    }

    // 倒序跑这一层登记的 defer；errdefer 只在出错离开时跑（返回了错误，或者贴进来的 inline fn 出错跳出）
    Flow run_defers(size_t mark, Flow f) {
        Frame &fr = frame();
        bool err_exit = false;
        if (f == Flow::ret && fr.ret.kind == CK::agg && fr.fn && isa<ErrorUnionType>(fr.fn->type->ret) && fr.ret.items[0].err) {
            err_exit = true;
            fr.cur_err = fr.ret.items[0];
        }
        if (f == Flow::brk && break_err_) err_exit = true;
        const hir::WhileStmt *saved_target = target_;
        while (frame().defers.size() > mark && !failed_) {
            const hir::DeferStmt *d = frame().defers.back();
            frame().defers.pop_back();
            if (d->on_error && !err_exit) continue;
            CtVal saved_ret = frame().ret;
            exec(d->body);
            frame().ret = saved_ret;
        }
        frame().defers.resize(std::min(frame().defers.size(), mark));
        target_ = saved_target;
        return f;
    }

    Flow loop(hir::WhileStmt *w) {
        for (;;) {
            if (w->cond) {
                CtVal c = eval(w->cond);
                if (stop()) return take_flow();
                if (!need(c, CK::bool_, w->span)) return Flow::normal;
                if (!c.b) break;
            }
            Flow f = exec(w->body);
            if (failed_) return Flow::normal;
            if (f == Flow::brk) {
                if (target_ == w) break;
                return f;
            }
            if (f == Flow::cont && target_ != w) return f;
            if (f == Flow::ret) return f;
            if (w->once) break;
            if (w->cont) {
                Flow cf = exec(w->cont);
                if (failed_) return Flow::normal;
                if (cf != Flow::normal) return cf;
            }
            if (!tick(w->span)) return Flow::normal;
        }
        return Flow::normal;
    }

    Flow switch_stmt(hir::SwitchStmt *sw) {
        CtVal v = eval(sw->subject);
        if (stop()) return take_flow();
        const Type *st = sw->subject->type;
        bool sg = is_signed(st);
        for (const hir::SwitchCase &c : sw->cases) {
            bool hit = false;
            if (v.kind == CK::err) {
                for (const std::string &n : c.errors) hit = hit || (v.err && *v.err == n);
            } else {
                APInt x = v.kind == CK::bool_ ? APInt(1, v.b) : v.i;
                for (const APInt &k : c.values) hit = hit || (k.getBitWidth() == x.getBitWidth() && k == x);
                for (auto &[lo, hi] : c.ranges)
                    if (lo.getBitWidth() == x.getBitWidth()) hit = hit || (sg ? lo.sle(x) && x.sle(hi) : lo.ule(x) && x.ule(hi));
            }
            if (hit) return exec(c.body);
        }
        if (sw->otherwise) return exec(sw->otherwise);
        fail(sw->span, "no prong of the switch matches");
        return Flow::normal;
    }

    // ------------------------------------------------------------ 结果做成常量

    hir::Expr *to_hir(const CtVal &v, Type *t, Span s) {
        if (t->kind == TK::error) return P.make<hir::Undef>(t, s);
        switch (v.kind) {
        case CK::undef: case CK::void_: return P.make<hir::Undef>(t, s);
        case CK::int_: return P.make<hir::IntConst>(t, s, fit(v.i, t));
        case CK::float_: return P.make<hir::FloatConst>(t, s, v.f);
        case CK::bool_: return P.make<hir::BoolConst>(t, s, v.b);
        case CK::err: return P.make<hir::ErrorConst>(t, s, v.err ? *v.err : "");
        case CK::type: return P.make<hir::TypeValue>(T.meta_t(), s, v.ty);
        case CK::slice: {
            if (!is_string(t)) { // 元素做成常量数组，切片指着它（生成时是一个私有的常量全局）
                Type *elem = cast<SliceType>(t)->elem;
                std::vector<hir::Expr *> es;
                for (u64 i = 0; i < v.len && !failed_; i++) es.push_back(to_hir(v.items[i], elem, s));
                if (failed_) return nullptr;
                return P.make<hir::ConstSlice>(t, s, P.make<hir::ArrayInit>(T.array(elem, v.len), s, std::move(es)));
            }
            std::string bytes;
            for (u64 i = 0; i < v.len; i++) bytes.push_back((char)v.items[i].i.getZExtValue());
            return P.make<hir::StrConst>(t, s, std::move(bytes));
        }
        case CK::ptr:
            if (auto *o = dyn_cast<OptionalType>(t); o && o->is_pointer() && !v.items) return P.make<hir::OptNone>(t, s);
            fail(s, "the result holds a pointer (only values can be kept from compile time)");
            return nullptr;
        case CK::agg: break;
        }
        if (auto *st = dyn_cast<StructType>(t)) {
            std::vector<hir::Expr *> fs;
            for (size_t i = 0; i < st->fields.size() && i < v.len; i++) fs.push_back(to_hir(v.items[i], st->fields[i].type, s));
            return failed_ ? nullptr : P.make<hir::StructInit>(st, s, std::move(fs));
        }
        if (auto *at = dyn_cast<ArrayType>(t)) {
            std::vector<hir::Expr *> es;
            for (u64 i = 0; i < v.len; i++) es.push_back(to_hir(v.items[i], at->elem, s));
            return failed_ ? nullptr : P.make<hir::ArrayInit>(at, s, std::move(es));
        }
        if (auto *vt = dyn_cast<VectorType>(t)) { // 向量、矩阵：一串分量的常量（同 F4{ … } 的字面量）
            std::vector<hir::Expr *> es;
            for (u64 i = 0; i < v.len; i++) es.push_back(to_hir(v.items[i], vt->elem, s));
            return failed_ ? nullptr : P.make<hir::ArrayInit>(vt, s, std::move(es));
        }
        if (auto *ot = dyn_cast<OptionalType>(t)) {
            if (!(v.items[0].kind == CK::bool_ && v.items[0].b)) return P.make<hir::OptNone>(t, s);
            hir::Expr *x = to_hir(v.items[1], ot->elem, s);
            return x ? P.make<hir::OptWrap>(t, s, x) : nullptr;
        }
        if (auto *eu = dyn_cast<ErrorUnionType>(t)) {
            if (v.items[0].err) return P.make<hir::ErrWrapErr>(t, s, P.make<hir::ErrorConst>(eu->set, s, *v.items[0].err));
            if (eu->payload->kind == TK::void_) return P.make<hir::ErrWrapOk>(t, s, nullptr);
            hir::Expr *x = to_hir(v.items[1], eu->payload, s);
            return x ? P.make<hir::ErrWrapOk>(t, s, x) : nullptr;
        }
        if (auto *ut = dyn_cast<UnionType>(t)) {
            for (size_t k = 0; k < ut->variants.size(); k++)
                if (v.items[0].kind == CK::int_ && fit(ut->tag->members[k].value, ut->tag) == fit(v.items[0].i, ut->tag)) {
                    Type *pt = ut->variants[k].payload;
                    hir::Expr *x = pt->kind == TK::void_ ? nullptr : to_hir(v.items[1], pt, s);
                    if (failed_) return nullptr;
                    return P.make<hir::UnionInit>(t, s, (unsigned)k, x);
                }
        }
        fail(s, "the result has a shape that can't be kept from compile time (" + type_name(t) + ")");
        return nullptr;
    }

    hir::Program &P;
    TypeTable &T;
    Diags &D;
    const ComptimeHooks &hooks_;
    Span at_;
    bool quiet_;
    bool failed_ = false;
    Flow flow_ = Flow::normal;               // 表达式里的 return / break / continue 交给外面的语句
    const hir::WhileStmt *target_ = nullptr; // break / continue 去哪个循环
    bool break_err_ = false;                 // 这次 break 是贴进来的 inline fn 出错跳出（errdefer 要跑）
    u64 steps_ = 0;
    u64 limit_ = kStepLimit; // #eval_quota 能提高
    static constexpr unsigned kNewStack = 64u << 20;     // 换的新栈的大小
    uintptr_t stack_base_ = llvm::getStackPointer();      // 这段栈从哪里起算（往低地址长）
    size_t stack_room_ = 128u << 10;                      // 这段栈还能用多少（调用方的栈只用 128 KB）
    std::deque<Frame> frames_;
    std::deque<std::vector<CtVal>> blocks_;
    std::set<std::string> names_;
    llvm::DenseMap<const hir::Global *, CtVal *> globals_;
};

} // namespace

hir::Expr *comptime_eval(hir::Program &P, TypeTable &T, Diags &D, const ComptimeHooks &hooks, hir::Expr *e, Span at, bool quiet) {
    Interp in(P, T, D, hooks, at, quiet);
    return in.run(e);
}

} // namespace bs
