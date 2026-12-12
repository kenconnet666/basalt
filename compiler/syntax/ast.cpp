// 语法树的通用遍历：一个节点的直接子节点（格式化给记号定角色、LSP 找光标处的节点和大纲都用它）；
// 转储（basalt dump ast、C 接口的 bs_parse；用 basalt 写的语法 selfhost/syntax/parser.bsl 拿它逐行对照）
#include "syntax/ast.h"

#include <cstdio>

namespace bs {

using llvm::cast;

namespace {

void attrs(llvm::ArrayRef<Attr> as, llvm::function_ref<void(const Node *)> f) {
    for (const Attr &a : as)
        for (const Node *x : a.args) f(x);
}

void params(llvm::ArrayRef<Param> ps, llvm::function_ref<void(const Node *)> f) {
    for (const Param &p : ps) {
        attrs(p.attrs, f);
        f(p.type);
        f(p.value);
    }
}

void fields(llvm::ArrayRef<FieldDecl> fs, llvm::function_ref<void(const Node *)> f) {
    for (const FieldDecl &d : fs) {
        attrs(d.attrs, f);
        f(d.type);
        f(d.value);
    }
}

} // namespace

void for_each_child(const Node *n, llvm::function_ref<void(const Node *)> visit) {
    if (!n) return;
    auto f = [&](const Node *c) {
        if (c) visit(c);
    };
    auto all = [&](llvm::ArrayRef<Node *> xs) {
        for (const Node *x : xs) f(x);
    };
    switch (n->kind) {
    case NK::ident: case NK::int_lit: case NK::float_lit: case NK::char_lit: case NK::string_lit: case NK::bool_lit: case NK::null_lit:
    case NK::undefined_lit: case NK::unreachable_lit: case NK::self_type: case NK::enum_lit: case NK::error_lit:
    case NK::infer_type: case NK::error_set_type: case NK::import_decl: case NK::unsupported: case NK::error_node:
        break;
    case NK::istring:
        for (const IStringPart &p : cast<IString>(n)->parts) f(p.expr);
        break;
    case NK::anon_init:
        for (const InitItem &i : cast<AnonInit>(n)->items) f(i.value);
        break;
    case NK::typed_init: {
        auto *t = cast<TypedInit>(n);
        f(t->type);
        for (const InitItem &i : t->items) f(i.value);
        break;
    }
    case NK::field: f(cast<Field>(n)->base); break;
    case NK::index: {
        auto *x = cast<Index>(n);
        f(x->base), f(x->index), all(x->more);
        break;
    }
    case NK::slice: {
        auto *s = cast<SliceExpr>(n);
        f(s->base), f(s->lo), f(s->hi);
        break;
    }
    case NK::deref: f(cast<Deref>(n)->base); break;
    case NK::unwrap: f(cast<Unwrap>(n)->base); break;
    case NK::unwrap_error: f(cast<UnwrapError>(n)->base); break;
    case NK::try_expr: f(cast<Try>(n)->value); break;
    case NK::catch_expr: f(cast<Catch>(n)->lhs), f(cast<Catch>(n)->rhs); break;
    case NK::call: {
        auto *c = cast<Call>(n);
        f(c->callee), all(c->args), f(c->trailing);
        break;
    }
    case NK::builtin_call: all(cast<BuiltinCall>(n)->args); break;
    case NK::binary: f(cast<Binary>(n)->lhs), f(cast<Binary>(n)->rhs); break;
    case NK::unary: f(cast<Unary>(n)->operand); break;
    case NK::as_expr: f(cast<AsExpr>(n)->value), f(cast<AsExpr>(n)->type); break;
    case NK::in_expr: f(cast<InExpr>(n)->value), f(cast<InExpr>(n)->set); break;
    case NK::distinct_type: f(cast<DistinctExpr>(n)->base); break;
    case NK::lambda: {
        auto *l = cast<Lambda>(n);
        for (const LambdaParam &p : l->params) f(p.type);
        f(l->body);
        break;
    }
    case NK::fn_type: all(cast<FnTypeExpr>(n)->params), f(cast<FnTypeExpr>(n)->ret); break;
    case NK::comptime_expr: f(cast<Comptime>(n)->value); break;
    case NK::query: {
        auto *q = cast<Query>(n);
        for (const QueryClause &c : q->clauses) {
            f(c.expr), f(c.key_l), f(c.key_r);
            for (const OrderKey &k : c.keys) f(k.expr);
        }
        f(q->select), f(q->group_key), f(q->alloc);
        break;
    }
    case NK::if_expr: {
        auto *i = cast<If>(n);
        f(i->cond), f(i->then), f(i->otherwise);
        break;
    }
    case NK::block: all(cast<Block>(n)->stmts); break;
    case NK::while_loop: {
        auto *w = cast<While>(n);
        attrs(w->attrs, f);
        f(w->cond), f(w->cont), f(w->body);
        break;
    }
    case NK::for_loop: {
        auto *l = cast<For>(n);
        attrs(l->attrs, f);
        all(l->operands), f(l->body);
        break;
    }
    case NK::range: f(cast<Range>(n)->lo), f(cast<Range>(n)->hi); break;
    case NK::switch_expr: {
        auto *s = cast<Switch>(n);
        f(s->operand);
        for (const Prong &p : s->prongs) all(p.items), f(p.guard), f(p.body);
        break;
    }
    case NK::switch_range: f(cast<SwitchRange>(n)->lo), f(cast<SwitchRange>(n)->hi); break;
    case NK::return_expr: f(cast<Return>(n)->value); break;
    case NK::yield_expr: f(cast<Yield>(n)->value); break;
    case NK::await_expr: f(cast<Await>(n)->value); break;
    case NK::break_expr: f(cast<Break>(n)->value); break;
    case NK::continue_expr: f(cast<Continue>(n)->value); break;
    case NK::ptr_type: f(cast<PtrTypeExpr>(n)->elem); break;
    case NK::slice_type: f(cast<SliceTypeExpr>(n)->elem); break;
    case NK::array_type: f(cast<ArrayTypeExpr>(n)->len), f(cast<ArrayTypeExpr>(n)->elem); break;
    case NK::optional_type: f(cast<OptionalTypeExpr>(n)->elem); break;
    case NK::container_type: {
        auto *c = cast<ContainerTypeExpr>(n);
        f(c->tag);
        fields(c->fields, f);
        all(c->decls);
        break;
    }
    case NK::interface_type: {
        auto *i = cast<InterfaceExpr>(n);
        for (const FnDecl *m : i->methods) f(m);
        all(i->uses);
        fields(i->assoc, f);
        break;
    }
    case NK::error_union_type: f(cast<ErrorUnionTypeExpr>(n)->set), f(cast<ErrorUnionTypeExpr>(n)->payload); break;
    case NK::var_decl: {
        auto *v = cast<VarDecl>(n);
        attrs(v->attrs, f);
        params(v->params, f);
        f(v->type), f(v->value);
        break;
    }
    case NK::fn_decl: {
        auto *d = cast<FnDecl>(n);
        attrs(d->attrs, f);
        params(d->params, f);
        for (const WhereItem &w : d->where) f(w.subject), f(w.iface);
        f(d->ret), f(d->body);
        break;
    }
    case NK::use_decl: f(cast<UseDecl>(n)->target); break;
    case NK::test_decl: {
        auto *t = cast<TestDecl>(n);
        if (t->table) f(t->table); // 表测试的体就是 table 的体
        else f(t->body);
        break;
    }
    case NK::defer_stmt: f(cast<Defer>(n)->body); break;
    case NK::assign: f(cast<Assign>(n)->lhs), f(cast<Assign>(n)->rhs); break;
    }
}

void walk(const Node *n, llvm::function_ref<void(const Node *)> visit) {
    if (!n) return;
    visit(n);
    for_each_child(n, [&](const Node *c) { walk(c, visit); });
}

// ---------------------------------------------------------------- 转储

namespace {

const char *nk_name(NK k) {
    static const char *const names[] = {
        "ident", "int_lit", "float_lit", "char_lit", "string_lit", "istring", "bool_lit", "null_lit", "undefined_lit", "unreachable_lit",
        "self_type", "enum_lit", "anon_init", "typed_init", "field", "index", "slice", "deref", "unwrap", "unwrap_error", "error_lit", "try_expr",
        "catch_expr", "call", "builtin_call", "binary", "unary", "as_expr", "in_expr", "distinct_type", "lambda", "fn_type",
        "comptime_expr", "query", "if_expr", "block", "while_loop", "for_loop", "range", "switch_expr", "switch_range", "return_expr",
        "break_expr", "continue_expr", "yield_expr", "await_expr", "ptr_type", "slice_type", "array_type", "optional_type",
        "container_type", "interface_type", "infer_type", "error_set_type", "error_union_type", "var_decl", "fn_decl", "use_decl",
        "test_decl", "import_decl", "defer_stmt", "assign", "unsupported", "error_node",
    };
    static_assert(sizeof(names) / sizeof(names[0]) == (size_t)NK::error_node + 1, "每个 NK 都要有名字");
    return names[(size_t)k];
}

} // namespace

// 带引号的字符串：" 和 \ 前面加 \，控制字符写成 \xNN，别的字节原样
std::string dump_quote(StringRef s) {
    std::string o = "\"";
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') {
            o += '\\';
            o += (char)c;
        } else if (c < 0x20 || c == 0x7f) {
            char b[8];
            snprintf(b, sizeof b, "\\x%02x", c);
            o += b;
        } else {
            o += (char)c;
        }
    }
    return o + "\"";
}

