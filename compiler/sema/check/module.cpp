// 模块：收集名字、import、别的模块的名字、命名约定（S107）、对外的入口和单元测试
#include "sema/check/checker.h"
#include "syntax/doc.h"

#include <functional>
#include <set>

#include <llvm/ADT/StringSet.h>
#include <llvm/Support/TimeProfiler.h>

#include "test.h"

namespace bs::sema {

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

// 三步，每一步所有模块都做完再做下一步（check() 里）
void Checker::collect_names() {
    collect_allows(); // 先于收名字：收名字时就报命名的警告
    collect();
}

// @allow(.种类)：按写法记下它管的范围——函数、常量 / 变量（顺带类型）、import、test、字段 / 变体 / 成员、局部变量、循环，
// 连同上面的属性和文档注释（S108 报在文档注释里）。实参不对的在查属性时报（allow_attr）
void Checker::collect_allows() {
    if (!mod_.src) return;
    const SourceFile &src = *mod_.src;
    auto add = [&](llvm::ArrayRef<Attr> attrs, u32 begin, u32 end) {
        if (W.opts.index)
            for (const Attr &a : attrs)
                for (const Node *x : a.args)
                    if (auto *el = dyn_cast<EnumLit>(x))
                        index_builtin(Span{el->span.file, el->span.end - (u32)el->name.size(), el->span.end}, "." + el->name.str() + " (@" + a.name.str() + ")", SymbolKind::enum_member);
        u32 kinds = 0;
        for (const Attr &a : attrs)
            if (a.name == "allow")
                for (const Node *x : a.args)
                    if (auto *el = dyn_cast<EnumLit>(x); el && llvm::is_contained(kWarningKinds, el->name)) kinds |= 1u << warning_kind(el->name);
        if (!kinds) return;
        for (const Attr &a : attrs) begin = std::min(begin, a.span.begin);
        if (std::optional<DocComment> d = doc_before(src, begin)) begin = std::min(begin, d->span.begin);
        W.allows[src.id].push_back({begin, end, kinds});
    };
    for (const Node *d : mod_.decls)
        walk(d, [&](const Node *n) {
            if (auto *f = dyn_cast<FnDecl>(n)) add(f->attrs, f->span.begin, f->span.end);
            else if (auto *v = dyn_cast<VarDecl>(n)) add(v->attrs, v->span.begin, v->span.end);
            else if (auto *i = dyn_cast<ImportDecl>(n)) add(i->attrs, i->span.begin, i->span.end);
            else if (auto *t = dyn_cast<TestDecl>(n)) add(t->attrs, t->span.begin, t->span.end);
            else if (auto *w = dyn_cast<While>(n)) add(w->attrs, w->span.begin, w->span.end);
            else if (auto *l = dyn_cast<For>(n)) add(l->attrs, l->span.begin, l->span.end);
            else if (auto *c = dyn_cast<ContainerTypeExpr>(n))
                for (const FieldDecl &fd : c->fields) {
                    u32 e = fd.span.end;
                    if (fd.type) e = std::max(e, fd.type->span.end);
                    if (fd.value) e = std::max(e, fd.value->span.end);
                    add(fd.attrs, fd.span.begin, e);
                }
        });
}

// 这条警告在不在哪个 @allow 管的范围里
bool Checker::allowed(StringRef code, Span span) const {
    int k = warning_kind(code);
    auto it = k < 0 || !span.file ? W.allows.end() : W.allows.find(span.file);
    if (it == W.allows.end()) return false;
    return llvm::any_of(it->second, [&](const World::Allow &a) { return (a.kinds >> k & 1) && a.begin <= span.begin && span.begin < a.end; });
}

void Checker::resolve_decls() {
    for (auto &entry : order_) resolve(*entry);
    if (W.opts.decls_only) return;
    for (const TestDecl *t : test_decls_) new_test(t);
    for (const Comptime *c : ct_decls_) new_comptime_block(c);
}

// 函数体：签名都定了再查（方法、模块之间互相调用不用管先后）。查的时候会展开新的泛型实例（可能在别的模块里），
// 所以 check() 反复调到哪个模块都没有新的；返回这次查了没有
bool Checker::check_bodies() {
    bool any = next_body_ < bodies_.size() || !tests_checked_;
    auto drain = [&] {
        for (; next_body_ < bodies_.size(); next_body_++) {
            check_body(bodies_[next_body_]);
            reach(bodies_[next_body_]); // 它用到的（依赖包里还没查的）排进各自的队列
        }
    };
    drain();
    if (!tests_checked_) {
        tests_checked_ = true;
        for (auto &[fn, decl, index] : tests_) {
            check_test(fn, decl, index);
            reach(fn);
        }
        for (auto &[fn, decl] : ct_blocks_) run_comptime_block(fn, decl);
        drain();
    }
    return any;
}

void Checker::finish() {
    warn_imports();
    warn_docs();
    removed_forms();
}

// 删掉的旧写法（syntax.md 第 24 节的弃用流程：报过一批 S114、全仓库改完以后删，S115）：普通文件里的 import x.*、comptime T: type。
// 还是正写法以外、但没删的（S114）要类型才知道，在查的时候报：.x = x、T{ … } 重写类型、catch 自己的 noreturn、str.f(s)
void Checker::removed_forms() {
    if (!mod_.src) return;
    const ModuleUnit &u = W.units[unit_];
    for (const Node *d : mod_.decls)
        if (auto *imp = dyn_cast<ImportDecl>(d); imp && imp->glob && !(u.is_index && imp->is_pub))
            D.error("S115", imp->path_span, "'import x.*' was removed outside a folder's index.bsl (it hid where names come from): name them, 'import x.{a, b}'; "
                                            "index.bsl still re-exports with 'pub import x.*'");
    auto params = [&](llvm::ArrayRef<Param> ps) {
        for (const Param &p : ps) {
            if (!p.is_comptime || !is_type_kw(p.type)) continue;
            Span kw = text_before(p.span, "comptime");
            Diag &dg = D.error("S115", kw.file ? kw : p.span, "'comptime' on a type parameter was removed (a type is always known when compiling): write '" + p.name.str() + ": type'");
            if (kw.file) dg.fixes.push_back({"drop 'comptime'", {{Span{kw.file, kw.begin, p.span.begin}, ""}}});
        }
    };
    for (const Node *d : mod_.decls)
        walk(d, [&](const Node *n) {
            if (auto *f = dyn_cast<FnDecl>(n)) params(f->params);
            else if (auto *v = dyn_cast<VarDecl>(n)) params(v->params);
        });
}

// 风格警告 S114：贴进来的 inline fn 的体里不报（只看写法，它自己查的时候报过了）
Diag *Checker::style(Span span, const llvm::Twine &message) {
    return paste_target() ? nullptr : warn("S114", span, message);
}

// var x: T = T{ … }：类型写了两遍，写成 .{ … }（S114）
void Checker::same_type_twice(const VarDecl *v, Type *t) {
    auto *ti = dyn_cast_or_null<TypedInit>(v->value);
    if (!ti || !v->type || source_text(ti->type->span) != source_text(v->type->span)) return;
    if (Diag *d = style(ti->type->span, "the type is already written on the left: write '.{ … }'"))
        d->fixes.push_back({"write '.{ … }'", {{ti->type->span, "."}}});
}

// .x = x：写成 .x（同名字段的简写，S114）
void Checker::same_name_field(const InitItem &it) {
    auto *id = dyn_cast_or_null<Ident>(it.value);
    if (it.name.empty() || it.spread || !id || id->name != it.name || id->span.begin == it.name_span.begin) return;
    if (Diag *d = style(it.name_span.to(id->span), "'." + it.name.str() + " = " + it.name.str() + "' is written '." + it.name.str() + "'"))
        d->fixes.push_back({"write '." + it.name.str() + "'", {{Span{it.name_span.file, it.name_span.end, id->span.end}, ""}}});
}

// 文档注释的标签（S108，syntax.md 第 1.2 节）：@param 要是真有的参数、不重复；什么都不返回的不写 @return；
// 错误集写明了的（error{ … } 或者本模块里这样的常量）@error 要在里面；只有函数收 @param / @return / @error
// （类型构造器的类型参数也收 @param）；拼错了的标签报出来。只看写法，不等类型
void Checker::warn_docs() {
    if (!mod_.src) return;
    const SourceFile &src = *mod_.src;
    // 写明了的错误集的名字；推断的（!T）、拼起来的、别的模块的给空（不查）
    auto error_names = [&](const Node *ret) -> std::optional<std::vector<StringRef>> {
        auto *eu = dyn_cast_or_null<ErrorUnionTypeExpr>(ret);
        if (!eu || !eu->set) return std::nullopt;
        const Node *set = eu->set;
        if (auto *id = dyn_cast<Ident>(set)) {
            set = nullptr;
            for (const Node *d : mod_.decls)
                if (auto *v = dyn_cast<VarDecl>(d); v && v->name == id->name) set = v->value;
        }
        auto *es = dyn_cast_or_null<ErrorSetExpr>(set);
        if (!es) return std::nullopt;
        return std::vector<StringRef>(es->names.begin(), es->names.end());
    };
    auto check = [&](u32 begin, llvm::ArrayRef<Param> params, bool is_fn, const Node *ret) {
        std::optional<DocComment> d = doc_before(src, begin);
        if (!d) return;
        std::set<std::string> seen;
        for (const DocTag &t : d->tags) {
            if (t.tag == "deprecated") {
                warn("S108", t.span, "write the attribute '@deprecated(\"…\")' in front of the declaration instead of a '@deprecated' doc tag (then users get warned)");
            } else if (t.tag == "param") {
                if (!is_fn && params.empty()) warn("S108", t.span, "only functions and type constructors take '@param'");
                else if (t.name.empty()) warn("S108", t.span, "'@param' needs the parameter's name: '@param name what it is'");
                else if (llvm::none_of(params, [&](const Param &p) { return p.name == t.name; })) warn("S108", t.span, "'@param " + t.name + "': there's no parameter '" + t.name + "'");
                else if (!seen.insert(t.name).second) warn("S108", t.span, "parameter '" + t.name + "' is documented twice");
            } else if (t.tag == "return") {
                auto *id = dyn_cast_or_null<Ident>(ret);
                if (!is_fn) warn("S108", t.span, "only functions take '@return'");
                else if (id && (id->name == "void" || id->name == "noreturn")) warn("S108", t.span, "'@return' on a function that returns nothing");
            } else if (t.tag == "error") {
                if (!is_fn) {
                    warn("S108", t.span, "only functions take '@error'");
                } else if (auto names = error_names(ret)) {
                    if (llvm::none_of(*names, [&](StringRef n) { return n == t.name; })) warn("S108", t.span, "'error." + t.name + "' isn't in the function's error set");
                }
            } else if (t.tag != "example" && t.tag != "see") { // 解析时只留下了像拼错了的
                warn("S108", t.span, "unknown doc tag '@" + t.tag + "': did you mean '@" + suggest_doc_tag(t.tag).str() + "'?");
            }
        }
    };
    std::function<void(const Node *)> walk = [&](const Node *n) {
        if (auto *f = dyn_cast<FnDecl>(n)) return check(f->span.begin, f->params, true, f->ret);
        auto *v = dyn_cast<VarDecl>(n);
        if (!v) return;
        check(v->span.begin, v->params, false, nullptr);
        if (auto *c = dyn_cast_or_null<ContainerTypeExpr>(v->value)) {
            for (const FieldDecl &fd : c->fields) check(fd.span.begin, {}, false, nullptr);
            for (const Node *d : c->decls) walk(d);
        } else if (auto *i = dyn_cast_or_null<InterfaceExpr>(v->value)) {
            for (const FnDecl *m : i->methods) walk(m);
            for (const FieldDecl &fd : i->assoc) check(fd.span.begin, {}, false, nullptr);
        }
    };
    for (const Node *d : mod_.decls) walk(d);
}

// 模块里 const X = 值 的值按写法看像不像类型（查名字时按类型名查 PascalCase；这时还没解析，只看写法）：
// 造类型的（struct / enum / error{…}…）、调 PascalCase 的（类型函数、类型构造器：schema.Infer(s)、List(u32)）、#Vector / #Matrix、
// 类型的写法（[]const u8、[4096]u8、?*T……）、指着 PascalCase 的名字（patch.Edit、Other）或者内建的类型名（u32、f32）、
// 两支都像类型的编译期 if
bool Checker::looks_like_type(const Node *n) {
    if (!n) return false;
    auto pascal = [](StringRef nm) { return !nm.empty() && llvm::isUpper(nm[0]); };
    if (isa<ContainerTypeExpr>(n) || isa<ErrorSetExpr>(n) || isa<InterfaceExpr>(n) || isa<DistinctExpr>(n)) return true;
    if (isa<PtrTypeExpr>(n) || isa<SliceTypeExpr>(n) || isa<ArrayTypeExpr>(n) || isa<OptionalTypeExpr>(n) || isa<ErrorUnionTypeExpr>(n) || isa<FnTypeExpr>(n))
        return true;
    if (auto *c = dyn_cast<Call>(n))
        return pascal(isa<Ident>(c->callee) ? cast<Ident>(c->callee)->name : isa<Field>(c->callee) ? cast<Field>(c->callee)->name : StringRef());
    if (auto *b = dyn_cast<BuiltinCall>(n)) return b->name == "Vector" || b->name == "Matrix";
    if (auto *i = dyn_cast<Ident>(n)) return pascal(i->name) || T.builtin(i->name);
    if (auto *f = dyn_cast<Field>(n)) return pascal(f->name);
    if (auto *i = dyn_cast<If>(n)) return i->otherwise && looks_like_type(i->then) && looks_like_type(i->otherwise);
    return false;
}

// 入口模块的 main
void Checker::find_main() {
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

void Checker::collect() {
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
            bool type_name = is_type || v->is_ctor || (v->is_const && !v->type && looks_like_type(v->value));
            bool c_name = type_name && v->name.starts_with("c_"); // c_int、c_long：照 C 起名的类型别名，同 C 的名字不查
            if (!v->is_extern && !c_name) check_name(v->name, v->name_span, type_name ? "type" : v->is_const ? "constant" : "variable", type_name);
            add_symbol(v->name, v->name_span, s);
        } else if (auto *f = dyn_cast<FnDecl>(n)) {
            Symbol s{};
            s.kind = Symbol::Kind::fn;
            s.decl = n;
            s.is_pub = f->is_pub;
            s.generic = is_generic_fn(f);
            add_symbol(f->name, f->name_span, s);
        } else if (auto *c = dyn_cast<Comptime>(n)) {
            ct_decls_.push_back(c);
        } else if (auto *t = dyn_cast<TestDecl>(n)) {
            for (const Attr &a : t->attrs) { // 认 @allow、@slow、@serial；@tag 只认名字（自举的编译器按它选测试，第 0 级不跑测试）
                if (a.name == "tag") continue;
                if (a.name != "slow" && a.name != "serial") other_attr(a, "a test");
                else if (!a.args.empty()) D.error("S025", a.span, "'@" + a.name.str() + "' takes no arguments");
            }
            // 普通构建里没有测试的代码，也不查；测试构建里只要根包的
            if (W.opts.tests && (W.opts.test_modules.empty() || (unit_ < W.opts.test_modules.size() && W.opts.test_modules[unit_]))) test_decls_.push_back(t);
        } else if (auto *u = dyn_cast<Unsupported>(n)) {
            unsupported(u->span, u->what);
        }
    }
}

