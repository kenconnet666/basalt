// 给 LSP 的（CheckOptions::index / probe 不为空时才做，不开不花钱）：
// - 索引：表达式的类型；名字（局部变量、全局变量、函数、字段、类型）用到的地方 → 声明，带种类（语义着色）和悬停的说明
// - 补全的探针：光标处打了一半的名字换成探针名再查一遍，第一次碰到它时记下那里能写的名字
//  （单独的名字：作用域里的局部、泛型绑定、类型里的成员、模块的名字；x.探针：值的字段和方法；T.探针：变体、常量、方法；
//    模块.探针：它 pub 的声明；.探针：按期望的类型）
#include "sema/check/checker.h"

namespace bs::sema {

static SymbolKind kind_of_type(const Type *t) {
    switch (t->kind) {
    case TK::struct_: return SymbolKind::struct_;
    case TK::enum_: return SymbolKind::enum_;
    case TK::union_: return SymbolKind::union_;
    case TK::interface_: return SymbolKind::interface;
    default: return SymbolKind::type;
    }
}

// 方法的第一个参数是 self：值后面的点能调（不带 self 的是类型上的函数：Vec2.zero()）
static bool has_self(const hir::Function *f) { return f->decl && !f->decl->params.empty() && f->decl->params[0].name == "self"; }

// ---------------------------------------------------------------- 索引

void Checker::index_expr(const Node *n, const hir::Expr *e) {
    CodeIndex &ix = *W.opts.index;
    if (e->type && e->type->kind != TK::error) ix.types.push_back({n->span, type_name(e->type)});
    Span name{};
    const Node *callee = isa<Call>(n) ? cast<Call>(n)->callee : n;
    if (auto *id = dyn_cast<Ident>(callee)) name = id->span;
    else if (auto *f = dyn_cast<Field>(callee)) name = f->name_span;
    if (!name.file) return;
    auto fn_ref = [&](const hir::Function *f) {
        ix.refs.push_back({name, f->decl ? f->decl->name_span : f->span, "fn " + f->display + ": " + type_name(f->type),
                           f->owner ? SymbolKind::method : SymbolKind::function});
    };
    // self.less(…)、f(x)、ops[op](…)：经 Fn / *fn 调，名字是被调的那个值（字段、变量）
    if (auto *cv = dyn_cast<hir::CallValue>(e); cv && isa<Call>(n)) {
        e = cv->callee;
        while (auto *d = dyn_cast<hir::Deref>(e)) e = d->ptr;
        if (isa<hir::FieldRef>(e) && !isa<Field>(callee)) return;
    }
    // 具名函数当值交给 Fn：值是转接函数，名字指到它转给的函数
    if (auto *mc = dyn_cast<hir::MakeClosure>(e))
        if (hir::Function *f = thunk_target_.lookup(mc->fn)) {
            fn_ref(f);
            return;
        }
    switch (e->kind) {
    case hir::EK::local: {
        const hir::Local *l = cast<hir::LocalRef>(e)->local;
        std::string detail = l->name + ": " + type_name(l->type);
        if (resource_type(l->type)) // 悬停时提醒（safety.md 第 3 节）
            detail += "\n// a resource (has 'deinit'): release it with 'defer " + l->name + ".deinit(…)', or hand it on";
        if (!l->hidden) ix.refs.push_back({name, l->span, std::move(detail), l->is_param ? SymbolKind::param : SymbolKind::local, l->is_mut});
        break;
    }
    case hir::EK::global: {
        const hir::Global *g = cast<hir::GlobalRef>(e)->global;
        ix.refs.push_back({name, g->span, std::string(g->is_mut ? "var " : "const ") + g->name + ": " + type_name(g->type),
                           g->is_mut ? SymbolKind::variable : SymbolKind::constant, g->is_mut});
        break;
    }
    case hir::EK::call:
        if (const hir::Function *f = cast<hir::Call>(e)->callee; f && isa<Call>(n)) fn_ref(f);
        break;
    case hir::EK::fn_ref: fn_ref(cast<hir::FnRef>(e)->fn); break;
    case hir::EK::field: {
        auto *fr = cast<hir::FieldRef>(e);
        if (auto *st = dyn_cast<StructType>(fr->base->type); st && fr->index < st->fields.size() && isa<Field>(callee)) {
            const StructField &fd = st->fields[fr->index];
            ix.refs.push_back({name, fd.span, "field " + fd.name + ": " + type_name(fd.type), SymbolKind::field});
        }
        break;
    }
    case hir::EK::type_value:
        if (auto *nt = dyn_cast<NamedType>(cast<hir::TypeValue>(e)->of))
            ix.refs.push_back({name, nt->name_span.file ? nt->name_span : nt->span, "type " + type_name(nt), kind_of_type(nt)});
        break;
    default: break;
    }
}

Span Checker::name_in(Span span, StringRef name) {
    if (!span.file || name.empty()) return {};
    std::string text = source_text(span);
    StringRef t(text);
    auto ident = [](char c) { return llvm::isAlnum(c) || c == '_' || (unsigned char)c >= 0x80; };
    u32 n = (u32)name.size();
    if (t.starts_with(name) && (t.size() == n || !ident(t[n]))) return {span.file, span.begin, span.begin + n};
    if (t.ends_with(name) && (t.size() == n || !ident(t[t.size() - n - 1]))) return {span.file, span.end - n, span.end};
    return {};
}

void Checker::index_decl(Span span, StringRef name, SymbolKind kind, bool is_mut) {
    if (!W.opts.index || !span.file || name.empty() || name == "_") return;
    if (Span at = name_in(span, name); at.file) W.opts.index->decls.push_back({at, kind, is_mut});
}

// T 指到 T: type、$T；n 指到 comptime n: usize。悬停显示绑的是什么（占位的实例里就是参数自己的名字）
void Checker::index_binding(Span use, StringRef name, const Binding &b) {
    if (!W.opts.index || !use.file) return;
    if (b.type) {
        std::string t = type_name(b.type);
        W.opts.index->refs.push_back({use, b.decl, "type parameter " + name.str() + (t == name ? "" : " = " + t), SymbolKind::type_param});
    } else if (b.value) {
        std::string v = const_text(b.value, false);
        if (auto *c = dyn_cast<hir::IntConst>(b.value)) // 枚举的值显示成员名（.acquire），不是数
            if (auto *et = dyn_cast<EnumType>(c->type))
                for (const EnumMember &m : et->members)
                    if (m.value.zextOrTrunc(c->value.getBitWidth()) == c->value) {
                        v = "." + m.name;
                        break;
                    }
        W.opts.index->refs.push_back({use, b.decl, "comptime " + name.str() + ": " + type_name(b.value->type) + " = " + v, SymbolKind::param});
    }
}

void Checker::index_builtin(Span use, std::string detail, SymbolKind kind, Span decl) {
    if (W.opts.index && use.file) W.opts.index->refs.push_back({use, decl, std::move(detail), kind});
}

void Checker::index_iface_method(Span use, const InterfaceType *it, const InterfaceMethod &m) {
    if (W.opts.index && use.file) W.opts.index->refs.push_back({use, m.decl ? m.decl->name_span : Span{}, "fn " + it->display + "." + m.name, SymbolKind::method});
}

void Checker::index_alias_decl(const VarDecl *v, Type *t) { index_decl(v->name_span, v->name, kind_of_type(t)); }

// 只认定义它的那个模块里的第一个名字：库给自己的实例起名（RwLock / ReaderRwLock），用的人在别处起的局部别名
// （const Bytes = List(u8);）不改变全程序共用的那个实例在 C 里的名字
void Checker::name_instance(Type *t, StringRef name) {
    auto *nt = dyn_cast<NamedType>(t);
    if (!nt || !nt->alias.empty() || nt->name.find('(') == std::string::npos) return;
    if (!StringRef(nt->name).starts_with(prefix_ + ".")) return;
    nt->alias = prefix_ + "." + name.str();
}

void Checker::index_callee(const Node *callee) {
    if (!W.opts.index || !callee) return;
    size_t diags = D.count();
    Symbol *s = nullptr;
    Span use{};
    if (auto *id = dyn_cast<Ident>(callee)) {
        if (!find_local(id->name) && !bound(id->name)) s = lookup_symbol(id->name, id->span), use = id->span;
    } else if (auto *f = dyn_cast<Field>(callee)) {
        if (Symbol *m = module_named(f->base)) s = module_member(*m, f->base, f->name, f->name_span, true), use = f->name_span;
    }
    D.truncate(diags);
    if (s && s->kind == Symbol::Kind::alias && s->target) s = s->target;
    if (auto *fd = s && s->kind == Symbol::Kind::fn ? dyn_cast_or_null<FnDecl>(s->decl) : nullptr; fd && use.file)
        W.opts.index->refs.push_back({use, fd->name_span, "fn " + fd->name.str(), SymbolKind::function});
}

void Checker::index_type_fn(const Node *callee, const FnDecl *fd) {
    if (!W.opts.index || !fd) return;
    Span use = isa<Ident>(callee) ? callee->span : isa<Field>(callee) ? cast<Field>(callee)->name_span : Span{};
    if (use.file) W.opts.index->refs.push_back({use, fd->name_span, "fn " + fd->name.str() + " (type function)", SymbolKind::function});
}

// 编译期参数（T: type、comptime n: usize）的声明：绑定记下名字在哪，名字着色
void Checker::index_param_decl(const Param &p, Binding &b) {
    if (!b.decl.file) b.decl = name_in(p.span, p.name);
    index_decl(p.span, p.name, is_type_kw(p.type) ? SymbolKind::type_param : SymbolKind::param);
}

void Checker::index_decl(NamedType *t) {
    if (t->name_span.file) index_decl(t->name_span, source_text(t->name_span), kind_of_type(t));
}

// target：最后一个模块段对应的模块（import 解析出来的）；前面的段按它的名字（std.core.mem）去掉后面几段找（std.core），
// 找到的指到那个模块的文件开头（悬停显示模块的文档），找不到的（std 这样的只是名字的一段）只着色、悬停
void Checker::index_import_path(const ImportDecl *imp, bool last_is_module, unsigned target) {
    if (!W.opts.index || !imp->path_span.file) return;
    std::string text = source_text(imp->path_span);
    std::vector<Span> parts;
    for (size_t i = 0; i < text.size();) {
        if (text[i] == '.' || llvm::isSpace(text[i])) {
            i++;
            continue;
        }
        size_t j = i;
        while (j < text.size() && text[j] != '.' && !llvm::isSpace(text[j])) j++;
        parts.push_back({imp->path_span.file, imp->path_span.begin + (u32)i, imp->path_span.begin + (u32)j});
        i = j;
    }
    if (!last_is_module && !parts.empty()) parts.pop_back();
    std::string name = target < W.units.size() ? W.units[target].prefix : std::string();
    for (size_t i = parts.size(); i-- > 0;) {
        unsigned unit = kNoUnit;
        for (unsigned k = 0; k < W.units.size() && !name.empty(); k++)
            if (W.units[k].prefix == name && W.units[k].ast.src) unit = k;
        std::string shown = name.empty() ? source_text(parts[i]) : name;
        Span to = unit != kNoUnit ? Span{W.units[unit].ast.src->id, 0, 0} : Span{};
        W.opts.index->refs.push_back({parts[i], to, "module " + shown, SymbolKind::module});
        size_t dot = name.rfind('.');
        name = dot == std::string::npos ? std::string() : name.substr(0, dot);
    }
    if (last_is_module && !imp->alias.empty() && imp->alias_span.file) W.opts.index->decls.push_back({imp->alias_span, SymbolKind::module});
}

// 声明都记到名字上（符号的 span、NamedType::name_span、字段 / 成员 / 变体的 span）：同一个声明不管从哪条路查到都一样，
// 改名、找引用才收得齐。同一处可能记几次（试着解析了几遍、泛型实例），查的时候去重
void Checker::index_type(Span use, const Symbol *s) {
    if (!W.opts.index || !use.file || !s || !s->span.file || (s->kind != Symbol::Kind::type && s->kind != Symbol::Kind::ctor)) return;
    Type *t = s->kind == Symbol::Kind::type ? s->type : nullptr;
    W.opts.index->refs.push_back({use, s->span, t ? "type " + type_name(t) : "type " + source_text(s->span) + "(…)", t ? kind_of_type(t) : SymbolKind::type});
}

void Checker::index_member(Span use, Type *t, StringRef name, bool shorthand) {
    if (!W.opts.index || !use.file) return;
    CodeIndex &ix = *W.opts.index;
    if (auto *st = dyn_cast<StructType>(t)) {
        if (int i = st->field_index(name); i >= 0) {
            const StructField &f = st->fields[(size_t)i];
            ix.refs.push_back({use, f.span, "field " + f.name + ": " + type_name(f.type), SymbolKind::field, false, shorthand});
        }
    } else if (auto *et = dyn_cast<EnumType>(t)) {
        if (int i = et->member_index(name); i >= 0)
            ix.refs.push_back({use, et->members[(size_t)i].span, et->display + "." + name.str(), SymbolKind::enum_member});
    } else if (auto *ut = dyn_cast<UnionType>(t)) {
        if (int i = ut->variant_index(name); i >= 0) {
            const UnionVariant &v = ut->variants[(size_t)i];
            ix.refs.push_back({use, v.span, ut->display + "." + v.name + (v.payload->kind == TK::void_ ? "" : ": " + type_name(v.payload)), SymbolKind::enum_member});
        }
    }
}

void Checker::index_import(const Symbol &alias) {
    if (!W.opts.index || !alias.target || !alias.target->span.file) return;
    Span name{alias.span.file, alias.span.end - (u32)std::min<size_t>(alias.member.size(), alias.span.end - alias.span.begin), alias.span.end};
    if (source_text(name) != alias.member) return; // import .geo.area as a：名字不在末尾，不记
    const Symbol &t = *alias.target;
    SymbolKind k = t.kind == Symbol::Kind::fn ? SymbolKind::function
                   : t.kind == Symbol::Kind::global ? (t.global && t.global->is_mut ? SymbolKind::variable : SymbolKind::constant)
                   : t.kind == Symbol::Kind::type && t.type ? kind_of_type(t.type)
                                                            : SymbolKind::type;
    W.opts.index->refs.push_back({name, t.span, alias.member, k});
}

// ---------------------------------------------------------------- 补全的探针

bool Checker::probing(StringRef name) const { return W.opts.probe && !W.opts.probe->hit && name == W.opts.probe->name; }

void Checker::probe_add(StringRef label, SymbolKind kind, std::string detail, Span decl) {
    CompletionProbe &p = *W.opts.probe;
    // 探针自己、运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不列
    if (label.empty() || label == p.name || (label.starts_with("operator") && label.size() > 8) || label.contains('.') || label.contains('$')) return;
    for (const CompletionProbe::Item &it : p.items)
        if (it.label == label) return; // 里层的先加：同名的外层被遮住
    p.items.push_back({label.str(), kind, std::move(detail), decl});
}

// 模块里的一个名字（声明或者 import 绑的）
void Checker::probe_symbol(StringRef name, Symbol &s) {
    Symbol *t = s.kind == Symbol::Kind::alias ? lookup_symbol(name) : &s; // import .geo.{Vec2}：跟到真正的声明
    if (!t) return;
    switch (t->kind) {
    case Symbol::Kind::type: probe_add(name, t->type ? kind_of_type(t->type) : SymbolKind::type, t->type ? type_name(t->type) : "", t->span); break;
    case Symbol::Kind::ctor: probe_add(name, SymbolKind::type, (name + "(…)").str(), t->span); break;
    case Symbol::Kind::fn: probe_add(name, SymbolKind::function, t->fn && t->fn->type ? type_name(t->fn->type) : t->generic ? "generic" : "", t->span); break;
    case Symbol::Kind::global:
        probe_add(name, t->global && t->global->is_mut ? SymbolKind::variable : SymbolKind::constant, t->global ? type_name(t->global->type) : "", t->span);
        break;
    case Symbol::Kind::module: case Symbol::Kind::builtin_module: probe_add(name, SymbolKind::module, "module"); break;
    case Symbol::Kind::alias: break;
    }
}

// 单独的名字：作用域里的局部（里层的先）→ 泛型绑定 → 所在类型里的常量和类型别名 → 这个模块的声明和 import →
// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的（同 lookup_symbol 的先后）
void Checker::probe_names(bool types_only) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = true;
    p.types_only = types_only;
    for (size_t i = scopes_.size(); i-- > 0;)
        for (auto &kv : scopes_[i])
            if (!kv.second->hidden) probe_add(kv.getKey(), kv.second->is_param ? SymbolKind::param : SymbolKind::local, type_name(kv.second->type), kv.second->span);
    if (env_)
        for (auto &kv : *env_) probe_add(kv.getKey(), kv.second.value ? SymbolKind::constant : SymbolKind::type, kv.second.type ? type_name(kv.second.type) : "");
    for (NamedType *t = cur_struct_; t; t = outer_types_.lookup(t))
        if (auto it = W.members.find(t); it != W.members.end())
            for (auto &kv : it->second.syms) W.mods[it->second.unit == kNoUnit ? unit_ : it->second.unit]->probe_symbol(kv.getKey(), kv.second);
    for (auto &kv : syms_) probe_symbol(kv.getKey(), kv.second);
    for (unsigned s : W.units[unit_].siblings)
        for (auto &kv : W.mods[s]->syms_)
            if (kv.second.is_pub && !kv.second.is_import) W.mods[s]->probe_symbol(kv.getKey(), kv.second);
    for (auto &kv : auto_syms_) probe_symbol(kv.getKey(), kv.second);
    for (const Glob &g : globs_)
        for (auto &kv : W.mods[g.unit]->syms_)
            if (kv.second.is_pub) W.mods[g.unit]->probe_symbol(kv.getKey(), kv.second);
}