namespace {

std::string q(StringRef s) { return dump_quote(s); }

std::string sp(Span s) { return std::to_string(s.begin) + "-" + std::to_string(s.end); }

// 一行一个节点：缩进、角色、内容（“种类 起-止 字段……”）；子节点缩进两格。字段的先后、写法和 selfhost/syntax/parser.bsl 的 dump 一样
class Dumper {
public:
    std::string out;

    void line(int d, StringRef role, const std::string &text) {
        out.append((size_t)d * 2, ' ');
        out += role.str();
        if (!text.empty()) out += " " + text;
        out += '\n';
    }

    void attrs(int d, llvm::ArrayRef<Attr> as) {
        for (const Attr &a : as) {
            line(d, "attr", q(a.name) + " " + sp(a.span));
            for (const Node *x : a.args) node(d + 1, "arg", x);
        }
    }

    void capture(int d, StringRef role, const Capture *c) {
        if (!c) return;
        std::string t = q(c->name) + " " + sp(c->span);
        if (c->by_ref) t += " ref";
        if (c->destructure) t += " destructure";
        if (c->positional) t += " positional";
        line(d, role, t);
        for (const PatField &f : c->fields) {
            line(d + 1, "patfield", q(f.name) + " " + sp(f.span));
            capture(d + 2, "sub", f.sub);
        }
    }