// test / bench / fuzz 块：一个返回 anyerror!void 的函数（表测试多一个 usize 参数：第几组；模糊测试块的参数是
// data: []const u8），登记进测试表；表在入口模块里，所以是外部链接
void Checker::new_test(const TestDecl *t) {
    const char *kind = t->is_bench ? "bench" : t->fuzz ? "fuzz" : "test";
    auto *fn = P.make<hir::Function>();
    fn->span = t->span;
    fn->module = unit_;
    fn->used_outside = true;
    fn->display = std::string(kind) + " \"" + t->name.str() + "\"";
    fn->symbol = prefix_ + "." + kind + "." + std::to_string(tests_.size() + 1);
    std::vector<Type *> params;
    if (const Capture *c = t->fuzz) {
        if (c->by_ref || c->destructure) D.error("S005", c->span, "a fuzz block takes its input as one name: 'fuzz \"…\" |data| { … }'");
        auto *l = P.make<hir::Local>();
        l->name = c->destructure ? "_" : c->name.str();
        l->type = T.slice(T.u8_t(), true);
        l->span = c->span;
        l->is_param = true;
        fn->params.push_back(l);
        params.push_back(l->type);
    }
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
    bool slow = llvm::any_of(t->attrs, [](const Attr &a) { return a.name == "slow"; });
    bool serial = llvm::any_of(t->attrs, [](const Attr &a) { return a.name == "serial"; });
    P.tests.push_back({t->name.str(), fn, 0, t->table != nullptr, t->is_bench, t->fuzz != nullptr, slow, serial, t->span, {}});
    tests_.push_back({fn, t, P.tests.size() - 1});
}

