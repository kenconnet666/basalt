// 语义检查（第一批的子集）：模块里的名字和同文件夹的 import、类型、整数规则、结构体和方法、局部变量、控制流、for 拆成 while。
// 一个模块一个 Checker（自己的名字表、函数体的状态），类型表、诊断、HIR 共用（World）；别的模块的声明在它自己的 Checker 里解析。
// 先全部模块收名字、再全部解析声明（类型、签名、全局变量）、最后查函数体：互相 import 不用管先后。
// 报错编号同存档 basalt-c（S001 未知名字、S002 类型不对……，explain 里有说明）。这一批不做的写法报 S005，说明哪一批做。
#include "sema/check.h"
#include "sema/comptime.h"

#include "test.h"

#include <llvm/ADT/APFloat.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/APSInt.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/Support/Error.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

#include <cmath>
#include <deque>
#include <set>

#include <optional>

namespace bs {

namespace {

using llvm::APInt;
using llvm::cast;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa;

// 模块里的一个名字：声明（类型、函数、全局变量），或者 import 绑的（模块、std 的模块、别的模块里的一个声明）
struct Symbol {
    enum class Kind : u8 { type, fn, global, std_module, module, alias, ctor } kind; // ctor：类型构造器 const List(T: type) = …
    const Node *decl = nullptr;
    bool is_pub = false;
    Type *type = nullptr; // Kind::type
    hir::Function *fn = nullptr;
    hir::Global *global = nullptr;
    StringRef module; // Kind::std_module："io"
    enum class State : u8 { unresolved, resolving, done } state = State::unresolved;
    unsigned unit = kNoUnit; // Kind::module / alias：哪个模块（找不到的是 kNoUnit，用到时不再报）
    std::string member;      // Kind::alias：那个模块里的名字（import .geo.{Vec2}、import .geo.Vec2）
    Symbol *target = nullptr; // Kind::alias 解析以后：真正的声明（在它自己的模块里解析过）
    Span span;                // 名字写在哪（import 的那一项：S102 指到这里）
    bool is_import = false, used = false; // import 绑的名字：用到过没有（S102）
    bool generic = false;     // Kind::fn：泛型函数的模板（用到时按实参展开，自己不生成）
    unsigned owner = kNoUnit; // 哪个模块的（解析、实例化在它的 Checker 里）
};

// 泛型的绑定（syntax.md 第 12 节）：类型参数是类型，comptime 参数是编译期的值（IntConst / BoolConst / StrConst）
struct Binding {
    Type *type = nullptr;
    hir::Expr *value = nullptr;
    std::vector<InterfaceType *> ifaces; // where T: Shape：T 要满足的接口（它没有的方法用接口的默认实现）
};
using Env = llvm::StringMap<Binding>;

// 类型里的常量、变量、类型别名（pub const capacity、pub var made、pub const Item = T）：泛型类型里每个实例一份
struct TypeMembers {
    unsigned unit = kNoUnit; // 类型所在的模块（在它的 Checker 里解析）
    llvm::StringMap<Symbol> syms;
};

struct LoopEntry {
    StringRef label;
    hir::WhileStmt *loop;
    bool is_block;                // 带标签的块：只能 break
    hir::Local *result = nullptr; // 块当值用时：break :标签 值 写进它
    bool infer = false;           // result 的类型还没定（由第一个 break 的值定）
    // inline for 的一遍：continue 跳出这一遍（iter 是只转一圈的循环），break 跳出整个（loop）；用到了才包这两层
    hir::WhileStmt *iter = nullptr;
    bool used_break = false, used_cont = false;
};

const char *batch_of(StringRef what) {
    // 这一批不做的写法，报错时说哪一批做（docs/plan.md）
    static const std::pair<const char *, const char *> table[] = {
        {"switch", "batch 2"}, {"try", "batch 2"}, {"catch", "batch 2"}, {"orelse", "batch 2"}, {"errdefer", "batch 2"},
        {"errors", "batch 2"}, {"error unions", "batch 2"}, {"optionals", "batch 2"}, {"enums", "batch 2"}, {"unions", "batch 2"},
        {"scope variables", "batch 2"}, {"if with a capture (optionals)", "batch 2"}, {"while with a capture (optionals)", "batch 2"},
        {"else with a capture (errors)", "batch 2"}, {"generics ($T)", "batch 3"}, {"generic constraints", "batch 3"},
        {"type constructors (generic types)", "batch 3"}, {"interfaces", "batch 3"}, {"operator overloading", "batch 3"},
        {"distinct types", "batch 3"}, {"packed struct", "batch 3"}, {"destructuring", "batch 3"}, {"lambdas", "batch 4"},
        {"trailing blocks", "batch 4"}, {"comptime", "batch 4"}, {"comptime blocks", "batch 4"}, {"query expressions", "batch 4"},
        {"inline for / while", "batch 4"}, {"function types", "batch 4"}, {"async functions (coroutines)", "batch 7"},
        {"await / yield (coroutines)", "batch 7"}, {"fuzz blocks", "batch 8"}, {"parent-folder imports (..)", "batch 2"},
        {"selective imports", "batch 2"}, {"variadic functions", "batch 5"}, {"switch guards", "batch 2"},
        {"destructuring captures", "batch 2"}, {"untagged unions", "batch 5"},
    };
    for (auto &[w, b] : table)
        if (what == w) return b;
    return "a later batch";
}

// ---------------------------------------------------------------- 命名约定（syntax.md 第 1.1 节，S107）

// 名字拆成词：下划线分开，小写 / 数字后面的大写开新词（parseJson），连着的大写后面跟小写时最后一个大写开新词（HTTPServer → HTTP Server）；
// 数字跟着前面的词（Vec2、utf8）
static std::vector<std::string> name_words(StringRef s) {
    std::vector<std::string> words;
    std::string cur;
    for (size_t i = 0; i < s.size(); i++) {
        char c = s[i];
        if (c == '_') {
            if (!cur.empty()) words.push_back(std::move(cur)), cur.clear();
            continue;
        }
        if (llvm::isUpper(c) && !cur.empty() && (!llvm::isUpper(s[i - 1]) || (i + 1 < s.size() && llvm::isLower(s[i + 1]))))
            words.push_back(std::move(cur)), cur.clear();
        cur += c;
    }
    if (!cur.empty()) words.push_back(std::move(cur));
    return words;
}

// 按约定改好的名字（开头的下划线照留：_ctx 是故意不用的）
static std::string conventional_name(StringRef name, bool pascal) {
    size_t lead = name.find_first_not_of('_');
    if (lead == StringRef::npos) return name.str();
    std::string out(lead, '_');
    for (const std::string &w : name_words(name.drop_front(lead))) {
        if (!pascal && out.size() > lead) out += '_';
        for (size_t i = 0; i < w.size(); i++) out += pascal && i == 0 ? llvm::toUpper(w[i]) : llvm::toLower(w[i]);
    }
    return out;
}

class Checker;

// 一次检查里所有模块共用的
struct World {
    llvm::ArrayRef<ModuleUnit> units;
    TypeTable &T;
    Diags &D;
    hir::Program &P;
    std::vector<std::unique_ptr<Checker>> mods; // 和 units 一一对应
    std::set<std::string> errors;               // 程序里出现过的错误名字（检查完按名字编号）
    CheckOptions opts;
    std::set<std::string> named_errors;         // 查过命名的错误名字（一个名字只报一次）
    std::map<const NamedType *, TypeMembers> members; // 类型里的常量、变量、类型别名
    // @deprecated：说明的存放；声明（FnDecl、VarDecl、NamedType）→ 说明（用的地方可能在别的模块）
    std::vector<std::unique_ptr<std::string>> deprecations;
    std::map<const void *, const std::string *> deprecated;
};

class Checker {
public:
    Checker(World &w, unsigned unit)
        : W(w), unit_(unit), mod_(w.units[unit].ast), prefix_(w.units[unit].prefix), T(w.T), D(w.D), P(w.P) {}

    // 三步，每一步所有模块都做完再做下一步（check() 里）
    void collect_names() { collect(); }
    void resolve_decls() {
        for (auto &entry : order_) resolve(*entry);
        for (const TestDecl *t : test_decls_) new_test(t);
    }
    // 函数体：签名都定了再查（方法、模块之间互相调用不用管先后）。查的时候会展开新的泛型实例（可能在别的模块里），
    // 所以 check() 反复调到哪个模块都没有新的；返回这次查了没有
    bool check_bodies() {
        bool any = next_body_ < bodies_.size() || !tests_checked_;
        for (; next_body_ < bodies_.size(); next_body_++) check_body(bodies_[next_body_]);
        if (!tests_checked_) {
            tests_checked_ = true;
            for (auto &[fn, decl, index] : tests_) check_test(fn, decl, index);
            for (; next_body_ < bodies_.size(); next_body_++) check_body(bodies_[next_body_]);
        }
        return any;
    }
    void finish() { warn_imports(); }
    // 入口模块的 main
    void find_main() {
        if (W.opts.tests) return; // 测试构建的 main 是生成的，用户的 main 只是一个普通的函数
        if (Symbol *m = own_symbol("main"); m && m->kind == Symbol::Kind::fn && m->fn && m->fn->type) {
            FnType *t = m->fn->type;
            auto *eu = dyn_cast<ErrorUnionType>(t->ret);
            bool ok_ret = t->ret->kind == TK::void_ || t->ret->kind == TK::noreturn || t->ret->kind == TK::error || (eu && eu->payload->kind == TK::void_);
            if (!t->params.empty() || !ok_ret) {
                D.error("S002", m->fn->decl->name_span, "main must be 'pub fn main() void' or 'pub fn main() !void'");
            } else {
                P.main = m->fn;
                m->fn->is_main = true;
            }
        }
    }

private:
    // ------------------------------------------------------------ 模块里的名字

    void collect() {
        for (Node *n : mod_.decls) {
            // test const / test fn：只在测试构建里有
            if (auto *v = dyn_cast<VarDecl>(n); v && v->is_test && !W.opts.tests) continue;
            if (auto *f = dyn_cast<FnDecl>(n); f && f->is_test && !W.opts.tests) continue;
            if (auto *imp = dyn_cast<ImportDecl>(n)) {
                import(imp);
            } else if (auto *v = dyn_cast<VarDecl>(n); v && v->pattern) {
                D.error("S005", v->span, "destructuring goes inside a function");
            } else if (auto *v = dyn_cast<VarDecl>(n)) {
                Symbol s{};
                s.decl = n;
                s.is_pub = v->is_pub;
                bool is_type = v->is_const && v->value &&
                               (isa<ContainerTypeExpr>(v->value) || isa<ErrorSetExpr>(v->value) || isa<InterfaceExpr>(v->value) || isa<DistinctExpr>(v->value));
                s.kind = v->is_ctor ? Symbol::Kind::ctor : is_type ? Symbol::Kind::type : Symbol::Kind::global;
                if (v->is_ctor) s.state = Symbol::State::done; // 模板：用到时按实参展开
                if (!v->is_extern) check_name(v->name, v->name_span, is_type || v->is_ctor ? "type" : v->is_const ? "constant" : "variable", is_type || v->is_ctor);
                add_symbol(v->name, v->name_span, s);
            } else if (auto *f = dyn_cast<FnDecl>(n)) {
                Symbol s{};
                s.kind = Symbol::Kind::fn;
                s.decl = n;
                s.is_pub = f->is_pub;
                s.generic = is_generic_fn(f);
                add_symbol(f->name, f->name_span, s);
            } else if (auto *t = dyn_cast<TestDecl>(n)) {
                if (W.opts.tests) test_decls_.push_back(t); // 普通构建里没有测试的代码，也不查
            } else if (auto *u = dyn_cast<Unsupported>(n)) {
                unsupported(u->span, u->what);
            }
        }
    }

    // test / bench 块：一个返回 anyerror!void 的函数（表测试多一个 usize 参数：第几组），登记进测试表；
    // 表在入口模块里，所以是外部链接
    void new_test(const TestDecl *t) {
        auto *fn = P.make<hir::Function>();
        fn->span = t->span;
        fn->module = unit_;
        fn->used_outside = true;
        fn->display = std::string(t->is_bench ? "bench" : "test") + " \"" + t->name.str() + "\"";
        fn->symbol = prefix_ + (t->is_bench ? ".bench." : ".test.") + std::to_string(tests_.size() + 1);
        std::vector<Type *> params;
        if (t->table) {
            auto *l = P.make<hir::Local>();
            l->name = "case_index";
            l->type = T.usize();
            l->span = t->table->span;
            l->is_param = true;
            l->used = true; // 表头绑捕获时用
            fn->params.push_back(l);
            params.push_back(T.usize());
        }
        fn->type = T.function(params, T.error_union(T.any_error(), T.void_t()));
        P.functions.push_back(fn);
        P.tests.push_back({t->name.str(), fn, 0, t->table != nullptr, t->is_bench, t->span});
        tests_.push_back({fn, t, P.tests.size() - 1});
    }

    // import 的一条（build.md 第 1 节）：绑一个模块、模块里的声明（别名），或者记下 x.*；
    // auto import 绑进这个文件夹的自动导入（只在 index.bsl 里），pub import 是转出
    void import(const ImportDecl *imp) {
        if (imp->path.empty() || imp->path.back().empty()) return; // 语法错，报过了
        const ModuleUnit &u = W.units[unit_];
        if (imp->is_auto && !u.is_index) {
            D.error("S023", imp->span, "'auto import' goes in a folder's index.bsl (it applies to every file in the folder)");
            return;
        }
        if (imp->is_auto && imp->is_pub) {
            D.error("S023", imp->span, "'auto import' is for this folder's files; to export, write 'pub import'");
            return;
        }
        llvm::StringMap<Symbol> &space = imp->is_auto ? auto_syms_ : syms_;
        Symbol base{};
        base.decl = imp;
        base.is_pub = imp->is_pub;
        base.is_import = !imp->is_auto && !imp->is_pub; // 转出的、自动导入的是给别人用的，不报没用到
        base.span = imp->alias.empty() ? imp->path_span : imp->alias_span;
        if (imp->dots == 0 && imp->path[0] == "std") {
            // std：这一批只有编译器认的 io（标准库是 std/ 里的包，第四批）
            bool io = imp->path.size() == 2 && imp->path[1] == "io" && !imp->glob && imp->items.empty();
            bool picked = imp->path.size() == 1 && imp->items.size() == 1 && imp->items[0].name == "io";
            if (!io && !picked) {
                D.error("S004", imp->path_span, "this batch's std has only io ('import std.io;'); the standard library comes in batch 4");
                return;
            }
            Symbol s = base;
            s.kind = Symbol::Kind::std_module;
            s.module = "io";
            s.state = Symbol::State::done;
            if (picked) s.span = imp->items[0].span;
            add_symbol(space, picked ? StringRef("io") : imp->bound_name(), s.span, s);
            return;
        }
        auto it = u.imports.find(imp);
        unsigned target = it == u.imports.end() ? kNoUnit : it->second.unit;
        std::string member = it == u.imports.end() ? std::string() : it->second.member;
        if (imp->glob) {
            if (!member.empty()) D.error("S004", imp->path_span, "'.*' brings in what a module exports; '" + member + "' is a declaration");
            else globs_.push_back({target, imp, false});
            return;
        }
        if (!imp->items.empty()) {
            if (!member.empty()) {
                D.error("S004", imp->path_span, "'" + member + "' is a declaration; '.{ … }' picks names from a module");
                return;
            }
            for (const ImportItem &item : imp->items) {
                Symbol s = base;
                s.kind = Symbol::Kind::alias;
                s.unit = target;
                s.member = item.name.str();
                s.span = item.span;
                add_symbol(space, item.name, item.span, s);
            }
            return;
        }
        Symbol s = base;
        s.unit = target;
        if (member.empty()) {
            s.kind = Symbol::Kind::module;
            s.state = Symbol::State::done;
        } else {
            s.kind = Symbol::Kind::alias;
            s.member = member;
        }
        add_symbol(space, imp->bound_name(), s.span, s);
    }

    void add_symbol(StringRef name, Span span, Symbol s) { add_symbol(syms_, name, span, s); }
    void add_symbol(llvm::StringMap<Symbol> &space, StringRef name, Span span, Symbol s) {
        if (name.empty()) return;
        if (!s.span.file) s.span = span;
        s.owner = unit_;
        auto [it, inserted] = space.try_emplace(name, s);
        if (!inserted) {
            D.error("S003", span, "'" + name + "' is declared twice in this module");
            if (it->second.decl) D.note(it->second.span.file ? it->second.span : it->second.decl->span, "the other declaration is here");
            return;
        }
        order_.push_back(&it->second);
    }

    // 这个模块自己的声明和 import 的名字（不带兄弟文件、自动导入；局部变量是不是遮蔽了声明看这个）
    Symbol *own_symbol(StringRef name) {
        auto it = syms_.find(name);
        return it == syms_.end() ? nullptr : &it->second;
    }

    // 名字查找（build.md 第 1 节）：这个文件的声明和 import → 同文件夹别的文件 pub 的 → 各层 index.bsl 的 auto import（近的先）→ import x.* 带进来的。
    // 别名跟着走到真正的声明；别的模块的声明在它自己的 Checker 里解析过了，这个模块自己的由用的地方解析
    Symbol *lookup_symbol(StringRef name, Span at = {}) {
        if (Symbol *s = own_symbol(name)) {
            s->used = true;
            if (s->kind != Symbol::Kind::alias) return s;
            resolve(*s);
            return s->target ? s->target : s; // 指不到的别名（报过了）：给它自己，用的地方不再连着报
        }
        const ModuleUnit &u = W.units[unit_];
        if (Symbol *s = pick_exported(u.siblings, name, at, "declare")) return s;
        for (unsigned idx : u.index_chain)
            if (Symbol *s = W.mods[idx]->auto_symbol(name)) return s;
        std::vector<unsigned> globs;
        for (const Glob &g : globs_) globs.push_back(g.unit);
        if (Symbol *s = pick_exported(globs, name, at, "export")) {
            for (Glob &g : globs_)
                if (g.unit != kNoUnit && W.mods[g.unit]->export_symbol(name, at, true) == s) g.used = true;
            return s;
        }
        return nullptr;
    }

    // 几个模块里找导出的 name：都有、又不是同一个声明时报歧义（index.bsl 转出兄弟文件的声明和那个声明算一个）
    Symbol *pick_exported(llvm::ArrayRef<unsigned> units, StringRef name, Span at, const char *verb) {
        Symbol *hit = nullptr;
        unsigned hit_unit = kNoUnit;
        for (unsigned u : units) {
            if (u == kNoUnit) continue;
            Symbol *s = W.mods[u]->export_symbol(name, at, true);
            if (!s || s == hit) continue;
            if (hit) {
                if (ambiguous_.insert(name.str()).second) {
                    D.error("S003", at, "'" + name + "' is ambiguous: both " + display_of(hit_unit) + " and " + display_of(u) + " " + verb +
                                            " it; import the one you mean (e.g. 'import ." + llvm::sys::path::stem(display_of(u)) + ".{" + name + "};')");
                }
                return hit;
            }
            hit = s, hit_unit = u;
        }
        return hit;
    }

    std::string display_of(unsigned unit) const { return W.units[unit].ast.src ? W.units[unit].ast.src->path : W.units[unit].prefix; }

    // 别的模块要这个模块的 name：自己的声明和 import 里 pub 的（转出的跟着走到真正的声明），在这里解析；
    // quiet 时不报错（只是看看有没有）
    Symbol *export_symbol(StringRef name, Span at, bool quiet, StringRef shown = {}) {
        std::string mod = shown.empty() ? prefix_ : shown.str();
        Symbol *s = own_symbol(name);
        if (!s) {
            if (!quiet) D.error("S012", at, "module '" + mod + "' has no '" + name + "'");
            return nullptr;
        }
        if (!s->is_pub) {
            if (!quiet) {
                D.error("S017", at, "'" + name + "' is not pub in module '" + mod + "'");
                D.note(s->span.file ? s->span : s->decl->span, "declared here");
            }
            return nullptr;
        }
        resolve(*s);
        return s->kind == Symbol::Kind::alias ? s->target : s;
    }

    // 这个文件夹的自动导入（这个模块是 index.bsl 时）
    Symbol *auto_symbol(StringRef name) {
        auto it = auto_syms_.find(name);
        if (it == auto_syms_.end()) return nullptr;
        Symbol &s = it->second;
        if (s.kind != Symbol::Kind::alias) return &s;
        resolve(s);
        return s.target ? s.target : &s;
    }

    // 没用到的 import（S102）：这个模块查完以后；这个模块有错时不报（出错的地方用到的没记上）
    void warn_imports() {
        u32 file = mod_.src ? mod_.src->id : 0;
        for (const Diag &d : D.all())
            if (d.severity == Severity::error && d.span.file == file) return;
        for (Symbol *s : order_)
            if (s->is_import && !s->used) D.warning("S102", s->span, "'" + source_text(s->span) + "' is imported but never used");
        for (const Glob &g : globs_)
            if (!g.used) D.warning("S102", g.decl->path_span, "nothing from '" + source_text(g.decl->path_span) + "' is used");
    }

    void unsupported(Span span, StringRef what) {
        D.error("S005", span, what + " is not supported yet (comes in " + batch_of(what) + ")");
    }

    void resolve(Symbol &s) {
        if (s.state == Symbol::State::done) return;
        if (s.owner != kNoUnit && s.owner != unit_) return W.mods[s.owner]->resolve(s); // 别的模块的：在它自己的 Checker 里
        Env *outer_env = env_;
        env_ = nullptr; // 模块里的声明不带谁的泛型绑定
        resolve_symbol(s);
        env_ = outer_env;
    }

    void resolve_symbol(Symbol &s) {
        if (s.state == Symbol::State::resolving) {
            // 结构体的方法、指针字段指回它自己：类型对象已经有了，照用（按值包含自己由 contains_by_value 报）
            if (s.kind == Symbol::Kind::type && s.type) return;
            D.error("S015", s.decl->span, "this declaration depends on itself");
            return;
        }
        s.state = Symbol::State::resolving;
        switch (s.kind) {
        case Symbol::Kind::type: {
            auto *v = cast<VarDecl>(s.decl);
            if (auto *es = dyn_cast<ErrorSetExpr>(v->value)) {
                s.type = error_set(es, v->name.str());
                break;
            }
            if (auto *ie = dyn_cast<InterfaceExpr>(v->value)) {
                s.type = new_interface(ie, v->name);
                break;
            }
            if (auto *de = dyn_cast<DistinctExpr>(v->value)) { // const Meters = distinct f32;
                Type *base = resolve_type(de->base);
                if (base->kind != TK::error && !base->is_int() && !base->is_float() && base->kind != TK::bool_ && !isa<PointerType>(base)) {
                    D.error("S002", de->base->span, "'distinct' needs a number, bool or pointer type, found " + type_name(base));
                    base = T.error();
                }
                s.type = base->kind == TK::error ? base : T.distinct(base, prefix_ + "." + v->name.str(), v->name.str());
                break;
            }
            NamedType *t = new_named(cast<ContainerTypeExpr>(v->value), v->name);
            s.type = t;
            if (!v->attrs.empty()) type_attrs_[t] = {v->attrs, v->name_span};
            resolve_named(t);
            break;
        }
        case Symbol::Kind::fn: {
            auto *f = cast<FnDecl>(s.decl);
            if (is_operator_name(f->name)) D.error("S005", f->name_span, "'" + f->name + "' goes inside a struct, union or enum (an operator belongs to the type on its left)");
            if (!s.generic && !f->where.empty())
                D.error("S027", f->where[0].span, "a 'where' clause constrains the type parameters of a generic function; '" + f->name + "' has none");
            if (s.generic) break; // 模板：用到时按实参展开
            s.fn = new_function(f, nullptr);
            resolve_signature(s.fn);
            break;
        }
        case Symbol::Kind::global: {
            auto *v = cast<VarDecl>(s.decl);
            if (Type *t = v->is_const && !v->type ? alias_type(v->value) : nullptr) { // const V = geo.Vec2;：类型的别名
                s.kind = Symbol::Kind::type;
                s.type = t;
                break;
            }
            resolve_global(s, nullptr);
            break;
        }
        case Symbol::Kind::std_module: case Symbol::Kind::module: case Symbol::Kind::ctor: break;
        case Symbol::Kind::alias:
            // import .geo.{Vec2}：目标模块里 pub 的那个（找不到、不是 pub 的在这里报）
            if (s.unit != kNoUnit) s.target = W.mods[s.unit]->export_symbol(s.member, s.span, false, W.units[s.unit].prefix);
            break;
        }
        s.state = Symbol::State::done;
    }

    // ------------------------------------------------------------ 别的模块

    // 名字（或者模块的成员路径：app.shapes）是不是一个模块（局部变量优先）
    Symbol *module_named(const Node *n) {
        if (auto *id = dyn_cast<Ident>(n)) {
            if (find_local(id->name)) return nullptr;
            Symbol *s = lookup_symbol(id->name, id->span);
            return s && s->kind == Symbol::Kind::module ? s : nullptr;
        }
        if (auto *f = dyn_cast<Field>(n))
            if (Symbol *m = module_named(f->base)) {
                Symbol *s = module_member(*m, f->base, f->name, f->name_span, true);
                return s && s->kind == Symbol::Kind::module ? s : nullptr;
            }
        return nullptr;
    }

    // geo.name：模块 pub 的声明（转出的跟着走），在它自己的 Checker 里解析。quiet 时不报错（只是看看是不是类型）
    Symbol *module_member(const Symbol &m, const Node *path, StringRef name, Span span, bool quiet = false) {
        if (m.unit == kNoUnit) return nullptr; // 加载时报过了
        return W.mods[m.unit]->export_symbol(name, span, quiet, source_text(path->span));
    }

    // 引用了别的模块的函数 / 全局变量：它要外部链接
    hir::Function *use(hir::Function *fn) {
        if (fn && fn->module != unit_) fn->used_outside = true;
        return fn;
    }
    hir::Global *use(hir::Global *g) {
        if (g && g->module != unit_) g->used_outside = true;
        return g;
    }

    std::string symbol_name(StringRef name, NamedType *owner) const {
        if (owner) return owner->name + "." + name.str();
        return prefix_ + "." + name.str();
    }

    void note_error(StringRef name) {
        if (!name.empty()) W.errors.insert(name.str());
    }

    // 不合命名约定时警告，带改好的名字；C 的名字（extern）不查，不是 ASCII 的名字不查
    void check_name(StringRef name, Span span, const char *what, bool pascal) {
        if (name.empty() || name == "_" || llvm::any_of(name, [](char c) { return (unsigned char)c >= 0x80; })) return;
        std::string want = conventional_name(name, pascal);
        if (want != name) warn("S107", span, std::string(what) + " '" + name + "' should be " + (pascal ? "PascalCase" : "snake_case") + ": '" + want + "'");
    }
    // 警告：同一个模板的第二个起的实例里不重复报
    void warn(StringRef code, Span span, const llvm::Twine &message) {
        if (!quiet_warnings_) D.warning(code, span, message);
    }
    void check_error_name(StringRef name, Span span) {
        if (W.named_errors.insert(name.str()).second) check_name(name, span, "error", false);
    }

    // error { a, b }：每个名字登记进全程序的错误表
    ErrorSetType *error_set(const ErrorSetExpr *es, std::string display) {
        std::vector<std::string> names;
        for (size_t i = 0; i < es->names.size(); i++) {
            StringRef nm = es->names[i];
            if (nm.empty()) continue;
            if (std::find(names.begin(), names.end(), nm.str()) != names.end()) {
                D.error("S003", es->spans[i], "'" + nm + "' is listed twice in the error set");
                continue;
            }
            names.push_back(nm.str());
            note_error(nm);
            check_error_name(nm, es->spans[i]);
        }
        return T.new_error_set(std::move(names), std::move(display));
    }

    NamedType *new_named(const ContainerTypeExpr *decl, StringRef name) {
        NamedType *t = nullptr;
        switch (decl->ckind) {
        case ContainerKind::struct_: t = T.new_struct(); break;
        case ContainerKind::enum_: t = T.new_enum(); break;
        case ContainerKind::union_: t = T.new_union(); break;
        }
        t->decl = decl;
        t->display = name.str();
        t->name = prefix_ + "." + name.str();
        t->span = decl->span;
        if (auto *st = dyn_cast<StructType>(t)) P.structs.push_back(st);
        return t;
    }

    // 先定字段 / 成员 / 变体，再定方法的签名（方法里可能用到这个类型自己）
    void resolve_named(NamedType *t) {
        if (t->state != NamedType::State::unresolved) return;
        t->state = NamedType::State::resolving;
        NamedType *outer = cur_struct_;
        Env *outer_env = env_;
        cur_struct_ = t;
        env_ = type_env_.lookup(t); // 泛型类型的实例：它的绑定；别的是空
        if (auto *st = dyn_cast<StructType>(t)) resolve_fields(st);
        else if (auto *et = dyn_cast<EnumType>(t)) resolve_members(et);
        else resolve_variants(cast<UnionType>(t));
        resolve_decls(t);
        cur_struct_ = outer;
        env_ = outer_env;
        t->state = NamedType::State::resolved;
        if (auto *st = dyn_cast<StructType>(t)) apply_delegates(st); // 自己写了的方法都登记了：它们不生成
        apply_type_attrs(t); // @derive 要字段的类型都定了、手写的方法都登记了
    }

    static bool has_member(const NamedType *t, StringRef n) {
        if (auto *st = dyn_cast<StructType>(t)) return st->field_index(n) >= 0;
        if (auto *et = dyn_cast<EnumType>(t)) return et->member_index(n) >= 0;
        return cast<UnionType>(t)->variant_index(n) >= 0;
    }

    void resolve_decls(NamedType *t) {
        for (Node *d : t->decl->decls) {
            if (auto *f = dyn_cast<FnDecl>(d); f && is_operator_name(f->name)) {
                add_operator(t, f);
            } else if (auto *f = dyn_cast<FnDecl>(d)) {
                if (t->methods.count(f->name) || has_member(t, f->name)) {
                    D.error("S003", f->name_span, "'" + f->name + "' is declared twice in '" + t->display + "'");
                    continue;
                }
                hir::Function *fn = new_function(f, t);
                t->methods[f->name] = fn;
                resolve_signature(fn);
            } else if (auto *v = dyn_cast<VarDecl>(d)) {
                // pub const capacity: usize = 4; pub var made: u32 = 0; pub const Item = T;：用到时解析
                TypeMembers &m = W.members[t];
                m.unit = unit_;
                if (auto *et = dyn_cast<EnumType>(t); et && et->member_index(v->name) >= 0) { // .red 就含糊了
                    D.error("S003", et->members[(size_t)et->member_index(v->name)].span,
                            "'" + v->name + "' is both a member and a declaration of '" + t->display + "' ('." + v->name + "' would be ambiguous)");
                    continue;
                }
                if (m.syms.count(v->name) || t->methods.count(v->name) || has_member(t, v->name)) {
                    D.error("S003", v->name_span, "'" + v->name + "' is declared twice in '" + t->display + "'");
                    continue;
                }
                Symbol s{};
                s.kind = Symbol::Kind::global;
                s.decl = v;
                s.is_pub = v->is_pub;
                s.owner = unit_;
                s.span = v->name_span;
                m.syms[v->name] = s;
            } else if (isa<UseDecl>(d)) {
                D.error("S027", d->span, "'use' goes inside an interface (it brings in another interface's methods)");
            } else if (auto *u = dyn_cast<Unsupported>(d)) {
                unsupported(u->span, u->what);
            } else {
                unsupported(d->span, std::string("this declaration inside a ") + t->decl->kind_name());
            }
        }
        name_overloads(t);
    }

    // ------------------------------------------------------------ 接口（syntax.md 第 12.1 节）

    // interface { … }：方法表（use 带进来的在前），默认实现留着语法树、用到时按具体的类型展开
    InterfaceType *new_interface(const InterfaceExpr *ie, StringRef name) {
        InterfaceType *it = T.new_interface();
        it->display = name.str();
        it->name = prefix_ + "." + name.str();
        it->span = ie->span;
        auto add = [&](InterfaceMethod m, Span at) {
            if (it->method_index(m.name) >= 0) D.error("S003", at, "'" + m.name + "' is declared twice in '" + it->display + "'");
            else it->methods.push_back(std::move(m));
        };
        for (Node *u : ie->uses) {
            Type *ut = resolve_type(u);
            auto *ui = dyn_cast<InterfaceType>(ut);
            if (!ui) {
                if (ut->kind != TK::error) D.error("S027", u->span, "'use' takes an interface, found " + type_name(ut));
                continue;
            }
            for (const InterfaceMethod &m : ui->methods) add(m, u->span);
            for (const std::string &a : ui->assoc) it->assoc.push_back(a);
        }
        for (FnDecl *f : ie->methods) add({f->name.str(), f, unit_}, f->name_span);
        for (const FieldDecl &a : ie->assoc) it->assoc.push_back(a.name.str());
        return it;
    }

    // 接口方法的签名，Self 换成 t、关联类型换成 t 里同名的（在声明它的模块里查名字）
    FnType *iface_sig(InterfaceType *it, const InterfaceMethod &m, Type *t) { return W.mods[m.owner_unit]->sig_with_self(it, m.decl, t); }
    FnType *sig_with_self(InterfaceType *it, const FnDecl *f, Type *t) {
        Type *outer_self = self_type_;
        InterfaceType *outer_iface = iface_ctx_;
        NamedType *outer_struct = cur_struct_;
        Env *outer_env = env_;
        self_type_ = t, iface_ctx_ = it, cur_struct_ = nullptr, env_ = nullptr;
        std::vector<Type *> ps;
        for (const Param &p : f->params) ps.push_back(resolve_type(p.type));
        Type *ret = f->ret ? resolve_type(f->ret) : T.void_t();
        self_type_ = outer_self, iface_ctx_ = outer_iface, cur_struct_ = outer_struct, env_ = outer_env;
        return T.function(ps, ret);
    }

    // 直接写的名字是不是类型里的常量 / 变量 / 类型别名：方法里查所属的类型；
    // 接口的签名、默认实现里的关联类型和常量查满足它的那个类型
    Symbol *member_here(StringRef name) {
        if (cur_struct_)
            if (Symbol *m = type_member(cur_struct_, name)) return m;
        if (iface_ctx_ && llvm::is_contained(iface_ctx_->assoc, name))
            if (auto *nt = dyn_cast_or_null<NamedType>(self_type_)) return type_member(nt, name);
        return nullptr;
    }

    // 两个签名对不对得上：接口写 *Self 时，收 *const T 的方法也算（不改自己的方法哪里都能调）
    static bool same_sig(const FnType *have, const FnType *want) {
        if (have->params.size() != want->params.size() || have->ret != want->ret) return false;
        for (size_t i = 0; i < have->params.size(); i++) {
            if (have->params[i] == want->params[i]) continue;
            auto *hp = dyn_cast<PointerType>(have->params[i]), *wp = dyn_cast<PointerType>(want->params[i]);
            if (i == 0 && hp && wp && hp->elem == wp->elem && hp->is_const && !wp->is_const) continue;
            return false;
        }
        return true;
    }

    // t 满不满足 it（按结构，不写 impl）：方法名、self 的形式、参数和返回类型都对上；有默认实现的可以没有；
    // 基本类型的数满足只有运算符的接口。不满足时 why 是说明
    bool satisfies(Type *t, InterfaceType *it, std::string &why) {
        auto *nt = dyn_cast<NamedType>(t);
        for (const std::string &a : it->assoc) // 先查关联的：方法的签名里要用
            if (!nt || !type_member(nt, a)) {
                why = type_name(t) + " doesn't satisfy " + it->display + ": it has no 'pub const " + a + "'";
                return false;
            }
        for (const InterfaceMethod &m : it->methods) {
            hir::Function *f = nullptr;
            FnType *want = iface_sig(it, m, t);
            if (nt && is_operator_name(m.name)) { // 运算符：在重载里找签名对得上的
                if (auto x = nt->ops.find(m.name); x != nt->ops.end()) {
                    f = x->second.front();
                    for (hir::Function *g : x->second)
                        if (g->type && same_sig(g->type, want)) f = g;
                }
            } else if (nt) {
                if (auto x = nt->methods.find(m.name); x != nt->methods.end()) f = x->second;
            }
            if (!f) {
                if (m.decl->body) continue;
                if (StringRef(m.name).starts_with("operator") && t->is_numeric()) continue;
            } else if (f->type && same_sig(f->type, want)) {
                continue;
            } else if (m.decl->body) {
                why = f->display + " doesn't match the default in " + it->display + ": it should be " + type_name(want);
                return false;
            }
            why = type_name(t) + " doesn't satisfy " + it->display + ": it has no method '" + m.name + "' of type " + type_name(want);
            return false;
        }
        return true;
    }

    static bool mentions_self(const Node *n) {
        if (!n) return false;
        switch (n->kind) {
        case NK::self_type: return true;
        case NK::ptr_type: return mentions_self(cast<PtrTypeExpr>(n)->elem);
        case NK::slice_type: return mentions_self(cast<SliceTypeExpr>(n)->elem);
        case NK::array_type: return mentions_self(cast<ArrayTypeExpr>(n)->elem);
        case NK::optional_type: return mentions_self(cast<OptionalTypeExpr>(n)->elem);
        case NK::error_union_type: return mentions_self(cast<ErrorUnionTypeExpr>(n)->payload);
        case NK::call: return llvm::any_of(cast<Call>(n)->args, [](const Node *a) { return mentions_self(a); });
        default: return false;
        }
    }

    // 能不能当运行时的接口值：方法只能收 *Self / *const Self，别处不能有 Self，不能是泛型的，不带关联类型；不能时返回说明
    static std::string runtime_problem(const InterfaceType *it) {
        std::string head = it->display + " can't be a runtime interface value: ";
        if (!it->assoc.empty()) return head + "it has associated types or constants";
        for (const InterfaceMethod &m : it->methods) {
            const FnDecl *f = m.decl;
            auto *p0 = f->params.empty() ? nullptr : dyn_cast<PtrTypeExpr>(f->params[0].type);
            bool other = mentions_self(f->ret);
            for (size_t i = 1; i < f->params.size(); i++) other = other || mentions_self(f->params[i].type);
            if (!p0 || !isa<SelfType>(p0->elem)) return head + "its method '" + m.name + "' doesn't take self as '*Self' or '*const Self'";
            if (other) return head + "its method '" + m.name + "' uses Self outside self";
            if (is_generic_fn(f)) return head + "its method '" + m.name + "' is generic";
        }
        return {};
    }

    // &x as Shape：从指针造接口值；函数表里类型有自己的方法就放自己的，没有放默认实现按它展开的那份
    hir::Expr *make_iface(hir::Expr *e, InterfaceType *it, const AsExpr *n) {
        auto *pt = dyn_cast<PointerType>(e->type);
        if (!pt || pt->many || isa<InterfaceType>(pt->elem)) {
            D.error("S027", n->span, "an interface value is made from a pointer: write '&" + source_text(n->value->span) + " as " + it->display + "'");
            return error_expr(n->span);
        }
        if (std::string p = runtime_problem(it); !p.empty()) {
            D.error("S027", n->span, p);
            return error_expr(n->span);
        }
        Type *t = pt->elem;
        std::string why;
        if (!satisfies(t, it, why)) {
            D.error("S027", n->span, why);
            return error_expr(n->span);
        }
        auto *nt = dyn_cast<NamedType>(t);
        std::vector<hir::Function *> slots;
        for (size_t i = 0; i < it->methods.size(); i++) {
            const InterfaceMethod &m = it->methods[i];
            if (pt->is_const && !cast<PtrTypeExpr>(m.decl->params[0].type)->is_const) {
                D.error("S027", n->span, "a pointer to const can't become " + it->display + ": its method '" + m.name + "' changes self");
                return error_expr(n->span);
            }
            hir::Function *f = nullptr;
            if (nt)
                if (auto x = nt->methods.find(m.name); x != nt->methods.end()) f = x->second;
            if (!f) f = W.mods[m.owner_unit]->iface_default(it, i, t);
            f->used_outside = true; // 函数表可能放在别的模块里
            slots.push_back(f);
        }
        return P.make<hir::MakeIface>(it, n->span, e, it->name + ".for(" + type_key(t) + ")", std::move(slots));
    }

    // 接口的默认实现按具体的类型展开的一份（Self 换成 t，里面对 self 的调用都是直接调用，和经函数表调结果一样）
    hir::Function *iface_default(InterfaceType *it, size_t index, Type *t) {
        const InterfaceMethod &m = it->methods[index];
        auto key = std::make_tuple(static_cast<const Node *>(m.decl), it, t);
        if (auto x = defaults_.find(key); x != defaults_.end()) return x->second;
        Type *outer_self = self_type_;
        InterfaceType *outer_iface = iface_ctx_;
        self_type_ = t, iface_ctx_ = it;
        hir::Function *fn = new_function(m.decl, nullptr);
        fn->symbol = it->name + "." + m.name + "(" + type_key(t) + ")";
        fn->display = it->display + "." + m.name + "(" + type_name(t) + ")";
        fn_self_[fn] = t;
        fn_iface_[fn] = it;
        defaults_[key] = fn;
        resolve_signature(fn);
        self_type_ = outer_self, iface_ctx_ = outer_iface;
        return fn;
    }

    // t 没有的方法：在接口的默认实现里（Self 是 t）、或者泛型里 where 约束了 t 的接口有默认实现时用它
    hir::Function *default_for(Type *t, StringRef name) {
        auto try_iface = [&](InterfaceType *it) -> hir::Function * {
            int i = it->method_index(name);
            if (i < 0 || !it->methods[(size_t)i].decl->body) return nullptr;
            return W.mods[it->methods[(size_t)i].owner_unit]->iface_default(it, (size_t)i, t);
        };
        if (iface_ctx_ && self_type_ == t)
            if (hir::Function *f = try_iface(iface_ctx_)) return f;
        if (env_)
            for (auto &e : *env_)
                if (e.second.type == t)
                    for (InterfaceType *it : e.second.ifaces)
                        if (hir::Function *f = try_iface(it)) return f;
        return nullptr;
    }

    // Shape.describe(&x, …)：对具体的类型调接口的方法（类型自己有就调自己的，没有调默认实现）；
    // Shape.describe_default(self, …)：总是调默认实现（在覆盖里调被覆盖的）。第一个实参查完放进 args
    hir::Function *iface_static_call(InterfaceType *it, const Field *f, const Call *n, std::vector<hir::Expr *> &args) {
        StringRef name = f->name;
        bool only_default = name.consume_back("_default");
        int i = it->method_index(name);
        if (i < 0) {
            D.error("S012", f->name_span, "'" + it->display + "' has no method '" + name.str() + "'");
            return nullptr;
        }
        const InterfaceMethod &m = it->methods[(size_t)i];
        if (only_default && !m.decl->body) {
            D.error("S012", f->name_span, "'" + it->display + "." + m.name + "' has no default implementation");
            return nullptr;
        }
        if (n->args.empty()) {
            D.error("S010", n->span, "'" + it->display + "." + f->name + "' takes self as its first argument");
            return nullptr;
        }
        hir::Expr *self = expr(n->args[0], nullptr);
        if (self->type->kind == TK::error) return nullptr;
        Type *recv = self->type;
        if (auto *p = dyn_cast<PointerType>(recv); p && !p->many) recv = p->elem;
        std::string why;
        if (!satisfies(recv, it, why)) {
            D.error("S027", n->args[0]->span, why);
            return nullptr;
        }
        hir::Function *fn = nullptr;
        if (auto *nt = dyn_cast<NamedType>(recv); nt && !only_default)
            if (auto x = nt->methods.find(m.name); x != nt->methods.end()) fn = x->second;
        if (!fn) fn = W.mods[m.owner_unit]->iface_default(it, (size_t)i, recv);
        if (!fn->type || fn->type->params.empty()) return nullptr;
        args.push_back(coerce(self, fn->type->params[0]));
        return fn;
    }

    // s.name()：经函数表调（运行时的接口里 Self 只在 self 上，签名里的 Self 拿 u8 占位，self 按指针传）
    hir::Expr *iface_method_call(InterfaceType *it, hir::Expr *v, const Field *f, const Call *n) {
        int i = it->method_index(f->name);
        if (i < 0) {
            D.error("S012", f->name_span, "'" + it->display + "' has no method '" + f->name + "'");
            return error_expr(n->span);
        }
        FnType *sig = iface_sig(it, it->methods[(size_t)i], T.u8_t());
        if (n->args.size() + 1 != sig->params.size()) {
            D.error("S010", n->span, "'" + it->display + "." + f->name + "' takes " + std::to_string(sig->params.size() - 1) + " arguments, got " + std::to_string(n->args.size()));
            return error_expr(n->span);
        }
        std::vector<hir::Expr *> args;
        for (size_t k = 0; k < n->args.size(); k++) args.push_back(expr(n->args[k], sig->params[k + 1]));
        return P.make<hir::IfaceCall>(sig->ret, n->span, v, (unsigned)i, sig, std::move(args));
    }

    // ------------------------------------------------------------ 泛型（syntax.md 第 12 节）

    // 正在查的泛型实例里绑的名字（T、n）
    Binding *bound(StringRef name) {
        if (!env_) return nullptr;
        auto it = env_->find(name);
        return it == env_->end() ? nullptr : &it->second;
    }

    static bool is_type_kw(const Node *n) { return n && isa<Ident>(n) && cast<Ident>(n)->name == "type"; }
    static bool has_infer(const Node *n) {
        if (!n) return false;
        switch (n->kind) {
        case NK::infer_type: return true;
        case NK::ptr_type: return has_infer(cast<PtrTypeExpr>(n)->elem);
        case NK::slice_type: return has_infer(cast<SliceTypeExpr>(n)->elem);
        case NK::array_type: return has_infer(cast<ArrayTypeExpr>(n)->elem);
        case NK::optional_type: return has_infer(cast<OptionalTypeExpr>(n)->elem);
        case NK::error_union_type: return has_infer(cast<ErrorUnionTypeExpr>(n)->payload);
        case NK::call: return llvm::any_of(cast<Call>(n)->args, [](const Node *a) { return has_infer(a); });
        default: return false;
        }
    }
    // 泛型函数：有 $T、comptime 参数或者类型参数（T: type）
    static bool is_generic_fn(const FnDecl *f) {
        return is_type_kw(f->ret) || llvm::any_of(f->params, [](const Param &p) { return p.is_comptime || is_type_kw(p.type) || has_infer(p.type); });
    }
    static bool compile_time_param(const Param &p) { return p.is_comptime || is_type_kw(p.type); }

    // 实例的名字：符号里用 type_key（不会撞），显示用 basalt 的写法
    static std::string binding_text(const Binding &b, bool key) {
        if (b.type) return key ? type_key(b.type) : type_name(b.type);
        if (auto *c = dyn_cast<hir::IntConst>(b.value)) return llvm::toString(c->value, 10, int_repr(c->type) ? int_repr(c->type)->is_signed : true);
        if (auto *c = dyn_cast<hir::BoolConst>(b.value)) return c->value ? "true" : "false";
        if (auto *c = dyn_cast<hir::StrConst>(b.value)) return "\"" + c->value + "\"";
        return "?";
    }
    static std::string args_text(const std::vector<Binding> &args, bool key) {
        std::string s = "(";
        for (size_t i = 0; i < args.size(); i++) s += (i ? ", " : "") + binding_text(args[i], key);
        return s + ")";
    }

    // 编译期的实参：整数、bool、字符串常量（不是时报 S019）
    hir::Expr *comptime_value(hir::Expr *e, Span at) {
        if (e->type->kind == TK::error) return nullptr;
        if (auto v = const_int(e)) return P.make<hir::IntConst>(e->type, e->span, *v);
        if (isa<hir::BoolConst>(e) || isa<hir::StrConst>(e)) return e;
        D.error("S019", at, "a comptime argument must be a compile-time integer, bool or string");
        return nullptr;
    }

    // List(u32)、geo.Pair(i32, u8)：类型构造器的实参在调用方这里算，实例在模板所在的模块里造
    Type *instantiate_type(Symbol &s, llvm::ArrayRef<Node *> args, Span at) {
        auto *v = cast<VarDecl>(s.decl);
        if (args.size() > v->params.size()) {
            D.error("S010", at, "'" + v->name + "' takes " + std::to_string(v->params.size()) + " parameters, got " + std::to_string(args.size()));
            return T.error();
        }
        std::vector<Binding> given;
        for (size_t i = 0; i < args.size(); i++) {
            Binding b;
            if (is_type_kw(v->params[i].type)) {
                b.type = resolve_type(args[i]);
                if (b.type->kind == TK::error) return T.error();
            } else if (!(b.value = comptime_value(check(args[i], nullptr), args[i]->span))) {
                return T.error();
            }
            given.push_back(b);
        }
        return W.mods[s.owner]->type_instance(v, given, at);
    }

    // 按实参造（或者找到已经造过的）类型的实例：少了的参数用默认值（能用前面的参数）
    Type *type_instance(const VarDecl *v, std::vector<Binding> given, Span at) {
        auto *decl = dyn_cast_or_null<ContainerTypeExpr>(v->value);
        if (!decl) {
            D.error("S005", v->name_span, "a type constructor makes a struct, a union or an enum: 'const List(T: type) = struct { … };' (type functions come with comptime)");
            return T.error();
        }
        Env env;
        Env *outer = env_;
        env_ = &env;
        for (size_t i = 0; i < v->params.size(); i++) {
            const Param &p = v->params[i];
            Binding b = i < given.size() ? given[i] : Binding{};
            if (i >= given.size()) {
                if (!p.value) {
                    env_ = outer;
                    D.error("S010", at, "'" + v->name + "' takes " + std::to_string(v->params.size()) + " parameters, got " + std::to_string(given.size()));
                    return T.error();
                }
                if (is_type_kw(p.type)) b.type = resolve_type(p.value);
                else b.value = comptime_value(check(p.value, nullptr), p.value->span);
                given.push_back(b);
            }
            if (b.value && !is_type_kw(p.type)) b.value = coerce(b.value, resolve_type(p.type));
            env[p.name] = b;
        }
        env_ = outer;
        auto key = std::make_pair(static_cast<const Node *>(v), args_text(given, true));
        if (auto it = type_instances_.find(key); it != type_instances_.end()) return it->second;
        NamedType *t = new_named(decl, v->name.str() + args_text(given, false));
        t->name = prefix_ + "." + v->name.str() + args_text(given, true);
        envs_.push_back(std::move(env));
        type_env_[t] = &envs_.back();
        type_site_[t] = at;
        type_instances_[key] = t;
        if (!v->attrs.empty()) type_attrs_[t] = {v->attrs, v->name_span};
        resolve_named(t);
        return t;
    }

    // 推断：参数的类型模式（$T、*T、[]T、?T、[N]T、List($T)）对上实参的类型，绑还没绑的推断变量
    void infer(const Node *pat, Type *t, Env &env, const std::set<std::string> &vars) {
        if (!pat || !t || t->kind == TK::error || t->is_untyped()) return;
        auto bind = [&](StringRef name) {
            if (vars.count(name.str()) && !env.count(name)) env[name].type = t;
        };
        switch (pat->kind) {
        case NK::infer_type: bind(cast<InferTypeExpr>(pat)->name); break;
        case NK::ident: bind(cast<Ident>(pat)->name); break;
        case NK::ptr_type:
            if (auto *p = dyn_cast<PointerType>(t)) infer(cast<PtrTypeExpr>(pat)->elem, p->elem, env, vars);
            break;
        case NK::slice_type:
            if (auto *s = dyn_cast<SliceType>(t)) infer(cast<SliceTypeExpr>(pat)->elem, s->elem, env, vars);
            else if (auto *p = dyn_cast<PointerType>(t); p && isa<ArrayType>(p->elem)) infer(cast<SliceTypeExpr>(pat)->elem, cast<ArrayType>(p->elem)->elem, env, vars);
            else if (auto *a = dyn_cast<ArrayType>(t)) infer(cast<SliceTypeExpr>(pat)->elem, a->elem, env, vars);
            break;
        case NK::array_type:
            if (auto *a = dyn_cast<ArrayType>(t)) infer(cast<ArrayTypeExpr>(pat)->elem, a->elem, env, vars);
            break;
        case NK::optional_type:
            infer(cast<OptionalTypeExpr>(pat)->elem, isa<OptionalType>(t) ? cast<OptionalType>(t)->elem : t, env, vars);
            break;
        case NK::call: { // List($T)：实参是同一个构造器的实例，按位置对它的绑定
            auto *c = cast<Call>(pat);
            auto *nt = dyn_cast<NamedType>(t);
            Env *te = nt ? lookup_type_env(nt) : nullptr;
            auto *ctor = te ? instance_ctor(nt) : nullptr;
            if (!ctor) break;
            for (size_t i = 0; i < c->args.size() && i < ctor->params.size(); i++)
                if (auto it = te->find(ctor->params[i].name); it != te->end() && it->second.type) infer(c->args[i], it->second.type, env, vars);
            break;
        }
        default: break;
        }
    }
    static void infer_vars(const Node *n, std::vector<std::string> &out) {
        if (!n) return;
        if (auto *i = dyn_cast<InferTypeExpr>(n)) {
            if (llvm::find(out, i->name.str()) == out.end()) out.push_back(i->name.str());
            return;
        }
        if (auto *p = dyn_cast<PtrTypeExpr>(n)) return infer_vars(p->elem, out);
        if (auto *s = dyn_cast<SliceTypeExpr>(n)) return infer_vars(s->elem, out);
        if (auto *a = dyn_cast<ArrayTypeExpr>(n)) return infer_vars(a->elem, out);
        if (auto *o = dyn_cast<OptionalTypeExpr>(n)) return infer_vars(o->elem, out);
        if (auto *e = dyn_cast<ErrorUnionTypeExpr>(n)) return infer_vars(e->payload, out);
        if (auto *c = dyn_cast<Call>(n))
            for (const Node *a : c->args) infer_vars(a, out);
    }
    Env *lookup_type_env(const NamedType *t) const {
        for (auto &m : W.mods)
            if (Env *e = m->type_env_.lookup(t)) return e;
        return nullptr;
    }
    const VarDecl *instance_ctor(const NamedType *t) const {
        for (auto &m : W.mods)
            for (auto &[k, inst] : m->type_instances_)
                if (inst == t) return cast<VarDecl>(k.first);
        return nullptr;
    }

    // 泛型函数的调用：实参在这里查（字面量不落地、.{ … } 等实例的参数类型定了再查），推断和实例在模板所在的模块里
    hir::Expr *generic_call(Symbol &s, const Call *n, std::vector<hir::Expr *> self_args) {
        auto *f = cast<FnDecl>(s.decl);
        size_t first = self_args.size();
        if (n->args.size() + first > f->params.size()) {
            D.error("S010", n->span, "'" + f->name + "' takes " + std::to_string(f->params.size() - first) + " arguments, got " + std::to_string(n->args.size()));
            return error_expr(n->span);
        }
        std::vector<hir::Expr *> checked(f->params.size(), nullptr);
        std::vector<Binding> fixed(f->params.size());
        for (size_t i = 0; i < first; i++) checked[i] = self_args[i];
        for (size_t k = 0; k < n->args.size(); k++) {
            size_t i = k + first;
            const Param &p = f->params[i];
            const Node *a = n->args[k];
            if (is_type_kw(p.type)) {
                fixed[i].type = resolve_type(a);
            } else if (p.is_comptime) {
                if (!(fixed[i].value = comptime_value(check(a, nullptr), a->span))) return error_expr(n->span);
            } else if ((!isa<AnonInit>(a) || isa<InferTypeExpr>(p.type)) && !isa<EnumLit>(a) && !isa<NullLit>(a) && !isa<Lambda>(a)) {
                checked[i] = check(a, nullptr); // 参数就是 $T 时 .{ … } 自己定类型（元组、编译器造的结构体）
            }
        }
        hir::Function *inst = W.mods[s.owner]->fn_instance(f, nullptr, fixed, checked, n->span);
        if (!inst) return error_expr(n->span);
        if (inst->type && inst->type->ret->kind == TK::meta) return type_fn_result(inst, n->span); // 类型函数：检查时就跑完
        if (wants_paste(inst, n, first)) { // 泛型的 inline fn：带着推出来的绑定贴进来（查过的实参不再查）
            std::vector<hir::Expr *> pre;
            for (size_t i = 0; i < f->params.size(); i++)
                if (!compile_time_param(f->params[i])) pre.push_back(i < first ? nullptr : checked[i]);
            return paste_call(inst, n, self_args, &pre);
        }
        if (n->trailing) {
            D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + inst->display + "' isn't one");
            return error_expr(n->span);
        }
        use(inst);
        std::vector<hir::Expr *> args;
        size_t rt = 0; // 实例里第几个运行时参数（编译期的不传）
        for (size_t i = 0; i < f->params.size(); i++) {
            if (compile_time_param(f->params[i])) continue;
            Type *pt = inst->type->params[rt++];
            if (checked[i]) args.push_back(coerce(checked[i], pt));
            else if (i - first < n->args.size()) args.push_back(expr(n->args[i - first], pt));
            else if (f->params[i].value) args.push_back(W.mods[inst->module]->default_arg(inst, i, pt));
            else {
                D.error("S010", n->span, "'" + f->name + "' needs an argument for '" + f->params[i].name + "'");
                return error_expr(n->span);
            }
        }
        return P.make<hir::Call>(inst->type->ret, n->span, inst, std::move(args));
    }

    // 按绑定造（或者找到已经造过的）泛型函数的实例；owner 是泛型类型的实例时是它的方法
    hir::Function *fn_instance(const FnDecl *f, NamedType *owner, const std::vector<Binding> &fixed, const std::vector<hir::Expr *> &args, Span at) {
        Env env;
        if (owner)
            if (Env *te = type_env_.lookup(owner)) env = *te;
        std::vector<std::string> vars;
        for (const Param &p : f->params) infer_vars(p.type, vars);
        std::set<std::string> var_set(vars.begin(), vars.end());
        Env *outer = env_;
        NamedType *outer_struct = cur_struct_;
        cur_struct_ = owner;
        env_ = &env;
        for (size_t i = 0; i < f->params.size(); i++) {
            const Param &p = f->params[i];
            if (fixed[i].type) env[p.name].type = fixed[i].type;
            else if (fixed[i].value) env[p.name].value = coerce(fixed[i].value, resolve_type(p.type));
        }
        for (size_t i = 0; i < f->params.size(); i++) // 按位置推；第一个实参推不出时后面写 T 的实参也能推
            if (i < args.size() && args[i]) infer(f->params[i].type, args[i]->type, env, var_set);
        // where T: Shape：在调用处查满足没有；记在绑定上（T 没有的方法用接口的默认实现）
        bool unbound = llvm::any_of(vars, [&](const std::string &v) { return !env.count(v); });
        for (const WhereItem &w : f->where) {
            if (unbound) break;
            Type *st = resolve_type(w.subject);
            Type *iface = resolve_type(w.iface);
            auto *it = dyn_cast<InterfaceType>(iface);
            if (!it) {
                if (iface->kind != TK::error) D.error("S027", w.iface->span, "'where' needs an interface, found " + type_name(iface));
                continue;
            }
            std::string why;
            if (st->kind != TK::error && !satisfies(st, it, why)) {
                env_ = outer;
                cur_struct_ = outer_struct;
                D.error("S027", at, why);
                return nullptr;
            }
            if (auto *id = dyn_cast<Ident>(w.subject)) env[id->name].ifaces.push_back(it);
        }
        env_ = outer;
        cur_struct_ = outer_struct;
        std::vector<Binding> key_args;
        for (const std::string &v : vars) {
            if (!env.count(v)) {
                const Param *who = nullptr;
                for (const Param &p : f->params)
                    if (!who && has_infer(p.type)) who = &p;
                for (const Param &p : f->params) {
                    std::vector<std::string> mine;
                    infer_vars(p.type, mine);
                    if (llvm::is_contained(mine, v)) {
                        who = &p;
                        break;
                    }
                }
                D.error("S026", at, "can't infer the type of '" + (who ? who->name.str() : v) + "': give the literal a type, e.g. '3 as i32'");
                return nullptr;
            }
            key_args.push_back(env[v]);
        }
        for (size_t i = 0; i < f->params.size(); i++)
            if (compile_time_param(f->params[i])) key_args.push_back(env[f->params[i].name]);
        auto key = std::make_tuple(static_cast<const Node *>(f), owner, args_text(key_args, true));
        if (auto it = fn_instances_.find(key); it != fn_instances_.end()) return it->second;
        envs_.push_back(std::move(env));
        Env *e = &envs_.back();
        Env *saved = env_;
        env_ = e;
        hir::Function *fn = new_function(f, owner);
        env_ = saved;
        if (!key_args.empty()) {
            fn->symbol += args_text(key_args, true);
            fn->display += args_text(key_args, false);
        }
        fn_env_[fn] = e;
        instance_site_[fn] = at;
        fn_instances_[key] = fn;
        resolve_signature(fn);
        return fn;
    }

    // 参数的默认值：在函数所在的模块里、带着实例的绑定查（syntax.md 第 4 节：调用处补上）
    hir::Expr *default_arg(hir::Function *fn, size_t index, Type *type) {
        Env *outer = env_;
        NamedType *outer_struct = cur_struct_;
        env_ = fn_env_.lookup(fn);
        cur_struct_ = fn->owner;
        hir::Expr *e = expr(fn->decl->params[index].value, type);
        env_ = outer;
        cur_struct_ = outer_struct;
        return e;
    }

    // 类型里的常量、变量、类型别名：在类型所在模块的 Checker 里、带着实例的绑定解析；没有是空
    Symbol *type_member(NamedType *t, StringRef name) {
        auto it = W.members.find(t);
        if (it == W.members.end()) return nullptr;
        auto s = it->second.syms.find(name);
        if (s == it->second.syms.end()) return nullptr;
        W.mods[it->second.unit]->resolve_member(t, s->second);
        return &s->second;
    }

    void resolve_member(NamedType *t, Symbol &s) {
        if (s.state == Symbol::State::done) return;
        if (s.state == Symbol::State::resolving) {
            D.error("S015", s.decl->span, "this declaration depends on itself");
            return;
        }
        s.state = Symbol::State::resolving;
        NamedType *outer = cur_struct_;
        Env *outer_env = env_;
        cur_struct_ = t;
        env_ = type_env_.lookup(t);
        auto *v = cast<VarDecl>(s.decl);
        if (Type *at = v->is_const && !v->type ? alias_type(v->value) : nullptr) {
            s.kind = Symbol::Kind::type;
            s.type = at;
        } else {
            resolve_global(s, t);
        }
        cur_struct_ = outer;
        env_ = outer_env;
        s.state = Symbol::State::done;
    }

    // 一个表达式写的是不是类型（类型别名 const Item = T; 的右边）：是就给出类型，不是给空（不报错）
    Type *alias_type(const Node *n) {
        if (!n) return nullptr;
        switch (n->kind) {
        case NK::ptr_type: case NK::slice_type: case NK::array_type: case NK::optional_type: case NK::error_union_type: case NK::self_type:
            return resolve_type(n);
        case NK::ident: {
            StringRef name = cast<Ident>(n)->name;
            if (Binding *b = bound(name)) return b->type;
            if (Type *t = T.builtin(name)) return t;
            if (find_local(name)) return nullptr;
            if (Symbol *m = member_here(name)) return m->kind == Symbol::Kind::type ? m->type : nullptr;
            Symbol *s = lookup_symbol(name, n->span);
            if (s && s->kind == Symbol::Kind::global) resolve(*s);
            return s && s->kind == Symbol::Kind::type ? resolve_type(n) : nullptr;
        }
        case NK::field: case NK::call: return as_type_name(n);
        default: return nullptr;
        }
    }

    // 没落地的常量按 128 位有符号；有类型的按它的符号扩到 128 位
    static APInt to128(const APInt &v, const Type *t) {
        if (IntType *it = int_repr(t); it && !it->is_signed) return v.zextOrTrunc(128);
        return v.sextOrTrunc(128);
    }

    // enum(u8) { red, green = 5, blue }：写了值的按写的（编译期常量），没写的是上一个加一；不写标签类型时按值的范围选最小的
    void resolve_members(EnumType *et) {
        const ContainerTypeExpr *d = et->decl;
        et->flags = has_type_attr(et, "flags"); // @flags：每个成员是一位（syntax.md 第 7.1 节）
        IntType *tag = nullptr;
        if (d->tag) {
            Type *t = resolve_type(d->tag);
            tag = dyn_cast<IntType>(t);
            if (!tag && t->kind != TK::error) D.error("S002", d->tag->span, "an enum's tag type must be an integer, found " + type_name(t));
            if (tag && et->flags && tag->is_signed) {
                D.error("S018", d->tag->span, "a '@flags' enum's tag must be unsigned, found " + type_name(tag));
                tag = nullptr;
            }
        }
        APInt next(128, 0);
        for (const FieldDecl &f : d->fields) {
            check_name(f.name, f.span, "enum member", false);
            if (f.type) D.error("S002", f.type->span, "an enum member has no type (a union's variants carry values)");
            const std::string *dep = member_attrs(f.attrs, "an enum member");
            APInt v = next;
            if (et->flags) { // 第几个成员就是第几位，不能写值
                if (f.value) D.error("S002", f.value->span, "a '@flags' member has no value: its position is its bit");
                v = APInt(128, 1).shl((unsigned)std::min<size_t>(et->members.size(), 127));
            } else if (f.value) {
                hir::Expr *e = check(f.value, nullptr);
                if (auto c = const_int(e)) v = to128(*c, e->type);
                else if (e->type->kind != TK::error) D.error("S019", f.value->span, "an enum member's value must be a compile-time integer");
            }
            if (et->member_index(f.name) >= 0) {
                D.error("S003", f.span, "'" + f.name + "' is declared twice in '" + et->display + "'");
                continue;
            }
            for (const EnumMember &m : et->members)
                if (m.value == v) {
                    D.error("S003", f.span, "'" + f.name + "' has the same value (" + llvm::toString(v, 10, true) + ") as '" + m.name + "'");
                    break;
                }
            et->members.push_back({f.name.str(), v, f.span, dep});
            next = v + 1;
        }
        if (et->flags) { // 成员最多是标签的位数；不写标签时按个数选
            size_t n = et->members.size();
            if (tag && n > tag->bits) {
                D.error("S007", d->tag->span, "'" + et->display + "' has " + std::to_string(n) + " flags, more than the " + std::to_string(tag->bits) + " bits of " + type_name(tag));
                tag = nullptr;
            }
            if (!tag) {
                if (n > 64) D.error("S007", d->span, "'" + et->display + "' has " + std::to_string(n) + " flags, more than 64");
                tag = T.int_t(n <= 8 ? 8 : n <= 16 ? 16 : n <= 32 ? 32 : 64, false);
            }
            for (EnumMember &m : et->members) m.value = m.value.trunc(tag->bits);
            et->tag = tag;
            return;
        }
        if (!tag) {
            APInt lo(128, 0), hi(128, 0);
            for (const EnumMember &m : et->members) {
                if (m.value.slt(lo)) lo = m.value;
                if (m.value.sgt(hi)) hi = m.value;
            }
            bool sg = lo.isNegative();
            for (u16 bits : {8, 16, 32, 64}) {
                tag = T.int_t(bits, sg);
                if (fits(lo, tag) && fits(hi, tag)) break;
            }
        }
        et->tag = tag ? tag : T.u8_t();
        for (EnumMember &m : et->members) {
            if (tag && !fits(m.value, tag))
                D.error("S007", m.span, "'" + m.name + "' = " + llvm::toString(m.value, 10, true) + " doesn't fit in " + type_name(tag));
            m.value = m.value.trunc(et->tag->bits);
        }
    }

    // union(enum) { circle: f32, none }：变体的载荷类型（没有的是 void）；标签是编译器造的枚举，或者 union(E) 给的枚举（变体和成员一一对应）
    void resolve_variants(UnionType *ut) {
        const ContainerTypeExpr *d = ut->decl;
        EnumType *tag = nullptr;
        if (d->tag) {
            Type *t = resolve_type(d->tag);
            tag = dyn_cast<EnumType>(t);
            if (!tag && t->kind != TK::error) D.error("S002", d->tag->span, "a union's tag must be an enum ('union(enum)' makes one), found " + type_name(t));
        } else if (!d->tag_enum) {
            unsupported(d->span, "untagged unions");
        }
        std::vector<UnionVariant> vars;
        for (const FieldDecl &f : d->fields) {
            check_name(f.name, f.span, "union variant", false);
            bool dup = false;
            for (const UnionVariant &v : vars) dup = dup || v.name == f.name;
            if (dup) {
                D.error("S003", f.span, "'" + f.name + "' is declared twice in '" + ut->display + "'");
                continue;
            }
            if (f.value) D.error("S002", f.value->span, "a union variant has no value; write its payload type: '" + f.name + ": T'");
            for (const Attr &a : f.attrs) attr_misplaced(a, "a union variant");
            Type *pt = T.void_t();
            if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(f.type)) { // rect: struct { w: f32, h: f32 }：变体的载荷能就地写类型
                NamedType *pn = new_named(ce, ut->display + "." + f.name.str());
                resolve_named(pn);
                pt = pn;
            } else if (f.type) {
                pt = resolve_type(f.type);
            }
            if (contains_by_value(pt, ut)) {
                D.error("S015", f.span, "'" + ut->display + "' contains itself by value through variant '" + f.name + "'; use a pointer");
                pt = T.error();
            }
            vars.push_back({f.name.str(), pt, f.span});
        }
        if (tag) {
            // 按枚举成员的顺序排；对不上的报
            std::vector<UnionVariant> ordered;
            for (const EnumMember &m : tag->members) {
                auto it = std::find_if(vars.begin(), vars.end(), [&](const UnionVariant &v) { return v.name == m.name; });
                if (it == vars.end()) {
                    D.error("S021", d->span, "union(" + tag->display + ") doesn't have a variant for '" + m.name + "'");
                    ordered.push_back({m.name, T.void_t(), m.span});
                } else {
                    ordered.push_back(*it);
                }
            }
            for (const UnionVariant &v : vars)
                if (tag->member_index(v.name) < 0) D.error("S012", v.span, "'" + tag->display + "' has no member '" + v.name + "'");
            vars = std::move(ordered);
        } else {
            // 编译器造的标签枚举：成员就是变体，值从 0 起
            tag = T.new_enum();
            tag->display = ut->display + ".Tag";
            tag->name = ut->name + ".Tag";
            tag->span = ut->span;
            tag->state = NamedType::State::resolved;
            size_t n = vars.size();
            tag->tag = T.int_t(n <= 0x100 ? 8 : n <= 0x10000 ? 16 : 32, false);
            for (size_t i = 0; i < n; i++) tag->members.push_back({vars[i].name, APInt(tag->tag->bits, i), vars[i].span});
        }
        ut->tag = tag;
        ut->variants = std::move(vars);
    }

    void resolve_fields(StructType *st) {
        for (const FieldDecl &f : st->decl->fields) {
            if (st->field_index(f.name) >= 0) {
                D.error("S003", f.span, "field '" + f.name + "' is declared twice");
                continue;
            }
            check_name(f.name, f.span, "field", false);
            StructField sf;
            sf.name = f.name.str();
            sf.span = f.span;
            sf.type = resolve_type(f.type);
            if (contains_by_value(sf.type, st)) {
                D.error("S015", f.span, "'" + st->display + "' contains itself by value through field '" + f.name + "'; use a pointer");
                sf.type = T.error();
            }
            for (const Attr &a : f.attrs) {
                if (a.name == "deprecated") sf.deprecated = deprecation(a);
                else if (a.name == "bits") D.error("S025", a.span, "'@bits' was removed: lay bits out with a 'packed struct(u8) { kind: u3, … }'");
                else if (a.name == "align") unsupported(a.span, "'@align' on a field (comes with explicit struct layout)");
                else if (a.name == "delegate") delegates_[st].push_back({st->fields.size(), &a}); // 方法都登记了再生成
                else attr_misplaced(a, "a field");
            }
            st->fields.push_back(sf);
        }
        if (st->decl->packed) packed_layout(st);
        // 默认值：类型都定了再查（默认值里可能用到别的结构体）
        for (size_t i = 0; i < st->decl->fields.size() && i < st->fields.size(); i++) {
            const FieldDecl &f = st->decl->fields[i];
            if (!f.value) continue;
            hir::Expr *e = expr(f.value, st->fields[i].type);
            if (!is_constant(e)) {
                D.error("S019", f.value->span, "a field's default value must be a compile-time constant");
                continue;
            }
            st->fields[i].default_value = e;
        }
    }

    // packed struct(u8)：字段从低位往高位排、一位不差，位数加起来等于底下整数的位数（syntax.md 第 5 节）
    void packed_layout(StructType *st) {
        Type *bt = resolve_type(st->decl->tag);
        auto *it = dyn_cast<IntType>(bt);
        if (!it) {
            if (bt->kind != TK::error) D.error("S002", st->decl->tag->span, "a packed struct's backing type is an integer: 'packed struct(u8)', found " + type_name(bt));
            return;
        }
        unsigned off = 0;
        bool ok = true;
        for (StructField &f : st->fields) {
            unsigned n = packed_bits(f.type);
            if (!n) {
                if (f.type->kind != TK::error) D.error("S002", f.span, "a packed struct's field is an integer, bool, enum or another packed struct; '" + f.name + "' is " + type_name(f.type));
                ok = false;
                continue;
            }
            st->bit_offset.push_back((u16)off);
            off += n;
        }
        if (ok && off != it->bits) {
            D.error("S002", st->decl->tag->span, "the fields of '" + st->display + "' take " + std::to_string(off) + " bits, but its backing " + type_name(it) + " has " + std::to_string(it->bits));
            ok = false;
        }
        if (ok) st->backing = it;
    }
    static unsigned packed_bits(const Type *t) {
        if (auto *i = dyn_cast<IntType>(t)) return i->bits;
        if (t->kind == TK::bool_) return 1;
        if (auto *e = dyn_cast<EnumType>(t)) return e->tag ? e->tag->bits : 0;
        if (auto *s = dyn_cast<StructType>(t); s && s->backing) return s->backing->bits;
        return 0;
    }

    bool contains_by_value(Type *t, NamedType *self) {
        if (t == self) return true;
        if (auto *a = dyn_cast<ArrayType>(t)) return contains_by_value(a->elem, self);
        if (auto *s = dyn_cast<StructType>(t)) {
            if (s->state == NamedType::State::resolving) return false; // 外层正在排的那个：在它自己那里查
            for (auto &f : s->fields)
                if (contains_by_value(f.type, self)) return true;
        }
        if (auto *u = dyn_cast<UnionType>(t)) {
            if (u->state == NamedType::State::resolving) return false;
            for (auto &v : u->variants)
                if (contains_by_value(v.payload, self)) return true;
        }
        return false;
    }

    hir::Function *new_function(const FnDecl *f, NamedType *owner) {
        auto *fn = P.make<hir::Function>();
        fn->decl = f;
        fn->owner = owner;
        fn->span = f->span;
        fn->is_extern = f->is_extern;
        fn->is_export = f->is_export;
        fn->display = owner ? owner->display + "." + f->name.str() : f->name.str();
        fn->symbol = (f->is_extern || f->is_export) ? f->name.str() : symbol_name(f->name, owner);
        fn->module = unit_;
        if (env_) fn_env_[fn] = env_; // 泛型类型实例的方法：查体时要它的绑定
        if (owner)
            if (auto it = type_site_.find(owner); it != type_site_.end()) instance_site_[fn] = it->second;
        if (!f->is_extern && !f->is_export && !is_operator_name(f->name)) // 类型函数（返回 type）和类型一样用 PascalCase
            check_name(f->name, f->name_span, is_type_kw(f->ret) ? "type function" : owner ? "method" : "function", is_type_kw(f->ret));
        P.functions.push_back(fn);
        return fn;
    }

    void resolve_signature(hir::Function *fn) {
        const FnDecl *f = fn->decl;
        NamedType *outer = cur_struct_;
        Env *outer_env = env_;
        cur_struct_ = fn->owner;
        env_ = fn_env_.lookup(fn);
        Type *outer_self = self_type_;
        self_type_ = fn_self_.lookup(fn); // 接口默认实现的实例：Self 是具体的类型
        std::vector<Type *> params;
        bool seen_default = false;
        for (const Param &p : f->params) {
            for (const Attr &a : p.attrs) D.error("S025", a.span, "attributes don't go on parameters");
            if (compile_time_param(p)) continue; // 编译期的参数在实例的绑定里，不传
            if (isa<ContainerTypeExpr>(p.type)) D.error("S005", p.type->span, "an anonymous struct type is only allowed as a function's return type; declare it: 'const Name = struct { … };'");
            Type *t = isa<ContainerTypeExpr>(p.type) ? T.error() : resolve_type(p.type);
            if (p.value) {
                seen_default = true;
                // 默认值在调用处补上，要是编译期常量（syntax.md 第 4 节）；它自己报过错的不再报
                size_t before = D.count();
                hir::Expr *dv = expr(p.value, t);
                if (D.count() == before && dv->type->kind != TK::error && !is_constant(dv))
                    D.error("S024", p.value->span, "a default value must be a compile-time constant (it's filled in at each call)");
            } else if (seen_default) {
                D.error("S024", p.span, "parameters with default values must come last; '" + p.name + "' comes after one");
            }
            if (!f->is_extern && !fn_env_.count(fn)) check_name(p.name, p.span, "parameter", false);
            auto *l = P.make<hir::Local>();
            l->name = p.name.str();
            l->type = t;
            l->span = p.span;
            l->is_param = true;
            l->param_index = (unsigned)params.size();
            fn->params.push_back(l);
            params.push_back(t);
        }
        Type *ret = T.error();
        if (auto *ce = dyn_cast_or_null<ContainerTypeExpr>(f->ret)) { // fn bounds() struct { lo: f32, hi: f32 }：多个返回值（syntax.md 第 4 节）
            NamedType *rt = new_named(ce, fn->display + ".Result");
            resolve_named(rt);
            ret = rt;
        } else if (f->ret) {
            ret = resolve_type(f->ret);
        }
        fn->type = T.function(params, ret);
        cur_struct_ = outer;
        env_ = outer_env;
        self_type_ = outer_self;
        fn_attrs(fn, f);
        if (f->is_inline) fn->inline_ = hir::Function::Inline::always; // 不带尾随块调就是内联的普通函数（带的在调用处贴）
        if (f->is_extern || fn->is_export) {
            // C 的调用约定：这一批只有标量（结构体、切片怎么传要按 clang 算，第五批）
            auto scalar = [](Type *t) { return t->is_int() || t->is_float() || t->kind == TK::bool_ || t->kind == TK::pointer || t->kind == TK::void_ || t->kind == TK::error; };
            bool ok = scalar(ret);
            for (Type *t : params) ok = ok && scalar(t);
            if (!ok) D.error("S005", f->name_span, "passing structs or slices to / from C is not supported yet (comes in batch 5)");
        }
        if (f->is_extern) {
            if (f->body && !isa<Unsupported>(f->body)) D.error("S002", f->body->span, "an extern function has no body");
        } else if (!f->body) {
            D.error("P001", f->name_span, "the function '" + f->name + "' needs a body");
        } else {
            bodies_.push_back(fn);
        }
    }

    // 全局变量；owner 不为空时是类型里的（符号名是 类型.名字，泛型类型每个实例一份）
    void resolve_global(Symbol &s, NamedType *owner) {
        auto *v = cast<VarDecl>(s.decl);
        auto *g = P.make<hir::Global>();
        g->name = v->name.str();
        g->symbol = v->is_extern ? v->name.str() : symbol_name(v->name, owner);
        g->is_mut = !v->is_const;
        g->is_threadlocal = v->is_threadlocal;
        g->span = v->span;
        g->module = unit_;
        s.global = g;
        global_attrs(g, v);
        Type *t = v->type ? resolve_type(v->type) : nullptr;
        if (!v->value) {
            D.error("S019", v->name_span, "a global needs an initial value (write '= undefined' to leave it zeroed)");
            g->type = t ? t : T.error();
            P.globals.push_back(g);
            return;
        }
        if (isa<UndefinedLit>(v->value)) {
            if (!t) D.error("S006", v->value->span, "'undefined' needs a type: write 'var x: T = undefined;'");
            g->type = t ? t : T.error();
            P.globals.push_back(g);
            return;
        }
        hir::Expr *e = expr(v->value, t);
        if (!t) {
            t = e->type;
            if (t->is_untyped()) {
                D.error("S006", v->value->span, "this literal has no type to land on; write it: 'const " + v->name + ": i32 = …'");
                t = T.error();
            }
        }
        if (!is_constant(e) && e->type->kind != TK::error) {
            // 别的常量算出来的（const m = n * 2）编译期直接算；要调函数的得写 comptime（显式，看代码就知道哪里在编译时跑）
            if (calls_function(e)) D.error("S019", v->value->span, "a global's initial value is computed when compiling: to run a function then, write 'comptime f(…)'");
            else if (hir::Expr *folded = fold(e, v->value->span)) e = folded;
            else D.error("S019", v->value->span, "a global's initial value must be a compile-time constant");
        }
        g->type = t;
        g->init = e;
        P.globals.push_back(g);
    }

    // ------------------------------------------------------------ 类型

    Type *resolve_type(const Node *n) {
        if (!n) return T.error();
        switch (n->kind) {
        case NK::ident: {
            StringRef name = cast<Ident>(n)->name;
            if (find_local(name)) return value_type(n); // inline for 的捕获、类型函数里的 type 变量
            if (Binding *b = bound(name)) { // 泛型实例里的 T
                if (b->type) return b->type;
                D.error("S018", n->span, "'" + name + "' is a compile-time value, not a type");
                return T.error();
            }
            if (Type *b = T.builtin(name)) return b;
            if (Symbol *m = member_here(name); m && m->kind == Symbol::Kind::type) return m->type; // const Item = T;
            if (Symbol *s = lookup_symbol(name, n->span)) {
                if (s->kind == Symbol::Kind::global) resolve(*s); // 可能是类型的别名
                if (s->kind == Symbol::Kind::type) {
                    resolve(*s);
                    if (s->type) deprecated_use(deprecated_decl(s->type), name, n->span);
                    return s->type ? s->type : T.error();
                }
                if (s->kind == Symbol::Kind::alias) return T.error(); // 指不到的 import（报过了）
                if (s->kind == Symbol::Kind::ctor) {
                    D.error("S026", n->span, "'" + name + "' is generic: give its parameters, e.g. '" + name + "(…)'");
                    return T.error();
                }
                D.error("S018", n->span, "'" + name + "' is not a type");
                return T.error();
            }
            D.error("S001", n->span, "unknown type '" + name + "'");
            return T.error();
        }
        case NK::infer_type: {
            if (Binding *b = bound(cast<InferTypeExpr>(n)->name); b && b->type) return b->type;
            D.error("S026", n->span, "'$" + cast<InferTypeExpr>(n)->name + "' only goes in a generic function's parameter types");
            return T.error();
        }
        case NK::call: { // List(u32)：类型构造器的实例
            auto *c = cast<Call>(n);
            if (Symbol *s = ctor_symbol(c->callee)) return instantiate_type(*s, c->args, n->span);
            if (Symbol *s = type_fn_symbol(c->callee)) return type_of_value(generic_call(*s, c, {}), n->span); // Partial(Style)：类型函数
            D.error("S018", n->span, "a type was expected here");
            return T.error();
        }
        case NK::builtin_call: {
            auto *b = cast<BuiltinCall>(n);
            if (b->args.empty() && b->name == "StructField") return struct_field_type();
            if (b->args.empty() && b->name == "EnumField") return T.enum_field_t();
            return value_type(n);
        }
        case NK::self_type:
            if (self_type_) return self_type_; // 接口的签名、默认实现里：具体的类型
            if (cur_struct_) return cur_struct_;
            D.error("S018", n->span, "'Self' is only valid inside a struct");
            return T.error();
        case NK::ptr_type: {
            auto *p = cast<PtrTypeExpr>(n);
            if (auto *ft = dyn_cast<FnTypeExpr>(p->elem); ft && !ft->closure) return T.pointer(fn_sig(ft), false, false); // *fn (A) R：C 的函数指针
            return T.pointer(resolve_type(p->elem), p->is_const, p->many);
        }
        case NK::fn_type: {
            auto *ft = cast<FnTypeExpr>(n);
            if (!ft->closure) {
                D.error("S018", n->span, "a function type is written '*fn (…) R' (a C function pointer) or 'Fn(…) R' (a function with its context)");
                return T.error();
            }
            return T.closure(fn_sig(ft));
        }
        case NK::slice_type: {
            auto *s = cast<SliceTypeExpr>(n);
            return T.slice(resolve_type(s->elem), s->is_const);
        }
        case NK::array_type: {
            auto *a = cast<ArrayTypeExpr>(n);
            Type *elem = resolve_type(a->elem);
            if (auto *id = dyn_cast<Ident>(a->len); id && id->name == "_") {
                D.error("S002", a->len->span, "'[_]T' takes its length from an array literal: write '[_]T{ … }', or give the length");
                return T.error();
            }
            hir::Expr *len = expr(a->len, T.usize());
            std::optional<APInt> v = const_int(len);
            if (!v && len->type->kind != TK::error && !calls_function(len))
                if (hir::Expr *folded = fold(len, a->len->span)) v = const_int(folded); // [m]u8：m 是常量算出来的
            if (!v) {
                D.error("S019", a->len->span, "an array length must be a compile-time constant");
                return T.error();
            }
            return T.array(elem, v->getZExtValue());
        }
        case NK::optional_type: {
            Type *e = resolve_type(cast<OptionalTypeExpr>(n)->elem);
            if (e->kind == TK::error) return e;
            if (e->kind == TK::void_ || e->kind == TK::noreturn) {
                D.error("S002", n->span, "'?" + type_name(e) + "' isn't a type: an optional needs a value type");
                return T.error();
            }
            return T.optional(e);
        }
        case NK::container_type:
            D.error("S005", n->span, "an anonymous struct type is only allowed as a function's return type (or a union variant's payload); declare it: 'const Name = struct { … };'");
            return T.error();
        case NK::distinct_type: D.error("S005", n->span, "'distinct' declares a type: write 'const Name = distinct T;'"); return T.error();
        case NK::error_set_type: {
            auto *es = cast<ErrorSetExpr>(n);
            std::string display = "error{";
            for (size_t i = 0; i < es->names.size(); i++) display += (i ? ", " : "") + es->names[i].str();
            return error_set(es, display + "}");
        }
        case NK::error_union_type: {
            // E!T；!T 是"任何错误"
            auto *u = cast<ErrorUnionTypeExpr>(n);
            ErrorSetType *set = T.any_error();
            if (u->set) {
                Type *s = resolve_type(u->set);
                if (auto *es = dyn_cast<ErrorSetType>(s)) set = es;
                else if (s->kind != TK::error) D.error("S002", u->set->span, "'E!T' needs an error set before '!', found " + type_name(s));
            }
            Type *p = resolve_type(u->payload);
            if (p->kind == TK::error) return p;
            if (p->kind == TK::noreturn || isa<ErrorUnionType>(p) || isa<ErrorSetType>(p)) {
                D.error("S002", u->payload->span, "'!" + type_name(p) + "' isn't a type: an error union carries a value (or void)");
                return T.error();
            }
            return T.error_union(set, p);
        }
        case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return T.error();
        case NK::error_node: return T.error();
        case NK::field: {
            // geo.Vec2：别的模块 pub 的类型；Pool(u8).Item：类型里的类型别名
            auto *f = cast<Field>(n);
            if (Symbol *m = module_named(f->base)) {
                Symbol *s = module_member(*m, f->base, f->name, f->name_span);
                if (!s) return T.error();
                if (s->kind == Symbol::Kind::type && s->type) return s->type;
                if (s->kind == Symbol::Kind::ctor) {
                    D.error("S026", n->span, "'" + f->name + "' is generic: give its parameters, e.g. '" + f->name + "(…)'");
                    return T.error();
                }
                D.error("S018", n->span, "'" + f->name + "' is not a type");
                return T.error();
            }
            if (Type *bt = as_type_name(f->base)) {
                auto *nt = dyn_cast<NamedType>(bt);
                if (Symbol *m = nt ? type_member(nt, f->name) : nullptr; m && m->kind == Symbol::Kind::type) return m->type;
                if (bt->kind != TK::error) D.error("S018", n->span, "'" + type_name(bt) + "' has no type named '" + f->name + "'");
                return T.error();
            }
            return value_type(n); // f.type：编译期的类型值
        }
        default: D.error("S018", n->span, "a type was expected here"); return T.error();
        }
    }

    // ------------------------------------------------------------ 常量

    static bool is_constant(const hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::int_const: case hir::EK::float_const: case hir::EK::bool_const: case hir::EK::str_const: case hir::EK::undef: case hir::EK::type_value: return true;
        case hir::EK::struct_init:
            for (auto *f : cast<hir::StructInit>(e)->fields)
                if (!is_constant(f)) return false;
            return true;
        case hir::EK::array_init:
            for (auto *f : cast<hir::ArrayInit>(e)->elems)
                if (!is_constant(f)) return false;
            return true;
        case hir::EK::union_init: {
            auto *u = cast<hir::UnionInit>(e);
            return !u->payload || is_constant(u->payload);
        }
        case hir::EK::opt_none: case hir::EK::error_const: return true;
        case hir::EK::opt_wrap: return is_constant(cast<hir::OptWrap>(e)->value);
        case hir::EK::cast: {
            auto *c = cast<hir::Cast>(e);
            return c->cast == hir::CastKind::int_resize && is_constant(c->value) && c->value->kind == hir::EK::int_const;
        }
        default: return false;
        }
    }

    std::optional<APInt> const_int(const hir::Expr *e) {
        if (auto *c = dyn_cast<hir::IntConst>(e)) return c->value;
        if (auto *g = dyn_cast<hir::GlobalRef>(e))
            if (!g->global->is_mut && g->global->init) return const_int(g->global->init);
        if (auto *c = dyn_cast<hir::Cast>(e))
            if (c->cast == hir::CastKind::int_resize) {
                if (auto v = const_int(c->value)) {
                    auto *it = cast<IntType>(c->type);
                    return it->is_signed ? v->sextOrTrunc(it->bits) : v->zextOrTrunc(it->bits);
                }
            }
        return std::nullopt;
    }

    // 没落地的整数常量是 128 位有符号的；比较放到 129 位上做（u128 的最大值在 128 位有符号里放不下）
    static APInt min_of(const IntType *t) {
        return t->is_signed ? APInt::getSignedMinValue(t->bits).sext(129) : APInt(129, 0);
    }
    static APInt max_of(const IntType *t) {
        return t->is_signed ? APInt::getSignedMaxValue(t->bits).sext(129) : APInt::getMaxValue(t->bits).zext(129);
    }
    static bool fits(const APInt &v128, const IntType *t) {
        APInt v = v128.sext(129);
        return v.sge(min_of(t)) && v.sle(max_of(t));
    }

    // ------------------------------------------------------------ 转换

    // 不丢信息的整数加宽（syntax.md 第 2.2 节）：同符号变宽；无符号到更宽的有符号
    static bool int_widens(const IntType *from, const IntType *to) {
        if (from->is_signed == to->is_signed) return to->bits >= from->bits;
        return !from->is_signed && to->is_signed && to->bits > from->bits;
    }
    // 整数到浮点不丢精度：数值的位数放得进尾数（f32 24 位、f64 53 位）
    static bool int_fits_float(const IntType *from, const FloatType *to) {
        unsigned magnitude = from->is_signed ? from->bits - 1u : from->bits;
        return magnitude <= (to->bits == 32 ? 24u : 53u);
    }

    hir::Expr *coerce(hir::Expr *e, Type *to) {
        if (!to || e->type == to || to->kind == TK::error || e->type->kind == TK::error) return e;
        if (to->kind == TK::anyval) return e; // #StructField 的 .default：什么值都行（造类型时落到字段的类型上）
        Type *from = e->type;
        if (from->kind == TK::noreturn) return e;
        if ((from->distinct || to->distinct) && !from->is_untyped()) { // distinct 类型不和别的混（字面量能落上去）
            D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from) + ": a distinct type doesn't mix with others (convert with 'as')");
            return P.make<hir::Undef>(T.error(), e->span);
        }
        if (auto *ts = dyn_cast<ErrorSetType>(to); ts && isa<ErrorSetType>(from)) {
            // 错误集 → 装得下它的错误集
            auto *fs = cast<ErrorSetType>(from);
            if (fs->subset_of(ts)) return P.make<hir::Cast>(to, e->span, hir::CastKind::error_set, e, false);
            std::string missing;
            unsigned n = 0;
            for (const std::string &nm : fs->names)
                if (!ts->has(nm)) missing += (n++ ? ", " : "") + std::string("error.") + nm;
            if (fs->any) missing = "any error", n = 1;
            D.error("S002", e->span, missing + (n == 1 ? " is" : " are") + " not in " + type_name(to));
            return P.make<hir::Undef>(T.error(), e->span);
        }
        if (auto *tu = dyn_cast<ErrorUnionType>(to)) {
            if (auto *fu = dyn_cast<ErrorUnionType>(from)) {
                // E1!T → E2!T：值一样、错误装得下
                if (fu->payload == tu->payload) {
                    hir::Expr *c = coerce(P.make<hir::Undef>(fu->set, e->span), tu->set); // 只为了照错误集的说法报
                    if (c->type->kind == TK::error) return c;
                    return P.make<hir::Cast>(to, e->span, hir::CastKind::error_set, e, false);
                }
                D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from));
                return P.make<hir::Undef>(T.error(), e->span);
            }
            if (isa<ErrorSetType>(from)) { // return error.x
                hir::Expr *c = coerce(e, tu->set);
                if (c->type->kind == TK::error) return c;
                return P.make<hir::ErrWrapErr>(to, e->span, c);
            }
            hir::Expr *inner = coerce(e, tu->payload); // T → E!T
            if (inner->type->kind == TK::error) return inner;
            return P.make<hir::ErrWrapOk>(to, e->span, inner);
        }
        if (auto *ot = dyn_cast<OptionalType>(to)) {
            if (auto *fo = dyn_cast<OptionalType>(from)) {
                // ?*T → ?*const T
                auto *fp = dyn_cast<PointerType>(fo->elem), *tp = dyn_cast<PointerType>(ot->elem);
                if (fp && tp && fp->elem == tp->elem && fp->many == tp->many && tp->is_const && !fp->is_const)
                    return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
                D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from));
                return P.make<hir::Undef>(T.error(), e->span);
            }
            hir::Expr *inner = coerce(e, ot->elem); // T → ?T：先落到 T 上再包
            if (inner->type->kind == TK::error) return inner;
            return P.make<hir::OptWrap>(to, e->span, inner);
        }
        if (from->kind == TK::untyped_int) {
            APInt v = cast<hir::IntConst>(e)->value;
            if (auto *it = dyn_cast<IntType>(to)) {
                if (!fits(v, it)) {
                    D.error("S007", e->span, "the constant " + llvm::toString(v, 10, true) + " doesn't fit in " + type_name(to));
                    return P.make<hir::IntConst>(T.error(), e->span, v);
                }
                return P.make<hir::IntConst>(to, e->span, v.sextOrTrunc(it->bits));
            }
            if (auto *ft = dyn_cast<FloatType>(to)) return P.make<hir::FloatConst>(ft, e->span, (double)v.getSExtValue());
        }
        if (from->kind == TK::untyped_float) {
            if (auto *ft = dyn_cast<FloatType>(to)) return P.make<hir::FloatConst>(ft, e->span, cast<hir::FloatConst>(e)->value);
        }
        if (auto *fi = dyn_cast<IntType>(from)) {
            if (auto *ti = dyn_cast<IntType>(to); ti && int_widens(fi, ti))
                return P.make<hir::Cast>(to, e->span, hir::CastKind::int_resize, e, false);
            if (auto *tf = dyn_cast<FloatType>(to); tf && int_fits_float(fi, tf))
                return P.make<hir::Cast>(to, e->span, hir::CastKind::int_to_float, e, false);
        }
        if (auto *ff = dyn_cast<FloatType>(from))
            if (auto *tf = dyn_cast<FloatType>(to); tf && tf->bits > ff->bits)
                return P.make<hir::Cast>(to, e->span, hir::CastKind::float_resize, e, false);
        if (auto *fp = dyn_cast<PointerType>(from)) {
            // *T → *const T
            if (auto *tp = dyn_cast<PointerType>(to); tp && tp->elem == fp->elem && tp->many == fp->many && tp->is_const && !fp->is_const)
                return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
            // *[N]T → []T / []const T
            if (auto *ts = dyn_cast<SliceType>(to); ts && !fp->many)
                if (auto *arr = dyn_cast<ArrayType>(fp->elem); arr && arr->elem == ts->elem && (ts->is_const || !fp->is_const))
                    return P.make<hir::Cast>(to, e->span, hir::CastKind::array_ptr_to_slice, e, false);
        }
        if (auto *fs = dyn_cast<SliceType>(from))
            if (auto *ts = dyn_cast<SliceType>(to); ts && ts->elem == fs->elem && ts->is_const && !fs->is_const)
                return P.make<hir::Cast>(to, e->span, hir::CastKind::slice_to_const, e, false);
        std::string hint;
        if (from->is_int() && to->is_int()) hint = " (narrowing or changing the sign needs 'as')";
        else if (from->is_numeric() && to->is_numeric()) hint = " (convert with 'as')";
        D.error("S002", e->span, "expected " + type_name(to) + ", found " + type_name(from) + hint);
        return P.make<hir::Undef>(T.error(), e->span);
    }

    // 二元运算两边落到同一个类型上（字面量跟着另一边；同符号的窄的加宽）
    bool unify(hir::Expr *&a, hir::Expr *&b, Span op_span) {
        Type *ta = a->type, *tb = b->type;
        if (ta->kind == TK::error || tb->kind == TK::error) return false;
        if (ta == tb) return true;
        if (ta->kind == TK::noreturn || tb->kind == TK::noreturn) return true; // 走不到后面的一边不给值：类型是另一边的（unified_type）
        if ((ta->distinct || tb->distinct) && !ta->is_untyped() && !tb->is_untyped()) {
            D.error("S002", op_span, "this mixes " + type_name(ta) + " and " + type_name(tb) + " (a distinct type doesn't mix with others; convert one with 'as')");
            return false;
        }
        if (auto *sa = dyn_cast<ErrorSetType>(ta), *sb = dyn_cast<ErrorSetType>(tb); sa && sb) {
            // e == error.x：小的落到大的上（不在里面的由 coerce 报）
            if (sa->subset_of(sb) && !sb->subset_of(sa)) a = coerce(a, tb);
            else b = coerce(b, ta);
            return a->type->kind != TK::error && b->type->kind != TK::error;
        }
        if (ta->is_untyped() && tb->is_untyped()) {
            if (ta->kind == TK::untyped_int) a = P.make<hir::FloatConst>(T.untyped_float(), a->span, (double)cast<hir::IntConst>(a)->value.getSExtValue());
            else b = P.make<hir::FloatConst>(T.untyped_float(), b->span, (double)cast<hir::IntConst>(b)->value.getSExtValue());
            return true;
        }
        if (ta->is_untyped()) {
            a = coerce(a, tb);
            return a->type->kind != TK::error;
        }
        if (tb->is_untyped()) {
            b = coerce(b, ta);
            return b->type->kind != TK::error;
        }
        if (auto *sa = dyn_cast<SliceType>(ta), *sb = dyn_cast<SliceType>(tb); sa && sb && sa->elem == sb->elem) {
            // []u8 和 []const u8：落到 const 的上
            if (sa->is_const) b = coerce(b, ta);
            else a = coerce(a, tb);
            return true;
        }
        // 切片和指向数组的指针（word == &buf）：指针转成切片（同传参）
        auto array_ptr_of = [](Type *p, SliceType *s) {
            auto *pt = dyn_cast<PointerType>(p);
            auto *at = pt && !pt->many ? dyn_cast<ArrayType>(pt->elem) : nullptr;
            return at && at->elem == s->elem;
        };
        if (auto *sa = dyn_cast<SliceType>(ta); sa && array_ptr_of(tb, sa)) {
            b = coerce(b, ta);
            return b->type->kind != TK::error;
        }
        if (auto *sb = dyn_cast<SliceType>(tb); sb && array_ptr_of(ta, sb)) {
            a = coerce(a, tb);
            return a->type->kind != TK::error;
        }
        auto *ia = dyn_cast<IntType>(ta), *ib = dyn_cast<IntType>(tb);
        if (ia && ib) {
            if (ia->is_signed != ib->is_signed) {
                D.error("S008", op_span, "signed and unsigned integers don't mix (" + type_name(ta) + " and " + type_name(tb) + "); convert one side with 'as'");
                return false;
            }
            if (ia->bits >= ib->bits) b = coerce(b, ta);
            else a = coerce(a, tb);
            return true;
        }
        auto *fa = dyn_cast<FloatType>(ta), *fb = dyn_cast<FloatType>(tb);
        if (fa && fb) {
            if (fa->bits >= fb->bits) b = coerce(b, ta);
            else a = coerce(a, tb);
            return true;
        }
        D.error("S002", op_span, "the two sides have different types: " + type_name(ta) + " and " + type_name(tb));
        return false;
    }

    // 两边 unify 过以后的类型：一边走不到后面（noreturn）时是另一边的
    static Type *unified_type(const hir::Expr *a, const hir::Expr *b) { return a->type->kind == TK::noreturn ? b->type : a->type; }

    // ------------------------------------------------------------ 位置（能赋值、能取地址的）

    static bool is_place(const hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::local: case hir::EK::global: case hir::EK::deref: return true;
        case hir::EK::field: return is_place(cast<hir::FieldRef>(e)->base);
        case hir::EK::payload: return is_place(cast<hir::PayloadRef>(e)->base);
        case hir::EK::opt_value: {
            auto *ov = cast<hir::OptValue>(e);
            return !cast<OptionalType>(ov->opt->type)->is_pointer() && is_place(ov->opt);
        }
        case hir::EK::index: {
            auto *i = cast<hir::IndexRef>(e);
            return !isa<ArrayType>(i->base->type) || is_place(i->base);
        }
        default: return false;
        }
    }
    static bool is_mutable(const hir::Expr *e) {
        switch (e->kind) {
        case hir::EK::local: return cast<hir::LocalRef>(e)->local->is_mut;
        case hir::EK::global: return cast<hir::GlobalRef>(e)->global->is_mut;
        case hir::EK::deref: return !cast<PointerType>(cast<hir::Deref>(e)->ptr->type)->is_const;
        case hir::EK::field: return is_mutable(cast<hir::FieldRef>(e)->base);
        case hir::EK::payload: return is_mutable(cast<hir::PayloadRef>(e)->base);
        case hir::EK::opt_value: return is_mutable(cast<hir::OptValue>(e)->opt);
        case hir::EK::index: {
            auto *i = cast<hir::IndexRef>(e);
            if (auto *s = dyn_cast<SliceType>(i->base->type)) return !s->is_const;
            if (auto *p = dyn_cast<PointerType>(i->base->type)) return !p->is_const;
            return is_mutable(i->base);
        }
        default: return false;
        }
    }

    hir::Expr *addr_of(hir::Expr *place, Span span) {
        return P.make<hir::AddrOf>(T.pointer(place->type, !is_mutable(place)), span, place);
    }

    // ------------------------------------------------------------ 局部变量的作用域

    hir::Local *find_local(StringRef name) {
        for (auto it = scopes_.rbegin(); it != scopes_.rend(); ++it) {
            auto f = it->find(name);
            if (f != it->end()) return f->second;
        }
        return nullptr;
    }

    hir::Local *declare_local(StringRef name, Span span, Type *type, bool is_mut) {
        auto *l = P.make<hir::Local>();
        l->name = name.str();
        l->span = span;
        l->type = type;
        l->is_mut = is_mut;
        if (!frames_.empty()) local_frames_[l] = (unsigned)frames_.size(); // lambda 里声明的
        if (name == "_") return l;
        check_name(name, span, "variable", false);
        fn_locals_.push_back(l);
        if (hir::Local *prev = find_local(name)) {
            D.error("S003", span, "'" + name + "' shadows another local; give it another name");
            D.note(prev->span, "the other one is here");
        } else if (Symbol *s = own_symbol(name); s && s->kind != Symbol::Kind::std_module) {
            D.error("S003", span, "'" + name + "' shadows a declaration of this module; give it another name");
        }
        scopes_.back()[name] = l;
        return l;
    }

    hir::Local *hidden_local(StringRef name, Type *type, Span span, bool is_mut) {
        auto *l = P.make<hir::Local>();
        l->name = name.str();
        l->type = type;
        l->span = span;
        l->is_mut = is_mut;
        l->hidden = true;
        return l;
    }

    // ------------------------------------------------------------ 函数体和语句

    void check_body(hir::Function *fn) {
        if (fn->body) return; // 编译期求值调到时已经查过了
        body_errors_ = D.errors();
        size_t first_diag = D.count();
        env_ = fn_env_.lookup(fn);
        self_type_ = fn_self_.lookup(fn);
        iface_ctx_ = fn_iface_.lookup(fn);
        // 同一个模板的别的实例不再报警告（第一个实例报过了）
        quiet_warnings_ = (env_ || self_type_) && !warned_templates_.insert(fn->decl).second;
        unsigned errs = D.errors();
        check_body_inner(fn);
        fn->has_errors = D.errors() > errs;
        quiet_warnings_ = false;
        env_ = nullptr;
        self_type_ = nullptr;
        iface_ctx_ = nullptr;
        if (auto it = instance_site_.find(fn); it != instance_site_.end() && D.count() > first_diag)
            D.note_since(first_diag, it->second, "in the instance '" + fn->display + "' made here");
    }

    void check_body_inner(hir::Function *fn) {
        cur_fn_ = fn;
        cur_struct_ = fn->owner;
        scopes_.clear();
        scopes_.emplace_back();
        for (hir::Local *p : fn->params) {
            if (p->name == "_") continue;
            if (scopes_.back().count(p->name)) D.error("S003", p->span, "parameter '" + p->name + "' is declared twice");
            else if (Symbol *s = own_symbol(p->name); s && s->kind != Symbol::Kind::std_module)
                D.error("S003", p->span, "parameter '" + p->name + "' shadows a declaration of this module; give it another name");
            scopes_.back()[p->name] = p;
        }
        const FnDecl *f = fn->decl;
        Type *ret = fn->type->ret;
        auto *body = P.make<hir::Block>(f->body->span);
        if (f->is_arrow) {
            hir::Expr *v = expr(f->body, ret->kind == TK::void_ ? nullptr : ret);
            if (ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(f->body->span, v));
            else body->stmts.push_back(make_return(f->body->span, v));
        } else {
            push_stmts(body, cast<Block>(f->body)->stmts);
        }
        fn->body = body;
        finish_body(fn, f->body->span, f->name);
    }

    // test "名字" { … } / 表测试：体前面绑上 cases[第几组] 的捕获
    void check_test(hir::Function *fn, const TestDecl *t, size_t index) {
        body_errors_ = D.errors();
        cur_fn_ = fn;
        cur_struct_ = nullptr;
        scopes_.clear();
        scopes_.emplace_back();
        auto *body = P.make<hir::Block>(t->body->span);
        if (t->table) P.tests[index].cases = table_case(fn, t->table, body);
        if (auto *b = dyn_cast<Block>(t->body)) {
            push_stmts(body, b->stmts);
        } else {
            push_stmt(body, t->body);
        }
        fn->body = body;
        finish_body(fn, t->body->span, fn->display);
    }

    // 表测试的头 for (cases) |c|：cases 是数组或者指向数组的指针（组数编译期就知道，build.md 第 3 节），
    // 捕获同 for 的（|c|、|*c|、解构）；返回组数
    u32 table_case(hir::Function *fn, const For *f, hir::Block *body) {
        auto fail = [&] {
            for (const Capture &c : f->captures) declare_failed(c);
            return 0u;
        };
        if (f->operands.size() != 1 || f->captures.size() != 1 || isa<Range>(f->operands[0])) {
            D.error("S002", f->span, "a table test takes one array of cases and one capture: 'test \"…\" for (cases) |c| { … }'");
            return fail();
        }
        hir::Expr *xs = check(f->operands[0], nullptr);
        Type *t = xs->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
            xs = P.make<hir::Deref>(p->elem, xs->span, xs);
            t = p->elem;
        }
        auto *at = dyn_cast<ArrayType>(t);
        if (!at) {
            if (t->kind != TK::error)
                D.error("S002", f->operands[0]->span, "a table test needs an array of cases (its length is known when compiling), found " + type_name(xs->type));
            return fail();
        }
        if (!is_place(xs)) {
            hir::Local *tmp = hidden_local("__cases", at, xs->span, false);
            body->stmts.push_back(P.make<hir::VarStmt>(xs->span, tmp, xs));
            xs = P.make<hir::LocalRef>(xs->span, tmp);
        }
        const Capture &c = f->captures[0];
        hir::Expr *v = P.make<hir::IndexRef>(at->elem, c.span, xs, P.make<hir::LocalRef>(c.span, fn->params[0]), false); // 运行时只给 0..组数
        if (c.by_ref && !c.destructure) v = addr_of(v, c.span);
        bind_capture(c, v, body);
        return (u32)at->len;
    }

    // 函数体查完：!void 走到末尾补上没错的 return，别的走得到末尾时报错；有 scope 变量的查交出去的路径
    void finish_body(hir::Function *fn, Span body_span, StringRef name) {
        hir::Block *body = fn->body;
        Type *ret = fn->type->ret;
        auto *reu = dyn_cast<ErrorUnionType>(ret);
        bool void_err = reu && reu->payload->kind == TK::void_;
        Span end = body_span;
        end.begin = end.end > 0 ? end.end - 1 : end.end;
        if (void_err && !terminates(body)) body->stmts.push_back(P.make<hir::ReturnStmt>(end, P.make<hir::ErrWrapOk>(reu, end, nullptr)));
        if (ret->kind != TK::void_ && ret->kind != TK::error && !void_err && !terminates(body)) {
            if (ret->kind == TK::noreturn) D.error("S014", end, "a noreturn function must not reach its end");
            else D.error("S014", end, "'" + name + "' returns " + type_name(ret) + " but this path reaches the end without 'return'");
        }
        if (has_scope_) check_handover(P, *fn, D);
        warn_locals(fn);
        has_scope_ = false;
        pending_takes_.clear();
        scopes_.clear();
        cur_fn_ = nullptr;
    }

    // 没用到的局部变量和参数（S103；_ 开头的、_ = x; 过的不算）、有 deinit 却没释放也没交出去的局部变量（S106）
    void warn_locals(hir::Function *fn) {
        if (D.errors() > body_errors_) { // 有错的函数不报：出错的表达式里用到的变量没记上，报了是连着的假警告
            fn_locals_.clear();
            owned_locals_.clear();
            return;
        }
        auto unused = [&](hir::Local *l, const char *what) {
            // scope 变量块结束时 deinit 就是它的用处（scope lock = m.lock(); 这样的守卫）
            if (l->used || l->is_scope || l->hidden || l->name.empty() || l->name[0] == '_' || l->type->kind == TK::error) return;
            warn("S103", l->span, std::string(what) + "'" + l->name + "' is never used (write '_ = " + l->name + ";', or name it '_" + l->name + "' if that's on purpose)");
        };
        for (hir::Local *p : fn->params) unused(p, "parameter ");
        for (hir::Local *l : fn_locals_) unused(l, "");
        for (hir::Local *l : owned_locals_) {
            if (!l->used || l->released || l->is_scope) continue;
            warn("S106", l->span, "'" + l->name + "' has a 'deinit' but is never released: declare it with 'scope', add 'defer " + l->name +
                                          ".deinit()', or hand it over");
        }
        fn_locals_.clear();
        owned_locals_.clear();
    }

    // 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查
    void push_stmts(hir::Block *b, llvm::ArrayRef<Node *> stmts) {
        bool dead = false;
        for (Node *s : stmts) {
            if (!dead && !b->stmts.empty() && diverges(b->stmts.back())) {
                warn("S104", s->span, "this code is never reached");
                dead = true;
            }
            push_stmt(b, s);
        }
    }

    void push_stmt(hir::Block *b, const Node *n) {
        if (auto *v = dyn_cast<VarDecl>(n); v && v->is_scope) return scope_var(b, v); // 变量和它的 deinit 都登记在这一层
        if (auto *v = dyn_cast<VarDecl>(n); v && v->pattern) return destructure_var(b, v); // 拆出来的变量登记在这一层
        if (hir::Stmt *s = stmt(n)) b->stmts.push_back(s);
    }

    // scope x = e; / scope(a, b) x: T = e;：变量加上块结束时调的 x.deinit(a, b)（syntax.md 第 10.1 节）。
    // 就是声明时绑定的 defer，实参在出口处才算；交出去的路上不跑（handover.cpp）
    void scope_var(hir::Block *out, const VarDecl *v) {
        size_t takes = pending_takes_.size();
        auto *var = cast<hir::VarStmt>(local_var(v));
        pending_takes_.resize(takes);
        out->stmts.push_back(var);
        hir::Local *l = var->local;
        l->is_mut = true; // deinit 拿 *T
        l->is_scope = true;
        has_scope_ = true;
        if (v->value && isa<UndefinedLit>(v->value)) {
            D.error("S022", v->value->span, "a scope variable is released at the end of its block, so it needs a real value");
            return;
        }
        if (l->type->kind == TK::error) return;
        auto *nt = dyn_cast<NamedType>(l->type);
        auto it = nt ? nt->methods.find("deinit") : llvm::StringMap<hir::Function *>::iterator();
        if (!nt || it == nt->methods.end()) {
            D.error("S012", v->name_span, type_name(l->type) + " has no 'deinit' method (scope calls it at the end of the block)");
            return;
        }
        hir::Function *fn = it->second;
        if (!fn->type) return;
        const std::vector<Type *> &ps = fn->type->params;
        auto *ref = P.make<hir::LocalRef>(v->name_span, l);
        hir::Expr *self = nullptr;
        if (!ps.empty() && ps[0] == nt) self = ref;
        else if (auto *sp = ps.empty() ? nullptr : dyn_cast<PointerType>(ps[0]); sp && !sp->many && sp->elem == nt) self = coerce(addr_of(ref, v->name_span), ps[0]);
        if (!self) {
            D.error("S012", v->name_span, "'" + fn->display + "' has no self parameter, so scope can't call it on '" + l->name + "'");
            return;
        }
        if (fn->type->ret->kind != TK::void_) {
            D.error("S022", v->name_span, "'" + fn->display + "' returns " + type_name(fn->type->ret) +
                                             "; scope needs a deinit that returns void (a release error has nowhere to go: call it yourself)");
            return;
        }
        size_t want = ps.size() - 1;
        if (v->scope_args.size() != want) {
            D.error("S010", v->span, "'" + fn->display + "' takes " + std::to_string(want) + " argument" + (want == 1 ? "" : "s") + " besides self; write " +
                                         (want == 1 ? "it" : "them") + " in 'scope(…)', got " + std::to_string(v->scope_args.size()));
            return;
        }
        use(fn);
        std::vector<hir::Expr *> args{self};
        ++defer_depth_; // 同 defer：实参在出口处算，不能 try / return / take
        for (const Node *a : v->scope_args) args.push_back(expr(a, ps[args.size()]));
        --defer_depth_;
        auto *call = P.make<hir::Call>(T.void_t(), v->span, fn, std::move(args));
        auto *d = P.make<hir::DeferStmt>(v->span, P.make<hir::ExprStmt>(v->span, call));
        d->owner = l;
        out->stmts.push_back(d);
    }

    // take x：把 scope 变量交出去（syntax.md 第 10.1 节）。交给不返回错误的调用时调用回来就算交了，
    // 交给返回错误联合的由 try / catch 看结果（出错的路上交回来），别的这句走完就算交了（pending_takes_）
    hir::Expr *take_expr(const Take *n) {
        hir::Local *l = find_local(n->name);
        if (!l) {
            D.error("S001", n->name_span, "unknown name '" + n->name + "'");
            return error_expr(n->span);
        }
        l->used = true;
        if (!l->is_scope) {
            D.error("S022", n->name_span, "'" + n->name + "' is not a scope variable; 'take' hands over scope variables (others are just copied: write '" + n->name + "')");
            return error_expr(n->span);
        }
        if (defer_depth_) {
            D.error("S022", n->span, "'take' can't be used here: this runs when the block is left");
            return error_expr(n->span);
        }
        return take_of(l, n->span);
    }

    // ------------------------------------------------------------ #expect（build.md 第 3 节）

    std::string source_text(Span s) const { return StringRef(mod_.src->text).slice(s.begin, s.end).str(); }

    Type *expect_type() {
        note_error("expect_failed");
        return T.error_union(T.error_literal("expect_failed"), T.void_t());
    }

    // 打值用哪个运行时函数：整数（枚举按标签）、浮点、bool、字符串、错误、指针；别的只打原文
    static hir::ExpectKind expect_kind(const Type *t) {
        if (IntType *it = int_repr(t); it && it->bits <= 64) return it->is_signed ? hir::ExpectKind::i64 : hir::ExpectKind::u64;
        if (t->is_float()) return hir::ExpectKind::f64;
        if (t->kind == TK::bool_) return hir::ExpectKind::bool_;
        if (is_string(t)) return hir::ExpectKind::str;
        if (isa<ErrorSetType>(t)) return hir::ExpectKind::error;
        if (isa<PointerType>(t)) return hir::ExpectKind::ptr;
        return hir::ExpectKind::plain;
    }

    // #expect(cond)：cond 是一个比较时两边各算一次、存进隐藏变量，失败时打出两边的值（syntax.md 第 18 节）
    hir::Expr *expect(const BuiltinCall *b) {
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
    hir::Expr *expect_error(const BuiltinCall *b) {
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

    hir::Expr *take_of(hir::Local *l, Span span) {
        l->used = true;
        pending_takes_.push_back(l);
        return P.make<hir::Take>(span, l, P.make<hir::LocalRef>(span, l));
    }

    // 交给的函数返回了错误：这几个又回到手里（照样 deinit）
    void give_back(hir::Block *b, llvm::ArrayRef<hir::Local *> ls, Span span) {
        for (hir::Local *l : ls) b->stmts.push_back(P.make<hir::TakeState>(span, l, false));
    }

    hir::Block *block(const Block *n) {
        auto *b = P.make<hir::Block>(n->span);
        scopes_.emplace_back();
        push_stmts(b, n->stmts);
        scopes_.pop_back();
        return b;
    }

    // if / while / for 的体：块，或者一条语句（放进自己的块里，局部变量的作用域只到它）
    hir::Stmt *branch(const Node *n) {
        if (auto *b = dyn_cast<Block>(n); b && b->label.empty()) return block(b);
        scopes_.emplace_back();
        hir::Stmt *s = stmt(n);
        scopes_.pop_back();
        return s ? s : P.make<hir::Block>(n->span);
    }

    hir::Stmt *stmt(const Node *n) {
        size_t takes = pending_takes_.size();
        hir::Stmt *s = one_stmt(n);
        pending_takes_.resize(takes); // 这句走完：里面 take 的算交出去了
        return s;
    }

    hir::Stmt *one_stmt(const Node *n) {
        switch (n->kind) {
        case NK::var_decl: {
            auto *v = cast<VarDecl>(n);
            if (!v->is_scope) return local_var(v);
            auto *b = P.make<hir::Block>(n->span); // if (c) scope x = …;：作用域就到这一句
            scope_var(b, v);
            return b;
        }
        case NK::defer_stmt: {
            auto *d = cast<Defer>(n);
            Type *fret = paste_target() ? paste_target()->ret : cur_fn_->type->ret; // inline fn 里的：看它自己的返回类型
            auto *eu = dyn_cast<ErrorUnionType>(fret);
            if (d->on_error && !eu && fret->kind != TK::error)
                D.error("S002", n->span, "'errdefer' only runs when the function returns an error ('!T'); use 'defer'");
            ++defer_depth_;
            hir::Stmt *body = nullptr;
            if (d->on_error && d->capture && eu)
                body = capture_body(d->body, *d->capture, P.make<hir::CurrentError>(eu->set, d->capture->span)); // errdefer |e|
            else
                body = branch(d->body);
            --defer_depth_;
            return P.make<hir::DeferStmt>(n->span, body, d->on_error);
        }
        case NK::assign: return assign(cast<Assign>(n));
        case NK::block: {
            auto *b = cast<Block>(n);
            if (b->label.empty()) return block(b);
            auto *w = P.make<hir::WhileStmt>(n->span);
            w->once = true;
            loops_.push_back({b->label, w, true});
            w->body = block(b);
            loops_.pop_back();
            return w;
        }
        case NK::if_expr: {
            auto *i = cast<If>(n);
            if (i->capture || i->else_capture) {
                // if (opt) |v| A else B、if (res) |v| A else |e| B
                auto *outer = P.make<hir::Block>(n->span);
                hir::Expr *payload = nullptr, *err = nullptr;
                hir::Expr *has = cond_capture(i->cond, i->capture, i->else_capture, outer, payload, err);
                hir::Stmt *then = i->capture ? capture_body(i->then, *i->capture, payload) : branch(i->then);
                hir::Stmt *otherwise = !i->otherwise ? nullptr
                                       : i->else_capture ? capture_body(i->otherwise, *i->else_capture, err)
                                                         : branch(i->otherwise);
                outer->stmts.push_back(P.make<hir::IfStmt>(n->span, has ? has : P.make<hir::BoolConst>(T.bool_t(), n->span, false), then, otherwise));
                return outer;
            }
            hir::Expr *cond = expr(i->cond, T.bool_t());
            if (auto *k = dyn_cast<hir::BoolConst>(ct_known(cond))) {
                // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104）
                const Node *taken = k->value ? i->then : i->otherwise;
                hir::Stmt *s = taken ? branch(taken) : nullptr;
                return P.make<hir::IfStmt>(n->span, P.make<hir::BoolConst>(T.bool_t(), n->span, true), s ? s : P.make<hir::Block>(n->span), nullptr);
            }
            hir::Stmt *then = branch(i->then);
            hir::Stmt *otherwise = i->otherwise ? branch(i->otherwise) : nullptr;
            return P.make<hir::IfStmt>(n->span, cond, then, otherwise);
        }
        case NK::while_loop: return while_loop(cast<While>(n));
        case NK::for_loop: return cast<For>(n)->is_inline ? inline_for(cast<For>(n)) : for_loop(cast<For>(n));
        case NK::switch_expr: return switch_lower(cast<Switch>(n), nullptr);
        case NK::return_expr: {
            auto *r = cast<Return>(n);
            if (defer_depth_) D.error("S013", n->span, "'return' can't leave a defer block");
            if (PasteFrame *pf = paste_target()) return paste_return(*pf, r, n->span); // inline fn 里的 return：跳出贴进来的代码
            Type *ret = cur_fn_->type->ret;
            if (!r->value) {
                if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_)
                    return P.make<hir::ReturnStmt>(n->span, P.make<hir::ErrWrapOk>(eu, n->span, nullptr)); // !void 的 return;：没错
                if (ret->kind != TK::void_ && ret->kind != TK::error)
                    D.error("S002", n->span, "'" + cur_fn_->display + "' returns " + type_name(ret) + "; 'return' needs a value");
                return P.make<hir::ReturnStmt>(n->span, nullptr);
            }
            if (ret->kind == TK::void_) {
                D.error("S002", r->value->span, "'" + cur_fn_->display + "' returns void; remove the value");
                return P.make<hir::ReturnStmt>(n->span, nullptr);
            }
            if (auto *id = dyn_cast<Ident>(r->value))
                if (hir::Local *l = find_local(id->name); l && l->is_scope && !defer_depth_)
                    return make_return(n->span, coerce(take_of(l, r->value->span), ret)); // return x：交出去
            return make_return(n->span, expr(r->value, ret));
        }
        case NK::break_expr: {
            auto *b = cast<Break>(n);
            LoopEntry *l = find_loop(b->label, n->span, true);
            if (!l) return nullptr;
            l->used_break = true;
            if (!b->value) {
                if (l->result) {
                    D.error("S002", n->span, "this block gives a value: write 'break :" + l->label + " value'");
                    if (l->infer) l->result->type = T.error(), l->infer = false; // 不连着报
                }
                return P.make<hir::BreakStmt>(n->span, l->loop);
            }
            if (!l->result) {
                D.error("S002", b->value->span, "'break' with a value leaves a labeled block used as a value ('const v = blk: { … break :blk x; };')");
                return P.make<hir::BreakStmt>(n->span, l->loop);
            }
            // break :blk x：值写进块的结果（类型还没定时由它定）
            hir::Expr *v = l->infer ? check(b->value, nullptr) : expr(b->value, l->result->type);
            if (l->infer && v->type->kind != TK::noreturn) {
                if (v->type->is_untyped()) {
                    D.error("S006", b->value->span, "the block gives a literal; it needs a type to land on: 'const x: T = blk: { … }'");
                    v = error_expr(b->value->span);
                }
                l->result->type = v->type;
                l->infer = false;
            }
            auto *out = P.make<hir::Block>(n->span);
            out->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, l->result), v));
            out->stmts.push_back(P.make<hir::BreakStmt>(n->span, l->loop));
            return out;
        }
        case NK::continue_expr: {
            auto *c = cast<Continue>(n);
            LoopEntry *l = find_loop(c->label, n->span, false);
            if (l && l->iter) { // inline for：跳出这一遍
                l->used_cont = true;
                return P.make<hir::BreakStmt>(n->span, l->iter);
            }
            return l ? P.make<hir::ContinueStmt>(n->span, l->loop) : nullptr;
        }
        case NK::unreachable_lit: return P.make<hir::UnreachableStmt>(n->span);
        case NK::call: {
            auto *c = cast<Call>(n);
            if (auto *f = dyn_cast<Field>(c->callee))
                if (auto *id = dyn_cast<Ident>(f->base); id && !find_local(id->name))
                    if (Symbol *s = lookup_symbol(id->name); s && s->kind == Symbol::Kind::std_module) return print(c, f);
            hir::Expr *e = check(n, nullptr);
            return expr_stmt(e, n->span);
        }
        case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return nullptr;
        case NK::error_node: return nullptr;
        default: {
            hir::Expr *e = check(n, nullptr);
            return expr_stmt(e, n->span);
        }
        }
    }

    // return v：返回错误时先记一处追踪（error.x 从头记，转交别的错误接着记），并标上是不是出错的路（errdefer 要用）
    hir::Stmt *make_return(Span span, hir::Expr *v) {
        if (stack_closure(v)) D.error("S002", span, "this lambda uses variables of this function (its context is on the stack), so it can't be returned; keep the values with '#fn_box'");
        if (auto *w = dyn_cast<hir::ErrWrapErr>(v)) {
            const hir::Expr *code = w->code;
            while (auto *c = dyn_cast<hir::Cast>(code)) code = c->value;
            auto *b = P.make<hir::Block>(span);
            b->stmts.push_back(P.make<hir::ErrTraceStmt>(span, isa<hir::ErrorConst>(code)));
            b->stmts.push_back(P.make<hir::ReturnStmt>(span, v, hir::ErrPath::err));
            return b;
        }
        hir::ErrPath path = isa<ErrorUnionType>(v->type) && !isa<hir::ErrWrapOk>(v) ? hir::ErrPath::unknown : hir::ErrPath::ok;
        return P.make<hir::ReturnStmt>(span, v, path);
    }

    hir::Stmt *expr_stmt(hir::Expr *e, Span span) {
        TK k = e->type->kind;
        if (k == TK::error_union)
            D.error("S002", span, "the error of this call is ignored: handle it with 'try' or 'catch', or discard it with '_ = …'");
        else if (k == TK::void_ || k == TK::noreturn || k == TK::error)
            ;
        else if (auto *c = dyn_cast<hir::Call>(e))
            warn("S101", span, "the return value of '" + c->callee->display + "' (" + type_name(e->type) + ") is not used; write '_ = …' to discard it");
        else
            D.error("S002", span, "the value (" + type_name(e->type) + ") is not used; write '_ = …' to discard it");
        return P.make<hir::ExprStmt>(span, e);
    }

    LoopEntry *find_loop(StringRef label, Span span, bool is_break) {
        if (defer_depth_) {
            D.error("S013", span, std::string("'") + (is_break ? "break" : "continue") + "' can't leave a defer block");
            return nullptr;
        }
        for (auto it = loops_.rbegin(); it != loops_.rend(); ++it) {
            if (label.empty() && it->is_block) continue; // 不带标签的 break / continue 只认循环
            if (!label.empty() && it->label != label) continue;
            if (!is_break && it->is_block) {
                D.error("S013", span, "'continue' needs a loop; '" + label + "' is a block");
                return nullptr;
            }
            return &*it;
        }
        if (label.empty()) D.error("S013", span, std::string("'") + (is_break ? "break" : "continue") + "' outside a loop");
        else D.error("S013", span, "unknown label '" + label + "'");
        return nullptr;
    }

    hir::Stmt *local_var(const VarDecl *v) {
        if (v->is_comptime && !in_type_fn())
            D.error("S005", v->span, "'comptime var' / 'comptime const' only work in type functions for now (the whole function runs at compile time there)");
        Type *t = v->type ? resolve_type(v->type) : nullptr;
        hir::Expr *init = nullptr;
        if (!v->value) {
            D.error("S019", v->name_span, "a local needs an initial value (write '= undefined' to leave it uninitialized)");
        } else if (isa<UndefinedLit>(v->value)) {
            if (!t) D.error("S006", v->value->span, "'undefined' needs a type: write 'var x: T = undefined;'");
        } else {
            init = expr(v->value, t);
            if (!t) {
                t = init->type;
                if (t->is_untyped()) {
                    D.error("S006", v->value->span, "this literal has no type to land on; write it: '" + std::string(v->is_const ? "const " : "var ") +
                                                        v->name.str() + ": i32 = …'");
                    t = T.error();
                }
            }
        }
        if (!t) t = T.error();
        if (t->kind == TK::void_ || t->kind == TK::noreturn) {
            D.error("S002", v->name_span, "a variable can't have type " + type_name(t));
            t = T.error();
        }
        if (comptime_only(t) && !in_type_fn()) { // 类型、#fields 的项：类型函数以外不能存进变量
            D.error("S019", v->name_span, "'" + v->name + "' would hold " + type_name(t) + ", which only exists at compile time: use it where it's written (e.g. 'inline for (#fields(T)) |f|')");
            t = T.error();
        }
        hir::Local *l = declare_local(v->name, v->name_span, t, !v->is_const);
        if (v->is_const && init && is_constant(init)) const_inits_[l] = init; // const plan = comptime …：编译期也能读
        for (const Attr &a : v->attrs) {
            if (a.name == "align") l->align = attr_align(a);
            else attr_misplaced(a, "a local variable");
        }
        if (auto *nt = dyn_cast<NamedType>(t); nt && nt->methods.count("deinit")) owned_locals_.push_back(l); // S106 要看它释放了没有
        return P.make<hir::VarStmt>(v->span, l, init);
    }

    static std::optional<hir::BinOp> compound_op(Tok k) {
        switch (k) {
        case Tok::plus_eq: return hir::BinOp::add;
        case Tok::minus_eq: return hir::BinOp::sub;
        case Tok::star_eq: return hir::BinOp::mul;
        case Tok::slash_eq: return hir::BinOp::div;
        case Tok::percent_eq: return hir::BinOp::rem;
        case Tok::plus_percent_eq: return hir::BinOp::add_wrap;
        case Tok::minus_percent_eq: return hir::BinOp::sub_wrap;
        case Tok::star_percent_eq: return hir::BinOp::mul_wrap;
        case Tok::plus_pipe_eq: return hir::BinOp::add_sat;
        case Tok::minus_pipe_eq: return hir::BinOp::sub_sat;
        case Tok::star_pipe_eq: return hir::BinOp::mul_sat;
        case Tok::shl_pipe_eq: return hir::BinOp::shl_sat;
        case Tok::amp_eq: return hir::BinOp::band;
        case Tok::pipe_eq: return hir::BinOp::bor;
        case Tok::caret_eq: return hir::BinOp::bxor;
        case Tok::shl_eq: return hir::BinOp::shl;
        case Tok::shr_eq: return hir::BinOp::shr;
        default: return std::nullopt;
        }
    }

    hir::Stmt *assign(const Assign *a) {
        if (auto *pat = dyn_cast<AnonInit>(a->lhs); pat && a->op == Tok::eq) return destructure_assign(pat, a);
        if (auto *id = dyn_cast<Ident>(a->lhs); id && id->name == "_" && a->op == Tok::eq) {
            hir::Expr *e = check(a->rhs, nullptr);
            if (e->type->is_untyped()) e = P.make<hir::Undef>(T.void_t(), e->span); // 丢掉一个字面量：什么都不用算
            return P.make<hir::ExprStmt>(a->span, e);
        }
        hir::Expr *lhs = check(a->lhs, nullptr);
        if (auto it = bit_fields_.find(lhs); it != bit_fields_.end()) return bit_assign(a, it->second); // f.level = 3、m.alt = true
        if (auto *r = dyn_cast<hir::LocalRef>(lhs); r && r->local->is_scope)
            D.error("S022", a->lhs->span, "a scope variable can't be reassigned: '" + r->local->name + "' is released at the end of its block (declare another one)");
        else if (lhs->type->kind != TK::error) {
            if (!is_place(lhs)) {
                D.error("S009", a->lhs->span, "can't assign to this: only variables, fields and elements can be assigned");
            } else if (!is_mutable(lhs)) {
                D.error("S009", a->lhs->span, "can't assign through a constant (declare it with 'var', or use a *T pointer)");
            }
        }
        if (a->op == Tok::eq) {
            hir::Expr *rhs = expr(a->rhs, lhs->type);
            if (stack_closure(rhs) && !in_frame(lhs))
                D.error("S002", a->rhs->span, "this lambda uses variables of this function (its context is on the stack), so it can't be stored outside this function's frame; keep the values with '#fn_box'");
            return P.make<hir::AssignStmt>(a->span, lhs, rhs);
        }
        {
            std::string tok = tok_text(a->op);
            if (NamedType *nt = op_type(lhs->type, {"operator" + tok, "operator" + tok.substr(0, tok.size() - 1)})) return op_assign(a, lhs, nt);
        }
        std::optional<hir::BinOp> op = compound_op(a->op);
        if (!op) {
            D.error("S002", a->span, "'" + std::string(tok_text(a->op)) + "' isn't a compound assignment");
            return nullptr;
        }
        hir::Expr *rhs = nullptr;
        if (flags_enum(lhs->type)) { // x |= .ctrl：位标志只有 | & ^
            if (*op != hir::BinOp::bor && *op != hir::BinOp::band && *op != hir::BinOp::bxor) {
                D.error("S002", a->span, "'" + std::string(tok_text(a->op)) + "' doesn't apply to flags (use |= &= ^=)");
                return nullptr;
            }
            return P.make<hir::CompoundAssign>(a->span, *op, lhs, expr(a->rhs, lhs->type));
        }
        if (*op == hir::BinOp::shl || *op == hir::BinOp::shr || *op == hir::BinOp::shl_sat) rhs = shift_amount(check(a->rhs, nullptr), lhs->type);
        else {
            rhs = expr(a->rhs, lhs->type);
            if (!arith_ok(*op, lhs->type, a->span)) return nullptr;
        }
        return P.make<hir::CompoundAssign>(a->span, *op, lhs, rhs);
    }

    // if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；
    // 返回"有值"，payload 是捕获拿到的东西；不对时报错、返回空
    hir::Expr *capture_subject(hir::Expr *o, const Node *cond, const Capture &c, hir::Block *pre, hir::Expr *&payload) {
        payload = nullptr;
        auto *ot = dyn_cast<OptionalType>(o->type);
        if (!ot) {
            if (o->type->kind != TK::error) D.error("S002", cond->span, "a capture '|x|' needs an optional here, found " + type_name(o->type));
            return nullptr;
        }
        if (c.by_ref) {
            if (ot->is_pointer()) {
                D.error("S002", c.span, "the value of " + type_name(ot) + " is already a pointer: write '|x|'");
                return nullptr;
            }
            if (!is_place(o) || !is_mutable(o)) {
                D.error(is_place(o) ? "S009" : "S016", cond->span, "'|*x|' changes the optional's value: use a variable declared with 'var' (or reach it through a *T pointer)");
                return nullptr;
            }
            payload = addr_of(P.make<hir::OptValue>(ot->elem, c.span, o, false), c.span);
            return P.make<hir::OptHas>(T.bool_t(), cond->span, o);
        }
        hir::Local *tmp = hidden_local("__opt", ot, cond->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(cond->span, tmp, o));
        payload = P.make<hir::OptValue>(ot->elem, c.span, P.make<hir::LocalRef>(cond->span, tmp), false);
        return P.make<hir::OptHas>(T.bool_t(), cond->span, P.make<hir::LocalRef>(cond->span, tmp));
    }

    // if (x) |v| A else |e| B 的条件：x 是可选（|v| 是值），或者错误联合（|v| 是值、else |e| 是错误，要写 else |e|）；
    // 返回"走 then"的条件，payload / err 是两个捕获拿到的东西
    hir::Expr *cond_capture(const Node *cond, const Capture *c, const Capture *else_c, hir::Block *pre, hir::Expr *&payload, hir::Expr *&err) {
        payload = err = nullptr;
        hir::Expr *o = check(cond, nullptr);
        if (auto *eu = dyn_cast<ErrorUnionType>(o->type)) {
            if (!else_c) D.error("S002", cond->span, "an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
            hir::Local *tmp = hidden_local("__res", eu, cond->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(cond->span, tmp, o));
            auto ref = [&] { return P.make<hir::LocalRef>(cond->span, tmp); };
            if (c && c->by_ref) D.error("S002", c->span, "'|*x|' isn't supported on an error union; write '|x|'");
            else if (c && eu->payload->kind != TK::void_) payload = P.make<hir::ErrValue>(eu->payload, c->span, ref());
            else if (c && !c->destructure && c->name != "_") D.error("S002", c->span, type_name(eu) + " carries no value to capture");
            err = P.make<hir::ErrCode>(eu->set, cond->span, ref());
            return P.make<hir::Unary>(T.bool_t(), cond->span, hir::UnOp::not_, P.make<hir::ErrIsErr>(T.bool_t(), cond->span, ref()));
        }
        if (else_c && o->type->kind != TK::error) D.error("S002", else_c->span, "'else |e|' needs an error union, found " + type_name(o->type));
        if (!c) return o->type->kind == TK::bool_ ? o : nullptr;
        return capture_subject(o, cond, *c, pre, payload);
    }

    // 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）
    void bind_capture(const Capture &c, hir::Expr *payload, hir::Block *into, bool mut = false) {
        if (c.destructure) {
            destructure(c, payload, into, mut);
            return;
        }
        if (c.name == "_") return;
        bool ok = payload && payload->type->kind != TK::error;
        hir::Local *l = declare_local(c.name, c.span, ok ? payload->type : T.error(), mut);
        if (ok) into->stmts.push_back(P.make<hir::VarStmt>(c.span, l, payload));
    }

    // 模式里的名字都登记成出过错的（报过错以后，体里用到它们不接着报）
    void declare_failed(const Capture &c) {
        if (!c.destructure) {
            if (c.name != "_" && !c.name.empty()) declare_local(c.name, c.span, T.error(), false);
            return;
        }
        for (const PatField &f : c.fields) {
            if (f.sub) declare_failed(*f.sub);
            else declare_local(f.name, f.span, T.error(), false);
        }
    }

    // .{ .x, .y = w, .z = .{ … } }：值先存进隐藏变量（只算一次），再按字段一个个绑；经指针的也能拆
    // .{ a, b }（元组）：按位置一个个绑，个数要对上，_ 不要那一个；mut：var 的解构，拆出来的变量能改
    void destructure(const Capture &c, hir::Expr *v, hir::Block *into, bool mut = false) {
        if (c.by_ref) D.error("S002", c.span, "'*' can't take a destructuring '.{ … }'; take '|*x|' and use 'x.field'");
        if (!v || v->type->kind == TK::error || c.by_ref) {
            declare_failed(c);
            return;
        }
        hir::Expr *base = v;
        Type *t = v->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<StructType>(p->elem)) {
            base = P.make<hir::Deref>(p->elem, v->span, v);
            t = p->elem;
        }
        auto *st = dyn_cast<StructType>(t);
        if (c.positional) {
            if (llvm::any_of(c.fields, [](const PatField &f) { return !f.name.empty(); })) {
                D.error("S002", c.span, "a pattern names every field ('.{ .x, .y }') or none ('.{ a, b }' for a tuple)");
                declare_failed(c);
                return;
            }
            if (!st || !st->is_tuple()) {
                D.error("S002", c.span, "'.{ a, b }' destructures a tuple, found " + type_name(t) + (st ? " (name the fields: '.{ .x, .y }')" : ""));
                declare_failed(c);
                return;
            }
            if (c.fields.size() != st->fields.size()) {
                D.error("S002", c.span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the pattern has " + std::to_string(c.fields.size()));
                declare_failed(c);
                return;
            }
        } else if (!st) {
            D.error("S002", c.span, "only a struct can be destructured, found " + type_name(t) + " ('.{ .field }' takes a struct's fields)");
            declare_failed(c);
            return;
        }
        if (!is_place(base)) {
            hir::Local *tmp = hidden_local("__pat", st, c.span, false);
            into->stmts.push_back(P.make<hir::VarStmt>(c.span, tmp, base));
            base = P.make<hir::LocalRef>(c.span, tmp);
        }
        for (size_t k = 0; k < c.fields.size(); k++) {
            const PatField &f = c.fields[k];
            int i = c.positional ? (int)k : st->field_index(f.name);
            if (i < 0) {
                D.error("S012", f.span, "'" + st->display + "' has no field '" + f.name + "'");
                if (f.sub) declare_failed(*f.sub);
                else declare_local(f.name, f.span, T.error(), mut);
                continue;
            }
            hir::Expr *fv = P.make<hir::FieldRef>(st->fields[(size_t)i].type, f.span, base, (unsigned)i);
            if (f.sub) {
                bind_capture(*f.sub, fv, into, mut);
            } else {
                hir::Local *l = declare_local(f.name, f.span, fv->type, mut);
                into->stmts.push_back(P.make<hir::VarStmt>(f.span, l, fv));
            }
        }
    }

    // const .{ .x, .y } = p; / var .{ a, b } = pair;：右边算一次（不是变量时先存起来），拆出来的变量登记在这一层（syntax.md 第 3 节）
    void destructure_var(hir::Block *out, const VarDecl *v) {
        if (v->type) D.error("S002", v->type->span, "a destructuring declaration takes its types from the value; drop ': T'");
        for (const Attr &a : v->attrs) D.error("S025", a.span, "'@" + a.name + "' doesn't apply to a destructuring declaration");
        hir::Expr *rhs = v->value ? expr(v->value, nullptr) : nullptr;
        if (rhs && rhs->type->is_untyped()) {
            D.error("S006", v->value->span, "this literal has no type to destructure");
            rhs = nullptr;
        }
        destructure(*v->pattern, rhs, out, !v->is_const);
    }

    // .{ a, b } = .{ b, a }; / .{ .lo, .hi } = bounds(xs);：右边先整个算出来放进隐藏变量，再逐个赋给已有的变量（syntax.md 第 3 节）
    hir::Stmt *destructure_assign(const AnonInit *pat, const Assign *a) {
        hir::Expr *rhs = check(a->rhs, nullptr);
        if (rhs->type->kind == TK::error) return nullptr;
        Type *t = rhs->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<StructType>(p->elem)) rhs = P.make<hir::Deref>(p->elem, rhs->span, rhs), t = p->elem;
        auto *st = dyn_cast<StructType>(t);
        bool positional = llvm::any_of(pat->items, [](const InitItem &it) { return it.name.empty() && !isa<EnumLit>(it.value); });
        if (!st || (positional && !st->is_tuple())) {
            D.error("S002", pat->span, std::string(positional ? "'.{ a, b } = …' destructures a tuple" : "'.{ .x, .y } = …' destructures a struct") + ", found " + type_name(t));
            return nullptr;
        }
        if (positional && pat->items.size() != st->fields.size()) {
            D.error("S002", pat->span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the pattern has " + std::to_string(pat->items.size()));
            return nullptr;
        }
        auto *blk = P.make<hir::Block>(a->span);
        hir::Local *tmp = hidden_local("__rhs", st, a->rhs->span, false);
        blk->stmts.push_back(P.make<hir::VarStmt>(a->rhs->span, tmp, rhs));
        for (size_t k = 0; k < pat->items.size(); k++) {
            const InitItem &it = pat->items[k];
            int i = (int)k;
            const Node *target = it.value;
            if (!positional) { // .lo（赋给同名的变量）、.lo = x
                StringRef name = it.name.empty() ? cast<EnumLit>(it.value)->name : it.name;
                i = st->field_index(name);
                if (i < 0) {
                    D.error("S012", it.value->span, "'" + st->display + "' has no field '" + name + "'");
                    continue;
                }
                if (it.name.empty()) {
                    hir::Local *l = find_local(name);
                    if (!l) {
                        D.error("S001", it.value->span, "unknown variable '" + name + "' to assign field '" + name + "' to");
                        continue;
                    }
                    l->used = true;
                    if (!l->is_mut) D.error("S009", it.value->span, "can't assign to '" + name + "': declare it with 'var'");
                    blk->stmts.push_back(P.make<hir::AssignStmt>(it.value->span, local_ref(l, it.value->span),
                                                                 coerce(P.make<hir::FieldRef>(st->fields[(size_t)i].type, it.value->span, P.make<hir::LocalRef>(a->span, tmp), (unsigned)i), l->type)));
                    continue;
                }
            }
            if (auto *id = dyn_cast<Ident>(target); id && id->name == "_") continue;
            hir::Expr *lhs = check(target, nullptr);
            if (lhs->type->kind == TK::error) continue;
            if (!is_place(lhs) || !is_mutable(lhs)) {
                D.error("S009", target->span, "can't assign to this: only variables declared with 'var', fields and elements");
                continue;
            }
            hir::Expr *fv = P.make<hir::FieldRef>(st->fields[(size_t)i].type, target->span, P.make<hir::LocalRef>(a->span, tmp), (unsigned)i);
            blk->stmts.push_back(P.make<hir::AssignStmt>(target->span, lhs, coerce(fv, lhs->type)));
        }
        return blk;
    }

    // 带捕获的体：捕获在体的作用域里
    hir::Block *capture_body(const Node *body, const Capture &c, hir::Expr *payload) {
        auto *b = P.make<hir::Block>(body->span);
        scopes_.emplace_back();
        bind_capture(c, payload, b);
        if (auto *blk = dyn_cast<Block>(body); blk && blk->label.empty())
            for (Node *s : blk->stmts) push_stmt(b, s);
        else
            push_stmt(b, body);
        scopes_.pop_back();
        return b;
    }

    hir::Stmt *while_loop(const While *w) {
        auto *s = P.make<hir::WhileStmt>(w->span);
        if (w->capture) {
            // while (opt) |v| body：每一轮先算一次 opt，没有值就停
            loops_.push_back({w->label, s, false});
            auto *body = P.make<hir::Block>(w->body->span);
            hir::Expr *payload = nullptr;
            if (hir::Expr *has = capture_subject(check(w->cond, nullptr), w->cond, *w->capture, body, payload))
                body->stmts.push_back(P.make<hir::IfStmt>(w->span, P.make<hir::Unary>(T.bool_t(), w->span, hir::UnOp::not_, has), P.make<hir::BreakStmt>(w->span, s), nullptr));
            if (w->cont) {
                scopes_.emplace_back();
                s->cont = stmt(w->cont);
                scopes_.pop_back();
            }
            body->stmts.push_back(capture_body(w->body, *w->capture, payload));
            s->body = body;
            loops_.pop_back();
            return s;
        }
        s->cond = expr(w->cond, T.bool_t());
        if (auto *b = dyn_cast<hir::BoolConst>(s->cond); b && b->value) s->cond = nullptr; // while (true)：一直转
        loops_.push_back({w->label, s, false});
        if (w->cont) {
            scopes_.emplace_back();
            s->cont = stmt(w->cont);
            scopes_.pop_back();
        }
        s->body = branch(w->body);
        loops_.pop_back();
        return s;
    }

    // for (xs, 0..) |x, i| body 拆成：
    //   { const __n = xs.len; var __i: usize = 0; while (__i < __n) : (__i +%= 1) { const x = xs[__i]; const i = 0 + __i; body } }
    // 只有一个区间时下标就是区间的类型：for (lo..hi) |k| → { var __k = lo; const __hi = hi; while (__k < __hi) : (__k +%= 1) { const k = __k; body } }
    hir::Stmt *for_loop(const For *f) {
        auto *outer = P.make<hir::Block>(f->span);
        scopes_.emplace_back();
        if (f->captures.size() != f->operands.size() && !f->captures.empty())
            D.error("S010", f->span, "for has " + std::to_string(f->operands.size()) + " sequences but " + std::to_string(f->captures.size()) + " captures");
        struct Source {
            hir::Expr *seq = nullptr; // 切片 / 数组 / 指向数组的指针（已经存进隐藏变量的）
            hir::Expr *lo = nullptr;  // 区间的起点
            hir::Expr *hi = nullptr;  // 区间的终点（不封顶的为空）
            bool inclusive = false;
        };
        std::vector<Source> srcs;
        size_t open_ranges = 0;
        for (Node *op : f->operands)
            if (auto *r = dyn_cast<Range>(op); r && !r->hi && ++open_ranges == 2)
                D.error("S005", r->span, "a 'for' over several sequences counts with one '0..': the only range is one '0..'");
        for (Node *op : f->operands) {
            Source s;
            if (auto *r = dyn_cast<Range>(op)) {
                s.lo = check(r->lo, nullptr);
                s.hi = r->hi ? check(r->hi, nullptr) : nullptr;
                s.inclusive = r->inclusive;
                if (s.hi) {
                    if (!unify(s.lo, s.hi, r->span)) s.lo = s.hi = P.make<hir::Undef>(T.error(), r->span);
                }
                Type *t = s.lo->type;
                if (t->kind == TK::untyped_int) {
                    s.lo = coerce(s.lo, T.usize());
                    if (s.hi) s.hi = coerce(s.hi, T.usize());
                } else if (!t->is_int() && t->kind != TK::error) {
                    D.error("S002", r->span, "a range needs integers, found " + type_name(t));
                }
            } else if (auto *u = dyn_cast<Unsupported>(op)) {
                unsupported(u->span, u->what);
                scopes_.pop_back();
                return nullptr;
            } else {
                hir::Expr *e = check(op, nullptr);
                Type *t = e->type;
                if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
                    e = P.make<hir::Deref>(p->elem, e->span, e);
                    t = p->elem;
                }
                if (!isa<SliceType>(t) && !isa<ArrayType>(t)) {
                    if (t->kind != TK::error) D.error("S002", op->span, "for needs a slice, an array or a range, found " + type_name(t));
                    e = nullptr;
                } else if (!is_place(e)) {
                    // 值（函数的结果）先存进隐藏变量，只算一次
                    hir::Local *tmp = hidden_local("__seq", t, op->span, false);
                    outer->stmts.push_back(P.make<hir::VarStmt>(op->span, tmp, e));
                    e = P.make<hir::LocalRef>(op->span, tmp);
                }
                s.seq = e;
            }
            srcs.push_back(s);
        }
        auto *loop = P.make<hir::WhileStmt>(f->span);
        // 只有一个区间：下标就是区间的类型
        bool single_range = srcs.size() == 1 && !srcs[0].seq && srcs[0].hi;
        hir::Local *counter = nullptr;
        Type *ct = T.usize();
        if (single_range) {
            Source &s = srcs[0];
            ct = s.lo->type;
            counter = hidden_local("__i", ct, f->span, true);
            outer->stmts.push_back(P.make<hir::VarStmt>(f->span, counter, s.lo));
            hir::Local *hi = hidden_local("__hi", ct, f->span, false);
            outer->stmts.push_back(P.make<hir::VarStmt>(f->span, hi, s.hi));
            auto ref = [&](hir::Local *l) { return P.make<hir::LocalRef>(f->span, l); };
            if (s.inclusive) {
                // lo..=hi：先看 lo <= hi，体走完再看是不是到了 hi（不会因为 hi 是最大值而回绕成死循环）
                auto *guard = P.make<hir::Block>(f->span);
                auto *at_end = P.make<hir::IfStmt>(f->span, P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::eq, ref(counter), ref(hi)),
                                                   P.make<hir::BreakStmt>(f->span, loop), nullptr);
                auto *cont = P.make<hir::Block>(f->span);
                cont->stmts.push_back(at_end);
                cont->stmts.push_back(P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, ref(counter), P.make<hir::IntConst>(ct, f->span, APInt(cast<IntType>(ct)->bits, 1))));
                loop->cont = cont;
                outer->stmts.push_back(P.make<hir::IfStmt>(f->span, P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::le, ref(counter), ref(hi)), guard, nullptr));
                guard->stmts.push_back(loop);
            } else {
                loop->cond = P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::lt, ref(counter), ref(hi));
                loop->cont = P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, ref(counter), P.make<hir::IntConst>(ct, f->span, APInt(cast<IntType>(ct)->bits, 1)));
                outer->stmts.push_back(loop);
            }
        } else {
            // 长度：每个有长度的（切片、数组、封顶的区间），第一个当循环的长度，别的在循环前查和它一样长
            std::vector<hir::Expr *> lens;
            for (Source &s : srcs) {
                if (s.seq) {
                    lens.push_back(P.make<hir::Len>(T.usize(), s.seq->span, s.seq));
                } else if (s.hi) {
                    if (s.lo->type != T.usize() && s.lo->type->kind != TK::error) {
                        D.error("S002", s.lo->span, "a range beside other sequences counts in usize, found " + type_name(s.lo->type));
                        continue;
                    }
                    lens.push_back(P.make<hir::Binary>(T.usize(), s.hi->span, hir::BinOp::sub, s.hi, s.lo));
                }
            }
            hir::Expr *len = lens.empty() ? nullptr : lens[0];
            if (!len) {
                D.error("S002", f->span, "an unbounded range (lo..) needs a slice or array beside it for the length");
                scopes_.pop_back();
                return nullptr;
            }
            for (Source &s : srcs)
                if (!s.seq && s.lo) s.lo = coerce(s.lo, T.usize());
            counter = hidden_local("__i", T.usize(), f->span, true);
            hir::Local *n = hidden_local("__n", T.usize(), f->span, false);
            outer->stmts.push_back(P.make<hir::VarStmt>(f->span, n, len));
            for (size_t k = 1; k < lens.size(); k++)
                outer->stmts.push_back(P.make<hir::SameLenStmt>(f->span, P.make<hir::LocalRef>(f->span, n), lens[k]));
            outer->stmts.push_back(P.make<hir::VarStmt>(f->span, counter, P.make<hir::IntConst>(T.usize(), f->span, APInt(64, 0))));
            loop->cond = P.make<hir::Compare>(T.bool_t(), f->span, hir::CmpOp::lt, P.make<hir::LocalRef>(f->span, counter), P.make<hir::LocalRef>(f->span, n));
            loop->cont = P.make<hir::CompoundAssign>(f->span, hir::BinOp::add_wrap, P.make<hir::LocalRef>(f->span, counter), P.make<hir::IntConst>(T.usize(), f->span, APInt(64, 1)));
            outer->stmts.push_back(loop);
        }
        // 体：先绑上捕获
        auto *body = P.make<hir::Block>(f->body->span);
        scopes_.emplace_back();
        for (size_t k = 0; k < f->captures.size() && k < srcs.size(); k++) {
            const Capture &c = f->captures[k];
            Source &s = srcs[k];
            hir::Expr *v = nullptr;
            hir::Expr *idx = P.make<hir::LocalRef>(c.span, counter);
            if (s.seq) {
                Type *elem = isa<SliceType>(s.seq->type) ? cast<SliceType>(s.seq->type)->elem : cast<ArrayType>(s.seq->type)->elem;
                v = P.make<hir::IndexRef>(elem, c.span, s.seq, idx, false);
                if (c.by_ref && !c.destructure) v = addr_of(v, c.span);
            } else {
                if (c.by_ref) D.error("S016", c.span, "a range element has no address");
                v = single_range ? idx : P.make<hir::Binary>(T.usize(), c.span, hir::BinOp::add_wrap, s.lo, idx);
            }
            bind_capture(c, v, body); // |x|、|*x|、|.{ .a, .b }|
        }
        loops_.push_back({f->label, loop, false});
        hir::Stmt *inner = branch(f->body);
        loops_.pop_back();
        body->stmts.push_back(inner);
        scopes_.pop_back();
        loop->body = body;
        scopes_.pop_back();
        return outer;
    }

    // ------------------------------------------------------------ switch（syntax.md 第 7、11 节）

    // 走不到后面的分支体（switch 当值时它不给值）
    static bool ends_flow(const Node *n) { return isa<Return>(n) || isa<Break>(n) || isa<Continue>(n) || isa<UnreachableLit>(n); }

    // switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
    hir::Expr *switch_value(const Switch *sw, Type *expected) {
        bool infer = !expected || expected->kind == TK::error;
        hir::Local *res = hidden_local("__switch", infer ? T.error() : expected, sw->span, true);
        auto *b = P.make<hir::Block>(sw->span);
        b->stmts.push_back(P.make<hir::VarStmt>(sw->span, res, nullptr));
        if (hir::Stmt *s = switch_lower(sw, res, infer)) b->stmts.push_back(s);
        return P.make<hir::StmtExpr>(res->type, sw->span, b, P.make<hir::LocalRef>(sw->span, res));
    }

    // 分支里的值：编译期常量，落到被 switch 的类型上（位宽和它一样）
    std::optional<APInt> switch_const(const Node *n, Type *st, unsigned bits) {
        hir::Expr *e = expr(n, st);
        if (e->type->kind == TK::error) return std::nullopt;
        if (auto *b = dyn_cast<hir::BoolConst>(e)) return APInt(1, b->value);
        std::optional<APInt> c = const_int(e);
        if (!c) {
            D.error("S019", n->span, "a switch prong needs a compile-time constant");
            return std::nullopt;
        }
        return c->getBitWidth() == bits ? *c : c->sextOrTrunc(bits);
    }

    // 处理过的闭区间是不是盖住了这个类型的全部值
    static bool covers_all(std::vector<std::pair<APInt, APInt>> v, unsigned bits, bool sg) {
        auto lt = [&](const APInt &x, const APInt &y) { return sg ? x.slt(y) : x.ult(y); };
        std::sort(v.begin(), v.end(), [&](const auto &x, const auto &y) { return lt(x.first, y.first); });
        APInt need = sg ? APInt::getSignedMinValue(bits) : APInt(bits, 0);
        APInt top = sg ? APInt::getSignedMaxValue(bits) : APInt::getMaxValue(bits);
        for (auto &[a, b] : v) {
            if (lt(need, a)) return false; // 中间有空
            if (!lt(b, need)) {
                if (b == top) return true;
                need = b + 1;
            }
        }
        return false;
    }

    // 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
    hir::Expr *capture_payload(const Capture &c, UnionType *ut, bool usable, const std::vector<unsigned> &variants, hir::Expr *subj) {
        if (!ut) {
            if (usable) D.error("S002", c.span, "only a union's variant carries a value to capture");
            return error_expr(c.span);
        }
        if (variants.empty()) {
            D.error("S002", c.span, "the 'else' prong has no variant to capture");
            return error_expr(c.span);
        }
        Type *pt = ut->variants[variants[0]].payload;
        for (unsigned i : variants)
            if (ut->variants[i].payload != pt) {
                D.error("S002", c.span, "the variants of this prong carry different types; give each its own prong");
                return error_expr(c.span);
            }
        if (pt->kind == TK::void_) {
            D.error("S002", c.span, "'." + ut->variants[variants[0]].name + "' carries no value");
            return error_expr(c.span);
        }
        hir::Expr *v = P.make<hir::PayloadRef>(pt, c.span, subj, variants[0], false);
        return c.by_ref ? addr_of(v, c.span) : v;
    }

    // switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result；infer 时 result 的类型由第一个给值的分支定）
    hir::Stmt *switch_lower(const Switch *sw, hir::Local *result, bool infer = false) {
        auto *outer = P.make<hir::Block>(sw->span);
        scopes_.emplace_back();
        hir::Expr *subj = check(sw->operand, nullptr);
        if (subj->type->kind == TK::untyped_int) subj = coerce(subj, T.int_t(64, true));
        Type *st = subj->type;
        auto *ut = dyn_cast<UnionType>(st);
        auto *et = dyn_cast<EnumType>(st);
        auto *es = dyn_cast<ErrorSetType>(st);
        IntType *it = int_repr(st);
        bool is_bool = st->kind == TK::bool_;
        bool is_str = is_string(st);
        bool usable = ut || it || is_bool || es || is_str;
        if (flags_enum(st)) { // 值是成员的组合，不是一个成员
            D.error("S002", sw->operand->span, "can't switch on flags (" + type_name(st) + " is a set of members); test them with '." + cast<EnumType>(st)->members[0].name + "'");
            usable = false;
            st = T.error();
        } else if (!usable && st->kind != TK::error)
            D.error("S002", sw->operand->span, "can't switch on " + type_name(st) + " (switch takes integers, enums, unions, errors, strings and bool)");
        // |*x| 改的是被 switch 的东西：它得是能改的位置
        bool by_ref = false, guarded_any = false;
        for (const Prong &pr : sw->prongs) {
            for (const Capture &c : pr.captures) by_ref = by_ref || c.by_ref;
            guarded_any = guarded_any || pr.guard;
        }
        if (by_ref && usable && (!is_place(subj) || !is_mutable(subj)))
            D.error(is_place(subj) ? "S009" : "S016", sw->operand->span,
                    "'|*x|' changes the switched value: switch on a variable declared with 'var' (or on 'p.*')");
        // 只算一次：不是位置的先存进隐藏变量（联合的捕获要从它取载荷）
        if (usable && !is_place(subj)) {
            hir::Local *tmp = hidden_local("__subject", st, sw->operand->span, false);
            outer->stmts.push_back(P.make<hir::VarStmt>(sw->operand->span, tmp, subj));
            subj = P.make<hir::LocalRef>(sw->operand->span, tmp);
        }
        unsigned bits = ut ? ut->tag->tag->bits : it ? it->bits : es ? 16 : 1;
        bool sg = !ut && it && it->is_signed;
        Type *key_t = ut ? (Type *)ut->tag : st;
        auto key = [&] { return ut ? (hir::Expr *)P.make<hir::TagOf>(ut->tag, subj->span, subj) : subj; };
        // 有守卫、或者按字符串分支：按顺序展开成一串 if（每个分支的匹配条件 + 守卫），不然是 LLVM 的 switch
        bool chain = guarded_any || is_str;
        auto *out = P.make<hir::SwitchStmt>(sw->span, key());
        auto *once = P.make<hir::WhileStmt>(sw->span); // 展开时：命中的分支跑完 break 出这个块
        once->once = true;
        auto *chain_body = P.make<hir::Block>(sw->span);
        hir::Block *else_block = nullptr;
        // 已经处理的值（带守卫的分支只查有没有被前面盖住，不算处理过）
        std::vector<std::pair<APInt, APInt>> seen;
        std::set<std::string> seen_names; // 错误名字、字符串
        auto lt = [&](const APInt &x, const APInt &y) { return sg ? x.slt(y) : x.ult(y); };
        auto mark = [&](const APInt &lo, const APInt &hi, Span span, const std::string &what, bool guarded) {
            for (auto &[a, b] : seen)
                if (!lt(hi, a) && !lt(b, lo)) {
                    D.error("S003", span, what + " is already handled");
                    return false;
                }
            if (!guarded) seen.push_back({lo, hi});
            return true;
        };
        auto mark_name = [&](const std::string &n, Span span, const std::string &what, bool guarded) {
            if (seen_names.count(n)) {
                D.error("S003", span, what + " is already handled");
                return false;
            }
            if (!guarded) seen_names.insert(n);
            return true;
        };
        auto eq = [&](hir::Expr *v, Span s) { return (hir::Expr *)P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::eq, key(), v); };
        auto any_of = [&](hir::Expr *a, hir::Expr *b) { return a ? (hir::Expr *)P.make<hir::Logical>(T.bool_t(), b->span, false, a, b) : b; };
        bool has_else = false, typed = !infer;
        for (const Prong &pr : sw->prongs) {
            bool guarded = pr.guard != nullptr;
            hir::SwitchCase cs;
            hir::Expr *match = nullptr; // 展开时这个分支的匹配条件
            std::vector<unsigned> variants;
            if (pr.is_else) {
                if (has_else) D.error("S003", pr.span, "a switch has only one 'else' prong");
                if (guarded) D.error("S002", pr.guard->span, "the 'else' prong can't have a guard");
                has_else = true;
            }
            for (Node *item : pr.items) {
                if (!usable) break;
                if (es) {
                    // error.name：按名字记，编号生成时查
                    auto *lit = dyn_cast<ErrorLit>(item);
                    if (!lit) {
                        D.error("S002", item->span, "a prong on an error names it: 'error.name'");
                        continue;
                    }
                    note_error(lit->name);
                    if (!es->has(lit->name)) {
                        D.error("S002", item->span, "error." + lit->name + " is not in " + type_name(es));
                        continue;
                    }
                    if (!mark_name(lit->name.str(), item->span, "'error." + lit->name.str() + "'", guarded)) continue;
                    cs.errors.push_back(lit->name.str());
                    match = any_of(match, eq(P.make<hir::ErrorConst>(es, item->span, lit->name.str()), item->span));
                    continue;
                }
                if (is_str) {
                    hir::Expr *e = expr(item, st);
                    auto *s = dyn_cast<hir::StrConst>(e);
                    if (!s) {
                        if (e->type->kind != TK::error) D.error("S019", item->span, "a switch prong needs a compile-time constant (a string literal)");
                        continue;
                    }
                    if (mark_name(s->value, item->span, "\"" + s->value + "\"", guarded)) match = any_of(match, eq(e, item->span));
                    continue;
                }
                if (auto *r = dyn_cast<SwitchRange>(item)) {
                    if (!it || et) {
                        D.error("S002", item->span, "a range ('a...b') works on integers");
                        continue;
                    }
                    auto lo = switch_const(r->lo, st, bits), hi = switch_const(r->hi, st, bits);
                    if (!lo || !hi) continue;
                    if (lt(*hi, *lo)) {
                        D.error("S002", item->span, "the range is empty (its start is bigger than its end)");
                        continue;
                    }
                    if (!mark(*lo, *hi, item->span, "part of this range", guarded)) continue;
                    cs.ranges.push_back({*lo, *hi});
                    hir::Expr *ge = P.make<hir::Compare>(T.bool_t(), item->span, hir::CmpOp::ge, key(), P.make<hir::IntConst>(key_t, item->span, *lo));
                    hir::Expr *le = P.make<hir::Compare>(T.bool_t(), item->span, hir::CmpOp::le, key(), P.make<hir::IntConst>(key_t, item->span, *hi));
                    match = any_of(match, P.make<hir::Logical>(T.bool_t(), item->span, true, ge, le));
                    continue;
                }
                APInt v;
                std::string what;
                if (ut) {
                    auto *lit = dyn_cast<EnumLit>(item);
                    if (!lit) {
                        D.error("S002", item->span, "a union's prong names a variant: '.name'");
                        continue;
                    }
                    int i = ut->variant_index(lit->name);
                    if (i < 0) {
                        D.error("S012", item->span, "'" + ut->display + "' has no variant '" + lit->name + "'");
                        continue;
                    }
                    variants.push_back((unsigned)i);
                    v = ut->tag->members[(size_t)i].value;
                    what = "'." + lit->name.str() + "'";
                } else {
                    auto c = switch_const(item, st, bits);
                    if (!c) continue;
                    v = *c;
                    if (auto *lit = dyn_cast<EnumLit>(item)) what = "'." + lit->name.str() + "'";
                    else what = is_bool ? (v.isZero() ? "false" : "true") : llvm::toString(v, 10, sg);
                }
                if (!mark(v, v, item->span, what, guarded)) continue;
                cs.values.push_back(v);
                hir::Expr *k = is_bool ? (hir::Expr *)P.make<hir::BoolConst>(T.bool_t(), item->span, !v.isZero())
                                       : P.make<hir::IntConst>(key_t, item->span, v);
                match = any_of(match, eq(k, item->span));
            }
            // 分支：先绑捕获（守卫里能用），再判守卫，再是体
            auto *body = P.make<hir::Block>(pr.body ? pr.body->span : pr.span);
            scopes_.emplace_back();
            for (const Capture &c : pr.captures) bind_capture(c, capture_payload(c, ut, usable, variants, subj), body);
            hir::Expr *guard = pr.guard ? expr(pr.guard, T.bool_t()) : nullptr;
            auto *inner = guard ? P.make<hir::Block>(pr.body ? pr.body->span : pr.span) : body;
            if (pr.body && result && !ends_flow(pr.body)) {
                hir::Expr *v = typed ? expr(pr.body, result->type) : check(pr.body, nullptr);
                if (!typed && v->type->kind != TK::noreturn) {
                    if (v->type->is_untyped()) {
                        D.error("S006", pr.body->span, "the switch gives a literal; it needs a type to land on: 'const x: T = switch …'");
                        v = error_expr(pr.body->span);
                    }
                    result->type = v->type;
                    typed = true;
                }
                if (v->type->kind == TK::noreturn) inner->stmts.push_back(P.make<hir::ExprStmt>(pr.body->span, v));
                else inner->stmts.push_back(P.make<hir::AssignStmt>(pr.body->span, P.make<hir::LocalRef>(pr.body->span, result), v));
            } else if (pr.body) {
                push_stmt(inner, pr.body);
            }
            scopes_.pop_back();
            if (chain) {
                inner->stmts.push_back(P.make<hir::BreakStmt>(pr.span, once));
                if (guard) body->stmts.push_back(P.make<hir::IfStmt>(pr.guard->span, guard, inner, nullptr));
                if (pr.is_else) else_block = body; // else 放到最后
                else if (match) chain_body->stmts.push_back(P.make<hir::IfStmt>(pr.span, match, body, nullptr));
            } else if (pr.is_else) {
                out->otherwise = body;
            } else {
                cs.body = body;
                out->cases.push_back(std::move(cs));
            }
        }
        if (result && !typed) result->type = T.noreturn_t(); // 每个分支都走不到后面
        // 穷尽（编译期查）：枚举、联合的每个成员；整数、bool 的每个值；错误集的每个错误；字符串要有 else
        if (usable && !has_else) {
            if (is_str) {
                D.error("S021", sw->span, "a switch on strings needs an 'else' prong");
            } else if (es) {
                std::string missing;
                for (const std::string &nm : es->names)
                    if (!seen_names.count(nm)) missing += (missing.empty() ? "" : ", ") + std::string("error.") + nm;
                if (es->any) D.error("S021", sw->span, "switch on any error needs an 'else' prong");
                else if (!missing.empty()) D.error("S021", sw->span, "switch doesn't handle " + missing + " (or add an 'else' prong)");
            } else if (ut || et) {
                const EnumType *e = ut ? ut->tag : et;
                std::string missing;
                for (const EnumMember &m : e->members) {
                    bool hit = false;
                    for (auto &[a, b] : seen) hit = hit || (!lt(m.value, a) && !lt(b, m.value));
                    if (!hit) missing += (missing.empty() ? "" : ", ") + m.name;
                }
                if (!missing.empty()) D.error("S021", sw->span, "switch doesn't handle " + missing + " (or add an 'else' prong; guarded prongs don't count)");
            } else if (!covers_all(seen, bits, sg)) {
                D.error("S021", sw->span, "switch on " + type_name(st) + " needs an 'else' prong: not every value is handled");
            }
        }
        if (chain) {
            // 没有 else 时前面的分支盖住了全部的值（检查过）：走到这里是 bug
            if (else_block) chain_body->stmts.push_back(else_block);
            else chain_body->stmts.push_back(P.make<hir::UnreachableStmt>(sw->span));
            once->body = chain_body;
            outer->stmts.push_back(once);
        } else {
            outer->stmts.push_back(out);
        }
        scopes_.pop_back();
        return outer;
    }

    // io.print / println / eprint / eprintln（临时：插值字符串的洞按类型直接打，第四批换成 std.fmt）
    hir::Stmt *print(const Call *c, const Field *f) {
        auto *p = P.make<hir::PrintStmt>(c->span);
        StringRef name = f->name;
        if (name == "print") {
        } else if (name == "println") p->newline = true;
        else if (name == "eprint") p->to_stderr = true;
        else if (name == "eprintln") p->to_stderr = p->newline = true;
        else {
            D.error("S012", f->name_span, "std.io has no '" + name + "' yet (this batch has print, println, eprint, eprintln)");
            return nullptr;
        }
        if (c->args.size() != 1) {
            D.error("S010", c->span, "io." + name + " takes one argument");
            return nullptr;
        }
        const Node *arg = c->args[0];
        if (auto *s = dyn_cast<StringLit>(arg)) {
            p->parts.push_back({s->value.str(), nullptr});
        } else if (auto *is = dyn_cast<IString>(arg)) {
            for (const IStringPart &part : is->parts) {
                if (!part.expr) {
                    p->parts.push_back({part.text.str(), nullptr});
                    continue;
                }
                if (!part.spec.empty()) unsupported(part.span, "format specs");
                hir::Expr *e = check(part.expr, nullptr);
                if (e->type->kind == TK::untyped_int) e = coerce(e, T.int_t(64, true));
                else if (e->type->kind == TK::untyped_float) e = coerce(e, T.float_t(64));
                if (isa<ErrorSetType>(e->type)) e = P.make<hir::ErrorName>(T.slice(T.u8_t(), true), e->span, e); // 错误：打它的名字
                else if (auto *et = dyn_cast<EnumType>(e->type); et && !et->flags) e = P.make<hir::EnumName>(T.slice(T.u8_t(), true), e->span, e); // 枚举：成员名
                else if (auto *tv = dyn_cast<hir::TypeValue>(e)) e = P.make<hir::StrConst>(T.slice(T.u8_t(), true), e->span, type_name(tv->of)); // {f.type}：类型名
                if (!printable(e->type)) {
                    if (e->type->kind != TK::error)
                        D.error("S005", part.expr->span, "printing " + type_name(e->type) + " is not supported yet (std.fmt comes in batch 4)");
                    continue;
                }
                p->parts.push_back({"", e});
            }
        } else {
            hir::Expr *e = check(arg, nullptr);
            if (auto *p = dyn_cast<PointerType>(e->type); p && !p->many && isa<ArrayType>(p->elem))
                e = coerce(e, T.slice(cast<ArrayType>(p->elem)->elem, true)); // &buf：*[N]u8 → []const u8，同传参
            if (!is_string(e->type)) {
                if (e->type->kind != TK::error)
                    D.error("S002", arg->span, "io." + name + " takes a string or an interpolated string, found " + type_name(e->type));
                return nullptr;
            }
            p->parts.push_back({"", e});
        }
        return p;
    }

    static bool printable(const Type *t) {
        if (auto *i = dyn_cast<IntType>(t)) return i->bits <= 64;
        return t->kind == TK::float_ || t->kind == TK::bool_ || is_string(t);
    }

    // 走不到下一句：terminates 的那些，加上 break / continue（和两边 / 每个分支都这样的 if、switch）
    bool diverges(const hir::Stmt *s) {
        switch (s->kind) {
        case hir::SK::break_: case hir::SK::continue_: return true;
        case hir::SK::block:
            for (auto *x : cast<hir::Block>(s)->stmts)
                if (diverges(x)) return true;
            return false;
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            return i->otherwise && diverges(i->then) && diverges(i->otherwise);
        }
        case hir::SK::switch_: {
            auto *w = cast<hir::SwitchStmt>(s);
            for (const hir::SwitchCase &c : w->cases)
                if (!diverges(c.body)) return false;
            return !w->otherwise || diverges(w->otherwise);
        }
        default: return terminates(s);
        }
    }

    // 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
    bool terminates(const hir::Stmt *s) {
        switch (s->kind) {
        case hir::SK::return_: case hir::SK::unreachable: return true;
        case hir::SK::block:
            for (auto *x : cast<hir::Block>(s)->stmts)
                if (terminates(x)) return true;
            return false;
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            return i->otherwise && terminates(i->then) && terminates(i->otherwise);
        }
        case hir::SK::while_: {
            auto *w = cast<hir::WhileStmt>(s);
            if (w->once) return terminates(w->body) && !has_break(w->body, w);
            return !w->cond && !has_break(w->body, w);
        }
        case hir::SK::expr: return cast<hir::ExprStmt>(s)->expr->type->kind == TK::noreturn;
        case hir::SK::switch_: {
            // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
            auto *w = cast<hir::SwitchStmt>(s);
            for (const hir::SwitchCase &c : w->cases)
                if (!terminates(c.body)) return false;
            return !w->otherwise || terminates(w->otherwise);
        }
        default: return false;
        }
    }
    bool has_break_in(const hir::Expr *e, const hir::WhileStmt *target) {
        if (auto *x = dyn_cast<hir::StmtExpr>(e)) return has_break(x->body, target) || has_break_in(x->value, target);
        return false;
    }
    bool has_break(const hir::Stmt *s, const hir::WhileStmt *target) {
        switch (s->kind) {
        case hir::SK::break_: return cast<hir::BreakStmt>(s)->target == target;
        case hir::SK::block:
            for (auto *x : cast<hir::Block>(s)->stmts)
                if (has_break(x, target)) return true;
            return false;
        case hir::SK::if_: {
            auto *i = cast<hir::IfStmt>(s);
            return has_break(i->then, target) || (i->otherwise && has_break(i->otherwise, target));
        }
        case hir::SK::while_: {
            auto *w = cast<hir::WhileStmt>(s);
            return has_break(w->body, target) || (w->cont && has_break(w->cont, target));
        }
        case hir::SK::switch_: {
            auto *w = cast<hir::SwitchStmt>(s);
            for (const hir::SwitchCase &c : w->cases)
                if (has_break(c.body, target)) return true;
            return w->otherwise && has_break(w->otherwise, target);
        }
        // 贴进来的代码（尾随块里的 break）在表达式里的语句块中
        case hir::SK::expr: return has_break_in(cast<hir::ExprStmt>(s)->expr, target);
        case hir::SK::var: return cast<hir::VarStmt>(s)->init && has_break_in(cast<hir::VarStmt>(s)->init, target);
        case hir::SK::assign: return has_break_in(cast<hir::AssignStmt>(s)->rhs, target);
        default: return false;
        }
    }

    // ------------------------------------------------------------ 表达式

    // 查表达式并落到 expected 上（expected 为空：不落，字面量保持没落地）
    hir::Expr *expr(const Node *n, Type *expected) {
        hir::Expr *e = check(n, expected);
        if (auto *r = dyn_cast<hir::LocalRef>(e)) {
            r->local->released = true; // 整个当值交出去了（赋给别的、当实参、返回、放进结构体）：S106 不管它了
            if (r->local->is_scope) {
                const std::string &x = r->local->name;
                D.error("S022", n->span, "'" + x + "' is a scope variable and can't be copied: hand it over with 'take " + x + "', or pass '&" + x + "'");
            }
        }
        return coerce(e, expected);
    }

    hir::Expr *error_expr(Span s) { return P.make<hir::Undef>(T.error(), s); }

    hir::Expr *check(const Node *n, Type *expected) {
        switch (n->kind) {
        case NK::int_lit: return int_lit(cast<IntLit>(n), expected);
        case NK::float_lit: {
            std::string text = cast<FloatLit>(n)->text.str();
            llvm::erase(text, '_');
            llvm::APFloat f(llvm::APFloat::IEEEdouble());
            auto r = f.convertFromString(text, llvm::APFloat::rmNearestTiesToEven);
            if (!r) {
                llvm::consumeError(r.takeError());
                D.error("L003", n->span, "malformed float literal");
                return error_expr(n->span);
            }
            Type *t = expected && expected->is_float() ? expected : T.untyped_float();
            return P.make<hir::FloatConst>(t, n->span, f.convertToDouble());
        }
        case NK::char_lit: return P.make<hir::IntConst>(T.untyped_int(), n->span, APInt(128, cast<CharLit>(n)->codepoint));
        case NK::string_lit: return P.make<hir::StrConst>(T.slice(T.u8_t(), true), n->span, cast<StringLit>(n)->value.str());
        case NK::istring: unsupported(n->span, "interpolated strings outside io.print"); return error_expr(n->span);
        case NK::bool_lit: return P.make<hir::BoolConst>(T.bool_t(), n->span, cast<BoolLit>(n)->value);
        case NK::null_lit:
            if (auto *ot = dyn_cast_or_null<OptionalType>(expected)) return P.make<hir::OptNone>(ot, n->span);
            if (expected && expected->kind == TK::anyval) return P.make<hir::OptNone>(T.optional(T.anyval_t()), n->span); // #StructField 的 .default：落到 .type 上时再定
            if (expected && expected->kind == TK::error) return error_expr(n->span);
            if (expected) D.error("S002", n->span, "'null' needs an optional type ('?T'), but " + type_name(expected) + " is expected");
            else D.error("S006", n->span, "'null' needs a type to land on: give the variable an optional type ('?T')");
            return error_expr(n->span);
        case NK::undefined_lit:
            // 有期望的类型就行（变量的初值另在 local_var 里认）：字段的值、字段的默认值、实参，不写（同 Zig）
            if (expected && expected->kind != TK::error && !expected->is_untyped()) return P.make<hir::Undef>(expected, n->span);
            D.error("S002", n->span, "'undefined' needs a type to land on: a variable's initial value, a field, or an argument");
            return error_expr(n->span);
        case NK::ident: return ident(cast<Ident>(n), expected);
        case NK::lambda: return lambda(cast<Lambda>(n), expected);
        case NK::comptime_expr: { // comptime e：检查时就算，结果是常量
            auto *c = cast<Comptime>(n);
            hir::Expr *e = check(c->value, expected);
            if (e->type->kind == TK::error) return e;
            if (e->type->is_untyped() || is_constant(e)) return e;
            hir::Expr *r = comptime_eval(P, T, D, hooks(), e, n->span);
            return r ? r : error_expr(n->span);
        }
        case NK::field: case NK::index: case NK::slice: case NK::deref: case NK::unwrap: case NK::call:
            if (const Field *link = pending_opt_link(n)) return opt_chain(n, link);
            break;
        default: break;
        }
        switch (n->kind) {
        case NK::field: return field(cast<Field>(n));
        case NK::index: return index(cast<Index>(n));
        case NK::slice: return slice(cast<SliceExpr>(n));
        case NK::unwrap: {
            hir::Expr *o = check(cast<Unwrap>(n)->base, nullptr);
            auto *ot = dyn_cast<OptionalType>(o->type);
            if (!ot) {
                if (o->type->kind != TK::error) D.error("S002", n->span, "'.?' needs an optional, found " + type_name(o->type));
                return error_expr(n->span);
            }
            return P.make<hir::OptValue>(ot->elem, n->span, o, true);
        }
        case NK::deref: {
            hir::Expr *p = check(cast<Deref>(n)->base, nullptr);
            auto *pt = dyn_cast<PointerType>(p->type);
            if (!pt || pt->many) {
                if (p->type->kind != TK::error) D.error("S002", n->span, "'.*' needs a single-item pointer, found " + type_name(p->type));
                return error_expr(n->span);
            }
            return P.make<hir::Deref>(pt->elem, n->span, p);
        }
        case NK::call: return call(cast<Call>(n), expected);
        case NK::builtin_call: return builtin(cast<BuiltinCall>(n));
        case NK::binary: return binary(cast<Binary>(n), expected);
        case NK::unary: return unary(cast<Unary>(n), expected);
        case NK::as_expr: return as_expr(cast<AsExpr>(n));
        case NK::in_expr: return in_expr(cast<InExpr>(n));
        case NK::if_expr: return if_expr(cast<If>(n), expected);
        case NK::anon_init: {
            auto *a = cast<AnonInit>(n);
            if (expected && expected->kind == TK::error) return error_expr(n->span);
            if (!expected || expected->is_untyped()) return anon_literal(a); // 元组 / 编译器造的结构体
            return init(expected, a->items, n->span);
        }
        case NK::typed_init: {
            auto *t = cast<TypedInit>(n);
            Type *ty = nullptr;
            if (auto *a = dyn_cast<ArrayTypeExpr>(t->type); a && isa<Ident>(a->len) && cast<Ident>(a->len)->name == "_") {
                Type *elem = resolve_type(a->elem); // [_]T{ … }：长度是元素的个数
                ty = elem->kind == TK::error ? elem : T.array(elem, t->items.size());
            } else {
                ty = resolve_type(t->type);
            }
            if (ty->kind == TK::error) return error_expr(n->span);
            return init(ty, t->items, n->span);
        }
        case NK::enum_lit: return enum_lit(cast<EnumLit>(n), expected);
        case NK::error_lit: {
            auto *e = cast<ErrorLit>(n);
            note_error(e->name);
            check_error_name(e->name, n->span);
            return P.make<hir::ErrorConst>(T.error_literal(e->name), n->span, e->name.str());
        }
        case NK::try_expr: return try_expr(cast<Try>(n));
        case NK::catch_expr: return catch_expr(cast<Catch>(n));
        case NK::take_expr: return take_expr(cast<Take>(n));
        case NK::switch_expr: return switch_value(cast<Switch>(n), expected);
        case NK::unsupported: unsupported(n->span, cast<Unsupported>(n)->what); return error_expr(n->span);
        case NK::error_node: return error_expr(n->span);
        case NK::block: {
            // blk: { …; break :blk x; }：结果放进隐藏的局部变量
            auto *b = cast<Block>(n);
            if (b->label.empty()) {
                D.error("S002", n->span, "a block used as a value needs a label: 'blk: { …; break :blk x; }'");
                return error_expr(n->span);
            }
            bool infer = !expected || expected->kind == TK::error;
            hir::Local *res = hidden_local("__block", infer ? T.error() : expected, n->span, true);
            auto *w = P.make<hir::WhileStmt>(n->span);
            w->once = true;
            loops_.push_back({b->label, w, true, res, infer});
            w->body = block(b);
            bool unset = loops_.back().infer;
            loops_.pop_back();
            if (unset) res->type = T.noreturn_t(); // 没有 break 给值：走不到后面
            auto *pre = P.make<hir::Block>(n->span);
            pre->stmts.push_back(P.make<hir::VarStmt>(n->span, res, nullptr));
            pre->stmts.push_back(w);
            return P.make<hir::StmtExpr>(res->type, n->span, pre, P.make<hir::LocalRef>(n->span, res));
        }
        case NK::while_loop: case NK::for_loop:
            unsupported(n->span, "loops as values");
            return error_expr(n->span);
        case NK::return_expr: case NK::break_expr: case NK::continue_expr: case NK::unreachable_lit: {
            // 当表达式用（x orelse return 0、if (c) x else continue）：跑这条语句，值是 noreturn
            auto *b = P.make<hir::Block>(n->span);
            if (hir::Stmt *s = stmt(n)) b->stmts.push_back(s);
            return P.make<hir::StmtExpr>(T.noreturn_t(), n->span, b, P.make<hir::Undef>(T.noreturn_t(), n->span));
        }
        case NK::self_type: case NK::ptr_type: case NK::slice_type: case NK::array_type: case NK::optional_type:
        case NK::error_set_type: case NK::error_union_type: case NK::fn_type:
            return type_value(resolve_type(n), n->span); // ?f.type、[]T：类型当值（只在编译期有）
        case NK::container_type:
            D.error("S002", n->span, "a type can't be used as a value here");
            return error_expr(n->span);
        default: D.error("S002", n->span, "this can't be used as a value"); return error_expr(n->span);
        }
    }

    hir::Expr *int_lit(const IntLit *n, Type *expected) {
        StringRef text = n->text;
        unsigned radix = 10;
        if (text.starts_with("0x")) radix = 16, text = text.drop_front(2);
        else if (text.starts_with("0o")) radix = 8, text = text.drop_front(2);
        else if (text.starts_with("0b")) radix = 2, text = text.drop_front(2);
        std::string digits = text.str();
        llvm::erase(digits, '_');
        APInt v;
        if (StringRef(digits).getAsInteger(radix, v) || v.getActiveBits() > 127) {
            D.error("S007", n->span, "the integer literal is too large (more than 127 bits)");
            return error_expr(n->span);
        }
        // 不在这里落到期望的类型上：常量表达式整个按 128 位算完再落地（const c: i8 = 100 + 100 编译期就报），落地在调用方的 coerce
        return P.make<hir::IntConst>(T.untyped_int(), n->span, v.zextOrTrunc(128));
    }

    hir::Expr *ident(const Ident *n, Type *expected = nullptr) {
        if (hir::Local *l = find_local(n->name)) {
            l->used = true;
            if (hir::Expr *v = ct_values_.lookup(l)) return v; // inline for 的捕获：编译期的常量
            return local_ref(l, n->span); // lambda 里用外层的：经上下文
        }
        if (PasteFrame *pf = paste_target(); pf && pf->bodies.count(n->name)) {
            D.error("S002", n->span, "'" + n->name + "' is the pasted block: it can only be called here (not stored or passed on)");
            return error_expr(n->span);
        }
        if (n->name == "_") {
            D.error("S001", n->span, "'_' discards a value: it can only be assigned to ('_ = f();')");
            return error_expr(n->span);
        }
        if (Binding *b = bound(n->name)) { // 泛型实例里的编译期参数
            if (b->value) return b->value;
            return type_value(b->type, n->span); // T：类型当值（f.type == T、类型函数里 return T）
        }
        if (Symbol *m = member_here(n->name)) { // 方法里直接写类型里的常量、变量
            if (m->kind == Symbol::Kind::type) return type_value(m->type, n->span);
            return m->global ? (hir::Expr *)P.make<hir::GlobalRef>(n->span, use(m->global)) : error_expr(n->span);
        }
        if (Symbol *s = lookup_symbol(n->name, n->span)) {
            if (s->kind == Symbol::Kind::global) resolve(*s); // 可能是类型的别名
            switch (s->kind) {
            case Symbol::Kind::global:
                if (!s->global) return error_expr(n->span);
                deprecated_use(deprecated_decl(s->decl), n->name, n->span);
                return P.make<hir::GlobalRef>(n->span, use(s->global)); // 同文件夹别的文件的：外部链接
            case Symbol::Kind::ctor:
                D.error("S026", n->span, "'" + n->name + "' is generic: give its parameters, e.g. '" + n->name + "(…)'");
                return error_expr(n->span);
            case Symbol::Kind::fn:
                if (s->generic) {
                    D.error("S026", n->span, "'" + n->name + "' is generic and can't be used as a value; call it");
                    return error_expr(n->span);
                }
                return fn_value(*s, n, expected);
            case Symbol::Kind::type:
                resolve(*s);
                return type_value(s->type, n->span);
            case Symbol::Kind::std_module: case Symbol::Kind::module:
                D.error("S002", n->span, "'" + n->name + "' is a module, not a value");
                return error_expr(n->span);
            case Symbol::Kind::alias: return error_expr(n->span); // lookup_symbol 已经跟着走了；到这里是报过的
            }
        }
        if (Type *t = T.builtin(n->name)) return type_value(t, n->span);
        D.error("S001", n->span, "unknown name '" + n->name + "'");
        return error_expr(n->span);
    }

    // 名字或者成员路径指的是不是一个类型（Vec2.add(…) 里的 Vec2、Pool(u8).init() 里的 Pool(u8)、实例里的 T）
    Type *as_type_name(const Node *n) {
        if (auto *id = dyn_cast<Ident>(n)) {
            if (find_local(id->name)) return nullptr;
            if (Binding *b = bound(id->name)) return b->type;
            if (Symbol *m = member_here(id->name)) return m->kind == Symbol::Kind::type ? m->type : nullptr;
            Symbol *s = lookup_symbol(id->name, id->span);
            if (s && s->kind == Symbol::Kind::global) resolve(*s);
            if (s && s->kind == Symbol::Kind::type) {
                resolve(*s);
                return s->type;
            }
            if (!s) return T.builtin(id->name);
        }
        if (auto *f = dyn_cast<Field>(n)) {
            if (Symbol *m = module_named(f->base)) {
                if (Symbol *s = module_member(*m, f->base, f->name, f->name_span, true); s && s->kind == Symbol::Kind::type) return s->type;
            } else if (Type *bt = as_type_name(f->base)) {
                auto *nt = dyn_cast<NamedType>(bt);
                if (Symbol *s = nt ? type_member(nt, f->name) : nullptr; s && s->kind == Symbol::Kind::type) return s->type;
            }
        }
        if (auto *c = dyn_cast<Call>(n))
            if (Symbol *s = ctor_symbol(c->callee)) return instantiate_type(*s, c->args, n->span);
        if (isa<SelfType>(n)) return cur_struct_;
        return nullptr;
    }

    // List / geo.List：类型构造器（不是返回空，不报错）
    Symbol *ctor_symbol(const Node *n) {
        if (auto *id = dyn_cast<Ident>(n)) {
            if (find_local(id->name) || bound(id->name)) return nullptr;
            Symbol *s = lookup_symbol(id->name, id->span);
            return s && s->kind == Symbol::Kind::ctor ? s : nullptr;
        }
        if (auto *f = dyn_cast<Field>(n))
            if (Symbol *m = module_named(f->base)) {
                Symbol *s = module_member(*m, f->base, f->name, f->name_span, true);
                return s && s->kind == Symbol::Kind::ctor ? s : nullptr;
            }
        return nullptr;
    }

    hir::Expr *field(const Field *n) {
        if (Symbol *m = module_named(n->base)) {
            // geo.counter：别的模块 pub 的全局变量
            Symbol *s = module_member(*m, n->base, n->name, n->name_span);
            if (!s) return error_expr(n->span);
            switch (s->kind) {
            case Symbol::Kind::global:
                if (!s->global) return error_expr(n->span);
                deprecated_use(deprecated_decl(s->decl), n->name, n->span);
                return P.make<hir::GlobalRef>(n->span, use(s->global));
            case Symbol::Kind::fn: unsupported(n->span, "functions as values"); return error_expr(n->span);
            case Symbol::Kind::module: case Symbol::Kind::std_module:
                D.error("S002", n->span, "'" + n->name + "' is a module, not a value");
                return error_expr(n->span);
            default: D.error("S002", n->span, "'" + n->name + "' is a type, not a value"); return error_expr(n->span);
            }
        }
        if (Type *t = as_type_name(n->base)) {
            // Color.green、Shape.none：类型上取成员；Pool(u8).made：类型里的常量、变量
            if (auto *nt = dyn_cast<NamedType>(t))
                if (Symbol *m = type_member(nt, n->name)) {
                    if (m->kind == Symbol::Kind::type) {
                        D.error("S002", n->span, "'" + n->name + "' is a type, not a value");
                        return error_expr(n->span);
                    }
                    return m->global ? (hir::Expr *)P.make<hir::GlobalRef>(n->span, use(m->global)) : error_expr(n->span);
                }
            if (auto *et = dyn_cast<EnumType>(t); et && et->member_index(n->name) >= 0) return enum_member(et, n->name, n->span);
            if (auto *ut = dyn_cast<UnionType>(t); ut && ut->variant_index(n->name) >= 0) return union_void(ut, n->name, n->span);
            if (auto *nt = dyn_cast<NamedType>(t); nt && nt->methods.count(n->name))
                unsupported(n->span, "functions as values");
            else D.error("S012", n->name_span, "'" + type_name(t) + "' has no member '" + n->name + "'");
            return error_expr(n->span);
        }
        return member_of(field_base(n), n->name, n->span, n->name_span);
    }

    // v.name（字段、变体的载荷、位、len）；#field(v, "name") 也走这里。常量的结构体、数组直接折成字段、长度（#fields 的项只在编译期有）
    hir::Expr *member_of(hir::Expr *base, StringRef name, Span span, Span name_span) {
        Type *t = base->type;
        if (t->kind == TK::error) return error_expr(span);
        if (isa<OptionalType>(t)) {
            D.error("S002", name_span, "this is " + type_name(t) + ": write '?." + name + "' (null when it's empty) or '.?." + name + "'");
            return error_expr(span);
        }
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && (isa<StructType>(p->elem) || isa<UnionType>(p->elem) || isa<ArrayType>(p->elem) || flags_enum(p->elem))) {
            base = P.make<hir::Deref>(p->elem, base->span, base); // 经指针取字段：自动解引用
            t = p->elem;
        }
        if (auto *et = flags_enum(t)) { // m.ctrl：读一位
            int i = et->member_index(name);
            if (i < 0) {
                D.error("S012", name_span, "'" + et->display + "' has no field '" + name + "' (its flags: " + flag_names(et) + ")");
                return error_expr(span);
            }
            return bit_read(base, T.bool_t(), et->members[(size_t)i].value.countr_zero(), true, span);
        }
        if (auto *st = packed_struct(t)) { // f.level：取出那几位
            int i = st->field_index(name);
            if (i >= 0) {
                deprecated_use(st->fields[(size_t)i].deprecated, name, name_span);
                return bit_read(base, st->fields[(size_t)i].type, st->bit_offset[(size_t)i], false, span);
            }
        }
        if (auto *ut = dyn_cast<UnionType>(t)) {
            // s.circle：读载荷，debug 档先查标签
            int i = ut->variant_index(name);
            if (i >= 0) {
                Type *pt = ut->variants[(size_t)i].payload;
                if (pt->kind == TK::void_) {
                    D.error("S002", name_span, "'." + name + "' carries no value");
                    return error_expr(span);
                }
                return P.make<hir::PayloadRef>(pt, span, base, (unsigned)i, true);
            }
            if (ut->methods.count(name)) {
                D.error("S012", name_span, "'" + name + "' is a method; call it: '" + name + "(…)'");
                return error_expr(span);
            }
            D.error("S012", name_span, "'" + ut->display + "' has no variant '" + name + "'");
            return error_expr(span);
        }
        if (auto *st = dyn_cast<StructType>(t)) {
            int i = st->field_index(name);
            if (i >= 0 && !st->backing) {
                deprecated_use(st->fields[(size_t)i].deprecated, name, name_span);
                if (auto *si = dyn_cast<hir::StructInit>(base); si && is_constant(si) && (size_t)i < si->fields.size()) return si->fields[(size_t)i]; // f.name：编译期就知道
                return P.make<hir::FieldRef>(st->fields[(size_t)i].type, span, base, (unsigned)i);
            }
            if (st->methods.count(name)) {
                D.error("S012", name_span, "'" + name + "' is a method; call it: '" + name + "(…)'");
                return error_expr(span);
            }
            D.error("S012", name_span, "'" + st->display + "' has no field '" + name + "'");
            return error_expr(span);
        }
        if (isa<SliceType>(t) || isa<ArrayType>(t)) {
            if (name == "len") {
                // 数组的长度、字符串常量的长度编译期就知道（[#fields(T).len]#StructField）；底下要算的（调用）照旧算
                bool no_effect = is_constant(base) || isa<hir::LocalRef>(base) || isa<hir::GlobalRef>(base);
                if (auto *at = dyn_cast<ArrayType>(t); at && no_effect) return P.make<hir::IntConst>(T.usize(), span, APInt(64, at->len));
                if (auto *s = dyn_cast<hir::StrConst>(base)) return P.make<hir::IntConst>(T.usize(), span, APInt(64, s->value.size()));
                return P.make<hir::Len>(T.usize(), span, base);
            }
            if (name == "ptr" && isa<SliceType>(t)) unsupported(name_span, "'.ptr' of a slice");
            else D.error("S012", name_span, type_name(t) + " has no field '" + name + "' (slices and arrays have 'len')");
            return error_expr(span);
        }
        D.error("S012", name_span, type_name(t) + " has no field '" + name + "'");
        return error_expr(span);
    }

    // .red：按期望的类型找（枚举的成员、联合里没有载荷的变体）；都不是时是声明字面量：那个类型的常量（syntax.md 第 5.4 节）
    hir::Expr *enum_lit(const EnumLit *n, Type *expected) {
        if (auto *et = dyn_cast_or_null<EnumType>(expected)) {
            if (et->member_index(n->name) < 0 && type_member(et, n->name)) return decl_const(et, n);
            return enum_member(et, n->name, n->span);
        }
        if (auto *ut = dyn_cast_or_null<UnionType>(expected)) {
            if (ut->variant_index(n->name) < 0 && type_member(ut, n->name)) return decl_const(ut, n);
            return union_void(ut, n->name, n->span);
        }
        if (NamedType *nt = decl_target(expected); nt && isa<StructType>(nt)) return coerce(decl_const(nt, n), expected);
        if (expected && expected->kind == TK::error) return error_expr(n->span);
        if (!expected) D.error("S006", n->span, "'." + n->name + "' needs a type to land on: write 'Type." + n->name + "' or give the variable a type");
        else D.error("S002", n->span, "'." + n->name + "' is an enum member, but " + type_name(expected) + " is expected");
        return error_expr(n->span);
    }

    // 声明字面量找的类型：期望的类型（?T / E!T 看 T）
    static NamedType *decl_target(Type *expected) {
        if (!expected) return nullptr;
        if (auto *o = dyn_cast<OptionalType>(expected)) expected = o->elem;
        if (auto *u = dyn_cast<ErrorUnionType>(expected)) expected = u->payload;
        return dyn_cast<NamedType>(expected);
    }
    // 返回（或者就是）这个类型：T、?T、E!T
    static bool yields(Type *r, NamedType *nt) {
        if (r == nt) return true;
        if (auto *o = dyn_cast<OptionalType>(r)) return o->elem == nt;
        if (auto *u = dyn_cast<ErrorUnionType>(r)) return u->payload == nt;
        return false;
    }
    // .compact：类型里这个类型的常量
    hir::Expr *decl_const(NamedType *nt, const EnumLit *n) {
        Symbol *m = type_member(nt, n->name);
        if (m && m->kind == Symbol::Kind::global && m->global && m->global->type == nt && (m->is_pub || m->owner == unit_))
            return P.make<hir::GlobalRef>(n->span, use(m->global));
        D.error("S012", n->span, "'" + nt->display + "' has no pub constant '" + n->name + "' of type " + nt->display);
        return error_expr(n->span);
    }
    // .make(…)：类型里返回这个类型的函数
    hir::Function *decl_fn(const EnumLit *el, Type *expected) {
        NamedType *nt = decl_target(expected);
        if (!nt) {
            if (!expected) D.error("S006", el->span, "'." + el->name + "(…)' needs a type to land on: write 'Type." + el->name + "(…)' or give the variable a type");
            else if (expected->kind != TK::error) D.error("S002", el->span, "'." + el->name + "(…)' calls a function of the expected type, and " + type_name(expected) + " has none");
            return nullptr;
        }
        auto it = nt->methods.find(el->name);
        hir::Function *f = it != nt->methods.end() ? it->second : nullptr;
        if (!f || !f->type || !yields(f->type->ret, nt) || (f->module != unit_ && f->decl && !f->decl->is_pub)) {
            D.error("S012", el->span, "'" + nt->display + "' has no pub function '" + el->name + "' returning " + nt->display);
            return nullptr;
        }
        return f;
    }

    static std::string flag_names(const EnumType *et) {
        std::string s;
        for (const EnumMember &m : et->members) s += (s.empty() ? "." : ", .") + m.name;
        return s;
    }

    hir::Expr *enum_member(EnumType *et, StringRef name, Span span) {
        int i = et->member_index(name);
        if (i < 0) {
            D.error("S012", span, "'" + et->display + "' has no member '" + name + "'");
            return error_expr(span);
        }
        deprecated_use(et->members[(size_t)i].deprecated, name, span);
        return P.make<hir::IntConst>(et, span, et->members[(size_t)i].value);
    }

    hir::Expr *union_void(UnionType *ut, StringRef name, Span span) {
        int i = ut->variant_index(name);
        if (i < 0) {
            D.error("S012", span, "'" + ut->display + "' has no variant '" + name + "'");
            return error_expr(span);
        }
        Type *pt = ut->variants[(size_t)i].payload;
        if (pt->kind != TK::void_) {
            D.error("S002", span, "'." + name + "' carries " + type_name(pt) + ": write '" + ut->display + "{ ." + name + " = … }'");
            return error_expr(span);
        }
        return P.make<hir::UnionInit>(ut, span, (unsigned)i, nullptr);
    }

    hir::Expr *usize_index(const Node *n) {
        hir::Expr *e = check(n, T.usize());
        if (auto *it = dyn_cast<IntType>(e->type); it && it->is_signed) {
            D.error("S008", n->span, "an index is unsigned (usize); convert " + type_name(e->type) + " with 'as'");
            return error_expr(n->span);
        }
        return coerce(e, T.usize());
    }

    hir::Expr *index(const Index *n) {
        hir::Expr *base = check(n->base, nullptr);
        Type *t = base->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && (isa<ArrayType>(p->elem) || isa<NamedType>(p->elem))) {
            base = P.make<hir::Deref>(p->elem, base->span, base);
            t = p->elem;
        }
        if (auto *nt = dyn_cast<NamedType>(t)) return op_index(nt, base, n); // operator[]
        if (!n->more.empty() && t->kind != TK::error) {
            D.error("S002", n->more[0]->span, "only types with 'operator[]' take several indices");
            return error_expr(n->span);
        }
        hir::Expr *idx = usize_index(n->index);
        if (t->kind == TK::error) return error_expr(n->span);
        Type *elem = nullptr;
        bool checked = true;
        if (auto *a = dyn_cast<ArrayType>(t)) elem = a->elem;
        else if (auto *s = dyn_cast<SliceType>(t)) elem = s->elem;
        else if (auto *p = dyn_cast<PointerType>(t); p && p->many) elem = p->elem, checked = false;
        if (!elem) {
            D.error("S002", n->span, "can't index " + type_name(t) + " (only arrays, slices and [*]T)");
            return error_expr(n->span);
        }
        // 常量下标越界：编译期就报
        if (auto *a = dyn_cast<ArrayType>(t))
            if (auto v = const_int(idx); v && v->uge(a->len)) {
                D.error("S007", n->index->span, "index " + llvm::toString(*v, 10, false) + " is out of bounds for " + type_name(t));
                return error_expr(n->span);
            }
        return P.make<hir::IndexRef>(elem, n->span, base, idx, checked);
    }

    hir::Expr *slice(const SliceExpr *n) {
        hir::Expr *base = check(n->base, nullptr);
        Type *t = base->type;
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<NamedType>(p->elem)) base = P.make<hir::Deref>(p->elem, base->span, base), t = p->elem;
        if (auto *nt = dyn_cast<NamedType>(t)) return op_slice(nt, base, n); // operator[..]
        hir::Expr *lo = usize_index(n->lo);
        hir::Expr *hi = n->hi ? usize_index(n->hi) : nullptr;
        if (t->kind == TK::error) return error_expr(n->span);
        if (auto *p = dyn_cast<PointerType>(t); p && !p->many && isa<ArrayType>(p->elem)) {
            base = P.make<hir::Deref>(p->elem, base->span, base);
            t = p->elem;
        }
        Type *result = nullptr;
        if (auto *a = dyn_cast<ArrayType>(t)) {
            if (!is_place(base)) {
                D.error("S016", n->base->span, "can't slice an array value; store it in a variable first");
                return error_expr(n->span);
            }
            result = T.slice(a->elem, !is_mutable(base));
        } else if (auto *s = dyn_cast<SliceType>(t)) {
            result = s;
        } else {
            D.error("S002", n->span, "can't slice " + type_name(t) + " (only arrays and slices)");
            return error_expr(n->span);
        }
        return P.make<hir::SliceOf>(result, n->span, base, lo, hi);
    }

    hir::Expr *call(const Call *n, Type *expected = nullptr) {
        size_t takes = pending_takes_.size();
        // List(u8){}：类型构造器后面的空 {} 是空的字面量（语法上和空的尾随块一样）
        if (auto *tl = dyn_cast_or_null<Lambda>(n->trailing); tl && tl->params.empty() && isa<Block>(tl->body) && cast<Block>(tl->body)->stmts.empty())
            if (Symbol *cs = ctor_symbol(n->callee)) {
                Type *t = instantiate_type(*cs, n->args, n->callee->span.to(n->span));
                return t->kind == TK::error ? error_expr(n->span) : init(t, {}, n->span);
            }
        if (auto *id = dyn_cast<Ident>(n->callee))
            if (PasteFrame *pf = paste_target())
                if (auto it = pf->bodies.find(id->name); it != pf->bodies.end()) return paste_body(*pf, it->second, n); // body(x)：贴上尾随块
        hir::Function *fn = nullptr;
        std::vector<hir::Expr *> args;
        size_t skip = 0; // n->args 里前面已经查过、放进 args 的个数
        const Node *callee = n->callee;
        if (auto *el = dyn_cast<EnumLit>(callee)) { // .make(…)：声明字面量，期望的类型里的函数（syntax.md 第 5.4 节）
            fn = decl_fn(el, expected);
            if (!fn) return error_expr(n->span);
            goto have_fn;
        }
        if (auto *id = dyn_cast<Ident>(callee); id && !find_local(id->name)) {
            Symbol *s = lookup_symbol(id->name, id->span);
            if (s && s->kind == Symbol::Kind::fn && s->generic) return generic_call(*s, n, {});
            if (s && s->kind == Symbol::Kind::fn) {
                resolve(*s);
                fn = s->fn;
            } else if (s && s->kind == Symbol::Kind::type) {
                D.error("S011", callee->span, "'" + id->name + "' is a type; initialize it with '" + id->name + "{ … }'");
                return error_expr(n->span);
            } else if (!s) {
                D.error("S001", callee->span, "unknown function '" + id->name + "'");
                return error_expr(n->span);
            }
        } else if (auto *f = dyn_cast<Field>(callee)) {
            if (auto *mid = dyn_cast<Ident>(f->base); mid && !find_local(mid->name))
                if (Symbol *s = lookup_symbol(mid->name); s && s->kind == Symbol::Kind::std_module) {
                    D.error("S005", n->span, "io." + f->name + " can only be used as a statement in this batch");
                    return error_expr(n->span);
                }
            if (Symbol *m = module_named(f->base)) {
                // geo.dot(…)：别的模块 pub 的函数
                Symbol *s = module_member(*m, f->base, f->name, f->name_span);
                if (!s) return error_expr(n->span);
                if (s->kind == Symbol::Kind::type) {
                    D.error("S011", callee->span, "'" + f->name + "' is a type; initialize it with '" + source_text(f->base->span) + "." + f->name + "{ … }'");
                    return error_expr(n->span);
                }
                if (s->kind != Symbol::Kind::fn) {
                    D.error("S011", callee->span, "this is not a function, so it can't be called");
                    return error_expr(n->span);
                }
                if (s->generic) return generic_call(*s, n, {});
                fn = s->fn;
            } else if (Type *t = as_type_name(f->base)) {
                if (auto *iv = dyn_cast<InterfaceType>(t)) {
                    fn = iface_static_call(iv, f, n, args);
                    if (!fn) return error_expr(n->span);
                    skip = 1;
                    goto have_fn;
                }
                // Type.function(…)：类型上的函数，参数全写
                auto *st = dyn_cast<NamedType>(t);
                auto it = st ? st->methods.find(f->name) : llvm::StringMap<hir::Function *>::iterator();
                if (!st || it == st->methods.end()) {
                    D.error("S012", f->name_span, "'" + type_name(t) + "' has no function '" + f->name + "'");
                    return error_expr(n->span);
                }
                fn = it->second;
            } else {
                // x.method(…)：第一个参数是 self，要指针时自动取地址
                hir::Expr *base = field_base(f);
                Type *bt = base->type;
                if (bt->kind == TK::error) return error_expr(n->span);
                // 接口值：经函数表调
                if (auto *iv = dyn_cast<InterfaceType>(bt)) return iface_method_call(iv, base, f, n);
                if (auto *p = dyn_cast<PointerType>(bt); p && !p->many)
                    if (auto *iv = dyn_cast<InterfaceType>(p->elem)) return iface_method_call(iv, P.make<hir::Deref>(iv, base->span, base), f, n);
                NamedType *st = dyn_cast<NamedType>(bt);
                Type *recv_t = bt;
                if (auto *p = dyn_cast<PointerType>(bt); p && !p->many) st = dyn_cast<NamedType>(p->elem), recv_t = p->elem;
                auto it = st ? st->methods.find(f->name) : llvm::StringMap<hir::Function *>::iterator();
                if (st && it != st->methods.end()) fn = it->second;
                else fn = default_for(recv_t, f->name); // 接口的默认实现（在默认实现里、或者 where 约束了这个类型）
                if (!fn) {
                    if (auto *sst = dyn_cast_or_null<StructType>(st); sst && has_member(sst, f->name)) { // self.on_tick(n)：字段里的 Fn / *fn
                        int i = sst->field_index(f->name);
                        hir::Expr *b = isa<PointerType>(bt) ? (hir::Expr *)P.make<hir::Deref>(sst, base->span, base) : base;
                        return call_value(P.make<hir::FieldRef>(sst->fields[(size_t)i].type, f->span, b, (unsigned)i), n);
                    }
                    D.error("S012", f->name_span, type_name(bt) + " has no method '" + f->name + "'");
                    return error_expr(n->span);
                }
                if (f->name == "deinit")
                    if (auto *r = dyn_cast<hir::LocalRef>(base)) r->local->released = true; // x.deinit()（常在 defer 里）：S106 不管它了
                if (fn->type->params.empty()) {
                    D.error("S012", f->name_span, "'" + st->display + "." + f->name + "' has no self parameter; call it as '" + st->display + "." + f->name + "(…)'");
                    return error_expr(n->span);
                }
                bool no_self = false;
                hir::Expr *self = self_arg(base, fn->type->params[0], st, f->base->span, f->name, &no_self);
                if (no_self) D.error("S012", f->name_span, "'" + st->display + "." + f->name + "' has no self parameter; call it as '" + st->display + "." + f->name + "(…)'");
                if (!self) return error_expr(n->span);
                args.push_back(self);
            }
        } else {
            return call_value(check(callee, nullptr), n); // f(x)：Fn / *fn 的值
        }
    have_fn:
        if (!fn || !fn->type) return error_expr(n->span);
        if (fn->decl) deprecated_use(deprecated_decl(fn->decl), fn->decl->name, callee->span);
        if (skip == 0 && wants_paste(fn, n, args.size())) return paste_call(fn, n, args); // inline fn + 尾随块 / 表达式 lambda：贴进来
        if (n->trailing) {
            D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + fn->display + "' isn't one");
            return error_expr(n->span);
        }
        if (fn->owner && fn->module != unit_ && fn->decl && !fn->decl->is_pub) {
            D.error("S017", callee->span, "'" + fn->display + "' is not pub");
            D.note(fn->decl->name_span, "declared here");
            return error_expr(n->span);
        }
        use(fn);
        const std::vector<Type *> &params = fn->type->params;
        size_t want = params.size() - args.size();
        size_t self_n = args.size();
        size_t given = n->args.size() - skip;
        // 少给的尾巴上的参数用默认值（在函数所在的模块里算，syntax.md 第 4 节）
        size_t need = want;
        while (need > 0 && fn->decl && need + self_n - 1 < fn->decl->params.size() && fn->decl->params[need + self_n - 1].value) need--;
        if (given > want || given < need) {
            std::string range = need == want ? std::to_string(want + skip) : std::to_string(need + skip) + " to " + std::to_string(want + skip);
            D.error("S010", n->span, "'" + fn->display + "' takes " + range + " argument" + (want + skip == 1 ? "" : "s") + ", got " + std::to_string(n->args.size()));
            return error_expr(n->span);
        }
        for (size_t k = skip; k < n->args.size(); k++) args.push_back(expr(n->args[k], params[args.size()]));
        while (args.size() < params.size()) args.push_back(W.mods[fn->module]->default_arg(fn, args.size(), params[args.size()]));
        // 实参里 take 的：调用回来就交出去了；返回错误联合的等 try / catch 看结果
        if (!isa<ErrorUnionType>(fn->type->ret)) pending_takes_.resize(takes);
        return P.make<hir::Call>(fn->type->ret, n->span, fn, std::move(args));
    }

    static std::optional<hir::BinOp> arith_op(Tok k) {
        switch (k) {
        case Tok::plus: return hir::BinOp::add;
        case Tok::minus: return hir::BinOp::sub;
        case Tok::star: return hir::BinOp::mul;
        case Tok::plus_pipe: return hir::BinOp::add_sat;
        case Tok::minus_pipe: return hir::BinOp::sub_sat;
        case Tok::star_pipe: return hir::BinOp::mul_sat;
        case Tok::slash: return hir::BinOp::div;
        case Tok::percent: return hir::BinOp::rem;
        case Tok::plus_percent: return hir::BinOp::add_wrap;
        case Tok::minus_percent: return hir::BinOp::sub_wrap;
        case Tok::star_percent: return hir::BinOp::mul_wrap;
        case Tok::amp: return hir::BinOp::band;
        case Tok::pipe: return hir::BinOp::bor;
        case Tok::caret: return hir::BinOp::bxor;
        default: return std::nullopt;
        }
    }
    static std::optional<hir::CmpOp> cmp_op(Tok k) {
        switch (k) {
        case Tok::eq_eq: return hir::CmpOp::eq;
        case Tok::bang_eq: return hir::CmpOp::ne;
        case Tok::lt: return hir::CmpOp::lt;
        case Tok::lt_eq: return hir::CmpOp::le;
        case Tok::gt: return hir::CmpOp::gt;
        case Tok::gt_eq: return hir::CmpOp::ge;
        default: return std::nullopt;
        }
    }

    bool arith_ok(hir::BinOp op, Type *t, Span span) {
        if (t->kind == TK::error) return false;
        bool is_int = t->is_int() || t->kind == TK::untyped_int;
        bool is_float = t->is_float() || t->kind == TK::untyped_float;
        switch (op) {
        case hir::BinOp::add: case hir::BinOp::sub: case hir::BinOp::mul: case hir::BinOp::div:
            if (is_int || is_float) return true;
            break;
        case hir::BinOp::rem: case hir::BinOp::add_wrap: case hir::BinOp::sub_wrap: case hir::BinOp::mul_wrap: case hir::BinOp::band:
        case hir::BinOp::bor: case hir::BinOp::bxor: case hir::BinOp::shl: case hir::BinOp::shr: case hir::BinOp::add_sat:
        case hir::BinOp::sub_sat: case hir::BinOp::mul_sat: case hir::BinOp::shl_sat:
            if (is_int) return true;
            break;
        }
        static const char *const names[] = {"+", "-", "*", "/", "%", "+%", "-%", "*%", "&", "|", "^", "<<", ">>"};
        bool float_ok = op == hir::BinOp::add || op == hir::BinOp::sub || op == hir::BinOp::mul || op == hir::BinOp::div;
        D.error("S002", span, std::string("'") + names[(int)op] + "' needs " + (float_ok ? "numbers" : "integers") + ", found " + type_name(t));
        return false;
    }

    // 移位的位数：无符号整数（字面量落成 u32）
    hir::Expr *shift_amount(hir::Expr *e, Type *lhs) {
        Span s = e->span;
        if (e->type->kind == TK::untyped_int) e = coerce(e, T.int_t(32, false));
        auto *it = dyn_cast<IntType>(e->type);
        if (!it || it->is_signed) {
            if (e->type->kind != TK::error) D.error("S002", s, "the shift amount must be an unsigned integer, found " + type_name(e->type));
            return error_expr(s);
        }
        if (auto *lt = dyn_cast<IntType>(lhs))
            if (auto v = const_int(e); v && v->uge(lt->bits)) {
                D.error("S007", s, "shifting " + type_name(lhs) + " by " + llvm::toString(*v, 10, false) + " bits (must be less than " + std::to_string(lt->bits) + ")");
                return error_expr(s);
            }
        return e;
    }

    // 两个没落地的整数常量直接算（溢出 128 位报 S007）
    hir::Expr *fold_untyped(hir::BinOp op, hir::IntConst *a, hir::IntConst *b, Span span) {
        const APInt &x = a->value, &y = b->value;
        bool ov = false;
        APInt r(128, 0);
        switch (op) {
        case hir::BinOp::add: case hir::BinOp::add_wrap: case hir::BinOp::add_sat: r = x.sadd_ov(y, ov); break; // 没落地：没有类型可饱和，按 128 位算
        case hir::BinOp::sub: case hir::BinOp::sub_wrap: case hir::BinOp::sub_sat: r = x.ssub_ov(y, ov); break;
        case hir::BinOp::mul: case hir::BinOp::mul_wrap: case hir::BinOp::mul_sat: r = x.smul_ov(y, ov); break;
        case hir::BinOp::div:
        case hir::BinOp::rem:
            if (y.isZero()) {
                D.error("S007", span, "division by zero in a constant expression");
                return error_expr(span);
            }
            r = op == hir::BinOp::div ? x.sdiv_ov(y, ov) : x.srem(y);
            break;
        case hir::BinOp::band: r = x & y; break;
        case hir::BinOp::bor: r = x | y; break;
        case hir::BinOp::bxor: r = x ^ y; break;
        case hir::BinOp::shl: case hir::BinOp::shl_sat:
            if (y.uge(127)) ov = true;
            else r = x.sshl_ov(y, ov);
            break;
        case hir::BinOp::shr: r = y.uge(127) ? (x.isNegative() ? APInt::getAllOnes(128) : APInt(128, 0)) : x.ashr(y); break;
        }
        if (ov) {
            D.error("S007", span, "the constant expression overflows");
            return error_expr(span);
        }
        return P.make<hir::IntConst>(T.untyped_int(), span, r);
    }

    // try e：e 是错误时记一处追踪、原样往上交（函数要返回错误联合，错误集要装得下），不是时是它的值
    hir::Expr *try_expr(const Try *n) {
        size_t takes = pending_takes_.size();
        hir::Expr *a = check(n->value, nullptr);
        auto *eu = dyn_cast<ErrorUnionType>(a->type);
        if (!eu) {
            if (a->type->kind != TK::error) D.error("S002", n->span, "'try' needs an error union, found " + type_name(a->type));
            return error_expr(n->span);
        }
        PasteFrame *pf = paste_target(); // inline fn 里的 try：出错时写结果、跳出贴进来的代码（跑它的 errdefer）
        Type *ret_t = pf ? pf->ret : cur_fn_->type->ret;
        auto *fu = dyn_cast<ErrorUnionType>(ret_t);
        if (!fu && ret_t->kind != TK::error)
            D.error("S020", n->span, std::string("'try' passes the error on: the ") + (pf ? "inline " : "") + "function must return an error union ('!T')");
        if (defer_depth_) D.error("S013", n->span, "'try' can't leave a defer block");
        hir::Local *tmp = hidden_local("__res", eu, n->value->span, false);
        auto ref = [&] { return P.make<hir::LocalRef>(n->value->span, tmp); };
        auto *pre = P.make<hir::Block>(n->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(n->value->span, tmp, a));
        if (fu) {
            hir::Expr *code = coerce(P.make<hir::ErrCode>(eu->set, n->span, ref()), fu->set);
            auto *up = P.make<hir::Block>(n->span);
            give_back(up, pending_takes_, n->span); // 出错往上交：这句里 take 的都没交成，照样 deinit
            up->stmts.push_back(P.make<hir::ErrTraceStmt>(n->span, false));
            if (pf && pf->result) {
                up->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, pf->result), P.make<hir::ErrWrapErr>(fu, n->span, code)));
                auto *br = P.make<hir::BreakStmt>(n->span, pf->exit);
                br->path = hir::ErrPath::err;
                br->code = P.make<hir::ErrCode>(fu->set, n->span, P.make<hir::LocalRef>(n->span, pf->result));
                up->stmts.push_back(br);
            } else {
                up->stmts.push_back(P.make<hir::ReturnStmt>(n->span, P.make<hir::ErrWrapErr>(fu, n->span, code), hir::ErrPath::err));
            }
            pre->stmts.push_back(P.make<hir::IfStmt>(n->span, P.make<hir::ErrIsErr>(T.bool_t(), n->span, ref()), up, nullptr));
        }
        hir::Expr *v = eu->payload->kind == TK::void_ ? (hir::Expr *)P.make<hir::Undef>(T.void_t(), n->span) : P.make<hir::ErrValue>(eu->payload, n->span, ref());
        pending_takes_.resize(takes); // 没出错：交出去了
        return P.make<hir::StmtExpr>(eu->payload, n->span, pre, v);
    }

    // e catch b / e catch |err| b：e 是错误时是 b（err 是那个错误），不是时是 e 的值；E!void 的是一句语句（f() catch {}）
    hir::Expr *catch_expr(const Catch *n) {
        size_t takes = pending_takes_.size();
        hir::Expr *a = check(n->lhs, nullptr);
        // 左边 take 的：没出错就交出去了，出错时在处理的那段里交回来
        std::vector<hir::Local *> back(pending_takes_.begin() + takes, pending_takes_.end());
        pending_takes_.resize(takes);
        auto *eu = dyn_cast<ErrorUnionType>(a->type);
        if (!eu) {
            if (a->type->kind != TK::error) D.error("S002", n->op_span, "'catch' needs an error union on the left, found " + type_name(a->type));
            return error_expr(n->span);
        }
        hir::Local *tmp = hidden_local("__res", eu, n->lhs->span, false);
        auto ref = [&] { return P.make<hir::LocalRef>(n->lhs->span, tmp); };
        auto *pre = P.make<hir::Block>(n->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(n->lhs->span, tmp, a));
        hir::Expr *is_err = P.make<hir::ErrIsErr>(T.bool_t(), n->span, ref());
        auto code = [&] { return P.make<hir::ErrCode>(eu->set, n->span, ref()); };
        if (eu->payload->kind == TK::void_) {
            hir::Stmt *eb = n->capture ? capture_body(n->rhs, *n->capture, code()) : branch(n->rhs);
            if (!back.empty()) {
                auto *w = P.make<hir::Block>(n->rhs->span);
                give_back(w, back, n->span);
                w->stmts.push_back(eb);
                eb = w;
            }
            pre->stmts.push_back(P.make<hir::IfStmt>(n->span, is_err, eb, nullptr));
            return P.make<hir::StmtExpr>(T.void_t(), n->span, pre, P.make<hir::Undef>(T.void_t(), n->span));
        }
        scopes_.emplace_back();
        auto *eb = P.make<hir::Block>(n->rhs->span);
        give_back(eb, back, n->span);
        if (n->capture) bind_capture(*n->capture, code(), eb);
        hir::Expr *b = coerce(check(n->rhs, eu->payload), eu->payload);
        scopes_.pop_back();
        if (!eb->stmts.empty()) b = P.make<hir::StmtExpr>(b->type, n->rhs->span, eb, b);
        hir::Expr *res = P.make<hir::IfExpr>(eu->payload, n->span, is_err, b, P.make<hir::ErrValue>(eu->payload, n->span, ref()));
        return P.make<hir::StmtExpr>(eu->payload, n->span, pre, res);
    }

    // a orelse b：a 没有值时是 b（b 可以是 return / continue 这类走不到后面的，也可以是同样的 ?T）；a 只算一次
    hir::Expr *orelse(const Binary *n) {
        hir::Expr *a = check(n->lhs, nullptr);
        auto *ot = dyn_cast<OptionalType>(a->type);
        if (!ot) {
            if (a->type->kind != TK::error) D.error("S002", n->op_span, "'orelse' needs an optional on the left, found " + type_name(a->type));
            return error_expr(n->span);
        }
        hir::Local *tmp = hidden_local("__opt", ot, n->lhs->span, false);
        auto *pre = P.make<hir::Block>(n->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(n->lhs->span, tmp, a));
        auto ref = [&] { return P.make<hir::LocalRef>(n->lhs->span, tmp); };
        hir::Expr *b = check(n->rhs, ot->elem);
        hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, ref());
        hir::Expr *res = nullptr;
        if (b->type == ot) {
            res = P.make<hir::IfExpr>(ot, n->span, has, ref(), b);
        } else {
            b = coerce(b, ot->elem);
            res = P.make<hir::IfExpr>(ot->elem, n->span, has, P.make<hir::OptValue>(ot->elem, n->span, ref(), false), b);
        }
        return P.make<hir::StmtExpr>(res->type, n->span, pre, res);
    }

    // ------------------------------------------------------------ ?. 链（syntax.md 第 9 节）

    // n 的成员链里最里面（最左边）那一环还没处理的 ?.
    const Field *pending_opt_link(const Node *n) const {
        const Field *found = nullptr;
        for (;;) {
            if (auto *f = dyn_cast<Field>(n)) {
                if (f->opt && !chain_base_.count(f)) found = f;
                n = f->base;
            } else if (auto *c = dyn_cast<Call>(n)) n = c->callee;
            else if (auto *i = dyn_cast<Index>(n)) n = i->base;
            else if (auto *s = dyn_cast<SliceExpr>(n)) n = s->base;
            else if (auto *u = dyn_cast<Unwrap>(n)) n = u->base;
            else if (auto *d = dyn_cast<Deref>(n)) n = d->base;
            else return found;
        }
    }

    // a?.b.c：a 先算、存进隐藏变量，有值时链接着在它的值上走，没有值时整条是 null；
    // 链的末尾本来就是可选的不再包一层，是 void 的（w?.flush()）整条是一句语句
    hir::Expr *opt_chain(const Node *n, const Field *link) {
        hir::Expr *o = check(link->base, nullptr);
        auto *ot = dyn_cast<OptionalType>(o->type);
        if (!ot) {
            if (o->type->kind != TK::error) D.error("S002", link->name_span, "'?.' needs an optional on the left, found " + type_name(o->type) + " (write '.')");
            chain_base_[link] = error_expr(link->base->span); // 报过了：链接着查、不连着报
            hir::Expr *r = check(n, nullptr);
            chain_base_.erase(link);
            return r;
        }
        hir::Local *tmp = hidden_local("__opt", ot, link->base->span, false);
        auto ref = [&] { return P.make<hir::LocalRef>(link->base->span, tmp); };
        chain_base_[link] = P.make<hir::OptValue>(ot->elem, link->base->span, ref(), false);
        hir::Expr *r = check(n, nullptr);
        chain_base_.erase(link);
        auto *pre = P.make<hir::Block>(n->span);
        pre->stmts.push_back(P.make<hir::VarStmt>(link->base->span, tmp, o));
        hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, ref());
        if (r->type->kind == TK::void_ || r->type->kind == TK::noreturn || r->type->kind == TK::error) {
            pre->stmts.push_back(P.make<hir::IfStmt>(n->span, has, P.make<hir::ExprStmt>(n->span, r), nullptr));
            return P.make<hir::StmtExpr>(r->type->kind == TK::error ? r->type : T.void_t(), n->span, pre, P.make<hir::Undef>(T.void_t(), n->span));
        }
        if (r->type->is_untyped()) r = coerce(r, r->type->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64));
        auto *rt = isa<OptionalType>(r->type) ? cast<OptionalType>(r->type) : T.optional(r->type);
        hir::Expr *some = r->type == rt ? r : P.make<hir::OptWrap>(rt, n->span, r);
        hir::Expr *res = P.make<hir::IfExpr>(rt, n->span, has, some, P.make<hir::OptNone>(rt, n->span));
        return P.make<hir::StmtExpr>(rt, n->span, pre, res);
    }

    // f.name 的左边：?. 链里已经取出来的值，或者照常查
    hir::Expr *field_base(const Field *f) {
        auto it = chain_base_.find(f);
        return it != chain_base_.end() ? it->second : check(f->base, nullptr);
    }

    // ------------------------------------------------------------ 运算符重载（syntax.md 第 6 节）

    static bool is_operator_name(StringRef name) {
        return name.size() > 8 && name.starts_with("operator") && !llvm::isAlnum(name[8]) && name[8] != '_';
    }
    // operator 后面的写法 → 符号名里的词（同 C 那版的后缀）；不能重载的返回空
    static StringRef op_word(StringRef op, size_t nparams) {
        static const std::pair<StringRef, StringRef> table[] = {
            {"+", "add"},   {"-", "sub"},   {"*", "mul"},    {"/", "div"},    {"%", "rem"},    {"==", "eq"},    {"!=", "ne"},
            {"<", "lt"},    {"<=", "le"},   {">", "gt"},     {">=", "ge"},   {"&", "band"},   {"|", "bor"},   {"^", "bxor"},
            {"~", "bnot"},  {"<<", "shl"},  {">>", "shr"},   {"[]", "index"}, {"[..]", "slice"}, {"+=", "add_assign"},
            {"-=", "sub_assign"}, {"*=", "mul_assign"}, {"/=", "div_assign"}, {"%=", "rem_assign"}, {"&=", "band_assign"},
            {"|=", "bor_assign"}, {"^=", "bxor_assign"}, {"<<=", "shl_assign"}, {">>=", "shr_assign"}};
        if (op == "-" && nparams == 1) return "neg";
        for (auto &[k, v] : table)
            if (k == op) return v;
        return {};
    }

    // 类型里的 operator 函数：查写法和参数个数、登记进 ops（同一个运算符按参数的类型能写几份，一样的参数写两次报 S003）
    void add_operator(NamedType *t, const FnDecl *f) {
        StringRef op = f->name.drop_front(8);
        size_t np = f->params.size();
        StringRef word = op_word(op, np);
        if (word.empty()) {
            D.error("S005", f->name_span, "'" + f->name + "' can't be overloaded (only arithmetic, bitwise, comparison, '[]', '[..]' and compound assignment operators); write a method");
            return;
        }
        bool compound = word.ends_with("_assign");
        size_t want = op == "~" ? 1 : op == "[..]" ? 3 : 2;
        bool count_ok = op == "-" ? (np == 1 || np == 2) : op == "[]" ? np >= 2 : np == want;
        if (!count_ok) {
            D.error("S010", f->name_span, "'" + f->name + "' takes " + (op == "[]" ? std::string("self and at least one index") : op == "-" ? std::string("one or two parameters") : std::to_string(want) + " parameter" + (want == 1 ? "" : "s")));
            return;
        }
        hir::Function *fn = new_function(f, t);
        fn->symbol = t->name + "." + word.str();
        resolve_signature(fn);
        if (!fn->type) return;
        if (compound) {
            auto *p0 = dyn_cast<PointerType>(fn->type->params[0]);
            if (!p0 || p0->elem != t || p0->is_const || fn->type->ret->kind != TK::void_) {
                D.error("S002", f->name_span, "'" + f->name + "' changes the value in place: it takes '*" + t->display + "' first and returns void");
                return;
            }
        }
        auto &list = t->ops[f->name];
        for (hir::Function *g : list)
            if (g->type && g->type->params == fn->type->params) {
                D.error("S003", f->name_span, "'" + f->name + "' with these parameter types is declared twice in '" + t->display + "'");
                D.note(g->decl->name_span, "the other one is here");
                return;
            }
        list.push_back(fn);
    }
    // 同一个运算符写了几份时符号名带参数的类型：Vec3.mul(Vec3,f32)（只有一份的不带）
    void name_overloads(NamedType *t) {
        for (auto &e : t->ops) {
            if (e.second.size() < 2) continue;
            for (hir::Function *fn : e.second) {
                std::string k;
                for (Type *p : fn->type->params) k += (k.empty() ? "" : ",") + type_key(p);
                fn->symbol += "(" + k + ")";
            }
        }
    }

    // 能不能落到 to 上（不报错：试着落一下，再把报的去掉）
    bool converts(hir::Expr *e, Type *to) {
        if (e->type == to) return true;
        size_t n = D.count();
        hir::Expr *c = coerce(e, to);
        bool ok = D.count() == n && c->type->kind != TK::error;
        D.truncate(n);
        return ok;
    }

    // 方法、运算符的 self：要 T 给值（经指针的解一层），要 *T / *const T 自动取地址（要能取、要改时要能改）；
    // 参数不是 self 的形式时 *no_self = true、返回空（调用处报）；取不了地址、不能改报错返回空
    hir::Expr *self_arg(hir::Expr *base, Type *self_t, NamedType *st, Span at, StringRef what, bool *no_self) {
        *no_self = false;
        Type *bt = base->type;
        if (self_t == st) return isa<PointerType>(bt) ? P.make<hir::Deref>(st, base->span, base) : base;
        auto *sp = dyn_cast<PointerType>(self_t);
        if (!sp || sp->elem != st || sp->many) {
            *no_self = true;
            return nullptr;
        }
        if (auto *bp = dyn_cast<PointerType>(bt)) {
            if (bp->is_const && !sp->is_const) {
                D.error("S009", at, "'" + what + "' takes *" + st->display + " but this is a *const pointer");
                return nullptr;
            }
            return coerce(base, self_t);
        }
        if (!is_place(base)) {
            D.error("S016", at, "'" + what + "' takes a pointer to self; store the value in a variable first");
            return nullptr;
        }
        if (!sp->is_const && !is_mutable(base)) {
            D.error("S009", at, "'" + what + "' changes self (takes *" + st->display + "); declare the variable with 'var'");
            return nullptr;
        }
        if (unaligned_place(base)) {
            D.error("S016", at, "'" + what + "' takes a pointer to self, and a field of a '@layout(.packed)' struct may be unaligned; copy it into a variable first");
            return nullptr;
        }
        return coerce(addr_of(base, at), self_t);
    }

    // 运算符要找重载的类型：结构体、联合；枚举只在写了 names 里的运算符时（== 、< 这些枚举本来就有）
    static NamedType *op_type(Type *t, std::initializer_list<StringRef> names) {
        auto *nt = dyn_cast<NamedType>(t);
        if (!nt) return nullptr;
        if (isa<EnumType>(nt) && llvm::none_of(names, [&](StringRef s) { return nt->ops.count(s) > 0; })) return nullptr;
        return nt;
    }
    static bool ptr_to(Type *p, Type *t) {
        auto *pp = dyn_cast<PointerType>(p);
        return pp && !pp->many && pp->elem == t;
    }
    // 在 t 的重载里按实参挑：先找每个实参的类型都一模一样的（参数是 *T、实参是 T 也算，自动取地址），再找都能不丢信息落过去的
    hir::Function *pick_op(NamedType *t, StringRef name, llvm::ArrayRef<hir::Expr *> args) {
        auto it = t->ops.find(name);
        if (it == t->ops.end()) return nullptr;
        for (int pass = 0; pass < 2; pass++)
            for (hir::Function *f : it->second) {
                if (!f->type || f->type->params.size() != args.size()) continue;
                bool ok = true;
                for (size_t i = 0; ok && i < args.size(); i++) {
                    Type *p = f->type->params[i];
                    bool exact = p == args[i]->type || ptr_to(p, args[i]->type);
                    ok = exact || (pass == 1 && converts(args[i], p));
                }
                if (ok) return f;
            }
        return nullptr;
    }
    // 只有一份 n 个参数的重载时它第 i 个参数的类型（.{ … }、.名字 这种要类型的实参按它查）
    static Type *only_param(NamedType *t, StringRef name, size_t n, size_t i) {
        auto it = t->ops.find(name);
        if (it == t->ops.end()) return nullptr;
        Type *r = nullptr;
        for (hir::Function *f : it->second) {
            if (!f->type || f->type->params.size() != n) continue;
            if (r) return nullptr;
            r = f->type->params[i];
        }
        return r;
    }
    static bool needs_type(const Node *n) { return isa<AnonInit>(n) || isa<EnumLit>(n) || isa<NullLit>(n); }
    hir::Expr *op_operand(const Node *n, NamedType *t, StringRef name, size_t nargs, size_t i) {
        Type *want = needs_type(n) ? only_param(t, name, nargs, i) : nullptr;
        return want ? expr(n, want) : check(n, nullptr);
    }
    hir::Expr *call_op(hir::Function *f, llvm::ArrayRef<hir::Expr *> args, Span span) {
        std::vector<hir::Expr *> xs;
        for (size_t i = 0; i < args.size(); i++) {
            Type *p = f->type->params[i];
            hir::Expr *x = nullptr;
            if (ptr_to(p, args[i]->type) || (ptr_to(p, f->owner) && isa<PointerType>(args[i]->type))) {
                bool no_self = false;
                x = self_arg(args[i], p, f->owner, args[i]->span, f->display, &no_self);
                if (!x) return error_expr(span);
            } else {
                x = coerce(args[i], p);
            }
            if (x->type->kind == TK::error) return error_expr(span);
            xs.push_back(x);
        }
        use(f);
        return P.make<hir::Call>(f->type->ret, span, f, std::move(xs));
    }
    // 没有这个重载时的报错：整个运算符都没写、写了但收不了这个类型
    hir::Expr *no_op(NamedType *t, StringRef name, Span at, hir::Expr *other) {
        std::string head = t->display + " has no '" + name.str() + "'";
        if (t->ops.count(name) && other) D.error("S012", at, head + " taking " + type_name(other->type));
        else if (name == "operator==" || name == "operator!=") D.error("S012", at, head + "; add '@derive(.eq)' or write 'operator=='");
        else if (name == "operator<" || name == "operator>" || name == "operator<=" || name == "operator>=") D.error("S012", at, head + "; add '@derive(.order)' or write 'operator<'");
        else D.error("S012", at, head);
        return error_expr(at);
    }

    // a op b 的重载：先在左边的类型里找；左边是基本类型（或者左边的类型没有收这两个的）时到右边的类型里找（2 * v，不自动交换两边）。
    // b 为空时按左边的重载查右边
    hir::Expr *op_binary(StringRef name, hir::Expr *a, const Node *rhs, hir::Expr *b, Span span, Span op_span) {
        NamedType *lt = op_type(a->type, {name});
        if (!b) b = lt ? op_operand(rhs, lt, name, 2, 1) : check(rhs, nullptr);
        if (b->type->kind == TK::error) return error_expr(span);
        if (lt)
            if (hir::Function *f = pick_op(lt, name, {a, b})) return call_op(f, {a, b}, span);
        NamedType *rt = op_type(b->type, {name});
        if (rt)
            if (hir::Function *f = pick_op(rt, name, {a, b}); f && (f->type->params[1] == rt || ptr_to(f->type->params[1], rt))) return call_op(f, {a, b}, span);
        if (!lt && !rt) {
            D.error("S002", op_span, "can't use '" + name.drop_front(8) + "' on " + type_name(a->type) + " and " + type_name(b->type));
            return error_expr(span);
        }
        return no_op(lt ? lt : rt, name, op_span, lt ? b : a);
    }

    // 只写了返回 bool 的 == / < 时推出别的比较：!= 是 !(==)，> 是 < 两边换，<= 是 !(两边换的 <)，>= 是 !(<)。
    // 两边换时先按从左到右存进临时变量（变量、常量本身不用存），求值顺序照旧
    hir::Expr *op_compare(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span) {
        std::string name = "operator" + std::string(tok_text(k));
        NamedType *lt = op_type(a->type, {name, "operator==", "operator<"});
        if (!lt || lt->ops.count(name)) return op_binary(name, a, rhs, nullptr, span, op_span);
        bool ne = k == Tok::bang_eq;
        StringRef base = ne ? "operator==" : k == Tok::eq_eq ? "" : "operator<";
        if (base.empty() || !lt->ops.count(base)) return no_op(lt, name, op_span, nullptr);
        hir::Expr *b = op_operand(rhs, lt, base, 2, 1);
        if (b->type->kind == TK::error) return error_expr(span);
        bool swap = k == Tok::gt || k == Tok::lt_eq, negate = ne || k == Tok::lt_eq || k == Tok::gt_eq;
        auto *pre = P.make<hir::Block>(span);
        if (swap) { // 两边都先算好
            auto hoist = [&](hir::Expr *&side) {
                if (isa<hir::LocalRef>(side) || isa<hir::GlobalRef>(side) || side->type->is_untyped() || isa<hir::IntConst>(side) || isa<hir::FloatConst>(side)) return;
                hir::Local *l = hidden_local("__op", side->type, side->span, false);
                pre->stmts.push_back(P.make<hir::VarStmt>(side->span, l, side));
                side = P.make<hir::LocalRef>(side->span, l);
            };
            hoist(a);
            hoist(b);
            std::swap(a, b);
        }
        hir::Function *f = pick_op(lt, base, {a, b});
        if (!f || f->type->ret->kind != TK::bool_) {
            if (f) D.error("S012", op_span, "'" + std::string(tok_text(k)) + "' is derived only from an '" + base.str() + "' that returns bool; write '" + name + "'");
            else D.error("S012", op_span, lt->display + " has no '" + name + "', and its '" + base.str() + "' doesn't take " + type_name(a->type) + " and " + type_name(b->type) + " to derive it");
            return error_expr(span);
        }
        hir::Expr *r = call_op(f, {a, b}, span);
        if (r->type->kind == TK::error) return r;
        if (negate) r = P.make<hir::Unary>(T.bool_t(), span, hir::UnOp::not_, r);
        return pre->stmts.empty() ? r : P.make<hir::StmtExpr>(r->type, span, pre, r);
    }

    // -a、~a
    hir::Expr *op_unary(StringRef name, NamedType *t, hir::Expr *e, Span span) {
        if (hir::Function *f = pick_op(t, name, {e})) return call_op(f, {e}, span);
        D.error("S012", span, t->display + " has no '" + name.str() + "' with one parameter");
        return error_expr(span);
    }

    // a[i] / g[x, y]：operator[]，返回指针时解一层（能赋值、取地址）
    hir::Expr *op_index(NamedType *t, hir::Expr *base, const Index *n) {
        std::vector<hir::Expr *> args{base};
        size_t nargs = 2 + n->more.size();
        args.push_back(op_operand(n->index, t, "operator[]", nargs, 1));
        for (size_t i = 0; i < n->more.size(); i++) args.push_back(op_operand(n->more[i], t, "operator[]", nargs, i + 2));
        for (hir::Expr *x : args)
            if (x->type->kind == TK::error) return error_expr(n->span);
        hir::Function *f = pick_op(t, "operator[]", args);
        if (!f) {
            if (t->ops.count("operator[]")) D.error("S012", n->span, t->display + " has no 'operator[]' taking these indices");
            else D.error("S002", n->span, "can't index " + t->display + " (only arrays, slices, [*]T and types with 'operator[]')");
            return error_expr(n->span);
        }
        hir::Expr *r = call_op(f, args, n->span);
        if (auto *p = dyn_cast<PointerType>(r->type); p && !p->many) return P.make<hir::Deref>(p->elem, n->span, r);
        return r;
    }

    // a[lo..hi] / a[lo..]：operator[..]，缺的上界是 a.len()
    hir::Expr *op_slice(NamedType *t, hir::Expr *base, const SliceExpr *n) {
        auto lenf = t->methods.find("len");
        if (!n->hi && lenf == t->methods.end()) {
            D.error("S012", n->span, "'" + source_text(n->base->span) + "[lo..]' needs '" + t->display + ".len()' for the upper bound");
            return error_expr(n->span);
        }
        auto *pre = P.make<hir::Block>(n->span);
        if (!n->hi && !isa<hir::LocalRef>(base) && !isa<hir::GlobalRef>(base)) {
            // a 要用两次（a.len() 和 operator[..]）：先存起来，位置存地址、值存值
            if (is_place(base)) {
                hir::Expr *addr = addr_of(base, base->span);
                hir::Local *l = hidden_local("__base", addr->type, base->span, false);
                pre->stmts.push_back(P.make<hir::VarStmt>(base->span, l, addr));
                base = P.make<hir::Deref>(t, base->span, P.make<hir::LocalRef>(base->span, l));
            } else {
                hir::Local *l = hidden_local("__base", base->type, base->span, true);
                pre->stmts.push_back(P.make<hir::VarStmt>(base->span, l, base));
                base = P.make<hir::LocalRef>(base->span, l);
            }
        }
        hir::Expr *lo = check(n->lo, nullptr);
        hir::Expr *hi = n->hi ? check(n->hi, nullptr) : nullptr;
        if (!hi) {
            // 上界用 a.len()：a 要算两次时先存起来（变量本身不用存）
            hir::Function *lf = lenf->second;
            bool no_self = false;
            if (!lf->type || lf->type->params.size() != 1) {
                D.error("S012", n->span, "'" + t->display + ".len' should take only self");
                return error_expr(n->span);
            }
            hir::Expr *self = self_arg(base, lf->type->params[0], t, n->base->span, lf->display, &no_self);
            if (!self) return error_expr(n->span);
            hi = P.make<hir::Call>(lf->type->ret, n->span, use(lf), std::vector<hir::Expr *>{self});
        }
        if (lo->type->kind == TK::error || hi->type->kind == TK::error) return error_expr(n->span);
        hir::Function *f = pick_op(t, "operator[..]", {base, lo, hi});
        if (!f) {
            if (t->ops.count("operator[..]")) D.error("S012", n->span, t->display + " has no 'operator[..]' taking these bounds");
            else D.error("S002", n->span, "can't slice " + t->display + " (only arrays, slices and types with 'operator[..]')");
            return error_expr(n->span);
        }
        hir::Expr *r = call_op(f, {base, lo, hi}, n->span);
        return pre->stmts.empty() || r->type->kind == TK::error ? r : P.make<hir::StmtExpr>(r->type, n->span, pre, r);
    }

    // a op= b：写了 operator+= 就用它（原地改）；没写就是 a = a + b，a 的位置只算一次
    hir::Stmt *op_assign(const Assign *a, hir::Expr *lhs, NamedType *t) {
        std::string tok = tok_text(a->op);
        std::string in_place = "operator" + tok, bin = "operator" + tok.substr(0, tok.size() - 1);
        if (t->ops.count(in_place)) {
            hir::Expr *b = op_operand(a->rhs, t, in_place, 2, 1);
            if (b->type->kind == TK::error) return nullptr;
            hir::Function *f = pick_op(t, in_place, {lhs, b});
            if (!f) {
                no_op(t, in_place, a->span, b);
                return nullptr;
            }
            return P.make<hir::ExprStmt>(a->span, call_op(f, {lhs, b}, a->span));
        }
        auto *blk = P.make<hir::Block>(a->span);
        hir::Expr *place = lhs;
        if (!isa<hir::LocalRef>(lhs) && !isa<hir::GlobalRef>(lhs)) {
            hir::Expr *addr = addr_of(lhs, lhs->span);
            hir::Local *l = hidden_local("__lhs", addr->type, lhs->span, false);
            blk->stmts.push_back(P.make<hir::VarStmt>(lhs->span, l, addr));
            place = P.make<hir::Deref>(lhs->type, lhs->span, P.make<hir::LocalRef>(lhs->span, l));
        }
        hir::Expr *v = op_binary(bin, place, a->rhs, nullptr, a->span, a->span);
        if (v->type->kind == TK::error) return nullptr;
        hir::Stmt *s = P.make<hir::AssignStmt>(a->span, place, coerce(v, lhs->type));
        if (blk->stmts.empty()) return s;
        blk->stmts.push_back(s);
        return blk;
    }

    // ------------------------------------------------------------ 元组、编译器造的结构体、按字段生成（syntax.md 第 5.2、5.3 节）

    // 能用几次、不用先存的：变量、常量、它们的字段
    static bool pure(const hir::Expr *e) {
        if (isa<hir::LocalRef>(e) || isa<hir::GlobalRef>(e) || isa<hir::IntConst>(e) || isa<hir::FloatConst>(e) || isa<hir::BoolConst>(e) || isa<hir::StrConst>(e)) return true;
        if (auto *f = dyn_cast<hir::FieldRef>(e)) return pure(f->base);
        return false;
    }
    // 要用两次的值：不是 pure 的先存进隐藏变量（只算一次，按写的先后）
    hir::Expr *hoist(hir::Expr *e, hir::Block *pre, const char *name = "__tmp") {
        if (pure(e) || e->type->kind == TK::error) return e;
        hir::Local *l = hidden_local(name, e->type, e->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(e->span, l, e));
        return P.make<hir::LocalRef>(e->span, l);
    }
    hir::Expr *with_pre(hir::Block *pre, hir::Expr *e) {
        return pre->stmts.empty() || e->type->kind == TK::error ? e : P.make<hir::StmtExpr>(e->type, e->span, pre, e);
    }

    // 没有期望的类型时的 .{ … }：都按位置是元组，都带名字（和空的 .{}）是编译器造的结构体；元素要自己有类型
    hir::Expr *anon_literal(const AnonInit *a) {
        bool named = a->items.empty() || !a->items[0].name.empty();
        std::vector<Type *> types;
        std::vector<std::string> names;
        std::vector<hir::Expr *> vals;
        bool bad = false;
        for (const InitItem &it : a->items) {
            if (it.spread) {
                D.error("S006", it.name_span, "'..x' needs the literal's type: write 'T{ ..x, … }' or give the variable a type");
                bad = true;
                continue;
            }
            if (it.name.empty() == named) {
                D.error("S002", it.value->span, "a struct literal names every field (or none: a tuple)");
                bad = true;
                continue;
            }
            if (named && llvm::is_contained(names, it.name.str())) {
                D.error("S003", it.name_span, "field '" + it.name + "' is given twice");
                bad = true;
                continue;
            }
            hir::Expr *v = expr(it.value, nullptr);
            if (v->type->kind == TK::error) {
                bad = true;
                continue;
            }
            if (v->type->is_untyped() || v->type->kind == TK::void_ || v->type->kind == TK::noreturn) {
                std::string fix = v->type->is_untyped() ? ": write '" + source_text(it.value->span) + (v->type->kind == TK::untyped_float ? " as f64'" : " as i32'") : "";
                D.error("S006", it.value->span, std::string(named ? "give the field a type" : "give the tuple element a type") + fix);
                bad = true;
                continue;
            }
            types.push_back(v->type);
            names.push_back(it.name.str());
            vals.push_back(v);
        }
        if (bad) return error_expr(a->span);
        StructType *st = named ? T.anon_struct(names, types) : T.tuple(types);
        return P.make<hir::StructInit>(st, a->span, std::move(vals));
    }

    // 元组、编译器造的结构体的 == / !=：逐个元素比（规则同 @derive(.eq)），右边按左边的类型查
    hir::Expr *struct_eq(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span) {
        auto *st = cast<StructType>(a->type);
        hir::Expr *b = expr(rhs, st);
        if (b->type->kind == TK::error) return error_expr(span);
        auto *pre = P.make<hir::Block>(span);
        a = hoist(a, pre);
        b = hoist(b, pre);
        hir::Expr *r = fields_eq(st, a, b, span, [&](size_t i) {
            std::string which = st->is_tuple() ? "element " + std::to_string(i) : "field '" + st->fields[i].name + "'";
            D.error("S002", op_span, which + " (" + type_name(st->fields[i].type) + ") has no ==");
        });
        if (!r) return error_expr(span);
        if (k == Tok::bang_eq) r = P.make<hir::Unary>(T.bool_t(), span, hir::UnOp::not_, r);
        return with_pre(pre, r);
    }

    // 一对值的 ==：数、bool、枚举、指针、错误照 C，字符串比内容，元组逐个元素，结构体 / 联合用它的 operator==；不支持返回空
    hir::Expr *value_eq(hir::Expr *x, hir::Expr *y, Span span) {
        Type *t = x->type;
        if (t->kind == TK::error) return P.make<hir::BoolConst>(T.bool_t(), span, false);
        bool own_eq = isa<NamedType>(t) && cast<NamedType>(t)->ops.count("operator==");
        if (t->is_numeric() || t->kind == TK::bool_ || (isa<EnumType>(t) && !own_eq) || isa<PointerType>(t) || isa<ErrorSetType>(t) || is_string(t))
            return P.make<hir::Compare>(T.bool_t(), span, hir::CmpOp::eq, x, y);
        if (auto *st = dyn_cast<StructType>(t); st && st->structural()) return fields_eq(st, x, y, span, [](size_t) {});
        if (auto *nt = dyn_cast<NamedType>(t))
            if (hir::Function *f = pick_op(nt, "operator==", {x, y}); f && f->type->ret->kind == TK::bool_) return call_op(f, {x, y}, span);
        return nullptr;
    }
    // 逐个字段比 ==：a、b 是 pure 的；字段不支持时 bad(第几个) 报错、返回空
    hir::Expr *fields_eq(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad) {
        hir::Expr *all = nullptr;
        bool ok = true;
        for (size_t i = 0; i < st->fields.size(); i++) {
            Type *ft = st->fields[i].type;
            hir::Expr *e = value_eq(P.make<hir::FieldRef>(ft, span, a, (unsigned)i), P.make<hir::FieldRef>(ft, span, b, (unsigned)i), span);
            if (!e) {
                bad(i);
                ok = false;
                continue;
            }
            all = all ? P.make<hir::Logical>(T.bool_t(), span, true, all, e) : e;
        }
        if (!ok) return nullptr;
        return all ? all : P.make<hir::BoolConst>(T.bool_t(), span, true);
    }

    // 一对值的 <：数、bool、枚举按整数，结构体用它的 operator<；不支持返回空（字符串不收）
    hir::Expr *value_lt(hir::Expr *x, hir::Expr *y, Span span) {
        Type *t = x->type;
        bool own_lt = isa<NamedType>(t) && cast<NamedType>(t)->ops.count("operator<");
        if (t->is_numeric() || t->kind == TK::bool_ || (isa<EnumType>(t) && !own_lt)) return P.make<hir::Compare>(T.bool_t(), span, hir::CmpOp::lt, x, y);
        if (auto *nt = dyn_cast<NamedType>(t))
            if (hir::Function *f = pick_op(nt, "operator<", {x, y}); f && f->type->ret->kind == TK::bool_) return call_op(f, {x, y}, span);
        return nullptr;
    }
    // @derive(.order)：按字段的先后，a.f < b.f 就是 true、b.f < a.f 就是 false、一样就看下一个（只用字段的 <）
    hir::Expr *fields_lt(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad) {
        hir::Expr *r = P.make<hir::BoolConst>(T.bool_t(), span, false);
        bool ok = true;
        for (size_t i = st->fields.size(); i-- > 0;) {
            Type *ft = st->fields[i].type;
            hir::Expr *x = P.make<hir::FieldRef>(ft, span, a, (unsigned)i), *y = P.make<hir::FieldRef>(ft, span, b, (unsigned)i);
            hir::Expr *lt = value_lt(x, y, span), *gt = lt ? value_lt(y, x, span) : nullptr;
            if (!lt || !gt) {
                bad(i);
                ok = false;
                continue;
            }
            auto *yes = P.make<hir::BoolConst>(T.bool_t(), span, true), *no = P.make<hir::BoolConst>(T.bool_t(), span, false);
            r = P.make<hir::IfExpr>(T.bool_t(), span, lt, yes, P.make<hir::IfExpr>(T.bool_t(), span, gt, no, r));
        }
        return ok ? r : nullptr;
    }

    // #hash 的值（u64）：整数、bool、枚举、指针、错误、浮点、字符串照运行时的 bs_hash_*，元组逐个元素混，
    // 结构体 / 联合调它的 hash 方法；要用几次的值存进 pre；不支持返回空
    hir::Expr *hash_of(hir::Expr *x, Span span, hir::Block *pre) {
        Type *t = x->type;
        Type *u64 = T.int_t(64, false);
        auto mk = [&](hir::HashKind k, hir::Expr *a, hir::Expr *b = nullptr) -> hir::Expr * { return P.make<hir::Hash>(u64, span, k, a, b); };
        if (t->is_int() || t->kind == TK::bool_ || isa<EnumType>(t) || isa<PointerType>(t) || isa<ErrorSetType>(t)) return mk(hir::HashKind::u64, x);
        if (t->is_float()) return mk(hir::HashKind::f64, x);
        if (is_string(t)) return mk(hir::HashKind::bytes, x);
        if (auto *st = dyn_cast<StructType>(t); st && st->structural()) return fields_hash(st, hoist(x, pre), span, pre, [](size_t) {});
        if (auto *nt = dyn_cast<NamedType>(t)) {
            auto it = nt->methods.find("hash");
            if (it == nt->methods.end() || !it->second->type || it->second->type->params.size() != 1 || it->second->type->ret != u64) return nullptr;
            bool no_self = false;
            hir::Expr *self = self_arg(x, it->second->type->params[0], nt, span, it->second->display, &no_self);
            if (!self) return nullptr;
            return P.make<hir::Call>(u64, span, use(it->second), std::vector<hir::Expr *>{self});
        }
        return nullptr;
    }
    // 逐个字段混哈希：h = #hash(f0)，h = mix(h, #hash(f1))……；x 是 pure 的
    hir::Expr *fields_hash(StructType *st, hir::Expr *x, Span span, hir::Block *pre, llvm::function_ref<void(size_t)> bad) {
        Type *u64 = T.int_t(64, false);
        hir::Expr *h = nullptr;
        bool ok = true;
        for (size_t i = 0; i < st->fields.size(); i++) {
            hir::Expr *fh = hash_of(P.make<hir::FieldRef>(st->fields[i].type, span, x, (unsigned)i), span, pre);
            if (!fh) {
                bad(i);
                ok = false;
                continue;
            }
            h = h ? P.make<hir::Hash>(u64, span, hir::HashKind::mix, h, fh) : fh;
        }
        if (!ok) return nullptr;
        return h ? h : P.make<hir::Hash>(u64, span, hir::HashKind::u64, P.make<hir::IntConst>(u64, span, APInt(64, 0)), nullptr);
    }

    // ------------------------------------------------------------ 属性（syntax.md 第 4.1 节）

    static bool known_attr(StringRef n) {
        static const StringRef all[] = {"inline", "cold", "hot", "export", "section", "deprecated", "align", "layout",
                                        "target", "float_mode", "unroll", "vectorize", "derive", "delegate", "flags"};
        return llvm::is_contained(all, n);
    }
    // 用错了地方的、不认识的：S025
    void attr_misplaced(const Attr &a, const char *site) {
        if (known_attr(a.name)) D.error("S025", a.span, "'@" + a.name + "' doesn't apply to " + site);
        else D.error("S025", a.span, "unknown attribute '@" + a.name + "'");
    }
    // 一个字符串实参：@section(".x")
    std::optional<std::string> attr_string(const Attr &a) {
        if (a.args.size() == 1)
            if (auto *s = dyn_cast<StringLit>(a.args[0])) return s->value.str();
        D.error("S025", a.span, "'@" + a.name + "' takes one string: '@" + a.name + "(\"…\")'");
        return std::nullopt;
    }
    // @align(64)：2 的幂，不对时报错给 0
    unsigned attr_align(const Attr &a) {
        if (a.args.size() == 1 && isa<IntLit>(a.args[0]))
            if (auto v = const_int(check(a.args[0], nullptr)); v && v->ule(1u << 16) && v->isPowerOf2()) return (unsigned)v->getZExtValue();
        D.error("S025", a.span, "'@align' takes a power of two from 1 to 65536: '@align(64)'");
        return 0;
    }
    // @deprecated / @deprecated("改用 xxx")：说明存进 World（用的地方可能在别的模块）
    const std::string *deprecation(const Attr &a) {
        std::string why;
        if (!a.args.empty()) {
            if (auto s = attr_string(a)) why = *s;
        }
        W.deprecations.push_back(std::make_unique<std::string>(why));
        return W.deprecations.back().get();
    }
    // 用到了 @deprecated 的声明：警告 S105
    void deprecated_use(const std::string *why, StringRef name, Span at) {
        if (why) warn("S105", at, "'" + name + "' is deprecated" + (why->empty() ? std::string() : ": " + *why));
    }
    const std::string *deprecated_decl(const void *decl) const {
        auto it = W.deprecated.find(decl);
        return it == W.deprecated.end() ? nullptr : it->second;
    }
    // 枚举成员的属性：只有 @deprecated
    const std::string *member_attrs(llvm::ArrayRef<Attr> attrs, const char *site) {
        const std::string *dep = nullptr;
        for (const Attr &a : attrs) {
            if (a.name == "deprecated") dep = deprecation(a);
            else attr_misplaced(a, site);
        }
        return dep;
    }

    void fn_attrs(hir::Function *fn, const FnDecl *f) {
        for (const Attr &a : f->attrs) {
            StringRef n = a.name;
            auto *el = a.args.size() == 1 ? dyn_cast<EnumLit>(a.args[0]) : nullptr;
            if (n == "inline") {
                if (el && el->name == "always") fn->inline_ = hir::Function::Inline::always;
                else if (el && el->name == "never") fn->inline_ = hir::Function::Inline::never;
                else D.error("S025", a.span, "'@inline' takes .always or .never");
            } else if (n == "cold" || n == "hot") {
                if (!a.args.empty()) D.error("S025", a.span, "'@" + n + "' takes no arguments");
                (n == "cold" ? fn->cold : fn->hot) = true;
            } else if (n == "export") { // 给 C 调：外部名字就是它（同 export fn）
                if (auto s = attr_string(a)) {
                    fn->is_export = true;
                    fn->symbol = *s;
                    fn->used_outside = true;
                }
            } else if (n == "section") {
                if (auto s = attr_string(a)) fn->section = *s;
            } else if (n == "target") { // @target("avx512f,bmi2") → "+avx512f,+bmi2"
                if (auto s = attr_string(a)) {
                    llvm::SmallVector<StringRef, 4> feats;
                    StringRef(*s).split(feats, ',', -1, false);
                    for (StringRef x : feats) fn->target_features += (fn->target_features.empty() ? "+" : ",+") + x.trim().str();
                }
            } else if (n == "float_mode") {
                if (el && el->name == "fast") fn->fast_math = true;
                else if (el && el->name == "strict") fn->fast_math = false;
                else if (!el && a.args.size() == 1 && isa<AnonInit>(a.args[0])) unsupported(a.span, "'@float_mode' with a set of flags (only .fast / .strict for now)");
                else D.error("S025", a.span, "'@float_mode' takes .fast or .strict");
            } else if (n == "deprecated") {
                W.deprecated[f] = deprecation(a);
            } else {
                attr_misplaced(a, "a function");
            }
        }
    }

    void global_attrs(hir::Global *g, const VarDecl *v) {
        for (const Attr &a : v->attrs) {
            if (a.name == "align") {
                g->align = attr_align(a);
            } else if (a.name == "section") {
                if (auto s = attr_string(a)) g->section = *s;
            } else if (a.name == "export") {
                if (auto s = attr_string(a)) {
                    g->is_export = true;
                    g->symbol = *s;
                    g->used_outside = true;
                }
            } else if (a.name == "deprecated") {
                W.deprecated[v] = deprecation(a);
            } else {
                attr_misplaced(a, "a global variable");
            }
        }
    }

    bool has_type_attr(const NamedType *t, StringRef name) const {
        auto it = type_attrs_.find(t);
        return it != type_attrs_.end() && llvm::any_of(it->second.attrs, [&](const Attr &a) { return a.name == name; });
    }

    // 类型声明上的属性（类型解析完、方法都登记了以后）：@derive、@layout、@deprecated（@flags 在排成员时就用了）
    void apply_type_attrs(NamedType *t) {
        auto it = type_attrs_.find(t);
        if (it == type_attrs_.end()) return;
        for (const Attr &a : it->second.attrs) {
            if (a.name == "derive") derive(t, a, it->second.at);
            else if (a.name == "flags") {
                if (!isa<EnumType>(t)) D.error("S025", it->second.at, "'@flags' applies to enums");
            } else if (a.name == "layout") layout_attr(t, a, it->second.at);
            else if (a.name == "deprecated") W.deprecated[t] = deprecation(a);
            else if (a.name == "align") unsupported(a.span, "'@align' on a type (comes with explicit struct layout)");
            else attr_misplaced(a, "a type");
        }
    }

    // @derive(.eq, .hash, .order, .deinit)：按字段生成普通的方法，手写了的用手写的（syntax.md 第 5.2 节）
    void derive(NamedType *t, const Attr &a, Span decl_span) {
        auto *st = dyn_cast<StructType>(t);
        if (!st) {
            D.error("S025", decl_span, "'@derive' applies to structs");
            return;
        }
        auto field_bad = [&](const char *what, size_t i) {
            const StructField &f = st->fields[i];
            D.error("S002", f.span, std::string("@derive(.") + what + ") can't handle field '" + f.name + "' (" + type_name(f.type) + ")");
        };
        for (Node *arg : a.args) {
            auto *el = dyn_cast<EnumLit>(arg);
            StringRef what = el ? el->name : StringRef();
            if (what == "eq") {
                if (st->ops.count("operator==")) continue; // 手写了的用手写的
                hir::Function *fn = synth_fn(st, "operator==", "eq", {{"a", st}, {"b", st}}, T.bool_t());
                hir::Expr *r = fields_eq(st, param_ref(fn, 0), param_ref(fn, 1), st->span, [&](size_t i) { field_bad("eq", i); });
                set_body(fn, nullptr, r);
                st->ops["operator=="].push_back(fn);
            } else if (what == "order") {
                if (st->ops.count("operator<")) continue;
                hir::Function *fn = synth_fn(st, "operator<", "lt", {{"a", st}, {"b", st}}, T.bool_t());
                hir::Expr *r = fields_lt(st, param_ref(fn, 0), param_ref(fn, 1), st->span, [&](size_t i) { field_bad("order", i); });
                set_body(fn, nullptr, r);
                st->ops["operator<"].push_back(fn);
            } else if (what == "hash") {
                if (st->methods.count("hash")) continue;
                hir::Function *fn = synth_fn(st, "hash", "hash", {{"self", st}}, T.int_t(64, false));
                auto *pre = P.make<hir::Block>(st->span);
                hir::Expr *h = fields_hash(st, param_ref(fn, 0), st->span, pre, [&](size_t i) { field_bad("hash", i); });
                set_body(fn, pre, h);
                st->methods["hash"] = fn;
            } else if (what == "deinit") {
                derive_deinit(st);
            } else if (what == "format") {
                Symbol *io = own_symbol("io");
                if (!io || io->kind != Symbol::Kind::std_module) D.error("S004", decl_span, "@derive(.format) needs std.fmt: import std.io");
                else unsupported(arg->span, "@derive(.format) (comes with std.fmt in batch 4)");
            } else {
                D.error("S025", arg->span, "'@derive' takes .eq, .hash, .order, .format, .deinit");
            }
        }
    }

    // @derive(.deinit)：按声明的倒序调那些按值放着、自己有 deinit 的字段（指针、切片不归它管）；
    // 字段的 deinit 要别的参数（分配器）时，生成的 deinit 也收同样的参数传下去
    void derive_deinit(StructType *st) {
        if (st->methods.count("deinit")) return;
        std::vector<std::pair<size_t, hir::Function *>> owned;
        for (size_t i = st->fields.size(); i-- > 0;) {
            auto *nt = dyn_cast<NamedType>(st->fields[i].type);
            if (!nt) continue;
            auto it = nt->methods.find("deinit");
            if (it != nt->methods.end() && it->second->type && !it->second->type->params.empty()) owned.push_back({i, it->second});
        }
        std::vector<std::pair<const char *, Type *>> params{{"self", T.pointer(st, false)}};
        std::vector<std::string> names; // 参数名照第一个字段的 deinit
        const FnType *first = owned.empty() ? nullptr : owned[0].second->type;
        if (first) {
            for (size_t k = 1; k < first->params.size(); k++) names.push_back(owned[0].second->params[k]->name);
            for (size_t k = 1; k < first->params.size(); k++) params.push_back({names[k - 1].c_str(), first->params[k]});
        }
        for (auto &[i, fd] : owned)
            if (!std::equal(fd->type->params.begin() + 1, fd->type->params.end(), first->params.begin() + 1, first->params.end()))
                D.error("S002", st->fields[i].span, "@derive(.deinit): the 'deinit' of field '" + st->fields[i].name + "' takes other arguments than the one of '" + st->fields[owned[0].first].name + "'");
        hir::Function *fn = synth_fn(st, "deinit", "deinit", params, T.void_t());
        auto *body = P.make<hir::Block>(st->span);
        hir::Expr *self = P.make<hir::Deref>(st, st->span, param_ref(fn, 0));
        for (auto &[i, fd] : owned) {
            hir::Expr *field = P.make<hir::FieldRef>(st->fields[i].type, st->span, self, (unsigned)i);
            std::vector<hir::Expr *> args{isa<PointerType>(fd->type->params[0]) ? addr_of(field, st->span) : field};
            for (size_t k = 1; k < fn->params.size() && k < fd->type->params.size(); k++) args.push_back(param_ref(fn, k));
            body->stmts.push_back(P.make<hir::ExprStmt>(st->span, P.make<hir::Call>(fd->type->ret, st->span, use(fd), std::move(args))));
        }
        fn->body = body;
        st->methods["deinit"] = fn;
    }

    // ------------------------------------------------------------ 组合：@delegate（syntax.md 第 12.2 节）

    // 字段上写 @delegate(接口) / @delegate(.{ .名字, … })：生成转发到这个字段的方法（普通的方法，内联）；
    // 自己写了同名方法的不生成；两个字段转发同一个名字、自己又没写是 S003
    void apply_delegates(StructType *st) {
        auto it = delegates_.find(st);
        if (it == delegates_.end()) return;
        struct Plan {
            std::string name;
            size_t field;
            hir::Function *target;
            const Attr *attr;
        };
        std::vector<Plan> plans;
        std::set<std::string> conflicted;
        for (auto &[fi, a] : it->second) {
            if (fi >= st->fields.size()) continue;
            Type *ft = st->fields[fi].type;
            if (auto *p = dyn_cast<PointerType>(ft); p && !p->many) ft = p->elem;
            auto *nt = dyn_cast<NamedType>(ft);
            if (!nt) {
                if (ft->kind != TK::error) D.error("S025", a->span, "'@delegate' delegates to a field whose type is a struct, union or enum, found " + type_name(st->fields[fi].type));
                continue;
            }
            std::vector<std::pair<std::string, hir::Function *>> names;
            if (a->args.size() == 1 && isa<AnonInit>(a->args[0])) { // .{ .set_tint }：只转发点名的
                for (const InitItem &item : cast<AnonInit>(a->args[0])->items) {
                    auto *el = item.name.empty() ? dyn_cast<EnumLit>(item.value) : nullptr;
                    if (!el) {
                        D.error("S025", item.value->span, "'@delegate(.{ … })' lists method names: '.{ .name, … }'");
                        continue;
                    }
                    auto m = nt->methods.find(el->name);
                    if (m == nt->methods.end()) D.error("S012", el->span, "'" + nt->display + "' has no method '" + el->name + "' to delegate");
                    else names.push_back({el->name.str(), m->second});
                }
            } else if (InterfaceType *iface = a->args.size() == 1 ? dyn_cast<InterfaceType>(alias_type(a->args[0]) ? alias_type(a->args[0]) : T.error()) : nullptr) {
                // 接口：它的方法都转发（字段的类型覆盖了默认实现就转到它的，没覆盖就是默认的）
                for (size_t k = 0; k < iface->methods.size(); k++) {
                    const InterfaceMethod &im = iface->methods[k];
                    auto m = nt->methods.find(im.name);
                    if (m != nt->methods.end()) names.push_back({im.name, m->second});
                    else if (im.decl->body) names.push_back({im.name, W.mods[im.owner_unit]->iface_default(iface, k, nt)});
                    else D.error("S012", a->span, "'" + nt->display + "' has no method '" + im.name + "' that '" + iface->display + "' needs");
                }
            } else {
                D.error("S025", a->span, "'@delegate' takes an interface or '.{ .name, … }'");
                continue;
            }
            for (auto &[name, target] : names) {
                if (st->methods.count(name) || conflicted.count(name)) continue; // 自己写了：不生成
                auto other = llvm::find_if(plans, [&](const Plan &p) { return p.name == name; });
                if (other != plans.end()) {
                    D.error("S003", a->span, "'" + st->fields[other->field].name + "' and '" + st->fields[fi].name + "' both delegate '" + name +
                                                 "'; remove one, or write '" + name + "' in '" + st->display + "' to choose");
                    D.note(other->attr->span, "the other '@delegate' is here");
                    conflicted.insert(name);
                    continue;
                }
                plans.push_back({name, fi, target, a});
            }
        }
        for (const Plan &p : plans)
            if (!conflicted.count(p.name)) forward_fn(st, p.field, p.name, p.target);
    }

    // 转发方法：self 的形式跟着字段的方法（T / *T / *const T），参数、返回类型照抄；体就是 self.field.name(…)
    void forward_fn(StructType *st, size_t fi, const std::string &name, hir::Function *target) {
        FnType *tt = target->type;
        Type *ft = st->fields[fi].type;
        auto *fp = dyn_cast<PointerType>(ft);
        NamedType *nt = cast<NamedType>(fp ? fp->elem : ft);
        Type *self0 = tt && !tt->params.empty() ? tt->params[0] : nullptr;
        auto *sp = dyn_cast_or_null<PointerType>(self0);
        if (!self0 || (self0 != nt && !(sp && sp->elem == nt && !sp->many))) {
            D.error("S012", st->fields[fi].span, "'" + nt->display + "." + name + "' has no self parameter; only methods are delegated");
            return;
        }
        Type *gself = sp ? (Type *)T.pointer(st, sp->is_const) : st;
        std::vector<std::string> names{"self"};
        for (size_t k = 1; k < tt->params.size(); k++) names.push_back(k < target->params.size() ? target->params[k]->name : "arg" + std::to_string(k));
        std::vector<std::pair<const char *, Type *>> params{{"self", gself}};
        for (size_t k = 1; k < tt->params.size(); k++) params.push_back({names[k].c_str(), tt->params[k]});
        hir::Function *fn = synth_fn(st, name, name, params, tt->ret);
        fn->inline_ = hir::Function::Inline::always;
        Span s = st->fields[fi].span;
        hir::Expr *self = param_ref(fn, 0);
        hir::Expr *base = sp ? (hir::Expr *)P.make<hir::Deref>(st, s, self) : self;
        hir::Expr *field = P.make<hir::FieldRef>(ft, s, base, (unsigned)fi);
        hir::Expr *arg0 = nullptr;
        if (!sp) arg0 = fp ? (hir::Expr *)P.make<hir::Deref>(nt, s, field) : field;       // 方法收值
        else if (fp) arg0 = coerce(field, self0);                                        // 字段本来就是指针
        else arg0 = coerce(addr_of(field, s), self0);                                    // 取字段的地址
        std::vector<hir::Expr *> args{arg0};
        for (size_t k = 1; k < fn->params.size(); k++) args.push_back(param_ref(fn, k));
        hir::Expr *call = P.make<hir::Call>(tt->ret, s, use(target), std::move(args));
        auto *body = P.make<hir::Block>(s);
        if (tt->ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(s, call));
        else body->stmts.push_back(P.make<hir::ReturnStmt>(s, call));
        fn->body = body;
        st->methods[name] = fn;
    }

    // 编译器生成的方法（@derive、@delegate）：没有语法树，体直接用 HIR 搭（不进查体的队列）
    hir::Function *synth_fn(NamedType *t, StringRef name, StringRef word, llvm::ArrayRef<std::pair<const char *, Type *>> params, Type *ret) {
        auto *fn = P.make<hir::Function>();
        fn->owner = t;
        fn->span = t->span;
        fn->display = t->display + "." + name.str();
        fn->symbol = t->name + "." + word.str();
        fn->module = unit_;
        std::vector<Type *> ps;
        for (auto &[n, pt] : params) {
            auto *l = P.make<hir::Local>();
            l->name = n;
            l->type = pt;
            l->span = t->span;
            l->is_param = true;
            l->used = true;
            l->param_index = (unsigned)ps.size();
            fn->params.push_back(l);
            ps.push_back(pt);
        }
        fn->type = T.function(ps, ret);
        P.functions.push_back(fn);
        return fn;
    }
    hir::Expr *param_ref(hir::Function *fn, size_t i) { return P.make<hir::LocalRef>(fn->span, fn->params[i]); }
    // 体是先跑 pre、再 return value（value 为空：生成的时候报过错了，放一个出错的值，反正不会生成）
    void set_body(hir::Function *fn, hir::Block *pre, hir::Expr *value) {
        auto *b = pre ? pre : P.make<hir::Block>(fn->span);
        b->stmts.push_back(P.make<hir::ReturnStmt>(fn->span, value ? value : error_expr(fn->span)));
        fn->body = b;
    }

    // ------------------------------------------------------------ 按位排：packed struct、@flags（syntax.md 第 5、7.1 节）
    // 字段 / 一位的读写在这里就展开成整数的移位、掩码；生成时 packed struct 就是它底下的整数

    static EnumType *flags_enum(Type *t) {
        auto *e = dyn_cast<EnumType>(t);
        return e && e->flags ? e : nullptr;
    }
    static StructType *packed_struct(Type *t) {
        auto *s = dyn_cast<StructType>(t);
        return s && s->backing ? s : nullptr;
    }
    // 按位运算用的无符号整数：packed struct 的底下整数、@flags 的标签
    IntType *bits_type(Type *t) {
        if (auto *s = packed_struct(t)) return T.int_t(s->backing->bits, false);
        if (auto *e = flags_enum(t)) return e->tag;
        return nullptr;
    }
    hir::Expr *uconst(IntType *w, const APInt &v, Span s) { return P.make<hir::IntConst>(w, s, v.zextOrTrunc(w->bits)); }
    hir::Expr *uconst(IntType *w, u64 v, Span s) { return P.make<hir::IntConst>(w, s, APInt(w->bits, v)); }
    hir::Expr *bin(IntType *w, hir::BinOp op, hir::Expr *a, hir::Expr *b, Span s) { return P.make<hir::Binary>(w, s, op, a, b); }
    // 一个值的位，放大 / 截到 w：packed struct → 它的整数、bool → 0 / 1、枚举和有符号的整数按无符号的位
    hir::Expr *to_bits(hir::Expr *v, IntType *w) {
        Span s = v->span;
        Type *t = v->type;
        if (t->kind == TK::bool_) return P.make<hir::Cast>(w, s, hir::CastKind::bool_to_int, v, false);
        unsigned bits = packed_bits(t);
        IntType *u = T.int_t(bits, false);
        if (packed_struct(t)) v = P.make<hir::Cast>(u, s, hir::CastKind::reinterpret, v, false);
        else if (t != u) v = P.make<hir::Cast>(u, s, hir::CastKind::int_resize, v, false); // 同宽：只是换个看法
        if (u != w) v = P.make<hir::Cast>(w, s, hir::CastKind::int_resize, v, false);     // 无符号：零扩展或截断
        return v;
    }
    // 从 w 位的整数里取出第 off 位起的 n 位，变成 ft
    hir::Expr *from_bits(hir::Expr *x, Type *ft, unsigned off, Span s) {
        auto *w = cast<IntType>(x->type);
        unsigned n = packed_bits(ft);
        if (off) x = bin(w, hir::BinOp::shr, x, uconst(w, off, s), s);
        if (n < w->bits) x = bin(w, hir::BinOp::band, x, uconst(w, APInt::getLowBitsSet(w->bits, n), s), s);
        if (ft->kind == TK::bool_) return P.make<hir::Compare>(T.bool_t(), s, hir::CmpOp::ne, x, uconst(w, 0, s));
        IntType *u = T.int_t(n, false);
        if (u != w) x = P.make<hir::Cast>(u, s, hir::CastKind::int_resize, x, false);
        if (packed_struct(ft)) return P.make<hir::Cast>(ft, s, hir::CastKind::reinterpret, x, false);
        if (isa<EnumType>(ft)) return P.make<hir::Cast>(ft, s, hir::CastKind::int_to_enum, x, false);
        return ft == u ? x : P.make<hir::Cast>(ft, s, hir::CastKind::int_resize, x, false);
    }
    // w 位的整数变回 packed struct / @flags 枚举
    hir::Expr *bits_back(hir::Expr *x, Type *t, Span s) {
        return P.make<hir::Cast>(t, s, packed_struct(t) ? hir::CastKind::reinterpret : hir::CastKind::int_to_enum, x, false);
    }

    // packed struct 的字段、@flags 的一位：读出来的值记下它从哪来（赋值、取地址要认出它）
    struct BitField {
        hir::Expr *base; // packed struct / @flags 的值或位置（经指针的已经解了引用）
        Type *type;      // 字段的类型（一位是 bool）
        unsigned off;    // 从第几位起
        bool is_flag;
    };
    hir::Expr *bit_read(hir::Expr *base, Type *ft, unsigned off, bool is_flag, Span s) {
        hir::Expr *r = from_bits(to_bits(base, bits_type(base->type)), ft, off, s);
        bit_fields_[r] = {base, ft, off, is_flag};
        return r;
    }
    // 给一个字段 / 一位赋值：旧的位清掉、新的放进去，整个写回去（位置不简单时先取地址存起来）
    hir::Stmt *bit_assign(const Assign *a, const BitField &bf) {
        hir::Expr *base = bf.base;
        std::string what = bf.is_flag ? "a flag" : "a field of a packed struct";
        if (!is_place(base)) {
            D.error("S016", a->lhs->span, "can't assign to " + what + " of a temporary value; store it in a variable first");
            return nullptr;
        }
        if (!is_mutable(base)) {
            D.error("S009", a->lhs->span, "can't assign to a constant (declare it with 'var', or reach it through a *T pointer)");
            return nullptr;
        }
        if (a->op != Tok::eq && bf.is_flag) {
            D.error("S002", a->span, "a flag is a bool: set it with '='");
            return nullptr;
        }
        auto *blk = P.make<hir::Block>(a->span);
        hir::Expr *place = base;
        if (!pure(base)) {
            hir::Expr *addr = addr_of(base, base->span);
            hir::Local *l = hidden_local("__bits", addr->type, base->span, false);
            blk->stmts.push_back(P.make<hir::VarStmt>(base->span, l, addr));
            place = P.make<hir::Deref>(base->type, base->span, P.make<hir::LocalRef>(base->span, l));
        }
        IntType *w = bits_type(base->type);
        Span s = a->span;
        hir::Expr *v = nullptr;
        if (a->op == Tok::eq) {
            v = expr(a->rhs, bf.type);
        } else { // f.level += 1：读出来算完再写
            std::optional<hir::BinOp> op = compound_op(a->op);
            hir::Expr *old = from_bits(to_bits(place, w), bf.type, bf.off, s);
            hir::Expr *rhs = expr(a->rhs, bf.type);
            if (!op || !arith_ok(*op, bf.type, s)) return nullptr;
            v = P.make<hir::Binary>(bf.type, s, *op, old, rhs);
        }
        if (v->type->kind == TK::error) return nullptr;
        unsigned n = packed_bits(bf.type);
        APInt mask = APInt::getBitsSet(w->bits, bf.off, bf.off + n);
        hir::Expr *cleared = bin(w, hir::BinOp::band, to_bits(place, w), uconst(w, ~mask, s), s);
        hir::Expr *set = to_bits(v, w);
        if (bf.off) set = bin(w, hir::BinOp::shl, set, uconst(w, bf.off, s), s);
        hir::Expr *joined = bin(w, hir::BinOp::bor, cleared, set, s);
        blk->stmts.push_back(P.make<hir::AssignStmt>(s, place, bits_back(joined, base->type, s)));
        return blk->stmts.size() == 1 ? blk->stmts[0] : blk;
    }

    // packed struct 的字面量：字段按位或起来；都是常量时直接算成一个常量（全局变量的初值要它）
    hir::Expr *packed_value(StructType *st, const std::vector<hir::Expr *> &fields, Span s) {
        IntType *w = bits_type(st);
        APInt folded(w->bits, 0);
        bool all_const = true;
        hir::Expr *acc = nullptr;
        for (size_t i = 0; i < fields.size(); i++) {
            hir::Expr *f = fields[i];
            if (f->type->kind == TK::error) return error_expr(s);
            unsigned off = st->bit_offset[i], n = packed_bits(st->fields[i].type);
            std::optional<APInt> c;
            if (auto *b = dyn_cast<hir::BoolConst>(f)) c = APInt(64, b->value);
            else c = const_int(f);
            if (c) folded |= (c->zextOrTrunc(w->bits) & APInt::getLowBitsSet(w->bits, n)) << off;
            else all_const = false;
            hir::Expr *x = to_bits(f, w);
            if (off) x = bin(w, hir::BinOp::shl, x, uconst(w, off, s), s);
            acc = acc ? bin(w, hir::BinOp::bor, acc, x, s) : x;
        }
        if (all_const) return P.make<hir::IntConst>(st, s, folded);
        return bits_back(acc ? acc : uconst(w, 0, s), st, s);
    }

    // .{ .shift, .alt }：列出来的成员的位或起来；.{} 是全不选
    hir::Expr *flags_value(EnumType *et, llvm::ArrayRef<InitItem> items, Span s) {
        APInt v(et->tag->bits, 0);
        for (const InitItem &it : items) {
            auto *el = it.name.empty() && !it.spread ? dyn_cast<EnumLit>(it.value) : nullptr;
            if (!el) {
                D.error("S002", it.value->span, "a flags literal lists members: '.{ ." + (et->members.empty() ? std::string("a") : et->members[0].name) + ", … }'");
                return error_expr(s);
            }
            int i = et->member_index(el->name);
            if (i < 0) {
                D.error("S012", el->span, "'" + et->display + "' has no member '" + el->name + "'");
                return error_expr(s);
            }
            v |= et->members[(size_t)i].value;
        }
        return P.make<hir::IntConst>(et, s, v);
    }

    // @layout(.packed)：按字节紧排（LLVM 的 packed 结构体）；字段只收标量、数组和别的紧排的结构体
    //（生成时字段的读写按 1 字节对齐；字段不能取地址，地址可能没对齐）
    void layout_attr(NamedType *t, const Attr &a, Span at) {
        auto *el = a.args.size() == 1 ? dyn_cast<EnumLit>(a.args[0]) : nullptr;
        if (!el || el->name != "packed") {
            D.error("S025", a.span, "'@layout' takes .packed");
            return;
        }
        auto *st = dyn_cast<StructType>(t);
        if (!st || st->decl->packed) {
            D.error("S025", at, st ? "a 'packed struct(…)' is laid out by bits already; '@layout(.packed)' is for byte layout" : "'@layout' applies to structs");
            return;
        }
        bool ok = true;
        for (const StructField &f : st->fields)
            if (!byte_packable(f.type)) {
                D.error("S002", f.span, "a '@layout(.packed)' struct's field is a number, bool, enum, pointer, array or another packed struct; '" + f.name + "' is " + type_name(f.type));
                ok = false;
            }
        st->byte_packed = ok;
    }
    static bool byte_packable(const Type *t) {
        if (t->is_int() || t->is_float() || t->kind == TK::bool_ || isa<EnumType>(t) || isa<PointerType>(t)) return true;
        if (auto *a = dyn_cast<ArrayType>(t)) return byte_packable(a->elem);
        if (auto *s = dyn_cast<StructType>(t)) return s->byte_packed || s->backing;
        return false;
    }
    // 地址可能没对齐的位置：@layout(.packed) 结构体的字段（和它里面的元素）
    static bool unaligned_place(const hir::Expr *e) {
        if (auto *f = dyn_cast<hir::FieldRef>(e)) {
            auto *st = dyn_cast<StructType>(f->base->type);
            return (st && st->byte_packed) || unaligned_place(f->base);
        }
        if (auto *i = dyn_cast<hir::IndexRef>(e); i && isa<ArrayType>(i->base->type)) return unaligned_place(i->base);
        return false;
    }

    // ------------------------------------------------------------ 编译期求值（syntax.md 第 16 节，comptime.cpp 解释 HIR）

    ComptimeHooks hooks() {
        ComptimeHooks h;
        h.ensure_body = [this](hir::Function *fn) { return ensure_body(fn); };
        h.const_local = [this](const hir::Local *l) -> hir::Expr * { return const_inits_.lookup(l); };
        return h;
    }
    // 不写 comptime 也在编译期算的（全局常量的初值、数组的长度）：算不了不报错，给空
    hir::Expr *fold(hir::Expr *e, Span at) { return comptime_eval(P, T, D, hooks(), e, at, /*quiet=*/true); }
    // 表达式里有没有调函数（全局常量的初值要调函数得写 comptime）
    static bool calls_function(const hir::Expr *e) {
        if (isa<hir::Call>(e)) return true;
        if (auto *b = dyn_cast<hir::Binary>(e)) return calls_function(b->lhs) || calls_function(b->rhs);
        if (auto *u = dyn_cast<hir::Unary>(e)) return calls_function(u->operand);
        if (auto *c = dyn_cast<hir::Cast>(e)) return calls_function(c->value);
        if (auto *c = dyn_cast<hir::Compare>(e)) return calls_function(c->lhs) || calls_function(c->rhs);
        if (auto *s = dyn_cast<hir::StructInit>(e)) return llvm::any_of(s->fields, [](const hir::Expr *f) { return calls_function(f); });
        if (auto *a = dyn_cast<hir::ArrayInit>(e)) return llvm::any_of(a->elems, [](const hir::Expr *f) { return calls_function(f); });
        if (auto *f = dyn_cast<hir::FieldRef>(e)) return calls_function(f->base);
        if (auto *i = dyn_cast<hir::IndexRef>(e)) return calls_function(i->base) || calls_function(i->index);
        return false;
    }
    // 编译期调到的函数：还没查函数体的先查（存下、查完换回正在查的东西）
    bool ensure_body(hir::Function *fn) {
        if (fn->body) return true;
        if (!fn->decl || !fn->decl->body || fn->is_extern) return false;
        if (fn->module != unit_) return W.mods[fn->module]->ensure_body(fn);
        BodyState saved = save_body();
        Env *e = env_;
        NamedType *cs = cur_struct_;
        Type *st = self_type_;
        InterfaceType *ic = iface_ctx_;
        bool qw = quiet_warnings_;
        auto frames = std::move(frames_);
        auto pastes = std::move(pastes_);
        frames_.clear();
        pastes_.clear();
        check_body(fn);
        frames_ = std::move(frames);
        pastes_ = std::move(pastes);
        env_ = e, cur_struct_ = cs, self_type_ = st, iface_ctx_ = ic, quiet_warnings_ = qw;
        restore_body(saved);
        return fn->body != nullptr;
    }

    // ------------------------------------------------------------ 内建（#name(…)）、反射（syntax.md 第 16 节）

    hir::Expr *builtin(const BuiltinCall *b) {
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
        if (name == "expect_error") return expect_error(b);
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
        unsupported(s, "#" + name.str());
        return error_expr(s);
    }

    // 类型当值（类型是 type，只在编译期有）
    hir::Expr *type_value(Type *t, Span s) {
        if (!t || t->kind == TK::error) return error_expr(s);
        return P.make<hir::TypeValue>(T.meta_t(), s, t);
    }
    // 当类型用的值（f.type、inline for 的捕获、类型函数的结果）：要检查时就知道
    Type *type_of_value(hir::Expr *e, Span at) {
        e = ct_known(e);
        if (e->type->kind == TK::error) return T.error();
        if (auto *tv = dyn_cast<hir::TypeValue>(e)) return tv->of;
        if (e->type->kind == TK::meta) D.error("S019", at, "this type must be known while checking (a 'type' variable of a type function can't be used as a type)");
        else D.error("S018", at, "a type was expected here, found a value of type " + type_name(e->type));
        return T.error();
    }
    Type *value_type(const Node *n) { return type_of_value(check(n, nullptr), n->span); }

    bool in_type_fn() const { return cur_fn_ && cur_fn_->type && cur_fn_->type->ret->kind == TK::meta; }

    // 编译期就知道的值折成常量（常量、类型、inline for 的捕获、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；
    // 不知道的原样返回，不报错
    hir::Expr *ct_known(hir::Expr *e) {
        if (is_constant(e) || !ct_leaves(e)) return e;
        hir::Expr *r = fold(e, e->span);
        return r ? r : e;
    }
    bool ct_leaves(const hir::Expr *e) {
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
        default: return is_constant(e);
        }
    }
    // 编译期就知道的字符串（字面量、常量、f.name）；不知道时报 S019
    const hir::StrConst *ct_string(const Node *n, StringRef what) {
        hir::Expr *e = ct_known(check(n, nullptr));
        if (auto *sc = dyn_cast<hir::StrConst>(e)) return sc;
        if (e->type->kind == TK::error) return nullptr;
        if (!is_string(e->type)) D.error("S002", n->span, what + " is a string ([]const u8), found " + type_name(e->type));
        else D.error("S019", n->span, what + " must be known at compile time");
        return nullptr;
    }

    // #StructField：.default 不写就是没有默认值（反射的记录在 TypeTable 里，默认值是 HIR，在这里补）
    StructType *struct_field_type() {
        StructType *sf = T.struct_field_t();
        if (!sf->fields[2].default_value) sf->fields[2].default_value = P.make<hir::Undef>(T.anyval_t(), Span{});
        return sf;
    }

    // #fields(T)：结构体的字段、联合的变体、元组的元素是 [N]#StructField，枚举的成员是 [N]#EnumField；都是常量
    hir::Expr *fields_of(Type *t, Span s, Span arg) {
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
        auto item = [&](const std::string &name, Type *ft) {
            return P.make<hir::StructInit>(sf, s, std::vector<hir::Expr *>{str(name), type_value(ft, s), P.make<hir::Undef>(T.anyval_t(), s)});
        };
        if (auto *st = dyn_cast<StructType>(t)) {
            if (auto *nt = dyn_cast<NamedType>(st)) resolve_named(nt);
            for (const StructField &f : st->fields) items.push_back(item(f.name, f.type));
        } else if (auto *ut = dyn_cast<UnionType>(t)) {
            resolve_named(ut);
            for (const UnionVariant &v : ut->variants) items.push_back(item(v.name, v.payload));
        } else {
            D.error("S002", arg, "#fields takes a struct, a tagged union, an enum or a tuple type, found " + type_name(t));
            return error_expr(s);
        }
        return P.make<hir::ArrayInit>(T.array(sf, items.size()), s, std::move(items));
    }

    // ------------------------------------------------------------ inline for（syntax.md 第 16 节）

    // 序列编译期就知道（数组、元组、字符串、#fields(T)、lo..hi）：每个元素把体查一遍、按顺序排开；常量的元素捕获成编译期的常量，
    // 不是常量的（长度知道的数组、元组的变量）捕获成取那个元素。break 跳出整个、continue 到下一个（用到时才包只转一圈的循环）
    hir::Stmt *inline_for(const For *f) {
        auto *outer = P.make<hir::Block>(f->span);
        if (f->captures.size() != f->operands.size() && !f->captures.empty())
            D.error("S010", f->span, "for has " + std::to_string(f->operands.size()) + " sequences but " + std::to_string(f->captures.size()) + " captures");
        std::vector<std::vector<hir::Expr *>> seqs(f->operands.size());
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
                for (APInt v = from; v.slt(to); ++v) seqs[k].push_back(P.make<hir::IntConst>(t, r->span, v.trunc(it->bits)));
            } else {
                hir::Expr *e = check(op, nullptr);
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
    bool elements_of(hir::Expr *e, Span at, hir::Block *pre, std::vector<hir::Expr *> &out) {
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
    hir::Local *bind_inline_capture(const Capture &c, hir::Expr *v, hir::Block *into) {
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

    // ------------------------------------------------------------ 类型函数（syntax.md 第 16.2 节）

    // Partial / geo.Partial：类型函数（返回 type 的函数）；不是返回空，不报错
    Symbol *type_fn_symbol(const Node *n) {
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
    hir::Expr *type_fn_result(hir::Function *inst, Span at) {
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
    hir::Expr *make_type(const BuiltinCall *b, hir::MakeKind k) {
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

    // ------------------------------------------------------------ 函数类型、lambda（syntax.md 第 13 节）

    FnType *fn_sig(const FnTypeExpr *ft) {
        std::vector<Type *> ps;
        for (const Node *p : ft->params) ps.push_back(resolve_type(p));
        return T.function(ps, ft->ret ? resolve_type(ft->ret) : T.void_t());
    }
    // Fn 的函数真正的签名：前面多一个上下文（不透明的指针）
    FnType *with_ctx(FnType *sig) {
        std::vector<Type *> ps{T.pointer(T.u8_t(), true)};
        ps.insert(ps.end(), sig->params.begin(), sig->params.end());
        return T.function(ps, sig->ret);
    }

    // 一层 lambda：它在 scopes_ 里从哪一层起、它的上下文（抓到的外层变量的地址）
    struct LambdaFrame {
        size_t scope_base;
        hir::Function *fn;
        hir::Local *ctx;      // 上下文参数（*Ctx）；交给 *fn 的 lambda 没有
        StructType *ctx_type; // 字段和 captured 一一对应：指向外层变量的指针
        std::vector<hir::Local *> captured;
    };
    // 一个局部变量在当前这层里怎么拿：本层的就是它，外层的经上下文（捕获一律取地址，改了外面看得见）
    hir::Expr *local_ref(hir::Local *l, Span s) { return place_in(l, (unsigned)frames_.size(), s); }
    hir::Expr *place_in(hir::Local *l, unsigned frame, Span s) {
        unsigned home = local_frames_.lookup(l);
        if (home >= frame) return P.make<hir::LocalRef>(s, l);
        LambdaFrame &fr = frames_[frame - 1];
        if (!fr.ctx) {
            D.error("S002", s, "this lambda is passed as a '*fn' (a C function pointer, no context), so it can't use '" + l->name + "'");
            return error_expr(s);
        }
        size_t j = (size_t)(llvm::find(fr.captured, l) - fr.captured.begin());
        if (j == fr.captured.size()) {
            fr.captured.push_back(l);
            fr.ctx_type->fields.push_back({l->name, T.pointer(l->type, !l->is_mut), nullptr, l->span, nullptr});
        }
        Type *pt = fr.ctx_type->fields[j].type;
        hir::Expr *ctx = P.make<hir::Deref>(fr.ctx_type, s, P.make<hir::LocalRef>(s, fr.ctx));
        return P.make<hir::Deref>(l->type, s, P.make<hir::FieldRef>(pt, s, ctx, (unsigned)j));
    }

    // 查 lambda 的体时要换掉、查完要换回来的一个函数体的状态
    struct BodyState {
        hir::Function *fn;
        std::vector<llvm::StringMap<hir::Local *>> scopes;
        std::deque<LoopEntry> loops;
        unsigned defer_depth, body_errors;
        std::vector<hir::Local *> fn_locals, owned_locals, pending_takes;
        bool has_scope;
    };
    BodyState save_body() {
        BodyState s{cur_fn_, scopes_, std::move(loops_), defer_depth_, body_errors_, std::move(fn_locals_), std::move(owned_locals_), std::move(pending_takes_), has_scope_};
        loops_.clear();
        fn_locals_.clear();
        owned_locals_.clear();
        pending_takes_.clear();
        defer_depth_ = 0;
        has_scope_ = false;
        return s;
    }
    void restore_body(BodyState &s) {
        cur_fn_ = s.fn;
        scopes_ = std::move(s.scopes);
        loops_ = std::move(s.loops);
        defer_depth_ = s.defer_depth;
        body_errors_ = s.body_errors;
        fn_locals_ = std::move(s.fn_locals);
        owned_locals_ = std::move(s.owned_locals);
        pending_takes_ = std::move(s.pending_takes);
        has_scope_ = s.has_scope;
    }

    // |x| …：一个单独的函数（名字是所在函数.l序号）+ 这一帧里的上下文；交给 *fn 的没有上下文、不能捕获
    hir::Expr *lambda(const Lambda *n, Type *expected) {
        if (expected && expected->kind == TK::error) return error_expr(n->span);
        if (auto *o = dyn_cast_or_null<OptionalType>(expected)) expected = o->elem; // ?Fn(…)：按 Fn 查、调用方再包上
        auto *ct = dyn_cast_or_null<ClosureType>(expected);
        auto *pt = dyn_cast_or_null<PointerType>(expected);
        FnType *sig = ct ? ct->sig : (pt && isa<FnType>(pt->elem)) ? cast<FnType>(pt->elem) : nullptr;
        if (!cur_fn_) {
            D.error("S005", n->span, "a lambda goes inside a function");
            return error_expr(n->span);
        }
        if (!sig) {
            D.error("S006", n->span, "a lambda needs to know its function type here: give the variable a type ('Fn(…) R')");
            return error_expr(n->span);
        }
        if (n->params.size() != sig->params.size()) {
            D.error("S010", n->span, "this lambda takes " + std::to_string(n->params.size()) + " parameter" + (n->params.size() == 1 ? "" : "s") + ", but here it must take " +
                                         std::to_string(sig->params.size()));
            return error_expr(n->span);
        }
        bool c_ptr = !ct;
        auto *fn = P.make<hir::Function>();
        unsigned id = ++lambda_count_;
        fn->symbol = cur_fn_->symbol + ".l" + std::to_string(id);
        fn->display = cur_fn_->display + ".l" + std::to_string(id);
        fn->module = unit_;
        fn->span = n->span;
        StructType *ctx_type = nullptr;
        hir::Local *ctx = nullptr;
        std::vector<Type *> ps;
        if (!c_ptr) {
            ctx_type = T.new_struct();
            ctx_type->name = fn->symbol + ".ctx";
            ctx_type->display = fn->display + " context";
            ctx_type->span = n->span;
            ctx_type->state = NamedType::State::resolved;
            ctx = hidden_local("__ctx", T.pointer(ctx_type, true), n->span, false);
            ctx->is_param = true;
            fn->params.push_back(ctx);
            ps.push_back(ctx->type);
        }
        BodyState saved = save_body();
        frames_.push_back({scopes_.size(), fn, ctx, ctx_type, {}});
        scopes_.emplace_back();
        cur_fn_ = fn;
        body_errors_ = D.errors();
        auto *body = P.make<hir::Block>(n->span);
        for (size_t i = 0; i < n->params.size(); i++) {
            const LambdaParam &lp = n->params[i];
            Type *t = sig->params[i];
            if (lp.type) {
                Type *w = resolve_type(lp.type);
                if (w != t && w->kind != TK::error && t->kind != TK::error)
                    D.error("S002", lp.type->span, "this parameter is " + type_name(t) + " here, not " + type_name(w));
            }
            const Capture &c = *lp.pattern;
            if (c.by_ref) D.error("S005", c.span, "a lambda parameter is a name or a pattern ('|*x|' is for captures of 'for', 'if' and 'switch')");
            auto *l = P.make<hir::Local>();
            l->name = c.destructure ? "__arg" + std::to_string(i) : c.name.str();
            l->type = t;
            l->span = c.span;
            l->is_param = true;
            l->param_index = (unsigned)ps.size();
            local_frames_[l] = (unsigned)frames_.size();
            if (!c.destructure && c.name != "_") scopes_.back()[c.name] = l;
            fn->params.push_back(l);
            ps.push_back(t);
            if (c.destructure) destructure(c, P.make<hir::LocalRef>(c.span, l), body); // |.{ .x, .y }|
        }
        fn->type = T.function(ps, sig->ret);
        if (auto *blk = dyn_cast<Block>(n->body)) {
            push_stmts(body, blk->stmts);
        } else if (sig->ret->kind == TK::void_) {
            push_stmt(body, n->body); // |x| io.print(…)：当语句
        } else {
            body->stmts.push_back(make_return(n->body->span, expr(n->body, sig->ret)));
        }
        fn->body = body;
        finish_body(fn, n->span, fn->display);
        LambdaFrame fr = std::move(frames_.back());
        frames_.pop_back();
        restore_body(saved);
        P.functions.push_back(fn);
        if (c_ptr) return P.make<hir::FnRef>(expected, n->span, fn);
        if (fr.captured.empty()) return P.make<hir::MakeClosure>(ct, n->span, fn, nullptr);
        // 上下文是这一帧里的一个隐藏变量，放抓到的变量的地址（外层也是 lambda 时从它的上下文拿）
        auto *pre = P.make<hir::Block>(n->span);
        std::vector<hir::Expr *> inits;
        for (size_t j = 0; j < fr.captured.size(); j++)
            inits.push_back(coerce(addr_of(place_in(fr.captured[j], (unsigned)frames_.size(), n->span), n->span), ctx_type->fields[j].type));
        hir::Local *cl = hidden_local("__ctx", ctx_type, n->span, false);
        pre->stmts.push_back(P.make<hir::VarStmt>(n->span, cl, P.make<hir::StructInit>(ctx_type, n->span, std::move(inits))));
        hir::Expr *addr = P.make<hir::AddrOf>(T.pointer(ctx_type, true), n->span, P.make<hir::LocalRef>(n->span, cl));
        return with_pre(pre, P.make<hir::MakeClosure>(ct, n->span, fn, addr));
    }

    // 具名函数当值：交给 Fn 的用一个转接函数（多一个不用的上下文参数），交给 *fn 的就是它的地址
    hir::Expr *fn_value(Symbol &s, const Ident *n, Type *expected) {
        resolve(s);
        hir::Function *f = s.fn;
        if (!f || !f->type) return error_expr(n->span);
        if (auto *ct = dyn_cast_or_null<ClosureType>(expected)) {
            if (ct->sig != f->type) {
                D.error("S002", n->span, "expected " + type_name(ct) + ", found '" + n->name + "' of type " + type_name(f->type));
                return error_expr(n->span);
            }
            use(f);
            return P.make<hir::MakeClosure>(ct, n->span, thunk_for(f), nullptr);
        }
        if (auto *pt = dyn_cast_or_null<PointerType>(expected); pt && isa<FnType>(pt->elem)) {
            if (pt->elem != f->type) {
                D.error("S002", n->span, "expected " + type_name(pt) + ", found '" + n->name + "' of type " + type_name(f->type));
                return error_expr(n->span);
            }
            use(f);
            return P.make<hir::FnRef>(pt, n->span, f);
        }
        if (expected && expected->kind == TK::error) return error_expr(n->span);
        D.error("S006", n->span, "'" + n->name + "' used as a value needs a function type: 'Fn(…) R' or '*fn (…) R'");
        return error_expr(n->span);
    }
    // 具名函数交给 Fn：在用到的模块里生成 f.fn(ctx, …) { return f(…); }
    hir::Function *thunk_for(hir::Function *f) {
        if (auto it = thunks_.find(f); it != thunks_.end()) return it->second;
        auto *fn = P.make<hir::Function>();
        fn->symbol = f->symbol + ".fn";
        fn->display = f->display;
        fn->module = unit_;
        fn->span = f->span;
        std::vector<Type *> ps{T.pointer(T.u8_t(), true)};
        auto *ctx = hidden_local("__ctx", ps[0], f->span, false);
        ctx->is_param = true;
        fn->params.push_back(ctx);
        std::vector<hir::Expr *> args;
        for (size_t i = 0; i < f->type->params.size(); i++) {
            auto *l = hidden_local("a" + std::to_string(i), f->type->params[i], f->span, false);
            l->is_param = true;
            l->param_index = (unsigned)ps.size();
            fn->params.push_back(l);
            ps.push_back(l->type);
            args.push_back(P.make<hir::LocalRef>(f->span, l));
        }
        fn->type = T.function(ps, f->type->ret);
        hir::Expr *call = P.make<hir::Call>(f->type->ret, f->span, use(f), std::move(args));
        auto *body = P.make<hir::Block>(f->span);
        if (f->type->ret->kind == TK::void_) body->stmts.push_back(P.make<hir::ExprStmt>(f->span, call));
        else body->stmts.push_back(P.make<hir::ReturnStmt>(f->span, call));
        fn->body = body;
        P.functions.push_back(fn);
        thunks_[f] = fn;
        return fn;
    }

    // 调一个值：Fn（上下文排在实参前面）或者 *fn（C 的函数指针）
    hir::Expr *call_value(hir::Expr *c, const Call *n) {
        if (c->type->kind == TK::error) return error_expr(n->span);
        FnType *sig = nullptr;
        bool closure = false;
        if (auto *ct = dyn_cast<ClosureType>(c->type)) sig = ct->sig, closure = true;
        else if (auto *pt = dyn_cast<PointerType>(c->type); pt && isa<FnType>(pt->elem)) sig = cast<FnType>(pt->elem);
        if (!sig) {
            D.error("S011", n->callee->span, "this is " + type_name(c->type) + ", not a function, so it can't be called");
            return error_expr(n->span);
        }
        if (n->args.size() != sig->params.size()) {
            D.error("S010", n->span, "this " + type_name(c->type) + " takes " + std::to_string(sig->params.size()) + " argument" + (sig->params.size() == 1 ? "" : "s") +
                                         ", got " + std::to_string(n->args.size()));
            return error_expr(n->span);
        }
        std::vector<hir::Expr *> args;
        for (size_t i = 0; i < n->args.size(); i++) args.push_back(expr(n->args[i], sig->params[i]));
        return P.make<hir::CallValue>(sig->ret, n->span, c, closure ? with_ctx(sig) : sig, closure, std::move(args));
    }

    // ------------------------------------------------------------ inline fn 和尾随块（syntax.md 第 13.1 节）
    // 贴一次：inline fn 的体按它自己的作用域查、贴在调用处（一个只转一圈的循环）；它的 return / try 是写结果、跳出；
    // 它调 Fn 参数的地方贴上尾随块（按调用处的作用域、循环查：块里的 return / break / try 是外层的）

    struct PastedBody {
        const Lambda *lambda;
        FnType *sig; // 那个 Fn 参数的签名
    };
    struct PasteFrame {
        hir::WhileStmt *exit; // inline fn 的 return：跳出它
        hir::Local *result;   // 结果（void 的没有）
        Type *ret;
        std::string name;
        llvm::StringMap<PastedBody> bodies; // Fn 参数名 → 贴进来的块
        std::vector<llvm::StringMap<hir::Local *>> caller_scopes;
        std::deque<LoopEntry> caller_loops;
        Env *caller_env;
        NamedType *caller_struct;
        bool in_block = false; // 正在贴调用处的块
    };
    // 现在在哪个 inline fn 的体里（贴块时块是写在调用处的，往外找）；不在是空
    PasteFrame *paste_target() {
        for (size_t i = pastes_.size(); i-- > 0;)
            if (!pastes_[i].in_block) return &pastes_[i];
        return nullptr;
    }

    // 要不要贴：有尾随块，或者有表达式 lambda 交给 Fn 参数（体是块的 lambda 照普通的交）
    static bool wants_paste(const hir::Function *fn, const Call *n, size_t self_n) {
        if (!fn->decl || !fn->decl->is_inline || !fn->type) return false;
        if (n->trailing) return true;
        for (size_t k = 0; k < n->args.size(); k++) {
            auto *l = dyn_cast<Lambda>(n->args[k]);
            if (l && !isa<Block>(l->body) && k + self_n < fn->type->params.size() && isa<ClosureType>(fn->type->params[k + self_n])) return true;
        }
        return false;
    }

    // inline fn 的调用贴进来：参数先算好存进局部变量（名字就是参数名，作用域只有 inline fn 的体），
    // 尾随块和表达式 lambda 记下来等体里调到时贴；self_args 是 x.f() 的 x
    hir::Expr *paste_call(hir::Function *fn, const Call *n, std::vector<hir::Expr *> self_args, const std::vector<hir::Expr *> *pre = nullptr) {
        const FnDecl *f = fn->decl;
        if (fn->module != unit_) {
            unsupported(n->span, "pasting an inline fn from another module");
            return error_expr(n->span);
        }
        std::vector<const Param *> rparams; // 运行时的参数（和 fn->type->params 一一对应）
        for (const Param &p : f->params)
            if (!compile_time_param(p)) rparams.push_back(&p);
        size_t total = self_args.size() + n->args.size() + (n->trailing ? 1 : 0);
        if (n->trailing && (fn->type->params.empty() || !isa<ClosureType>(fn->type->params.back()))) {
            D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + fn->display + "' has none");
            return error_expr(n->span);
        }
        if (total != fn->type->params.size()) {
            D.error("S010", n->span, "'" + fn->display + "' takes " + std::to_string(fn->type->params.size() - self_args.size()) + " arguments" +
                                         (n->trailing ? " (the trailing block is the last)" : "") + ", got " + std::to_string(total - self_args.size()));
            return error_expr(n->span);
        }
        PasteFrame pf{nullptr, nullptr, fn->type->ret, fn->display, {}, {}, {}, env_, cur_struct_};
        std::vector<std::pair<const Param *, hir::Expr *>> binds;
        for (size_t i = 0; i < fn->type->params.size(); i++) {
            Type *pt = fn->type->params[i];
            const Node *arg = i < self_args.size() ? nullptr : i - self_args.size() < n->args.size() ? n->args[i - self_args.size()] : n->trailing;
            auto *lam = dyn_cast_or_null<Lambda>(arg);
            if (auto *ct = dyn_cast<ClosureType>(pt); ct && lam && (arg == n->trailing || !isa<Block>(lam->body))) {
                if (isa<Block>(lam->body) && ct->sig->ret->kind != TK::void_) { // 块里的 return 是外层的，块没有值
                    D.error("S010", lam->span, "a trailing block gives no value, and '" + rparams[i]->name + "' needs " + type_name(ct->sig->ret) + "; pass a lambda '|…| value' in the parentheses");
                    return error_expr(n->span);
                }
                pf.bodies[rparams[i]->name] = {lam, ct->sig};
                continue;
            }
            if (arg == n->trailing) {
                D.error("S010", n->trailing->span, "a trailing block goes to an 'inline fn' whose last parameter is 'Fn'; '" + rparams[i]->name + "' is " + type_name(pt));
                return error_expr(n->span);
            }
            hir::Expr *given = pre && i < pre->size() ? (*pre)[i] : nullptr; // 泛型调用里已经查过的实参
            binds.push_back({rparams[i], i < self_args.size() ? coerce(self_args[i], pt) : given ? coerce(given, pt) : expr(arg, pt)});
        }
        auto *blk = P.make<hir::Block>(n->span);
        std::vector<hir::Local *> param_locals;
        for (auto &[p, v] : binds) {
            auto *l = P.make<hir::Local>();
            l->name = p->name.str();
            l->type = v->type;
            l->span = p->span;
            if (!frames_.empty()) local_frames_[l] = (unsigned)frames_.size();
            blk->stmts.push_back(P.make<hir::VarStmt>(p->span, l, v));
            param_locals.push_back(l);
        }
        Type *ret = fn->type->ret;
        if (ret->kind != TK::void_ && ret->kind != TK::noreturn && ret->kind != TK::error) {
            pf.result = hidden_local("__inline", ret, n->span, true);
            blk->stmts.push_back(P.make<hir::VarStmt>(n->span, pf.result, nullptr));
        }
        auto *exit = P.make<hir::WhileStmt>(n->span);
        exit->once = true;
        pf.exit = exit;
        // 换成 inline fn 自己的作用域（只有参数）、没有循环、它的绑定
        pf.caller_scopes = std::move(scopes_);
        pf.caller_loops = std::move(loops_);
        scopes_.clear();
        loops_.clear();
        scopes_.emplace_back();
        for (hir::Local *l : param_locals) scopes_.back()[l->name] = l;
        env_ = fn_env_.lookup(fn);
        cur_struct_ = fn->owner;
        pastes_.push_back(std::move(pf));
        size_t first_diag = D.count();
        auto *ib = P.make<hir::Block>(f->body->span);
        if (f->is_arrow) {
            hir::Expr *v = expr(f->body, ret->kind == TK::void_ ? nullptr : ret);
            if (pastes_.back().result) ib->stmts.push_back(P.make<hir::AssignStmt>(f->body->span, P.make<hir::LocalRef>(f->body->span, pastes_.back().result), v));
            else ib->stmts.push_back(P.make<hir::ExprStmt>(f->body->span, v));
        } else {
            push_stmts(ib, cast<Block>(f->body)->stmts);
        }
        // !void 走到末尾：结果是没错
        if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_ && !terminates(ib))
            ib->stmts.push_back(P.make<hir::AssignStmt>(n->span, P.make<hir::LocalRef>(n->span, pastes_.back().result), P.make<hir::ErrWrapOk>(eu, n->span, nullptr)));
        exit->body = ib;
        // inline fn 自己的体里、贴到这里才出的错：报在调用处（它自己的体另外按普通函数查过）
        D.retarget(first_diag, f->span, n->span, "'" + fn->display + "' can't be pasted here: ");
        PasteFrame done = std::move(pastes_.back());
        pastes_.pop_back();
        scopes_ = std::move(done.caller_scopes);
        loops_ = std::move(done.caller_loops);
        env_ = done.caller_env;
        cur_struct_ = done.caller_struct;
        blk->stmts.push_back(exit);
        hir::Expr *value = done.result ? (hir::Expr *)P.make<hir::LocalRef>(n->span, done.result) : P.make<hir::Undef>(ret->kind == TK::error ? T.error() : ret, n->span);
        return P.make<hir::StmtExpr>(value->type, n->span, blk, value);
    }

    // inline fn 的体里调了贴进来的 Fn 参数：实参在这里算，块按调用处的作用域、循环查（参数绑上实参）
    hir::Expr *paste_body(PasteFrame &pf, const PastedBody &pb, const Call *n) {
        const Lambda *lam = pb.lambda;
        FnType *sig = pb.sig;
        if (n->args.size() != sig->params.size()) {
            D.error("S010", n->span, "this takes " + std::to_string(sig->params.size()) + " arguments, got " + std::to_string(n->args.size()));
            return error_expr(n->span);
        }
        if (lam->params.size() != sig->params.size()) {
            D.error("S010", lam->span, "this trailing block takes " + std::to_string(lam->params.size()) + " value" + (lam->params.size() == 1 ? "" : "s") + ", and the inline fn passes " +
                                           std::to_string(sig->params.size()));
            return error_expr(n->span);
        }
        std::vector<hir::Expr *> vals;
        for (size_t i = 0; i < n->args.size(); i++) vals.push_back(expr(n->args[i], sig->params[i]));
        // 换到调用处：它的作用域（加一层放块的参数）、它的循环、它的绑定
        auto inner_scopes = std::move(scopes_);
        auto inner_loops = std::move(loops_);
        Env *inner_env = env_;
        NamedType *inner_struct = cur_struct_;
        scopes_ = pf.caller_scopes;
        loops_ = pf.caller_loops;
        env_ = pf.caller_env;
        cur_struct_ = pf.caller_struct;
        pf.in_block = true;
        scopes_.emplace_back();
        auto *blk = P.make<hir::Block>(lam->span);
        for (size_t i = 0; i < lam->params.size(); i++) {
            const LambdaParam &lp = lam->params[i];
            if (lp.type) {
                Type *w = resolve_type(lp.type);
                if (w != sig->params[i] && w->kind != TK::error) D.error("S002", lp.type->span, "this parameter is " + type_name(sig->params[i]) + " here, not " + type_name(w));
            }
            bind_capture(*lp.pattern, vals[i], blk);
        }
        hir::Expr *value = nullptr;
        if (auto *b = dyn_cast<Block>(lam->body)) {
            push_stmts(blk, b->stmts);
        } else if (sig->ret->kind == TK::void_) {
            push_stmt(blk, lam->body); // |x| io.print(…)：当语句
        } else {
            value = expr(lam->body, sig->ret);
        }
        pf.in_block = false;
        scopes_ = std::move(inner_scopes);
        loops_ = std::move(inner_loops);
        env_ = inner_env;
        cur_struct_ = inner_struct;
        if (!value) value = P.make<hir::Undef>(sig->ret, n->span);
        return P.make<hir::StmtExpr>(value->type, n->span, blk, value);
    }

    // inline fn 的体里的 return：写结果、跳出贴进来的代码（返回错误时 errdefer 要跑）
    hir::Stmt *paste_return(PasteFrame &pf, const Return *r, Span span) {
        auto *b = P.make<hir::Block>(span);
        auto *br = P.make<hir::BreakStmt>(span, pf.exit);
        Type *ret = pf.ret;
        hir::Expr *v = nullptr;
        if (r->value) {
            if (ret->kind == TK::void_) D.error("S002", r->value->span, "'" + pf.name + "' returns void; remove the value");
            else v = expr(r->value, ret);
        } else if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && eu->payload->kind == TK::void_) {
            v = P.make<hir::ErrWrapOk>(eu, span, nullptr);
        } else if (ret->kind != TK::void_ && ret->kind != TK::error) {
            D.error("S002", span, "'" + pf.name + "' returns " + type_name(ret) + "; 'return' needs a value");
        }
        if (v && pf.result) {
            b->stmts.push_back(P.make<hir::AssignStmt>(span, P.make<hir::LocalRef>(span, pf.result), v));
            if (auto *eu = dyn_cast<ErrorUnionType>(ret); eu && !isa<hir::ErrWrapOk>(v)) {
                br->path = isa<hir::ErrWrapErr>(v) ? hir::ErrPath::err : hir::ErrPath::unknown;
                br->code = P.make<hir::ErrCode>(eu->set, span, P.make<hir::LocalRef>(span, pf.result));
            }
        }
        b->stmts.push_back(br);
        return b;
    }

    // 带捕获的 lambda（上下文在这一帧的栈上）：不能返回、不能存到这一帧外面（只挡最明显的，syntax.md 第 13.2 节）
    static bool stack_closure(const hir::Expr *e) {
        if (auto *x = dyn_cast<hir::StmtExpr>(e)) return stack_closure(x->value);
        if (auto *w = dyn_cast<hir::OptWrap>(e)) return stack_closure(w->value);
        if (auto *m = dyn_cast<hir::MakeClosure>(e)) return m->ctx != nullptr;
        return false;
    }
    static bool in_frame(const hir::Expr *p) {
        if (isa<hir::LocalRef>(p)) return true;
        if (auto *f = dyn_cast<hir::FieldRef>(p)) return in_frame(f->base);
        if (auto *i = dyn_cast<hir::IndexRef>(p)) return isa<ArrayType>(i->base->type) && in_frame(i->base);
        return false;
    }

    // x in lo..hi → lo <= x and x < hi（x 只算一次）；x in xs → xs.contains(x)
    hir::Expr *in_expr(const InExpr *n) {
        if (auto *r = dyn_cast<Range>(n->set)) {
            if (!r->hi) {
                D.error("S002", r->span, "'in' needs both ends of the range: 'lo..hi'");
                return error_expr(n->span);
            }
            hir::Expr *x = check(n->value, nullptr);
            hir::Expr *lo = check(r->lo, x->type->is_untyped() ? nullptr : x->type);
            hir::Expr *hi = check(r->hi, x->type->is_untyped() ? nullptr : x->type);
            if (x->type->kind == TK::error || lo->type->kind == TK::error || hi->type->kind == TK::error) return error_expr(n->span);
            // 三个落到同一个类型上（x 可能在第二次才落地，所以 lo 再跟一次）
            if (!unify(x, lo, n->op_span) || !unify(x, hi, n->op_span) || !unify(x, lo, n->op_span)) return error_expr(n->span);
            if (!x->type->is_numeric()) {
                D.error("S002", n->op_span, "'in' with a range needs numbers, found " + type_name(x->type));
                return error_expr(n->span);
            }
            if (x->type->is_untyped()) { // 都是字面量：落到最宽的类型上（LLVM 会折掉）
                Type *to = x->type->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64);
                x = coerce(x, to), lo = coerce(lo, to), hi = coerce(hi, to);
            }
            auto *pre = P.make<hir::Block>(n->span);
            if (!isa<hir::LocalRef>(x) && !isa<hir::GlobalRef>(x) && !isa<hir::IntConst>(x) && !isa<hir::FloatConst>(x)) {
                hir::Local *l = hidden_local("__in", x->type, x->span, false);
                pre->stmts.push_back(P.make<hir::VarStmt>(x->span, l, x));
                x = P.make<hir::LocalRef>(x->span, l);
            }
            hir::Expr *ge = P.make<hir::Compare>(T.bool_t(), n->span, hir::CmpOp::le, lo, x);
            hir::Expr *lt = P.make<hir::Compare>(T.bool_t(), n->span, r->inclusive ? hir::CmpOp::le : hir::CmpOp::lt, x, hi);
            hir::Expr *both = P.make<hir::Logical>(T.bool_t(), n->span, true, ge, lt);
            return pre->stmts.empty() ? both : P.make<hir::StmtExpr>(T.bool_t(), n->span, pre, both);
        }
        hir::Expr *x = check(n->value, nullptr);
        hir::Expr *set = check(n->set, nullptr);
        if (x->type->kind == TK::error || set->type->kind == TK::error) return error_expr(n->span);
        Type *st = set->type;
        if (auto *p = dyn_cast<PointerType>(st); p && !p->many) st = p->elem;
        auto *nt = dyn_cast<NamedType>(st);
        auto it = nt ? nt->methods.find("contains") : llvm::StringMap<hir::Function *>::iterator();
        if (!nt || it == nt->methods.end()) {
            D.error("S012", n->op_span, "'in' calls 'contains', and " + type_name(set->type) + " has no method 'contains'");
            return error_expr(n->span);
        }
        hir::Function *fn = it->second;
        if (!fn->type || fn->type->params.size() != 2) {
            D.error("S012", n->op_span, "'" + fn->display + "' should take self and the value for 'in'");
            return error_expr(n->span);
        }
        bool no_self = false;
        hir::Expr *self = self_arg(set, fn->type->params[0], nt, n->set->span, fn->display, &no_self);
        if (no_self) D.error("S012", n->op_span, "'" + fn->display + "' has no self parameter");
        if (!self) return error_expr(n->span);
        hir::Expr *arg = coerce(x, fn->type->params[1]);
        if (arg->type->kind == TK::error) return error_expr(n->span);
        // 求值顺序：x 先于 xs（写在前面的先算）
        auto *pre = P.make<hir::Block>(n->span);
        if (!isa<hir::LocalRef>(arg) && !isa<hir::GlobalRef>(arg) && !isa<hir::IntConst>(arg) && !isa<hir::FloatConst>(arg) && !isa<hir::StrConst>(arg)) {
            hir::Local *l = hidden_local("__in", arg->type, arg->span, false);
            pre->stmts.push_back(P.make<hir::VarStmt>(arg->span, l, arg));
            arg = P.make<hir::LocalRef>(arg->span, l);
        }
        hir::Expr *call = P.make<hir::Call>(fn->type->ret, n->span, use(fn), std::vector<hir::Expr *>{self, arg});
        return pre->stmts.empty() ? call : P.make<hir::StmtExpr>(call->type, n->span, pre, call);
    }

    hir::Expr *binary(const Binary *n, Type *expected) {
        Tok k = n->op;
        if (k == Tok::kw_orelse) return orelse(n);
        if (k == Tok::kw_and || k == Tok::kw_or) {
            hir::Expr *a = expr(n->lhs, T.bool_t());
            hir::Expr *b = expr(n->rhs, T.bool_t());
            return P.make<hir::Logical>(T.bool_t(), n->span, k == Tok::kw_and, a, b);
        }
        if (auto c = cmp_op(k)) {
            bool eq_ne = *c == hir::CmpOp::eq || *c == hir::CmpOp::ne;
            if (eq_ne && (isa<NullLit>(n->lhs) || isa<NullLit>(n->rhs))) {
                // x == null 就是"没有值"：x != null 就是"有值"
                const Node *other = isa<NullLit>(n->lhs) ? n->rhs : n->lhs;
                hir::Expr *o = check(other, nullptr);
                if (!isa<OptionalType>(o->type)) {
                    if (o->type->kind != TK::error) D.error("S002", n->op_span, "only an optional can be compared with 'null', found " + type_name(o->type));
                    return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
                }
                hir::Expr *has = P.make<hir::OptHas>(T.bool_t(), n->span, o);
                return P.make<hir::Compare>(T.bool_t(), n->span, *c, has, P.make<hir::BoolConst>(T.bool_t(), n->span, false));
            }
            // .名字 跟着另一边的类型：在左边时先查右边（算的先后照旧是先左后右）
            const Node *first = n->lhs, *second = n->rhs;
            bool swapped = isa<EnumLit>(first) && !isa<EnumLit>(second);
            if (swapped) std::swap(first, second);
            hir::Expr *a = check(first, nullptr);
            if (auto *ut = dyn_cast<UnionType>(a->type); ut && isa<EnumLit>(second) && eq_ne) {
                // s == .none：比标签
                StringRef name = cast<EnumLit>(second)->name;
                int i = ut->variant_index(name);
                if (i < 0) {
                    D.error("S012", second->span, "'" + ut->display + "' has no variant '" + name + "'");
                    return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
                }
                hir::Expr *tag = P.make<hir::TagOf>(ut->tag, a->span, a);
                hir::Expr *v = P.make<hir::IntConst>(ut->tag, second->span, ut->tag->members[(size_t)i].value);
                return P.make<hir::Compare>(T.bool_t(), n->span, *c, tag, v);
            }
            // 元组、编译器造的结构体：逐个元素比；packed struct：整个整数比
            if (eq_ne && !swapped)
                if (auto *st = dyn_cast<StructType>(a->type); st && st->structural()) return struct_eq(k, a, second, n->span, n->op_span);
            if (eq_ne && !swapped)
                if (auto *st = packed_struct(a->type); st && !st->ops.count("operator==")) {
                    hir::Expr *b = expr(second, st);
                    if (b->type->kind == TK::error) return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
                    return P.make<hir::Compare>(T.bool_t(), n->span, *c, to_bits(a, bits_type(st)), to_bits(b, bits_type(st)));
                }
            // 重载的比较（写了的，或者从返回 bool 的 == / < 推出来的）
            std::string opname = "operator" + std::string(tok_text(k));
            StringRef derive_from = k == Tok::eq_eq || k == Tok::bang_eq ? "operator==" : "operator<";
            if (!swapped && op_type(a->type, {opname, derive_from})) return op_compare(k, a, second, n->span, n->op_span);
            hir::Expr *b = check(second, a->type->is_untyped() ? nullptr : a->type);
            if (!swapped && op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span);
            if (swapped) std::swap(a, b);
            if (!unify(a, b, n->op_span)) return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
            Type *t = a->type;
            if (eq_ne && t->kind == TK::meta) { // f.type == i32：类型在编译期比
                auto *x = dyn_cast<hir::TypeValue>(a), *y = dyn_cast<hir::TypeValue>(b);
                if (x && y) return P.make<hir::BoolConst>(T.bool_t(), n->span, (x->of == y->of) == (*c == hir::CmpOp::eq));
                return P.make<hir::Compare>(T.bool_t(), n->span, *c, a, b); // 类型函数里 type 的变量：解释器比
            }
            bool ok = t->is_numeric() || (eq_ne && (t->kind == TK::bool_ || isa<PointerType>(t) || isa<EnumType>(t) || isa<ErrorSetType>(t) || is_string(t)));
            if (!ok) {
                D.error("S002", n->op_span, "can't compare " + type_name(t) + " with '" + tok_text(k) + "'");
                return P.make<hir::BoolConst>(T.bool_t(), n->span, false);
            }
            if (t->is_untyped()) {
                // 两个字面量比较：落成最宽的类型再比（生成的时候 LLVM 会折掉）
                Type *to = t->kind == TK::untyped_int ? (Type *)T.int_t(64, true) : T.float_t(64);
                a = coerce(a, to);
                b = coerce(b, to);
            }
            return P.make<hir::Compare>(T.bool_t(), n->span, *c, a, b);
        }
        if (k == Tok::shl || k == Tok::shr || k == Tok::shl_pipe) {
            hir::BinOp sop = k == Tok::shl ? hir::BinOp::shl : k == Tok::shl_pipe ? hir::BinOp::shl_sat : hir::BinOp::shr;
            std::string opname = "operator" + std::string(tok_text(k));
            hir::Expr *a = check(n->lhs, nullptr);
            if (op_type(a->type, {opname})) return op_binary(opname, a, n->rhs, nullptr, n->span, n->op_span);
            hir::Expr *b = check(n->rhs, nullptr);
            if (op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span);
            if (a->type->kind == TK::untyped_int) {
                // 两边都是常量：按 128 位算（const m: u128 = 1 << 100）；位数不是常量时左边落到期望的类型上（const m: u32 = 1 << n）
                if (auto *bc = dyn_cast<hir::IntConst>(b); bc && b->type->kind == TK::untyped_int) return fold_untyped(sop, cast<hir::IntConst>(a), bc, n->span);
                if (!expected || !expected->is_int()) {
                    D.error("S006", n->lhs->span, "the shifted literal needs a type: write '(1 as u32) << n'");
                    return error_expr(n->span);
                }
                a = coerce(a, expected);
                if (a->type->kind == TK::error) return error_expr(n->span);
            }
            if (!arith_ok(sop, a->type, n->op_span)) return error_expr(n->span);
            b = shift_amount(b, a->type);
            return P.make<hir::Binary>(a->type, n->span, sop, a, b);
        }
        std::optional<hir::BinOp> op = arith_op(k);
        if (!op) {
            unsupported(n->op_span, std::string("the '") + tok_text(k) + "' operator");
            return error_expr(n->span);
        }
        // 期望的类型往下传（浮点字面量、~、移位用）；整数常量照样按 128 位算完再落地。
        // 回绕要位宽：左边是字面量时先落到期望的整数类型上（const x: u8 = 250 +% 10 是 4）
        Type *hint = expected && (expected->is_int() || expected->is_float() || flags_enum(expected)) ? expected : nullptr;
        std::string opname = "operator" + std::string(tok_text(k));
        hir::Expr *a = check(n->lhs, hint);
        if (op_type(a->type, {opname})) return op_binary(opname, a, n->rhs, nullptr, n->span, n->op_span);
        if (auto *et = flags_enum(a->type)) { // 位标志：| & ^
            if (*op != hir::BinOp::bor && *op != hir::BinOp::band && *op != hir::BinOp::bxor) {
                D.error("S002", n->op_span, "'" + std::string(tok_text(k)) + "' doesn't apply to flags (use | & ^)");
                return error_expr(n->span);
            }
            hir::Expr *b = expr(n->rhs, et);
            if (b->type->kind == TK::error) return error_expr(n->span);
            return P.make<hir::Binary>(et, n->span, *op, a, b);
        }
        bool wrap = *op == hir::BinOp::add_wrap || *op == hir::BinOp::sub_wrap || *op == hir::BinOp::mul_wrap;
        if (wrap && a->type->kind == TK::untyped_int && hint && hint->is_int()) a = coerce(a, hint);
        if (!a->type->is_untyped() && !arith_ok(*op, a->type, n->op_span)) return error_expr(n->span); // 先报左边不能算（不是右边落不到它上面）
        hir::Expr *b = check(n->rhs, a->type->is_untyped() ? hint : a->type);
        if (op_type(b->type, {opname})) return op_binary(opname, a, nullptr, b, n->span, n->op_span); // 2 * v
        if (!unify(a, b, n->op_span)) return error_expr(n->span);
        if (!arith_ok(*op, a->type, n->op_span)) return error_expr(n->span);
        if (a->type->kind == TK::untyped_int) return fold_untyped(*op, cast<hir::IntConst>(a), cast<hir::IntConst>(b), n->span);
        if (a->type->kind == TK::untyped_float) {
            double x = cast<hir::FloatConst>(a)->value, y = cast<hir::FloatConst>(b)->value, r = 0;
            switch (*op) {
            case hir::BinOp::add: r = x + y; break;
            case hir::BinOp::sub: r = x - y; break;
            case hir::BinOp::mul: r = x * y; break;
            case hir::BinOp::div: r = x / y; break;
            default: break;
            }
            return P.make<hir::FloatConst>(T.untyped_float(), n->span, r);
        }
        // 常量除以 0：编译期就报
        if ((*op == hir::BinOp::div || *op == hir::BinOp::rem) && a->type->is_int())
            if (auto v = const_int(b); v && v->isZero()) {
                D.error("S007", n->rhs->span, "division by zero");
                return error_expr(n->span);
            }
        return P.make<hir::Binary>(a->type, n->span, *op, a, b);
    }

    hir::Expr *unary(const Unary *n, Type *expected) {
        switch (n->op) {
        case Tok::amp: {
            hir::Expr *place = check(n->operand, nullptr);
            if (place->type->kind == TK::error) return error_expr(n->span);
            if (auto it = bit_fields_.find(place); it != bit_fields_.end()) {
                D.error("S016", n->span, std::string("can't take the address of ") + (it->second.is_flag ? "a flag" : "a bit field of a packed struct") + ": it's a few bits of an integer");
                return error_expr(n->span);
            }
            if (unaligned_place(place)) {
                D.error("S016", n->span, "can't take the address of a field of a '@layout(.packed)' struct: it may be unaligned");
                return error_expr(n->span);
            }
            if (!is_place(place)) {
                D.error("S016", n->operand->span, "can't take the address of this value: only of variables, fields and elements");
                return error_expr(n->span);
            }
            return addr_of(place, n->span);
        }
        case Tok::bang: return P.make<hir::Unary>(T.bool_t(), n->span, hir::UnOp::not_, expr(n->operand, T.bool_t()));
        case Tok::minus: case Tok::minus_percent: {
            hir::Expr *e = check(n->operand, expected && expected->is_numeric() ? expected : nullptr);
            Type *t = e->type;
            if (t->kind == TK::error) return e;
            if (NamedType *nt = op_type(t, {"operator-"}); nt && n->op == Tok::minus) return op_unary("operator-", nt, e, n->span);
            if (auto *c = dyn_cast<hir::IntConst>(e); c && t->kind == TK::untyped_int) return P.make<hir::IntConst>(t, n->span, -c->value);
            if (auto *c = dyn_cast<hir::FloatConst>(e); c && t->kind == TK::untyped_float) return P.make<hir::FloatConst>(t, n->span, -c->value);
            bool wrap = n->op == Tok::minus_percent;
            if (auto *it = dyn_cast<IntType>(t)) {
                if (!it->is_signed && !wrap) {
                    D.error("S002", n->span, "can't negate an unsigned integer (" + type_name(t) + "); use '0 -% x' or convert with 'as'");
                    return error_expr(n->span);
                }
                return P.make<hir::Unary>(t, n->span, wrap ? hir::UnOp::neg_wrap : hir::UnOp::neg, e);
            }
            if (t->is_float() && !wrap) return P.make<hir::Unary>(t, n->span, hir::UnOp::neg, e);
            D.error("S002", n->span, "can't negate " + type_name(t));
            return error_expr(n->span);
        }
        case Tok::tilde: {
            hir::Expr *e = check(n->operand, expected && expected->is_int() ? expected : nullptr);
            if (e->type->kind == TK::untyped_int && expected && expected->is_int()) e = coerce(e, expected); // const m: u8 = ~0
            if (NamedType *nt = op_type(e->type, {"operator~"})) return op_unary("operator~", nt, e, n->span);
            if (auto *et = flags_enum(e->type)) { // ~a：只留定义了的位
                APInt all(et->tag->bits, 0);
                for (const EnumMember &m : et->members) all |= m.value;
                hir::Expr *inv = P.make<hir::Unary>(et, n->span, hir::UnOp::bnot, e);
                return P.make<hir::Binary>(et, n->span, hir::BinOp::band, inv, P.make<hir::IntConst>(et, n->span, all));
            }
            if (!e->type->is_int()) {
                if (e->type->kind == TK::untyped_int) D.error("S006", n->span, "'~' on a literal needs a type: write '~(x as u8)'");
                else if (e->type->kind != TK::error) D.error("S002", n->span, "'~' needs an integer, found " + type_name(e->type));
                return error_expr(n->span);
            }
            return P.make<hir::Unary>(e->type, n->span, hir::UnOp::bnot, e);
        }
        default: unsupported(n->span, std::string("the unary '") + tok_text(n->op) + "' operator"); return error_expr(n->span);
        }
    }

    hir::Expr *as_expr(const AsExpr *n) {
        Type *to = resolve_type(n->type);
        hir::Expr *e = check(n->value, to->is_numeric() ? to : nullptr);
        Type *from = e->type;
        if (to->kind == TK::error || from->kind == TK::error) return error_expr(n->span);
        if (from == to) return e;
        if (auto *it = dyn_cast<InterfaceType>(to)) return make_iface(e, it, n);
        if (auto *ps = packed_struct(from)) { // f as u8：整个当整数
            e = to_bits(e, T.int_t(ps->backing->bits, false));
            from = e->type;
            if (from == to) return e;
            if (!to->is_int()) {
                D.error("S002", n->span, "a packed struct converts to an integer, not " + type_name(to));
                return error_expr(n->span);
            }
        }
        if (auto *ps = packed_struct(to)) { // x as Flags
            if (!from->is_int() && from->kind != TK::untyped_int) {
                D.error("S002", n->span, "a packed struct converts from an integer, not " + type_name(from));
                return error_expr(n->span);
            }
            IntType *w = T.int_t(ps->backing->bits, false);
            hir::Expr *x = from == w ? e : from->kind == TK::untyped_int ? coerce(e, w) : P.make<hir::Cast>(w, n->span, hir::CastKind::int_resize, e, true);
            return P.make<hir::Cast>(to, n->span, hir::CastKind::reinterpret, x, false);
        }
        // 浮点常量转整数：编译期向 0 取整（同运行时的 fptosi），装不下报 S007
        if (from->kind == TK::untyped_float && to->is_int()) {
            double v = std::trunc(cast<hir::FloatConst>(e)->value);
            if (!(std::fabs(v) < 0x1p126)) {
                D.error("S007", n->span, "the constant doesn't fit in " + type_name(to));
                return error_expr(n->span);
            }
            bool exact = false;
            llvm::APSInt iv(128, false);
            llvm::APFloat(v).convertToInteger(iv, llvm::APFloat::rmTowardZero, &exact);
            return coerce(P.make<hir::IntConst>(T.untyped_int(), n->span, iv), to);
        }
        // 整数 → 枚举：常量在编译期查是不是一个成员的值，别的 debug 档查
        if (auto *et = dyn_cast<EnumType>(to); et && (from->is_int() || from->kind == TK::untyped_int)) {
            if (auto v = const_int(e)) {
                APInt w = to128(*v, from);
                for (const EnumMember &m : et->members)
                    if (to128(m.value, et) == w) return P.make<hir::IntConst>(et, n->span, m.value);
                D.error("S007", n->value->span, llvm::toString(w, 10, true) + " is not a value of " + et->display);
                return error_expr(n->span);
            }
            return P.make<hir::Cast>(et, n->span, hir::CastKind::int_to_enum, e, true);
        }
        // 枚举 → 整数：就是它的标签
        if (auto *ef = dyn_cast<EnumType>(from); ef && to->is_int())
            return P.make<hir::Cast>(to, n->span, hir::CastKind::int_resize, e, !int_widens(ef->tag, cast<IntType>(to)));
        if (from->is_untyped()) return coerce(e, to);
        auto *fi = dyn_cast<IntType>(from);
        auto *ti = dyn_cast<IntType>(to);
        if (fi && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::int_resize, e, !int_widens(fi, ti));
        if (fi && to->is_float()) return P.make<hir::Cast>(to, n->span, hir::CastKind::int_to_float, e, false);
        if (from->is_float() && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::float_to_int, e, false);
        if (from->is_float() && to->is_float()) return P.make<hir::Cast>(to, n->span, hir::CastKind::float_resize, e, false);
        if (from->kind == TK::bool_ && ti) return P.make<hir::Cast>(to, n->span, hir::CastKind::bool_to_int, e, false);
        if (auto *fp = dyn_cast<PointerType>(from))
            if (auto *tp = dyn_cast<PointerType>(to)) {
                if (fp->is_const && !tp->is_const) {
                    D.error("S002", n->span, "'as' can't drop const from a pointer");
                    return error_expr(n->span);
                }
                return P.make<hir::Cast>(to, n->span, hir::CastKind::ptr_cast, e, false);
            }
        hir::Expr *c = coerce(e, to); // 隐式能转的（数组的指针 → 切片）也能写 as
        if (c->type == to) return c;
        return error_expr(n->span);
    }

    hir::Expr *if_expr(const If *n, Type *expected) {
        if (!n->otherwise) {
            D.error("S002", n->span, "'if' used as a value needs an 'else'");
            return error_expr(n->span);
        }
        auto *pre = P.make<hir::Block>(n->span);
        hir::Expr *cond = nullptr, *payload = nullptr, *err = nullptr;
        if (n->capture || n->else_capture) {
            cond = cond_capture(n->cond, n->capture, n->else_capture, pre, payload, err);
            if (!cond) cond = P.make<hir::BoolConst>(T.bool_t(), n->span, false);
        } else {
            cond = expr(n->cond, T.bool_t());
        }
        // then 的捕获只在 then 里
        scopes_.emplace_back();
        auto *tb = P.make<hir::Block>(n->then->span);
        if (n->capture) bind_capture(*n->capture, payload, tb);
        hir::Expr *a = check(n->then, expected);
        scopes_.pop_back();
        bool a_open = a->type->is_untyped() || a->type->kind == TK::noreturn;
        scopes_.emplace_back();
        auto *ebk = P.make<hir::Block>(n->otherwise->span);
        if (n->else_capture) bind_capture(*n->else_capture, err, ebk);
        hir::Expr *b = check(n->otherwise, expected ? expected : (a_open ? nullptr : a->type));
        scopes_.pop_back();
        if (expected) {
            a = coerce(a, expected);
            b = coerce(b, expected);
        } else if (!unify(a, b, n->span)) {
            return error_expr(n->span);
        }
        Type *t = unified_type(a, b);
        if (t->is_untyped()) {
            D.error("S006", n->span, "both branches are literals; the 'if' needs a type to land on");
            return error_expr(n->span);
        }
        if (!tb->stmts.empty()) a = P.make<hir::StmtExpr>(a->type, n->then->span, tb, a);
        if (!ebk->stmts.empty()) b = P.make<hir::StmtExpr>(b->type, n->otherwise->span, ebk, b);
        hir::Expr *res = P.make<hir::IfExpr>(t, n->span, cond, a, b);
        return pre->stmts.empty() ? res : P.make<hir::StmtExpr>(t, n->span, pre, res);
    }

    hir::Expr *init(Type *t, llvm::ArrayRef<InitItem> items, Span span) {
        if (auto *ut = dyn_cast<UnionType>(t)) {
            // Shape{ .circle = 2 }：一个变体和它的载荷
            if (items.size() != 1 || items[0].name.empty()) {
                D.error("S002", span, "a union is initialized with one variant: '" + ut->display + "{ .name = … }'");
                return error_expr(span);
            }
            const InitItem &it = items[0];
            int i = ut->variant_index(it.name);
            if (i < 0) {
                D.error("S012", it.name_span, "'" + ut->display + "' has no variant '" + it.name + "'");
                return error_expr(span);
            }
            Type *pt = ut->variants[(size_t)i].payload;
            if (pt->kind == TK::void_) {
                D.error("S002", it.name_span, "'." + it.name + "' carries no value; write '." + it.name + "'");
                return error_expr(span);
            }
            return P.make<hir::UnionInit>(ut, span, (unsigned)i, expr(it.value, pt));
        }
        // 期望 ?T / E!T：按 T 查再包上（return .{ .x = 1 }; 在返回 ?Point 的函数里）
        if (auto *ot = dyn_cast<OptionalType>(t); ot && !ot->is_pointer()) return coerce(init(ot->elem, items, span), t);
        if (auto *eu = dyn_cast<ErrorUnionType>(t)) return coerce(init(eu->payload, items, span), t);
        if (auto *et = flags_enum(t)) return flags_value(et, items, span);
        if (auto *st = dyn_cast<StructType>(t); st && st->is_tuple()) {
            // 元组：按位置，个数要对上，元素按它的类型查
            for (const InitItem &it : items)
                if (!it.name.empty() || it.spread) {
                    D.error("S002", it.name_span, "a tuple is initialized by position: '.{ a, b }'");
                    return error_expr(span);
                }
            if (items.size() != st->fields.size()) {
                D.error("S002", span, type_name(st) + " has " + std::to_string(st->fields.size()) + " elements, the literal has " + std::to_string(items.size()));
                return error_expr(span);
            }
            std::vector<hir::Expr *> elems;
            for (size_t i = 0; i < items.size(); i++) elems.push_back(expr(items[i].value, st->fields[i].type));
            return P.make<hir::StructInit>(st, span, std::move(elems));
        }
        if (auto *st = dyn_cast<StructType>(t)) {
            resolve_named(st);
            std::vector<hir::Expr *> fields(st->fields.size(), nullptr);
            auto *pre = P.make<hir::Block>(span);
            hir::Expr *base = nullptr;                    // ..x：没写的字段照它的（它先算，存进隐藏变量）
            const hir::StructInit *const_base = nullptr; // x 是常量结构体：直接拿它的字段（全局变量的初值要合成一个常量）
            bool had_spread = false;
            for (size_t k = 0; k < items.size(); k++) {
                const InitItem &it = items[k];
                if (it.spread) {
                    had_spread = true;
                    if (k != 0) D.error("S002", it.name_span, "'..x' goes first in the literal");
                    hir::Expr *b = check(it.value, nullptr);
                    if (b->type->kind == TK::error) continue;
                    if (b->type != st) {
                        D.error("S002", it.value->span, "'..x' must be the same type as the literal (" + type_name(st) + "), found " + type_name(b->type));
                        continue;
                    }
                    if (auto *g = dyn_cast<hir::GlobalRef>(b); g && !g->global->is_mut && g->global->init && is_constant(g->global->init))
                        const_base = dyn_cast<hir::StructInit>(g->global->init);
                    else if (auto *si = dyn_cast<hir::StructInit>(b); si && is_constant(si))
                        const_base = si;
                    if (!base && !const_base) base = hoist(b, pre, "__base");
                    continue;
                }
                if (it.name.empty()) {
                    D.error("S002", it.value->span, "'" + st->display + "' is initialized by field name: '.{ .x = … }'");
                    return error_expr(span);
                }
                int i = st->field_index(it.name);
                if (i < 0) {
                    D.error("S012", it.name_span, "'" + st->display + "' has no field '" + it.name + "'");
                    continue;
                }
                if (fields[(size_t)i]) {
                    D.error("S003", it.name_span, "field '" + it.name + "' is initialized twice");
                    continue;
                }
                Type *ft = st->fields[(size_t)i].type;
                if (st == T.struct_field_t() && i == 2) // #StructField 的 .default：.type 检查时就知道的话按它查
                    if (auto *tv = dyn_cast_or_null<hir::TypeValue>(fields[1])) ft = tv->of;
                fields[(size_t)i] = expr(it.value, ft);
            }
            for (size_t i = 0; i < fields.size(); i++) {
                if (fields[i]) continue;
                if (const_base && i < const_base->fields.size()) fields[i] = const_base->fields[i];
                else if (base && st->backing) fields[i] = from_bits(to_bits(base, bits_type(st)), st->fields[i].type, st->bit_offset[i], span);
                else if (base) fields[i] = P.make<hir::FieldRef>(st->fields[i].type, span, base, (unsigned)i);
                else if (st->fields[i].default_value) fields[i] = st->fields[i].default_value;
                else {
                    if (!had_spread) D.error("S002", span, "missing field '" + st->fields[i].name + "' of '" + st->display + "'");
                    fields[i] = error_expr(span);
                }
            }
            if (st->backing) return with_pre(pre, packed_value(st, fields, span)); // packed struct：一个整数
            return with_pre(pre, P.make<hir::StructInit>(st, span, std::move(fields)));
        }
        if (auto *at = dyn_cast<ArrayType>(t)) {
            std::vector<hir::Expr *> elems;
            for (const InitItem &it : items) {
                if (!it.name.empty()) {
                    D.error("S002", it.name_span, "an array is initialized by position: '.{ 1, 2, 3 }'");
                    return error_expr(span);
                }
                elems.push_back(expr(it.value, at->elem));
            }
            if (elems.size() != at->len) {
                D.error("S002", span, type_name(t) + " needs " + std::to_string(at->len) + " elements, got " + std::to_string(elems.size()));
                return error_expr(span);
            }
            return P.make<hir::ArrayInit>(at, span, std::move(elems));
        }
        D.error("S002", span, "'.{ … }' can't initialize " + type_name(t));
        return error_expr(span);
    }

    World &W;
    unsigned unit_; // 这个模块在 W.units 里的下标
    const Module &mod_;
    std::string prefix_;
    TypeTable &T;
    Diags &D;
    hir::Program &P;
    llvm::StringMap<Symbol> syms_;
    std::vector<Symbol *> order_;
    std::vector<hir::Function *> bodies_;
    std::vector<llvm::StringMap<hir::Local *>> scopes_;
    std::deque<LoopEntry> loops_; // deque：查 break 的值时又压进来的不让拿着的指针失效
    hir::Function *cur_fn_ = nullptr;
    NamedType *cur_struct_ = nullptr; // 正在解析的类型（Self 指它）
    llvm::DenseMap<const Field *, hir::Expr *> chain_base_; // ?. 链里已经处理的那一环：它左边取出来的值
    unsigned defer_depth_ = 0;
    std::vector<const TestDecl *> test_decls_; // 测试构建里这个模块的 test / bench 块
    struct TestFn {
        hir::Function *fn;
        const TestDecl *decl;
        size_t index; // 在 Program::tests 里
    };
    std::vector<TestFn> tests_;
    unsigned body_errors_ = 0;                // 查这个函数体之前的错误数
    size_t next_body_ = 0;                    // bodies_ 里查到哪了（实例的体会接着加进来）
    bool tests_checked_ = false;
    bool quiet_warnings_ = false;             // 同一个模板的第二个起的实例：不重复报警告
    // 泛型（syntax.md 第 12 节）
    Env *env_ = nullptr;                      // 正在查的实例的绑定
    std::deque<Env> envs_;                    // 实例的绑定（地址不变）
    llvm::DenseMap<const hir::Function *, Env *> fn_env_;
    llvm::DenseMap<const NamedType *, Env *> type_env_;
    std::map<std::pair<const Node *, std::string>, NamedType *> type_instances_;
    std::map<std::tuple<const Node *, NamedType *, std::string>, hir::Function *> fn_instances_;
    llvm::DenseMap<const hir::Function *, Span> instance_site_; // 在哪里实例化的（实例里的报错带 note）
    llvm::DenseMap<const NamedType *, Span> type_site_;
    std::set<const Node *> warned_templates_;
    // 接口（syntax.md 第 12.1 节）
    Type *self_type_ = nullptr;            // 接口的签名、默认实现的实例里 Self 是谁
    InterfaceType *iface_ctx_ = nullptr;   // 正在查的默认实现属于哪个接口
    llvm::DenseMap<const hir::Function *, Type *> fn_self_;
    llvm::DenseMap<const hir::Function *, InterfaceType *> fn_iface_;
    std::map<std::tuple<const Node *, InterfaceType *, Type *>, hir::Function *> defaults_;
    // 类型声明上的属性（@derive……）：解析完这个类型时用；at 是报"用在不对的类型上"的位置（类型的名字）
    struct TypeAttrs {
        llvm::ArrayRef<Attr> attrs;
        Span at;
    };
    llvm::DenseMap<const NamedType *, TypeAttrs> type_attrs_;
    llvm::DenseMap<const hir::Expr *, BitField> bit_fields_; // 读 packed struct 的字段、@flags 的一位得到的值 → 它从哪来
    llvm::DenseMap<const StructType *, std::vector<std::pair<size_t, const Attr *>>> delegates_; // 字段上的 @delegate：第几个字段
    std::vector<LambdaFrame> frames_;                           // 正在查的 lambda（一层套一层）
    llvm::DenseMap<const hir::Local *, unsigned> local_frames_; // 局部变量在第几层声明的（0 是函数本身）
    llvm::DenseMap<const hir::Function *, hir::Function *> thunks_; // 具名函数交给 Fn 的转接函数
    unsigned lambda_count_ = 0;
    std::vector<PasteFrame> pastes_; // 正在贴的 inline fn（一层套一层）
    llvm::DenseMap<const hir::Local *, hir::Expr *> const_inits_; // 初值是常量的 const 局部变量（编译期也能读）
    llvm::DenseMap<const hir::Local *, hir::Expr *> ct_values_;   // inline for 的编译期捕获：用到的地方直接是这个常量
    llvm::DenseMap<hir::Function *, Type *> type_fn_results_;     // 类型函数的实例→造出的类型（在实例所在的模块里记）
    llvm::DenseSet<hir::Function *> making_types_;                  // 正在跑的类型函数（自己用到自己时报）
    llvm::StringMap<Symbol> auto_syms_;       // index.bsl 的 auto import：这个文件夹和子文件夹的文件不写 import 就有
    struct Glob {
        unsigned unit;
        const ImportDecl *decl;
        bool used;
    };
    std::vector<Glob> globs_;                 // import x.*
    std::set<std::string> ambiguous_;         // 报过歧义的名字
    std::vector<hir::Local *> fn_locals_;     // 这个函数里有名字的局部变量和捕获（S103）
    std::vector<hir::Local *> owned_locals_;  // 类型有 deinit 的局部变量（S106）
    std::vector<hir::Local *> pending_takes_; // 这句里 take 的、还没定交没交成的 scope 变量（try 出错时交回来）
    bool has_scope_ = false;                  // 这个函数有 scope 变量：查完要跑 check_handover
};

} // namespace

std::unique_ptr<hir::Program> check(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags, const CheckOptions &opts) {
    auto prog = std::make_unique<hir::Program>();
    World w{units, types, diags, *prog, {}, {}, opts, {}, {}, {}, {}};
    for (unsigned i = 0; i < units.size(); i++) {
        prog->modules.push_back({units[i].prefix, units[i].ast.src ? units[i].ast.src->id : 0});
        w.mods.push_back(std::make_unique<Checker>(w, i));
    }
    for (auto &m : w.mods) m->collect_names();
    for (auto &m : w.mods) m->resolve_decls();
    // 查函数体会展开新的泛型实例（可能在别的模块里）：反复跑到哪个模块都没有新的
    for (bool more = true; more;) {
        more = false;
        for (auto &m : w.mods) more |= m->check_bodies();
    }
    for (auto &m : w.mods) m->finish();
    if (!w.mods.empty()) w.mods[0]->find_main();
    // 错误的编号：名字排好序从 1 起（std::set 本来就是排好的）
    for (const std::string &e : w.errors) {
        prog->error_codes[e] = (u16)prog->error_names.size();
        prog->error_names.push_back(e);
    }
    return prog;
}

std::unique_ptr<hir::Program> check(const Module &root, StringRef prefix, TypeTable &types, Diags &diags) {
    ModuleUnit u{root, prefix.str()};
    return check(llvm::ArrayRef<ModuleUnit>(u), types, diags);
}

// ---------------------------------------------------------------- 测试

static std::string check_errors(StringRef text) {
    Sources s;
    const SourceFile &f = s.add("t.bsl", text.str());
    Diags d(s);
    AstArena a;
    Module m = parse(f, lex(f, d), a, d);
    TypeTable t;
    auto p = check(m, "t", t, d);
    std::string out;
    for (const Diag &x : d.all())
        if (x.severity == Severity::error) out += (out.empty() ? "" : " ") + x.code;
    return out;
}

TEST("警告：命名约定改好的名字") {
    CHECK_EQ(conventional_name("bad_type", true), std::string("BadType"));
    CHECK_EQ(conventional_name("HTTPServer", true), std::string("HttpServer"));
    CHECK_EQ(conventional_name("Vec2", true), std::string("Vec2"));
    CHECK_EQ(conventional_name("T", true), std::string("T"));
    CHECK_EQ(conventional_name("maxDepth", false), std::string("max_depth"));
    CHECK_EQ(conventional_name("parseURL", false), std::string("parse_url"));
    CHECK_EQ(conventional_name("utf8Decode", false), std::string("utf8_decode"));
    CHECK_EQ(conventional_name("value_2", false), std::string("value_2"));
    CHECK_EQ(conventional_name("_ctx", false), std::string("_ctx"));
    CHECK_EQ(conventional_name("__initValue", false), std::string("__init_value"));
}

TEST("语义：整数字面量落地、装不下、混符号") {
    CHECK_EQ(check_errors("fn f() void { const a: u8 = 255; const b: i64 = a; _ = b; }"), std::string(""));
    CHECK_EQ(check_errors("fn f() void { const a: u8 = 256; _ = a; }"), std::string("S007"));
    CHECK_EQ(check_errors("fn f() void { var n = 1; _ = n; }"), std::string("S006"));
    CHECK_EQ(check_errors("fn f(a: i32, b: u32) bool { return a < b; }"), std::string("S008"));
    CHECK_EQ(check_errors("fn f(a: i64) i32 { return a; }"), std::string("S002"));
    CHECK_EQ(check_errors("fn f(a: i64) i32 { return a as i32; }"), std::string(""));
}

TEST("语义：缺 return、未知名字、赋值给常量、遮蔽") {
    CHECK_EQ(check_errors("fn f(x: i32) i32 { if (x > 0) return 1; }"), std::string("S014"));
    CHECK_EQ(check_errors("fn f() void { g(); }"), std::string("S001"));
    CHECK_EQ(check_errors("fn f() void { const a: i32 = 1; a = 2; }"), std::string("S009"));
    CHECK_EQ(check_errors("fn f() void { const a: i32 = 1; { const a: i32 = 2; _ = a; } _ = a; }"), std::string("S003"));
    CHECK_EQ(check_errors("fn f() void { while (true) {} }"), std::string(""));
    CHECK_EQ(check_errors("fn f() void { break; }"), std::string("S013"));
}

TEST("语义：结构体、方法自动取地址、for") {
    CHECK_EQ(check_errors("const V = struct { x: i32, y: i32 = 0, pub fn len2(self: V) i32 => self.x * self.x;\n"
                       "  pub fn scale(self: *V, k: i32) void { self.x *= k; } };\n"
                       "fn f() i32 { var v = V{ .x = 3 }; v.scale(2); const w = V{ .x = 1 }; w.scale(2); return v.len2(); }"), std::string("S009"));
    CHECK_EQ(check_errors("fn f(xs: []const i32) i64 { var t: i64 = 0; for (xs, 0..) |x, i| { t += x; _ = i; } return t; }"), std::string(""));
    CHECK_EQ(check_errors("const S = struct { s: S };"), std::string("S015"));
}

} // namespace bs