    void params(int d, llvm::ArrayRef<Param> ps) {
        for (const Param &p : ps) {
            line(d, "param", q(p.name) + " " + sp(p.span) + (p.is_comptime ? " comptime" : "") + (p.is_noalias ? " noalias" : ""));
            attrs(d + 1, p.attrs);
            node(d + 1, "type", p.type);
            node(d + 1, "value", p.value);
        }
    }

    void fields(int d, StringRef role, llvm::ArrayRef<FieldDecl> fs) {
        for (const FieldDecl &f : fs) {
            line(d, role, q(f.name) + " " + sp(f.span));
            attrs(d + 1, f.attrs);
            node(d + 1, "type", f.type);
            node(d + 1, "value", f.value);
        }
    }

    void items(int d, llvm::ArrayRef<InitItem> is) {
        for (const InitItem &it : is) {
            line(d, "item", q(it.name) + " " + sp(it.name_span) + (it.spread ? " spread" : ""));
            node(d + 1, "value", it.value);
        }
    }

    void list(int d, StringRef role, llvm::ArrayRef<Node *> ns) {
        for (const Node *n : ns) node(d, role, n);
    }

    static std::string flags(std::initializer_list<std::pair<bool, const char *>> fs) {
        std::string t;
        for (auto &[on, name] : fs)
            if (on) t += std::string(" ") + name;
        return t;
    }