// import 的一条（build.md 第 1 节）：绑一个模块、模块里的声明（别名），或者记下 x.*；
// auto import 绑进这个文件夹的自动导入（只在 index.bsl 里），pub import 是转出
void Checker::import(const ImportDecl *imp) {
    for (const Attr &a : imp->attrs) other_attr(a, "an import"); // 只认 @allow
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
    if (imp->dots == 0 && imp->path.size() == 1 && imp->path[0] == "builtin" && !imp->glob && imp->items.empty()) {
        // import builtin;：编译器给的编译期常量（arch、os、mode、is_test）和类型（Src、Os、Mode）
        index_import_path(imp, true);
        Symbol s = base;
        s.kind = Symbol::Kind::builtin_module;
        s.module = "builtin";
        s.state = Symbol::State::done;
        add_symbol(space, imp->bound_name(), s.span, s);
        return;
    }
    auto it = u.imports.find(imp);
    unsigned target = it == u.imports.end() ? kNoUnit : it->second.unit;
    std::string member = it == u.imports.end() ? std::string() : it->second.member;
    index_import_path(imp, member.empty(), target); // member 不空：最后一段是声明（import .geo.area as a）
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

void Checker::add_symbol(StringRef name, Span span, Symbol s) { add_symbol(syms_, name, span, s); }

void Checker::add_symbol(llvm::StringMap<Symbol> &space, StringRef name, Span span, Symbol s) {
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
Symbol *Checker::own_symbol(StringRef name) {
    auto it = syms_.find(name);
    return it == syms_.end() ? nullptr : &it->second;
}

// 名字查找（build.md 第 1 节）：这个文件的声明和 import → 同文件夹别的文件 pub 的 → 各层 index.bsl 的 auto import（近的先）→ import x.* 带进来的。
// 别名跟着走到真正的声明；别的模块的声明在它自己的 Checker 里解析过了，这个模块自己的由用的地方解析
Symbol *Checker::lookup_symbol(StringRef name, Span at) {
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
Symbol *Checker::pick_exported(llvm::ArrayRef<unsigned> units, StringRef name, Span at, const char *verb) {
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

std::string Checker::display_of(unsigned unit) const { return W.units[unit].ast.src ? W.units[unit].ast.src->path : W.units[unit].prefix; }

// 别的模块要这个模块的 name：自己的声明和 import 里 pub 的（转出的跟着走到真正的声明），在这里解析；
// quiet 时不报错（只是看看有没有）
Symbol *Checker::export_symbol(StringRef name, Span at, bool quiet, StringRef shown) {
    std::string mod = shown.empty() ? prefix_ : shown.str();
    Symbol *s = own_symbol(name);
    if (!s) {
        if (Symbol *g = glob_export(name, at)) return g; // pub import .x.*：x 导出的也转出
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

// pub import .x.*：x 导出的全部也由这个模块转出（自己的声明和具名的 import 优先；几个都有、又不是同一个声明时报歧义）。
// 两个模块互相 pub import 对方的 .* 时不绕圈
Symbol *Checker::glob_export(StringRef name, Span at) {
    if (exporting_globs_) return nullptr;
    std::vector<unsigned> units;
    for (const Glob &g : globs_)
        if (g.decl->is_pub) units.push_back(g.unit);
    if (units.empty()) return nullptr;
    exporting_globs_ = true;
    Symbol *s = pick_exported(units, name, at, "export");
    exporting_globs_ = false;
    return s;
}

// 这个文件夹的自动导入（这个模块是 index.bsl 时）
Symbol *Checker::auto_symbol(StringRef name) {
    auto it = auto_syms_.find(name);
    if (it == auto_syms_.end()) return nullptr;
    Symbol &s = it->second;
    if (s.kind != Symbol::Kind::alias) return &s;
    resolve(s);
    return s.target ? s.target : &s;
}

// 没用到的 import（S102）：这个模块查完以后；这个模块有错时不报（出错的地方用到的没记上）
void Checker::warn_imports() {
    u32 file = mod_.src ? mod_.src->id : 0;
    for (const Diag &d : D.all())
        if (d.severity == Severity::error && d.span.file == file) return;
    // 改法：整条 import 都没用到就删整条（连换行），否则删大括号里那一项和它旁边的逗号
    // 只看写法：没展开的泛型模板、没调过的 inline fn、编译期剪掉的分支没查过，里面用到的 import 没记上 used；
    // 局部变量不能和本模块的声明同名（S003），写法里出现了这个名字就是用了这个 import
    llvm::StringSet<> named;
    for (const Node *d : mod_.decls)
        if (!isa<ImportDecl>(d)) walk(d, [&](const Node *n) {
                if (auto *id = dyn_cast<Ident>(n)) named.insert(id->name);
            });
    for (Symbol *s : order_)
        if (s->is_import && !s->used) {
            auto *imp = cast<ImportDecl>(s->decl);
            s->used = named.count(imp->items.empty() ? imp->bound_name() : StringRef(source_text(s->span))) || allowed("S102", s->span);
        }
    std::map<const ImportDecl *, unsigned> unused_items;
    for (Symbol *s : order_)
        if (s->is_import && !s->used) unused_items[cast<ImportDecl>(s->decl)]++;
    auto remove = [&](const ImportDecl *imp, Span item) -> Fix {
        if (imp->items.size() <= 1 || unused_items[imp] == imp->items.size()) return {"remove the unused import", {{whole_lines(imp->span), ""}}};
        size_t k = 0;
        while (k < imp->items.size() && imp->items[k].span.begin != item.begin) k++;
        if (k + 1 < imp->items.size()) return {"remove the unused name", {{Span{item.file, item.begin, imp->items[k + 1].span.begin}, ""}}};
        return {"remove the unused name", {{Span{item.file, imp->items[k - 1].span.end, item.end}, ""}}};
    };
    for (Symbol *s : order_)
        if (s->is_import && !s->used)
            if (Diag *d = warn("S102", s->span, "'" + source_text(s->span) + "' is imported but never used")) d->fixes.push_back(remove(cast<ImportDecl>(s->decl), s->span));
    for (const Glob &g : globs_)
        if (!g.used && !g.decl->is_pub) // pub import .x.* 是转出给别人用的，不报
            if (Diag *d = warn("S102", g.decl->path_span, "nothing from '" + source_text(g.decl->path_span) + "' is used"))
                d->fixes.push_back({"remove the unused import", {{whole_lines(g.decl->span), ""}}});
}

// basalt 里没有的写法（语法层认出来、跳过成 Unsupported 的，和检查时才知道的）：message 是整句话，说改成怎么写
void Checker::unsupported(Span span, StringRef message) { D.error("S005", span, message); }

void Checker::resolve(Symbol &s) {
    if (s.state == Symbol::State::done) return;
    if (s.owner != kNoUnit && s.owner != unit_) return W.mods[s.owner]->resolve(s); // 别的模块的：在它自己的 Checker 里
    Env *outer_env = env_;
    env_ = nullptr; // 模块里的声明不带谁的泛型绑定
    resolve_symbol(s);
    env_ = outer_env;
}

void Checker::resolve_symbol(Symbol &s) {
    if (s.state == Symbol::State::resolving) {
        // 结构体的方法、指针字段指回它自己：类型对象已经有了，照用（按值包含自己由 contains_by_value 报）
        if (s.kind == Symbol::Kind::type && s.type) return;
        // import 的别名绕回来（a 经 index 的 import 用到 b，b 又经它用到 a）：再找一次目标，有没有环由目标自己的状态管
        if (s.kind == Symbol::Kind::alias && s.unit != kNoUnit) {
            s.target = W.mods[s.unit]->export_symbol(s.member, s.span, false, W.units[s.unit].prefix);
            return;
        }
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
        NamedType *t = new_named(cast<ContainerTypeExpr>(v->value), v->name, v->name_span);
        s.type = t;
        if (!v->attrs.empty()) type_attrs_[t] = {v->attrs, v->name_span};
        resolve_named(t);
        index_decl(t);
        break;
    }
    case Symbol::Kind::fn: {
        auto *f = cast<FnDecl>(s.decl);
        if (is_operator_name(f->name)) D.error("S005", f->name_span, "'" + f->name + "' goes inside a struct, union or enum (an operator belongs to the type on its left)");
        if (!s.generic && !f->where.empty())
            D.error("S027", f->where[0].span, "a 'where' clause constrains the type parameters of a generic function; '" + f->name + "' has none");
        if (s.generic) { // 模板：用到时按实参展开
            index_decl(f->name_span, f->name, SymbolKind::function);
            break;
        }
        s.fn = new_function(f, nullptr);
        resolve_signature(s.fn);
        break;
    }
    case Symbol::Kind::global: {
        auto *v = cast<VarDecl>(s.decl);
        if (Type *t = v->is_const && !v->type ? alias_type(v->value) : nullptr) { // const V = geo.Vec2;：类型的别名
            s.kind = Symbol::Kind::type;
            s.type = t;
            index_alias_decl(v, t);
            name_instance(t, v->name);
            break;
        }
        if (v->is_const && !v->type) { // const dot = F.dot;：函数的别名（同 Zig），用它就是用那个函数
            FnAlias fa = alias_fn(v->value);
            if (fa.sym) { // 模块里的函数（泛型的模板也行）：当 import 绑的那种别名，查名字时直接给它
                s.kind = Symbol::Kind::alias;
                s.target = fa.sym;
                index_decl(v->name_span, v->name, SymbolKind::function);
                break;
            }
            if (fa.fn) { // 类型里的函数（类型构造器的实例里的也行）
                s.kind = Symbol::Kind::fn;
                s.fn = fa.fn;
                index_decl(v->name_span, v->name, SymbolKind::function);
                break;
            }
        }
        resolve_global(s, nullptr);
        break;
    }
    case Symbol::Kind::ctor:
        if (auto *v = dyn_cast<VarDecl>(s.decl)) {
            auto *ce = dyn_cast_or_null<ContainerTypeExpr>(v->value);
            index_decl(v->name_span, v->name, !ce ? SymbolKind::type : ce->ckind == ContainerKind::enum_ ? SymbolKind::enum_ : SymbolKind::struct_);
        }
        break;
    case Symbol::Kind::builtin_module: case Symbol::Kind::module: break;
    case Symbol::Kind::alias:
        // import .geo.{Vec2}：目标模块里 pub 的那个（找不到、不是 pub 的在这里报）
        if (s.unit != kNoUnit) s.target = W.mods[s.unit]->export_symbol(s.member, s.span, false, W.units[s.unit].prefix);
        index_import(s);
        break;
    }
    s.state = Symbol::State::done;
}

// 名字（或者模块的成员路径：app.shapes）是不是一个模块（局部变量优先）
Symbol *Checker::module_named(const Node *n) {
    if (auto *id = dyn_cast<Ident>(n)) {
        if (find_local(id->name)) return nullptr;
        Symbol *s = lookup_symbol(id->name, id->span);
        if (!s || s->kind != Symbol::Kind::module) return nullptr;
        if (W.opts.index) { // 着色；跳到那个模块的文件（同 import 路径的段：IDE 里点模块名到模块，不到 import 那一行），找不到的到 import 里绑的名字
            bool known = s->unit < W.units.size() && W.units[s->unit].ast.src;
            Span to = known ? Span{W.units[s->unit].ast.src->id, 0, 0}
                      : s->span.file && s->span.end - s->span.begin >= id->name.size() ? Span{s->span.file, s->span.end - (u32)id->name.size(), s->span.end}
                                                                                     : Span{};
            W.opts.index->refs.push_back({id->span, to, "module " + (known ? W.units[s->unit].prefix : id->name.str()), SymbolKind::module});
        }
        return s;
    }
    if (auto *f = dyn_cast<Field>(n))
        if (Symbol *m = module_named(f->base)) {
            Symbol *s = module_member(*m, f->base, f->name, f->name_span, true);
            return s && s->kind == Symbol::Kind::module ? s : nullptr;
        }
    return nullptr;
}

Checker::FnAlias Checker::alias_fn(const Node *n) {
    if (auto *id = dyn_cast<Ident>(n)) {
        Symbol *s = lookup_symbol(id->name, id->span);
        if (s && s->kind == Symbol::Kind::fn) return {s, nullptr};
        return {};
    }
    auto *f = dyn_cast<Field>(n);
    if (!f) return {};
    if (Symbol *m = module_named(f->base)) { // geo.area
        Symbol *s = module_member(*m, f->base, f->name, f->name_span, true);
        if (s && s->kind == Symbol::Kind::fn) return {s, nullptr};
        return {};
    }
    if (Type *t = alias_type(f->base)) // F.dot：类型里的函数
        if (auto *nt = dyn_cast<NamedType>(t))
            if (hir::Function *fn = method_of(nt, f->name)) return {nullptr, fn};
    return {};
}

// 名字是不是 import builtin 绑的（局部变量优先）
bool Checker::is_builtin_module(const Node *n) {
    auto *id = dyn_cast<Ident>(n);
    if (!id || find_local(id->name)) return false;
    Symbol *s = lookup_symbol(id->name, id->span);
    return s && s->kind == Symbol::Kind::builtin_module && s->module == "builtin";
}

// builtin.名字：编译期常量和类型（类型当值是 TypeValue）
hir::Expr *Checker::builtin_member(StringRef name, Span span, Span name_span) {
    if (name == "arch") return P.make<hir::StrConst>(T.slice(T.u8_t(), true), span, "x86_64");
#ifdef _WIN32
    unsigned os = 0;
#else
    unsigned os = 1;
#endif
    if (name == "os") return P.make<hir::IntConst>(T.os_t(), span, APInt(8, os));
    if (name == "mode") return P.make<hir::IntConst>(T.mode_t(), span, APInt(8, W.opts.release ? 1 : 0));
    if (name == "is_test") return P.make<hir::BoolConst>(T.bool_t(), span, W.opts.tests);
    if (name == "sanitize") return P.make<hir::IntConst>(T.sanitize_t(), span, APInt(8, (unsigned)W.opts.sanitize));
    if (name == "profile") return P.make<hir::BoolConst>(T.bool_t(), span, W.opts.profile);
    if (Type *t = builtin_type(name)) return type_value(t, span);
    D.error("S012", name_span, "builtin has no '" + name + "' (it has arch, os, mode, is_test, sanitize, profile and the types Src, Os, Mode, Sanitize)");
    return error_expr(span);
}
Type *Checker::builtin_type(StringRef name) {
    if (name == "Src") return T.src_t();
    if (name == "Os") return T.os_t();
    if (name == "Mode") return T.mode_t();
    if (name == "Sanitize") return T.sanitize_t();
    return nullptr;
}

// geo.name：模块 pub 的声明（转出的跟着走），在它自己的 Checker 里解析。quiet 时不报错（只是看看是不是类型）
Symbol *Checker::module_member(const Symbol &m, const Node *path, StringRef name, Span span, bool quiet) {
    if (m.unit == kNoUnit) return nullptr; // 加载时报过了
    return W.mods[m.unit]->export_symbol(name, span, quiet, source_text(path->span));
}

// 引用了别的模块的函数 / 全局变量：它要外部链接（按代码生成在哪个模块算：别的模块贴进去的 inline fn 是调用方的）
hir::Function *Checker::use(hir::Function *fn) {
    if (fn && fn->module != emit_unit_) fn->used_outside = true;
    return fn;
}

hir::Global *Checker::use(hir::Global *g) {
    if (g && g->module != emit_unit_) g->used_outside = true;
    return g;
}

std::string Checker::symbol_name(StringRef name, NamedType *owner) const {
    if (owner) return owner->name + "." + name.str();
    return prefix_ + "." + name.str();
}

void Checker::note_error(StringRef name) {
    if (!name.empty()) W.errors.insert(name.str());
}

// 不合命名约定时警告，带改好的名字；C 的名字（extern）不查，不是 ASCII 的名字不查
void Checker::check_name(StringRef name, Span span, const char *what, bool pascal) {
    if (name.empty() || name == "_" || llvm::any_of(name, [](char c) { return (unsigned char)c >= 0x80; })) return;
    // 撞上关键字、基本类型名的后面加 _（error_、type_，同读 C 头文件的规矩；json 写键时去掉这个 _）
    if (name.size() > 1 && name.back() == '_' && (is_keyword(name.drop_back()) || T.builtin(name.drop_back()))) return;
    std::string want = conventional_name(name, pascal);
    if (want != name) warn("S107", span, std::string(what) + " '" + name + "' should be " + (pascal ? "PascalCase" : "snake_case") + ": '" + want + "'");
}

// 警告：同一个模板的第二个起的实例里不重复报
Diag *Checker::weak_warn(StringRef code, Span span, const llvm::Twine &message) {
    return quiet_warnings_ || allowed(code, span) ? nullptr : &D.hint(code, span, message);
}

Diag *Checker::warn(StringRef code, Span span, const llvm::Twine &message) {
    return quiet_warnings_ || allowed(code, span) ? nullptr : &D.warning(code, span, message);
}

Span Checker::whole_lines(Span s) const {
    if (!mod_.src || s.file != mod_.src->id) return s;
    StringRef text = mod_.src->text;
    u32 b = s.begin, e = s.end;
    while (b > 0 && (text[b - 1] == ' ' || text[b - 1] == '\t')) b--;
    while (e < text.size() && (text[e] == ' ' || text[e] == '\t' || text[e] == '\r')) e++;
    if ((b > 0 && text[b - 1] != '\n') || (e < text.size() && text[e] != '\n')) return s; // 同一行还有别的
    return Span{s.file, b, e < text.size() ? e + 1 : e};
}

std::pair<u32, std::string> Checker::next_line(Span s) const {
    if (!mod_.src || s.file != mod_.src->id) return {~0u, ""};
    StringRef text = mod_.src->text;
    size_t nl = text.find('\n', s.end);
    u32 at = nl == StringRef::npos ? (u32)text.size() : (u32)nl + 1;
    size_t bol = text.rfind('\n', s.begin);
    bol = bol == StringRef::npos ? 0 : bol + 1;
    StringRef line = text.slice(bol, s.begin);
    return {at, line.take_while([](char c) { return c == ' ' || c == '\t'; }).str()};
}

void Checker::check_error_name(StringRef name, Span span) {
    if (W.named_errors.insert(name.str()).second) check_name(name, span, "error", false);
}

} // namespace bs::sema

namespace bs {

using sema::Checker;
using sema::conventional_name;
using sema::World;

std::unique_ptr<hir::Program> check(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags, const CheckOptions &opts) {
    auto prog = std::make_unique<hir::Program>();
    World w{units, types, diags, *prog, {}, {}, opts, {}, {}, {}, {}, false, 0, {}, {}, {}, {}, {}, {}, {}};
    for (unsigned i = 0; i < units.size(); i++) {
        prog->modules.push_back({units[i].prefix, units[i].ast.src ? units[i].ast.src->id : 0});
        w.mods.push_back(std::make_unique<Checker>(w, i));
    }
    {
        llvm::TimeTraceScope trace("collect names");
        for (auto &m : w.mods) m->collect_names();
    }
    {
        llvm::TimeTraceScope trace("resolve declarations");
        for (auto &m : w.mods) m->resolve_decls();
    }
    // 查函数体会展开新的泛型实例（可能在别的模块里）：反复跑到哪个模块都没有新的
    {
        llvm::TimeTraceScope trace("check bodies");
        for (bool more = true; more;) {
            more = false;
            for (auto &m : w.mods) more |= m->check_bodies();
            if (more || w.mods.empty()) continue;
            w.mods[0]->reach_globals(); // 生成时全局变量都写出来：初值里用到的函数也要有体（按需检查）
            for (auto &m : w.mods) more |= m->check_bodies();
        }
    }
    if (!w.mods.empty()) w.mods[0]->report_escapes(); // S031：只报运行时走得到的函数里的
    // LSP：没人实例化的泛型按占位的类型参数再查一遍（generics.cpp 的 instantiate_unused），只要索引，报的错丢掉。
    // 一轮造的实例里可能又有没人调的泛型方法（占位的类型实例的），再来一轮；每个泛型最多造一次，轮数有限
    if (opts.index || opts.probe) {
        llvm::TimeTraceScope trace("placeholder instances");
        size_t mark = diags.count();
        for (bool made = true; made;) {
            made = false;
            for (auto &m : w.mods) made |= m->instantiate_unused();
            for (bool more = made; more;) {
                more = false;
                for (auto &m : w.mods) more |= m->check_bodies();
            }
        }
        diags.truncate(mark);
    }
    llvm::TimeTraceScope trace("finish");
    for (auto &m : w.mods) m->finish();
    if (!w.mods.empty()) w.mods[0]->find_main();
    // 错误的编号：名字排好序从 1 起（std::set 本来就是排好的）
    for (const std::string &e : w.errors) {
        prog->error_codes[e] = (u16)prog->error_names.size();
        prog->error_names.push_back(e);
    }
    return prog;
}

void Checker::dump_names(std::string &out) {
    static const char *const kinds[] = {"type", "fn", "global", "builtin_module", "module", "alias", "ctor"};
    for (Symbol *s : order_) {
        StringRef name;
        bool is_auto = false;
        for (auto &e : syms_)
            if (&e.second == s) name = e.first();
        for (auto &e : auto_syms_)
            if (&e.second == s) name = e.first(), is_auto = true;
        out += "  " + name.str() + " " + kinds[(int)s->kind] + (s->is_pub ? " pub" : "") + (is_auto ? " auto" : "") + (s->is_import ? " import" : "") +
               (s->generic ? " generic" : "") + (s->state == Symbol::State::done ? " done" : "") +
               (s->unit != kNoUnit ? " unit=" + std::to_string(s->unit) : "") + (s->member.empty() ? "" : " member=" + s->member) + " " +
               std::to_string(s->span.begin) + "-" + std::to_string(s->span.end) + "\n";
    }
    for (const Glob &g : globs_) out += "  glob " + (g.unit == kNoUnit ? std::string("-") : std::to_string(g.unit)) + (g.decl->is_pub ? " pub" : "") + "\n";
    if (!ct_decls_.empty()) out += "  comptime " + std::to_string(ct_decls_.size()) + "\n";
}

// 一个声明解析出的样子（dump_decls）：类型带字段、成员、变体、方法的签名；函数带签名；全局变量带写了的类型（没写的是 -）
void Checker::dump_decls(std::string &out) {
    auto name_of = [&](const Symbol *s) {
        for (auto &e : syms_)
            if (&e.second == s) return e.first();
        for (auto &e : auto_syms_)
            if (&e.second == s) return e.first();
        return StringRef();
    };
    auto sig = [&](const hir::Function *fn) { return fn && fn->type ? type_name(fn->type) : std::string("?"); };
    for (Symbol *s : order_) {
        StringRef name = name_of(s);
        switch (s->kind) {
        case Symbol::Kind::type: {
            out += "  type " + name.str() + " = " + (s->type ? type_name(s->type) : std::string("?")) + "\n";
            auto *nt = dyn_cast_or_null<NamedType>(s->type);
            auto *vd = dyn_cast_or_null<VarDecl>(s->decl);
            if (!nt || !vd || nt->decl != vd->value) break; // 别名（const V = geo.Vec2、泛型的实例）只写名字
            if (auto *st = dyn_cast<StructType>(nt))
                for (const StructField &f : st->fields) out += "    field " + f.name + ": " + type_name(f.type) + "\n";
            if (auto *et = dyn_cast<EnumType>(nt)) {
                out += "    tag " + (et->tag ? type_name(et->tag) : std::string("?")) + (et->flags ? " flags" : "") + "\n";
                for (const EnumMember &m : et->members) out += "    member " + m.name + "\n";
            }
            if (auto *ut = dyn_cast<UnionType>(nt))
                for (const UnionVariant &v : ut->variants) out += "    variant " + v.name + ": " + (v.payload ? type_name(v.payload) : std::string("void")) + "\n";
            std::vector<std::string> ms;
            for (auto &m : nt->methods) ms.push_back("    method " + m.first().str() + ": " + sig(m.second) + "\n");
            std::sort(ms.begin(), ms.end());
            for (const std::string &m : ms) out += m;
            break;
        }
        case Symbol::Kind::fn: out += "  fn " + name.str() + (s->generic ? " generic" : ": " + sig(s->fn)) + "\n"; break;
        case Symbol::Kind::global:
            out += std::string("  ") + (s->global && s->global->is_mut ? "var " : "const ") + name.str() + ": " +
                   (s->global && s->global->type ? type_name(s->global->type) : std::string("-")) + "\n";
            break;
        case Symbol::Kind::alias: out += "  alias " + name.str() + (s->target ? std::string(" ok") : std::string(" -")) + "\n"; break;
        case Symbol::Kind::ctor: out += "  ctor " + name.str() + "\n"; break;
        case Symbol::Kind::module: case Symbol::Kind::builtin_module: break; // 收名字的转储里有
        }
    }
}

std::string dump_decls(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags) {
    auto prog = std::make_unique<hir::Program>();
    CheckOptions opts;
    opts.decls_only = true;
    World w{units, types, diags, *prog, {}, {}, opts, {}, {}, {}, {}, false, 0, {}, {}, {}, {}, {}, {}, {}};
    for (unsigned i = 0; i < units.size(); i++) w.mods.push_back(std::make_unique<Checker>(w, i));
    size_t mark = diags.count();
    for (auto &m : w.mods) m->collect_names();
    for (auto &m : w.mods) m->resolve_decls();
    std::string out;
    for (unsigned i = 0; i < w.mods.size(); i++) {
        out += "unit " + std::to_string(i) + " " + units[i].prefix + "\n";
        w.mods[i]->dump_decls(out);
    }
    // 诊断的位置带模块的下标（u3）：对照时按模块跳过
    llvm::DenseMap<u32, unsigned> unit_of;
    for (unsigned i = 0; i < units.size(); i++)
        if (units[i].ast.src) unit_of[units[i].ast.src->id] = i;
    auto where = [&](Span s) {
        auto it = unit_of.find(s.file);
        return (it == unit_of.end() ? std::string("u-") : "u" + std::to_string(it->second)) + " " + std::to_string(s.begin) + " " + std::to_string(s.end);
    };
    static const char *const sev[] = {"error", "warning", "note", "hint"};
    for (size_t i = mark; i < diags.count(); i++) {
        const Diag &d = diags.all()[i];
        out += std::string("! ") + sev[(int)d.severity] + " " + d.code + " " + where(d.span) + " " + d.message + "\n";
        for (const Diag &n : d.notes) out += "  note " + where(n.span) + " " + n.message + "\n";
    }
    return out;
}

std::string dump_collected(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags) {
    auto prog = std::make_unique<hir::Program>();
    World w{units, types, diags, *prog, {}, {}, CheckOptions{}, {}, {}, {}, {}, false, 0, {}, {}, {}, {}, {}, {}, {}};
    for (unsigned i = 0; i < units.size(); i++) w.mods.push_back(std::make_unique<Checker>(w, i));
    size_t mark = diags.count();
    for (auto &m : w.mods) m->collect_names();
    std::string out;
    for (unsigned i = 0; i < w.mods.size(); i++) {
        out += "unit " + std::to_string(i) + " " + units[i].prefix + "\n";
        w.mods[i]->dump_names(out);
    }
    static const char *const sev[] = {"error", "warning", "note", "hint"};
    for (size_t i = mark; i < diags.count(); i++) {
        const Diag &d = diags.all()[i];
        out += std::string("! ") + sev[(int)d.severity] + " " + d.code + " " + std::to_string(d.span.begin) + " " + std::to_string(d.span.end) + " " + d.message + "\n";
        for (const Diag &n : d.notes) out += "  note " + std::to_string(n.span.begin) + " " + std::to_string(n.span.end) + " " + n.message + "\n";
    }
    return out;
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