// 模块.探针：它 pub 的声明（pub import 转出的也在 syms_ 里）
void Checker::probe_module(const Symbol &m) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = p.member = true;
    if (m.unit == kNoUnit) return;
    Checker &mc = *W.mods[m.unit];
    for (auto &kv : mc.syms_)
        if (kv.second.is_pub) mc.probe_symbol(kv.getKey(), kv.second);
}

// x.探针（on_type 为假：值的字段、变体、方法）、T.探针 / .探针（on_type：枚举的成员、没有载荷的变体、类型里的常量、所有方法）
void Checker::probe_type(Type *t, bool on_type) {
    CompletionProbe &p = *W.opts.probe;
    p.hit = p.member = true;
    if (!t || t->kind == TK::error) return;
    if (auto *ptr = dyn_cast<PointerType>(t); ptr && !ptr->many && !on_type) t = ptr->elem; // 经指针取字段：自动解引用
    auto methods = [&](NamedType *nt) {
        for (auto &kv : nt->methods)
            if (on_type || has_self(kv.second)) probe_add(kv.getKey(), SymbolKind::method, kv.second->type ? type_name(kv.second->type) : "", kv.second->decl ? kv.second->decl->name_span : kv.second->span);
    };
    if (auto *et = dyn_cast<EnumType>(t)) {
        if (on_type || et->flags) // @flags 的值上一位是一个 bool 字段
            for (const EnumMember &m : et->members) probe_add(m.name, on_type ? SymbolKind::enum_member : SymbolKind::field, on_type ? et->display : "bool", m.span);
        methods(et);
    } else if (auto *ut = dyn_cast<UnionType>(t)) {
        for (const UnionVariant &v : ut->variants)
            if (!on_type || v.payload->kind == TK::void_) probe_add(v.name, on_type ? SymbolKind::enum_member : SymbolKind::field, v.payload->kind == TK::void_ ? "" : type_name(v.payload), v.span);
        methods(ut);
    } else if (auto *st = dyn_cast<StructType>(t)) {
        if (!on_type)
            for (const StructField &f : st->fields) probe_add(f.name, SymbolKind::field, type_name(f.type), f.span);
        methods(st);
    } else if (auto *it = dyn_cast<InterfaceType>(t)) {
        for (const InterfaceMethod &m : it->methods) probe_add(m.name, SymbolKind::method, "");
    } else if (auto *sl = dyn_cast<SliceType>(t); sl && !on_type) {
        probe_add("len", SymbolKind::field, "usize");
        probe_add("ptr", SymbolKind::field, type_name(T.pointer(sl->elem, sl->is_const, true, sl->zero_end)));
    } else if (isa<ArrayType>(t) && !on_type) {
        probe_add("len", SymbolKind::field, "usize");
    }
    if (auto *nt = dyn_cast<NamedType>(t); nt && on_type)
        if (auto it = W.members.find(nt); it != W.members.end())
            for (auto &kv : it->second.syms) W.mods[it->second.unit == kNoUnit ? unit_ : it->second.unit]->probe_symbol(kv.getKey(), kv.second);
}

} // namespace bs::sema