    void node(int d, StringRef role, const Node *n) {
        if (!n) return;
        std::string t = std::string(nk_name(n->kind)) + " " + sp(n->span);
        auto head = [&](const std::string &extra) { line(d, role, extra.empty() ? t : t + " " + extra); };
        const int c = d + 1;
        switch (n->kind) {
        case NK::ident: head(q(cast<Ident>(n)->name)); break;
        case NK::int_lit: head(cast<IntLit>(n)->text.str()); break;
        case NK::float_lit: head(cast<FloatLit>(n)->text.str()); break;
        case NK::char_lit: head(std::to_string(cast<CharLit>(n)->codepoint)); break;
        case NK::string_lit: head(q(cast<StringLit>(n)->value)); break;
        case NK::istring:
            head("");
            for (const IStringPart &p : cast<IString>(n)->parts) {
                if (p.expr) {
                    line(c, "hole", sp(p.span) + (p.spec.empty() ? "" : " " + q(p.spec)));
                    node(c + 1, "expr", p.expr);
                } else {
                    line(c, "text", q(p.text) + " " + sp(p.span));
                }
            }
            break;
        case NK::bool_lit: head(cast<BoolLit>(n)->value ? "true" : "false"); break;
        case NK::enum_lit: head(q(cast<EnumLit>(n)->name)); break;
        case NK::anon_init: head(""); items(c, cast<AnonInit>(n)->items); break;
        case NK::typed_init: {
            auto *x = cast<TypedInit>(n);
            head("");
            node(c, "type", x->type);
            items(c, x->items);
            break;
        }
        case NK::field: {
            auto *x = cast<Field>(n);
            head(q(x->name) + " " + sp(x->name_span) + (x->opt ? " opt" : ""));
            node(c, "base", x->base);
            break;
        }
        case NK::index: {
            auto *x = cast<Index>(n);
            head("");
            node(c, "base", x->base);
            node(c, "index", x->index);
            list(c, "more", x->more);
            break;
        }
        case NK::slice: {
            auto *x = cast<SliceExpr>(n);
            head("");
            node(c, "base", x->base);
            node(c, "lo", x->lo);
            node(c, "hi", x->hi);
            break;
        }
        case NK::deref: head(""); node(c, "base", cast<Deref>(n)->base); break;
        case NK::unwrap: head(""); node(c, "base", cast<Unwrap>(n)->base); break;
        case NK::unwrap_error: head(""); node(c, "base", cast<UnwrapError>(n)->base); break;
        case NK::error_lit: head(q(cast<ErrorLit>(n)->name)); break;
        case NK::try_expr: head(""); node(c, "value", cast<Try>(n)->value); break;
        case NK::catch_expr: {
            auto *x = cast<Catch>(n);
            head(sp(x->op_span));
            capture(c, "capture", x->capture);
            node(c, "lhs", x->lhs);
            node(c, "rhs", x->rhs);
            break;
        }
        case NK::call: {
            auto *x = cast<Call>(n);
            head("");
            node(c, "callee", x->callee);
            list(c, "arg", x->args);
            node(c, "trailing", x->trailing);
            break;
        }
        case NK::builtin_call: {
            auto *x = cast<BuiltinCall>(n);
            head(q(x->name) + (x->has_keep ? " keep" : ""));
            for (size_t i = 0; i < x->keep.size(); i++) line(c, "keep", q(x->keep[i]) + " " + sp(x->keep_spans[i]));
            list(c, "arg", x->args);
            break;
        }
        case NK::binary: {
            auto *x = cast<Binary>(n);
            head(std::string(tok_id(x->op)) + " " + sp(x->op_span));
            node(c, "lhs", x->lhs);
            node(c, "rhs", x->rhs);
            break;
        }
        case NK::unary: head(tok_id(cast<Unary>(n)->op)); node(c, "operand", cast<Unary>(n)->operand); break;
        case NK::as_expr: head(""); node(c, "value", cast<AsExpr>(n)->value); node(c, "type", cast<AsExpr>(n)->type); break;
        case NK::in_expr: {
            auto *x = cast<InExpr>(n);
            head(sp(x->op_span));
            node(c, "value", x->value);
            node(c, "set", x->set);
            break;
        }
        case NK::distinct_type: head(""); node(c, "base", cast<DistinctExpr>(n)->base); break;
        case NK::lambda: {
            auto *x = cast<Lambda>(n);
            head("");
            for (const LambdaParam &p : x->params) {
                line(c, "lparam", "");
                capture(c + 1, "pattern", p.pattern);
                node(c + 1, "type", p.type);
            }
            node(c, "body", x->body);
            break;
        }
        case NK::fn_type: {
            auto *x = cast<FnTypeExpr>(n);
            head(x->closure ? "closure" : "");
            list(c, "param", x->params);
            node(c, "ret", x->ret);
            break;
        }
        case NK::comptime_expr: head(""); node(c, "value", cast<Comptime>(n)->value); break;
        case NK::query: {
            auto *x = cast<Query>(n);
            static const char *const into_names[] = {"none", "list", "map", "set", "count", "sum", "min", "max", "first", "last", "any", "all", "avg"};
            static const char *const clause_names[] = {"from", "let", "where", "join", "orderby", "into"};
            head(std::string(into_names[(size_t)x->into]) + " " + sp(x->select_span) + " " + sp(x->into_span));
            for (const QueryClause &qc : x->clauses) {
                line(c, "clause", std::string(clause_names[(size_t)qc.kind]) + " " + q(qc.name) + " " + sp(qc.name_span) + " " + sp(qc.span));
                node(c + 1, "expr", qc.expr);
                node(c + 1, "key_l", qc.key_l);
                node(c + 1, "key_r", qc.key_r);
                for (const OrderKey &k : qc.keys) {
                    line(c + 1, "key", k.desc ? "desc" : "");
                    node(c + 2, "expr", k.expr);
                }
            }
            node(c, "select", x->select);
            node(c, "group_key", x->group_key);
            node(c, "alloc", x->alloc);
            break;
        }
        case NK::if_expr: {
            auto *x = cast<If>(n);
            head("");
            capture(c, "capture", x->capture);
            capture(c, "else_capture", x->else_capture);
            node(c, "cond", x->cond);
            node(c, "then", x->then);
            node(c, "else", x->otherwise);
            break;
        }
        case NK::block: head(q(cast<Block>(n)->label)); list(c, "stmt", cast<Block>(n)->stmts); break;
        case NK::while_loop: {
            auto *x = cast<While>(n);
            head(q(x->label));
            attrs(c, x->attrs);
            capture(c, "capture", x->capture);
            node(c, "cond", x->cond);
            node(c, "cont", x->cont);
            node(c, "body", x->body);
            break;
        }
        case NK::for_loop: {
            auto *x = cast<For>(n);
            head(q(x->label) + flags({{x->is_inline, "inline"}, {x->is_await, "await"}}));
            attrs(c, x->attrs);
            list(c, "operand", x->operands);
            for (const Capture &cp : x->captures) capture(c, "capture", &cp);
            node(c, "body", x->body);
            break;
        }
        case NK::range: {
            auto *x = cast<Range>(n);
            head(x->inclusive ? "inclusive" : "");
            node(c, "lo", x->lo);
            node(c, "hi", x->hi);
            break;
        }
        case NK::switch_expr: {
            auto *x = cast<Switch>(n);
            head(x->label.empty() ? "" : q(x->label));
            node(c, "operand", x->operand);
            for (const Prong &p : x->prongs) {
                line(c, "prong", sp(p.span) + (p.is_inline ? " inline" : "") + (p.is_else ? " else" : ""));
                list(c + 1, "item", p.items);
                for (const Capture &cp : p.captures) capture(c + 1, "capture", &cp);
                node(c + 1, "guard", p.guard);
                node(c + 1, "body", p.body);
            }
            break;
        }
        case NK::switch_range: head(""); node(c, "lo", cast<SwitchRange>(n)->lo); node(c, "hi", cast<SwitchRange>(n)->hi); break;
        case NK::return_expr: head(""); node(c, "value", cast<Return>(n)->value); break;
        case NK::yield_expr: head(""); node(c, "value", cast<Yield>(n)->value); break;
        case NK::await_expr: head(""); node(c, "value", cast<Await>(n)->value); break;
        case NK::break_expr: head(q(cast<Break>(n)->label)); node(c, "value", cast<Break>(n)->value); break;
        case NK::continue_expr: head(q(cast<Continue>(n)->label)); node(c, "value", cast<Continue>(n)->value); break;
        case NK::ptr_type: {
            auto *x = cast<PtrTypeExpr>(n);
            std::string f = flags({{x->is_const, "const"}, {x->many, "many"}, {x->zero_end, "zero_end"}});
            head(f.empty() ? "" : f.substr(1));
            node(c, "elem", x->elem);
            break;
        }
        case NK::slice_type: {
            auto *x = cast<SliceTypeExpr>(n);
            std::string f = flags({{x->is_const, "const"}, {x->zero_end, "zero_end"}});
            head(f.empty() ? "" : f.substr(1));
            node(c, "elem", x->elem);
            break;
        }
        case NK::array_type: head(""); node(c, "len", cast<ArrayTypeExpr>(n)->len); node(c, "elem", cast<ArrayTypeExpr>(n)->elem); break;
        case NK::optional_type: head(""); node(c, "elem", cast<OptionalTypeExpr>(n)->elem); break;
        case NK::container_type: {
            auto *x = cast<ContainerTypeExpr>(n);
            head(std::string(x->kind_name()) + flags({{x->tag_enum, "tag_enum"}, {x->packed, "packed"}}));
            node(c, "tag", x->tag);
            fields(c, "field", x->fields);
            list(c, "decl", x->decls);
            break;
        }
        case NK::interface_type: {
            auto *x = cast<InterfaceExpr>(n);
            head("");
            for (const FnDecl *m : x->methods) node(c, "method", m);
            list(c, "use", x->uses);
            fields(c, "assoc", x->assoc);
            break;
        }
        case NK::infer_type: head(q(cast<InferTypeExpr>(n)->name)); break;
        case NK::error_set_type: {
            auto *x = cast<ErrorSetExpr>(n);
            head("");
            for (size_t i = 0; i < x->names.size(); i++) line(c, "name", q(x->names[i]) + " " + sp(x->spans[i]));
            break;
        }
        case NK::error_union_type: head(""); node(c, "set", cast<ErrorUnionTypeExpr>(n)->set); node(c, "payload", cast<ErrorUnionTypeExpr>(n)->payload); break;
        case NK::var_decl: {
            auto *x = cast<VarDecl>(n);
            head(q(x->name) + " " + sp(x->name_span) +
                 flags({{x->is_const, "const"}, {x->is_pub, "pub"}, {x->is_threadlocal, "threadlocal"}, {x->is_extern, "extern"},
                        {x->is_ctor, "ctor"}, {x->is_test, "test"}, {x->is_comptime, "comptime"}}));
            attrs(c, x->attrs);
            params(c, x->params);
            capture(c, "pattern", x->pattern);
            node(c, "type", x->type);
            node(c, "value", x->value);
            break;
        }
        case NK::fn_decl: {
            auto *x = cast<FnDecl>(n);
            head(q(x->name) + " " + sp(x->name_span) +
                 flags({{x->is_pub, "pub"}, {x->is_export, "export"}, {x->is_extern, "extern"}, {x->is_inline, "inline"}, {x->is_arrow, "arrow"},
                        {x->is_async, "async"}, {x->is_test, "test"}, {x->is_variadic, "variadic"}}));
            attrs(c, x->attrs);
            params(c, x->params);
            node(c, "ret", x->ret);
            for (const WhereItem &w : x->where) {
                line(c, "where", sp(w.span));
                node(c + 1, "subject", w.subject);
                node(c + 1, "iface", w.iface);
            }
            node(c, "body", x->body);
            break;
        }
        case NK::use_decl: head(""); node(c, "target", cast<UseDecl>(n)->target); break;
        case NK::test_decl: {
            auto *x = cast<TestDecl>(n);
            head(q(x->name) + " " + sp(x->name_span) + (x->is_bench ? " bench" : ""));
            attrs(c, x->attrs);
            capture(c, "fuzz", x->fuzz);
            if (x->table) node(c, "table", x->table); // 表测试的体就是表的 for 的体
            else node(c, "body", x->body);
            break;
        }
        case NK::import_decl: {
            auto *x = cast<ImportDecl>(n);
            std::string path;
            for (StringRef seg : x->path) path += (path.empty() ? "" : ".") + seg.str();
            std::string t2 = std::to_string(x->dots) + " " + q(path) + " " + sp(x->path_span) +
                             flags({{x->is_pub, "pub"}, {x->is_auto, "auto"}, {x->glob, "glob"}});
            if (!x->alias.empty()) t2 += " as " + q(x->alias) + " " + sp(x->alias_span);
            head(t2);
            for (const ImportItem &it : x->items) line(c, "item", q(it.name) + " " + sp(it.span));
            attrs(c, x->attrs);
            break;
        }
        case NK::defer_stmt: {
            auto *x = cast<Defer>(n);
            head(x->on_error ? "errdefer" : "");
            capture(c, "capture", x->capture);
            node(c, "body", x->body);
            break;
        }
        case NK::assign: {
            auto *x = cast<Assign>(n);
            head(tok_id(x->op));
            node(c, "lhs", x->lhs);
            node(c, "rhs", x->rhs);
            break;
        }
        case NK::unsupported: head(q(cast<Unsupported>(n)->what)); break;
        default: head(""); break; // null_lit、undefined_lit、unreachable_lit、self_type、error_node：只有位置
        }
    }
};

} // namespace

std::string dump_ast(const Module &m) {
    Dumper d;
    for (const Node *n : m.decls) d.node(0, "decl", n);
    std::string kw = "keywords";
    for (Span s : m.keywords) kw += " " + sp(s);
    d.out += kw + "\n";
    return d.out;
}

std::string dump_diags(const Diags &diags) {
    std::string out;
    for (const Diag &dg : diags.all()) {
        out += "! " + dg.code + " " + std::to_string(dg.span.begin) + " " + std::to_string(dg.span.end) + " " + dg.message + "\n";
        for (const Fix &f : dg.fixes) {
            out += "  fix " + q(f.title);
            for (auto &[span, text] : f.edits) out += " " + sp(span) + " " + q(text);
            out += "\n";
        }
    }
    return out;
}

} // namespace bs
