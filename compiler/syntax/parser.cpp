// 语法：记号 → 语法树。递归下降，表达式按优先级爬升（优先级表同存档 basalt-c 的 parser.c）。
// 出错时报 P001、跳到这条语句 / 这个声明的结尾接着分析。别的语言里有、basalt 里没有的写法（while … else、opaque 类型……）
// 认出来、跳过它们的记号，出一个 Unsupported 节点，由语义层报 S005（说改成怎么写），语法测试不受影响。
#include "syntax/ast.h"

#include "test.h"

#include <llvm/ADT/SmallVector.h>
#include <llvm/Support/ConvertUTF.h>

namespace bs {

namespace {

// 字符串字面量、插值字符串的文字：解转义（词法已经查过转义是对的）；istring 时 {{ }} 变成一个
std::string unescape(StringRef raw, bool istring) {
    std::string out;
    out.reserve(raw.size());
    for (size_t i = 0; i < raw.size(); i++) {
        char c = raw[i];
        if (istring && (c == '{' || c == '}') && i + 1 < raw.size() && raw[i + 1] == c) {
            out += c;
            i++;
            continue;
        }
        if (c != '\\' || i + 1 >= raw.size()) {
            out += c;
            continue;
        }
        char e = raw[++i];
        switch (e) {
        case 'n': out += '\n'; break;
        case 'r': out += '\r'; break;
        case 't': out += '\t'; break;
        case '0': out += '\0'; break;
        case 'x': {
            unsigned v = 0;
            for (int k = 0; k < 2 && i + 1 < raw.size(); k++) {
                char d = raw[++i];
                v = v * 16 + (unsigned)(d <= '9' ? d - '0' : (d | 0x20) - 'a' + 10);
            }
            out += (char)v;
            break;
        }
        case 'u': {
            unsigned cp = 0;
            i++; // {
            while (i + 1 < raw.size() && raw[i + 1] != '}') {
                char d = raw[++i];
                cp = cp * 16 + (unsigned)(d <= '9' ? d - '0' : (d | 0x20) - 'a' + 10);
            }
            i++; // }
            char buf[4];
            char *p = buf;
            llvm::ConvertCodePointToUTF8(cp, p);
            out.append(buf, p);
            break;
        }
        default: out += e; break; // \\ \' \"
        }
    }
    return out;
}

u32 decode_char(StringRef raw) {
    std::string s = unescape(raw.drop_front().drop_back(), false);
    const llvm::UTF8 *p = (const llvm::UTF8 *)s.data();
    llvm::UTF32 cp = 0;
    llvm::UTF32 *out = &cp;
    llvm::ConvertUTF8toUTF32(&p, p + s.size(), &out, out + 1, llvm::lenientConversion);
    return cp;
}

enum : u32 {
    EXPR_NO_INIT = 1,     // 类型的位置：后面的 { 不是 T{ … } 的初始化（fn f() Vec2 { 的函数体）
    EXPR_NO_TRAILING = 2, // 后面的 { 不是尾随块
};

class Parser {
public:
    // 文档注释不进记号流：/// 记下它后面是哪个记号，声明、字段开头在那里就算挂上了（内容以后给 LSP 的悬停用）；
    // //! 只能在文件开头（P002）
    Parser(const SourceFile &src, const std::vector<Token> &tokens, AstArena &a, Diags &d) : src_(src), a_(a), d_(d) {
        for (const Token &t : tokens) {
            if (t.kind == Tok::doc_comment) docs_.push_back({t_.size(), t.begin, t.end});
            else if (t.kind == Tok::module_doc) {
                if (!t_.empty() || !docs_.empty())
                    d_.error("P002", {src_.id, t.begin, t.end}, "'//!' module doc comments must come first in the file");
            } else t_.push_back(t);
        }
    }

    Module run() {
        llvm::SmallVector<Node *, 32> decls;
        while (cur() != Tok::eof) {
            size_t before = pos_;
            if (Node *n = top_decl()) decls.push_back(n);
            if (pos_ == before) advance(); // 保底前进
        }
        for (const Doc &doc : docs_)
            if (!doc.used)
                d_.error("P003", {src_.id, doc.begin, doc.end},
                         "'///' doc comment must be followed by a declaration, field or variant (use '//' for a plain comment)");
        return {&src_, a_.copy(llvm::ArrayRef<Node *>(decls)), a_.copy(llvm::ArrayRef<Span>(keywords_))};
    }

private:
    llvm::SmallVector<Span, 16> keywords_; // 当关键字用了的上下文关键字

    // 上下文关键字（写法是名字，在这个位置上当关键字）：记下位置再跳过
    void keyword() {
        keywords_.push_back(cur_span());
        advance();
    }

    // ------------------------------------------------------------ 记号

    Tok cur() const { return t_[pos_].kind; }
    Tok peek(size_t n) const { return pos_ + n < t_.size() ? t_[pos_ + n].kind : Tok::eof; }
    const Token &tok() const { return t_[pos_]; }
    StringRef text(size_t i) const { return StringRef(src_.text).slice(t_[i].begin, t_[i].end); }
    StringRef cur_text() const { return text(pos_); }
    Span span_of(size_t i) const { return {src_.id, t_[i].begin, t_[i].end}; }
    Span cur_span() const { return span_of(pos_); }
    // 从记号 start 到刚吃掉的那个记号
    Span since(size_t start) const { return {src_.id, t_[start].begin, pos_ > start ? t_[pos_ - 1].end : t_[start].end}; }
    bool newline_before() const { return t_[pos_].newline_before; }
    bool is_ident(StringRef word) const { return cur() == Tok::identifier && cur_text() == word; }
    bool is_ident_at(size_t n, StringRef word) const { return peek(n) == Tok::identifier && text(pos_ + n) == word; }

    // 声明、字段从当前记号开始：紧挨在它前面的 /// 挂到它上
    void attach_docs() {
        auto it = std::lower_bound(docs_.begin(), docs_.end(), pos_, [](const Doc &d, size_t tok) { return d.tok < tok; });
        for (; it != docs_.end() && it->tok == pos_; ++it) it->used = true;
    }

    size_t advance() {
        size_t i = pos_;
        if (cur() != Tok::eof) pos_++;
        return i;
    }
    bool accept(Tok k) {
        if (cur() != k) return false;
        advance();
        return true;
    }
    // 吃掉一个 k；不是的话报 P001（一条语句只报第一次）
    bool expect(Tok k, const char *what = nullptr) {
        if (accept(k)) return true;
        error_expected(what ? what : (std::string("'") + tok_text(k) + "'").c_str());
        return false;
    }
    void error_expected(const char *what) {
        if (silenced_) return;
        std::string found = cur() == Tok::eof ? "end of file" : ("'" + cur_text().str() + "'");
        d_.error("P001", cur_span(), llvm::Twine("expected ") + what + ", found " + found);
        silenced_ = true;
    }
    void error_at(Span s, const llvm::Twine &msg) {
        if (silenced_) return;
        d_.error("P001", s, msg);
        silenced_ = true;
    }
    // [*:0] / [:0] 里的 :0（结束符只认 0：C 的字符串，自己定的）；没写是 false
    bool zero_terminator() {
        if (!accept(Tok::colon)) return false;
        if (cur() != Tok::int_lit || cur_text() != "0") {
            error_at(cur_span(), "only 0 can end a pointer or slice ('[*:0]T', '[:0]T')");
            return false;
        }
        advance();
        return true;
    }
    StringRef expect_ident(Span *span = nullptr) {
        if (cur() == Tok::identifier) {
            if (span) *span = cur_span();
            StringRef name = cur_text();
            advance();
            if (name.starts_with("`")) name = name.drop_front().drop_back(); // `error` 这种带反引号的名字
            return name;
        }
        error_expected("a name");
        return {};
    }

    static int bracket_delta(Tok k) {
        switch (k) {
        case Tok::l_paren: case Tok::l_bracket: case Tok::l_brace: case Tok::dot_brace: case Tok::hole_begin: return 1;
        case Tok::r_paren: case Tok::r_bracket: case Tok::r_brace: case Tok::hole_end: return -1;
        default: return 0;
        }
    }
    // 跳到这一层的 ; 之后（或者这一层的 } 之前）：语句出错以后接着分析下一条
    void recover_stmt() {
        int depth = 0;
        while (cur() != Tok::eof) {
            Tok k = cur();
            if (depth == 0 && k == Tok::semicolon) {
                advance();
                break;
            }
            if (depth == 0 && k == Tok::r_brace) break;
            depth += bracket_delta(k);
            if (depth < 0) {
                if (k == Tok::hole_end) break;
                depth = 0; // 多出来的 ) ]：跳过（停在它上面会让调用方原地打转）
            }
            advance();
            if (depth == 0 && k == Tok::r_brace) break; // 刚跳过一个块：块后面不要 ;
        }
        silenced_ = false;
    }
    // 顶层：跳到下一个声明的开头
    void recover_top() {
        int depth = 0;
        while (cur() != Tok::eof) {
            Tok k = cur();
            if (depth == 0 && (k == Tok::kw_const || k == Tok::kw_var || k == Tok::kw_fn || k == Tok::kw_pub || k == Tok::kw_import) &&
                newline_before())
                break;
            depth += bracket_delta(k);
            if (depth < 0) depth = 0;
            advance();
            if (depth == 0 && k == Tok::semicolon) break;
        }
        silenced_ = false;
    }
    // basalt 里没有的写法：跳过它的记号（到这一层的 ; , ) ] } 为止，不吃掉），出 Unsupported（what 是报错的整句话）
    Node *unsupported(size_t start, const char *what) {
        int depth = 0;
        while (cur() != Tok::eof) {
            Tok k = cur();
            if (depth == 0 && (k == Tok::semicolon || k == Tok::comma || k == Tok::r_paren || k == Tok::r_bracket || k == Tok::r_brace ||
                               k == Tok::hole_end))
                break;
            depth += bracket_delta(k);
            advance();
            // 块形式的写法（switch (x) { … }、enum { … }）：合上的 } 就是结尾
            if (depth == 0 && k == Tok::r_brace) break;
        }
        return a_.make<Unsupported>(since(start), what);
    }

    template <class T> llvm::ArrayRef<T> copy(llvm::SmallVectorImpl<T> &v) { return a_.copy(llvm::ArrayRef<T>(v)); }

    // ------------------------------------------------------------ 声明

    llvm::ArrayRef<Attr> attrs() {
        llvm::SmallVector<Attr, 2> out;
        while (cur() == Tok::annotation) {
            Attr at;
            at.span = cur_span();
            at.name = cur_text().drop_front();
            advance();
            if (cur() == Tok::l_paren && !newline_before()) at.args = args();
            out.push_back(at);
        }
        return copy(out);
    }

    // test const / test var / test fn：只在测试构建里有的声明（build.md 第 3 节）
    bool test_only_ahead() const {
        Tok k = peek(1);
        return is_ident("test") && (k == Tok::kw_const || k == Tok::kw_var || k == Tok::kw_fn || k == Tok::kw_pub);
    }

    Node *top_decl() {
        size_t start = pos_;
        attach_docs();
        llvm::ArrayRef<Attr> at = attrs();
        if (test_only_ahead()) {
            advance(); // test
            if (cur() == Tok::kw_pub) {
                error_at(cur_span(), "a 'test' declaration is only for the tests in this file: it can't be 'pub'");
                advance();
            }
            Node *d = cur() == Tok::kw_fn ? fn_decl(start, false, at) : var_decl(start, false, at, true);
            if (auto *v = llvm::dyn_cast_or_null<VarDecl>(d)) v->is_test = true;
            else if (auto *f = llvm::dyn_cast_or_null<FnDecl>(d)) f->is_test = true;
            if (silenced_) recover_top();
            return d;
        }
        bool is_pub = accept(Tok::kw_pub);
        Node *n = nullptr;
        switch (cur()) {
        case Tok::kw_import: n = import_decl(start, is_pub, false); break;
        case Tok::kw_const: case Tok::kw_var: case Tok::kw_threadlocal: n = var_decl(start, is_pub, at, true); break;
        case Tok::kw_extern:
            if (peek(1) == Tok::kw_var || peek(1) == Tok::kw_const || peek(1) == Tok::kw_threadlocal) { // extern var x: T;：C 里定义的全局变量
                advance();
                n = var_decl(start, is_pub, at, true);
                if (auto *v = llvm::dyn_cast_or_null<VarDecl>(n)) v->is_extern = true;
                break;
            }
            n = fn_decl(start, is_pub, at);
            break;
        case Tok::kw_fn: case Tok::kw_export: case Tok::kw_inline: case Tok::kw_async:
            n = fn_decl(start, is_pub, at);
            break;
        case Tok::kw_comptime: // comptime { … }：编译期跑一次的块（syntax.md 第 16 节）
            advance();
            if (cur() != Tok::l_brace) {
                error_expected("'{' after 'comptime' (a 'comptime { … }' block)");
                recover_top();
                return nullptr;
            }
            {
                Node *b = block({});
                n = a_.make<Comptime>(since(start), b);
            }
            break;
        case Tok::identifier:
            if ((is_ident("test") || is_ident("bench") || is_ident("fuzz")) && peek(1) == Tok::string_lit) {
                n = test_decl(start);
                break;
            }
            if (is_ident("auto") && peek(1) == Tok::kw_import) { // auto import …;：文件夹的自动导入（只在 index.bsl 里，检查时查）
                keyword();
                n = import_decl(start, is_pub, true);
                break;
            }
            [[fallthrough]];
        default:
            error_expected("a declaration (const, var, fn, import)");
            recover_top();
            return nullptr;
        }
        // 属性挂到声明上（var / fn 在各自的分析里挂过了）；comptime 块不收属性
        if (auto *imp = llvm::dyn_cast_or_null<ImportDecl>(n)) imp->attrs = at;
        else if (auto *t = llvm::dyn_cast_or_null<TestDecl>(n)) t->attrs = at;
        else if (llvm::isa_and_nonnull<Comptime>(n) && !at.empty()) error_at(at.front().span, "attributes go on declarations and loops, not on a 'comptime' block");
        if (silenced_) recover_top();
        return n;
    }

    Node *test_decl(size_t start) {
        bool is_bench = is_ident("bench"), is_fuzz = is_ident("fuzz");
        keyword(); // test / bench / fuzz
        size_t ns = pos_;
        advance();
        auto *t = a_.make<TestDecl>(Span{}, a_.copy(StringRef(unescape(text(ns).drop_front().drop_back(), false))), since(ns));
        t->is_bench = is_bench;
        if (is_fuzz) { // fuzz "名字" |data| { … }
            if (cur() != Tok::pipe) {
                error_expected("'|data|' after the fuzz block's name");
                recover_top();
                return nullptr;
            }
            t->fuzz = capture();
            if (cur() != Tok::l_brace) {
                error_expected("'{' after '|data|'");
                recover_top();
                return nullptr;
            }
            t->body = block({});
        } else if (cur() == Tok::kw_for && !is_bench) {
            Node *loop = for_loop(pos_, "");
            auto *f = llvm::dyn_cast<For>(loop);
            if (!f) return loop; // for … else 这类还不做的写法
            t->table = f;
            t->body = f->body;
        } else if (cur() == Tok::l_brace) {
            t->body = block({});
        } else {
            error_expected(is_bench ? "'{' after the bench's name" : "'{' or 'for' after the test's name");
            recover_top();
            return nullptr;
        }
        t->span = since(start);
        return t;
    }

    Node *import_decl(size_t start, bool is_pub, bool is_auto) {
        advance(); // import
        auto *d = a_.make<ImportDecl>(Span{});
        d->is_pub = is_pub;
        d->is_auto = is_auto;
        size_t path_start = pos_;
        llvm::SmallVector<StringRef, 4> path;
        if (accept(Tok::dot)) d->dots = 1;       // import .lexer;：这个文件所在的文件夹里的
        else if (accept(Tok::dot2)) d->dots = 2; // import ..util;：往上一层
        path.push_back(expect_ident());
        for (;;) {
            if (accept(Tok::dot_star)) { // import .geo.*;
                d->glob = true;
                break;
            }
            if (accept(Tok::dot_brace)) { // import .geo.{Vec2, dot};
                llvm::SmallVector<ImportItem, 4> items;
                while (cur() != Tok::r_brace && cur() != Tok::eof) {
                    ImportItem it;
                    it.name = expect_ident(&it.span);
                    items.push_back(it);
                    if (!accept(Tok::comma)) break;
                }
                expect(Tok::r_brace);
                d->items = copy(items);
                break;
            }
            if (!accept(Tok::dot)) break;
            path.push_back(expect_ident());
        }
        d->path = copy(path);
        d->path_span = since(path_start);
        if (accept(Tok::kw_as)) { // import std.fmt as f;
            d->alias = expect_ident(&d->alias_span);
            if (d->glob || !d->items.empty()) error_at(d->alias_span, "'as' renames one module or name; it doesn't go after '.*' or '.{ … }'");
        }
        expect(Tok::semicolon);
        d->span = since(start);
        return d;
    }

    // scope x … / scope(…) x : / = …（scope(1); 这样的是调叫 scope 的函数）
    bool scope_decl_ahead() const {
        size_t i = pos_ + 1;
        if (i < t_.size() && t_[i].kind == Tok::l_paren) {
            int depth = 0;
            for (; i < t_.size(); i++) {
                depth += bracket_delta(t_[i].kind);
                if (depth == 0) break;
            }
            i++;
        }
        return i + 1 < t_.size() && t_[i].kind == Tok::identifier && (t_[i + 1].kind == Tok::eq || t_[i + 1].kind == Tok::colon);
    }

    Node *scope_decl(size_t start) {
        keyword(); // scope
        llvm::ArrayRef<Node *> sargs = cur() == Tok::l_paren ? args() : llvm::ArrayRef<Node *>();
        Span name_span;
        StringRef name = expect_ident(&name_span);
        auto *d = a_.make<VarDecl>(Span{}, name, name_span);
        d->is_scope = true;
        d->scope_args = sargs;
        if (accept(Tok::colon)) d->type = type();
        if (accept(Tok::eq)) d->value = expr();
        expect(Tok::semicolon);
        d->span = since(start);
        return d;
    }

    Node *var_decl(size_t start, bool is_pub, llvm::ArrayRef<Attr> at, bool top) {
        bool is_threadlocal = accept(Tok::kw_threadlocal);
        bool is_const = cur() == Tok::kw_const;
        if (!accept(Tok::kw_const) && !expect(Tok::kw_var, "'const' or 'var'")) return nullptr;
        if (cur() == Tok::dot_brace) { // const .{ .x, .y } = p;：解构
            auto *pat = a_.make<Capture>();
            capture_item(*pat);
            auto *d = a_.make<VarDecl>(Span{}, StringRef(), pat->span);
            d->pattern = pat;
            d->is_const = is_const;
            d->is_pub = is_pub;
            d->attrs = at;
            if (accept(Tok::colon)) d->type = type(); // 检查报：类型从值来
            if (expect(Tok::eq)) d->value = expr();
            expect(Tok::semicolon);
            d->span = since(start);
            return d;
        }
        Span name_span;
        StringRef name = expect_ident(&name_span);
        auto *d = a_.make<VarDecl>(Span{}, name, name_span);
        if (top && cur() == Tok::l_paren) { // 类型构造器 const List(T: type) = struct { … }
            d->params = params();
            d->is_ctor = true;
        }
        d->is_const = is_const;
        d->is_pub = is_pub;
        d->is_threadlocal = is_threadlocal;
        d->attrs = at;
        if (accept(Tok::colon)) d->type = type();
        if (accept(Tok::eq)) d->value = expr();
        expect(Tok::semicolon);
        d->span = since(start);
        return d;
    }

    // (a: T, comptime n: usize, b: T = 1)：函数和类型构造器的参数
    llvm::ArrayRef<Param> params(bool *variadic = nullptr) {
        llvm::SmallVector<Param, 4> out;
        expect(Tok::l_paren);
        while (cur() != Tok::r_paren && cur() != Tok::eof) {
            Param p;
            if (accept(Tok::kw_comptime)) p.is_comptime = true;
            if (is_ident("noalias") && peek(1) == Tok::identifier) {
                keyword();
                p.is_noalias = true;
            }
            if (cur() == Tok::dot3) { // 变参：调用方报不支持
                while (cur() != Tok::r_paren && cur() != Tok::eof) advance();
                if (variadic) *variadic = true;
                break;
            }
            p.attrs = attrs();
            p.name = expect_ident(&p.span);
            expect(Tok::colon);
            p.type = type();
            if (accept(Tok::eq)) p.value = expr();
            out.push_back(p);
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_paren);
        return copy(out);
    }

    Node *fn_decl(size_t start, bool is_pub, llvm::ArrayRef<Attr> at) {
        bool is_export = false, is_extern = false, is_inline = false, is_async = false;
        for (;;) {
            if (accept(Tok::kw_export)) is_export = true;
            else if (accept(Tok::kw_extern)) {
                is_extern = true;
                accept(Tok::string_lit); // extern "user32"
            } else if (accept(Tok::kw_inline)) is_inline = true;
            else if (accept(Tok::kw_async)) is_async = true;
            else break;
        }
        if (!expect(Tok::kw_fn)) return nullptr;
        Span name_span = cur_span();
        StringRef name;
        if (is_ident("operator") && (peek(1) != Tok::l_paren || (peek(2) == Tok::r_paren && peek(3) == Tok::l_paren))) { // operator+、operator==、operator[]、operator+=（syntax.md 第 6 节）；operator() 认出来交给检查报
            size_t s = pos_;
            advance();
            std::string op = cur_text().str();
            advance();
            if (op == "[" && accept(Tok::r_bracket)) op = "[]";
            else if (op == "[" && accept(Tok::dot2) && expect(Tok::r_bracket)) op = "[..]";
            else if (op == "(" && accept(Tok::r_paren)) op = "()";
            name = a_.copy(StringRef("operator" + op));
            name_span = since(s);
        } else {
            name = expect_ident(&name_span);
        }
        auto *f = a_.make<FnDecl>(Span{}, name, name_span);
        f->is_pub = is_pub;
        f->is_export = is_export;
        f->is_extern = is_extern;
        f->is_inline = is_inline;
        f->is_async = is_async;
        f->attrs = at;
        bool variadic = false;
        f->params = params(&variadic);
        if (variadic && is_extern) f->is_variadic = true; // 变参只用来调 C（printf）
        else if (variadic) f->body = unsupported(start, "only an 'extern fn' (a C function) takes '...'; a basalt function takes a slice or a tuple");
        // 返回类型不能省（没有值写 void）：报一条，体照常解析（模糊测试找到过把体当成返回类型）
        if (cur() == Tok::l_brace || cur() == Tok::semicolon || cur() == Tok::fat_arrow) error_expected("the return type ('void' if it returns nothing)");
        else f->ret = type();
        if (is_ident("where")) { // where T: Shape, W: io.Writer
            keyword();
            llvm::SmallVector<WhereItem, 2> items;
            do {
                size_t s = pos_;
                WhereItem w;
                w.subject = postfix(primary(EXPR_NO_INIT), EXPR_NO_INIT);
                expect(Tok::colon);
                w.iface = type();
                w.span = since(s);
                items.push_back(w);
            } while (accept(Tok::comma));
            f->where = copy(items);
        }
        if (accept(Tok::fat_arrow)) {
            f->is_arrow = true;
            f->body = expr();
            expect(Tok::semicolon);
        } else if (cur() == Tok::l_brace) {
            f->body = block({});
        } else {
            expect(Tok::semicolon, "a function body or ';'");
        }
        f->span = since(start);
        return f;
    }

    // ------------------------------------------------------------ 语句

    Block *block(StringRef label) {
        size_t start = pos_;
        expect(Tok::l_brace);
        llvm::SmallVector<Node *, 16> stmts;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            size_t before = pos_;
            Node *s = stmt();
            if (s) stmts.push_back(s);
            if (silenced_) recover_stmt();
            if (pos_ == before) advance();
        }
        expect(Tok::r_brace);
        return a_.make<Block>(since(start), copy(stmts), label);
    }

    static bool is_assign_op(Tok k) {
        switch (k) {
        case Tok::eq: case Tok::plus_eq: case Tok::minus_eq: case Tok::star_eq: case Tok::slash_eq: case Tok::percent_eq:
        case Tok::plus_percent_eq: case Tok::minus_percent_eq: case Tok::star_percent_eq: case Tok::plus_pipe_eq: case Tok::minus_pipe_eq:
        case Tok::star_pipe_eq: case Tok::shl_eq: case Tok::shr_eq: case Tok::shl_pipe_eq: case Tok::amp_eq: case Tok::pipe_eq: case Tok::caret_eq:
            return true;
        default: return false;
        }
    }

    // 以块结尾的写法后面不要 ;
    static bool ends_with_block(const Node *n) {
        switch (n->kind) {
        case NK::block: case NK::while_loop: case NK::for_loop: case NK::switch_expr: return true;
        case NK::if_expr: {
            auto *i = llvm::cast<If>(n);
            return ends_with_block(i->otherwise ? i->otherwise : i->then);
        }
        case NK::unsupported: return true; // 跳过的写法自己处理过了结尾
        case NK::call: return llvm::cast<Call>(n)->trailing != nullptr; // window("t") { … }
        case NK::try_expr: return ends_with_block(llvm::cast<Try>(n)->value); // try transaction(c) |tx| { … }
        default: return false;
        }
    }

    Node *assign_expr() {
        size_t start = pos_;
        Node *lhs = expr();
        if (is_assign_op(cur())) {
            Tok op = cur();
            advance();
            Node *rhs = expr();
            return a_.make<Assign>(since(start), op, lhs, rhs);
        }
        return lhs;
    }

    // 语句的体（if / while / for 的分支、defer 的体）：块，或者一条赋值 / 表达式
    Node *branch() { return cur() == Tok::l_brace ? block({}) : assign_expr(); }

    Node *stmt() {
        size_t start = pos_;
        switch (cur()) {
        case Tok::kw_const: case Tok::kw_var: return var_decl(start, false, {}, false);
        case Tok::kw_defer: {
            advance();
            Node *body = branch();
            if (!ends_with_block(body)) expect(Tok::semicolon);
            return a_.make<Defer>(since(start), body);
        }
        case Tok::kw_errdefer: {
            advance();
            const Capture *cap = cur() == Tok::pipe ? capture() : nullptr;
            Node *body = branch();
            if (!ends_with_block(body)) expect(Tok::semicolon);
            auto *d = a_.make<Defer>(since(start), body);
            d->on_error = true;
            d->capture = cap;
            return d;
        }
        case Tok::semicolon: advance(); return nullptr;
        case Tok::kw_comptime:
            if (peek(1) == Tok::kw_var || peek(1) == Tok::kw_const) { // comptime var / comptime const
                advance();
                Node *d = var_decl(start, false, {}, false);
                if (auto *v = llvm::dyn_cast_or_null<VarDecl>(d)) v->is_comptime = true;
                return d;
            }
            if (peek(1) == Tok::l_brace) { // comptime { … }：块里的代码全在编译期跑
                advance();
                Node *b = block({});
                return a_.make<Comptime>(since(start), b);
            }
            break;
        case Tok::identifier:
            if (is_ident("scope") && scope_decl_ahead()) return scope_decl(start);
            break;
        case Tok::annotation: { // 局部变量、循环的属性：@align(64) var buf、@unroll(4) for (…)
            llvm::ArrayRef<Attr> at = attrs();
            if (cur() == Tok::kw_const || cur() == Tok::kw_var) return var_decl(start, false, at, false);
            Node *e = assign_expr();
            if (auto *w = llvm::dyn_cast_or_null<While>(e)) w->attrs = at;
            else if (auto *f = llvm::dyn_cast_or_null<For>(e)) f->attrs = at;
            else if (!at.empty()) error_at(at.front().span, "attributes go on declarations and loops");
            if (!ends_with_block(e)) expect(Tok::semicolon);
            return e;
        }
        default: break;
        }
        Node *e = assign_expr();
        if (!ends_with_block(e)) expect(Tok::semicolon);
        return e;
    }

    // ------------------------------------------------------------ 表达式

    static int binary_prec(Tok k) {
        switch (k) {
        case Tok::kw_or: return 1;
        case Tok::kw_and: return 2;
        case Tok::eq_eq: case Tok::bang_eq: case Tok::lt: case Tok::gt: case Tok::lt_eq: case Tok::gt_eq: return 3;
        case Tok::amp: case Tok::caret: case Tok::pipe: case Tok::kw_orelse: case Tok::kw_catch: return 4;
        case Tok::shl: case Tok::shr: case Tok::shl_pipe: return 5;
        case Tok::plus: case Tok::minus: case Tok::plus_percent: case Tok::minus_percent: case Tok::plus_pipe: case Tok::minus_pipe: return 6;
        case Tok::star: case Tok::slash: case Tok::percent: case Tok::star_percent: case Tok::star_pipe: return 7;
        default: return 0;
        }
    }

    Node *expr(u32 flags = 0) { return binary(1, flags); }

    Node *binary(int min_prec, u32 flags) {
        size_t start = pos_;
        Node *lhs = as_expr(flags);
        if (cur() == Tok::bang && !newline_before()) { // E!T 当值（类型实参 co.Task(E!T)、List(E!T)）：表达式里没有中缀的 !
            advance();
            Node *payload = type();
            lhs = a_.make<ErrorUnionTypeExpr>(since(start), lhs, payload);
        }
        for (;;) {
            Tok k = cur();
            if (k == Tok::identifier && cur_text() == "in" && min_prec <= 3) {
                // x in xs / x in lo..hi：和比较同一级（in 只在这里当关键字）
                Span op_span = cur_span();
                advance();
                size_t rs = pos_;
                Node *set = binary(4, flags);
                if (cur() == Tok::dot2 || cur() == Tok::dot2_eq) {
                    bool inclusive = cur() == Tok::dot2_eq;
                    advance();
                    Tok nk = cur();
                    bool open = nk == Tok::semicolon || nk == Tok::r_paren || nk == Tok::comma || nk == Tok::r_bracket || nk == Tok::r_brace;
                    Node *hi = open ? nullptr : binary(4, flags); // lo..：检查报要两头
                    set = a_.make<Range>(since(rs), set, hi, inclusive);
                }
                lhs = a_.make<InExpr>(since(start), lhs, set, op_span);
                if (binary_prec(cur()) == 3) error_at(cur_span(), "comparison operators cannot be chained; use 'and'");
                continue;
            }
            int prec = binary_prec(k);
            if (prec == 0 || prec < min_prec) return lhs;
            if (k == Tok::kw_catch) {
                // e catch b / e catch |err| b
                Span op_span = cur_span();
                advance();
                const Capture *cap = cur() == Tok::pipe ? capture() : nullptr;
                Node *rhs = binary(prec + 1, flags);
                auto *c = a_.make<Catch>(since(start), lhs, rhs);
                c->capture = cap;
                c->op_span = op_span;
                lhs = c;
                continue;
            }
            Span op_span = cur_span();
            advance();
            Node *rhs = binary(prec + 1, flags);
            lhs = a_.make<Binary>(since(start), k, op_span, lhs, rhs);
            if (prec == 3 && binary_prec(cur()) == 3) error_at(cur_span(), "comparison operators cannot be chained; use 'and'");
        }
    }

    Node *as_expr(u32 flags) {
        size_t start = pos_;
        Node *e = prefix(flags);
        while (cur() == Tok::kw_as) {
            advance();
            Node *t = type();
            e = a_.make<AsExpr>(since(start), e, t);
        }
        return e;
    }

    Node *prefix(u32 flags) {
        size_t start = pos_;
        switch (cur()) {
        case Tok::minus: case Tok::minus_percent: case Tok::bang: case Tok::tilde: case Tok::amp: {
            Tok op = cur();
            advance();
            Node *e = prefix(flags);
            return a_.make<Unary>(since(start), op, e);
        }
        case Tok::kw_try: {
            advance();
            Node *e = prefix(flags);
            return a_.make<Try>(since(start), e);
        }
        case Tok::kw_comptime: { // comptime f(…)：编译期算（syntax.md 第 16 节）
            advance();
            Node *e = prefix(flags);
            return a_.make<Comptime>(since(start), e);
        }
        case Tok::identifier:
            if (is_ident("take") && peek(1) == Tok::identifier) { // take x
                keyword();
                Span ns;
                StringRef name = expect_ident(&ns);
                return a_.make<Take>(since(start), name, ns);
            }
            return postfix(primary(flags), flags);
        case Tok::kw_yield: { // yield x（生成器给出一个值）
            advance();
            Node *v = expr(flags);
            return a_.make<Yield>(since(start), v);
        }
        case Tok::kw_await: { // await t（同 try 一样是前缀：try await f()、await t catch …）
            advance();
            Node *e = prefix(flags);
            return a_.make<Await>(since(start), e);
        }
        case Tok::star: case Tok::question: return type_prefix();
        case Tok::l_bracket: return postfix(type_prefix(), flags); // [3]u8{ … }
        default: return postfix(primary(flags), flags);
        }
    }

    // 类型：*T、[*]T、[]T、[N]T、?T、!T，或者名字 / 成员路径（std.mem.Allocator）
    Node *type() {
        if (is_ident("Fn") && peek(1) == Tok::l_paren) return fn_type(true); // Fn(A, B) R：函数 + 上下文
        switch (cur()) {
        case Tok::star: case Tok::l_bracket: case Tok::question: case Tok::bang: case Tok::kw_fn: return type_prefix();
        default: {
            size_t start = pos_;
            Node *t = postfix(primary(EXPR_NO_INIT), EXPR_NO_INIT);
            if (cur() == Tok::bang && !newline_before()) { // E!T
                advance();
                Node *payload = type();
                return a_.make<ErrorUnionTypeExpr>(since(start), t, payload);
            }
            return t;
        }
        }
    }

    // Fn(A, B) R / fn (A, B) R（syntax.md 第 13 节）
    Node *fn_type(bool closure) {
        size_t start = pos_;
        advance(); // Fn / fn
        auto *t = a_.make<FnTypeExpr>(Span{});
        t->closure = closure;
        llvm::SmallVector<Node *, 4> ps;
        expect(Tok::l_paren);
        while (cur() != Tok::r_paren && cur() != Tok::eof) {
            ps.push_back(type());
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_paren);
        t->params = copy(ps);
        t->ret = type();
        t->span = since(start);
        return t;
    }

    // |a, b: i32, .{ .x, .y }| 表达式 / |x| { 语句 } / || …（syntax.md 第 13.2 节）
    Node *lambda() {
        size_t start = pos_;
        auto *l = a_.make<Lambda>(Span{});
        llvm::SmallVector<LambdaParam, 4> ps;
        if (!accept(Tok::pipe2)) {
            expect(Tok::pipe);
            while (cur() != Tok::pipe && cur() != Tok::eof) {
                LambdaParam p;
                auto *c = a_.make<Capture>();
                capture_item(*c);
                p.pattern = c;
                if (accept(Tok::colon)) p.type = type();
                ps.push_back(p);
                if (!accept(Tok::comma)) break;
            }
            expect(Tok::pipe);
        }
        l->params = copy(ps);
        l->body = cur() == Tok::l_brace ? (Node *)block({}) : expr();
        l->span = since(start);
        return l;
    }

    Node *type_prefix() {
        size_t start = pos_;
        switch (cur()) {
        case Tok::star: {
            advance();
            bool is_const = accept(Tok::kw_const);
            Node *elem = type();
            return a_.make<PtrTypeExpr>(since(start), elem, is_const, false);
        }
        case Tok::question: {
            advance();
            Node *elem = type();
            return a_.make<OptionalTypeExpr>(since(start), elem);
        }
        case Tok::bang: { // !T：任何错误
            advance();
            Node *payload = type();
            return a_.make<ErrorUnionTypeExpr>(since(start), nullptr, payload);
        }
        case Tok::kw_fn: return fn_type(false); // fn (A) R：只在 *fn 里（检查报）
        case Tok::l_bracket: {
            advance();
            if (accept(Tok::star)) { // [*]T、[*:0]T
                bool zero_end = zero_terminator();
                expect(Tok::r_bracket);
                bool is_const = accept(Tok::kw_const);
                Node *elem = type();
                auto *p = a_.make<PtrTypeExpr>(since(start), elem, is_const, true);
                p->zero_end = zero_end;
                return p;
            }
            if (cur() == Tok::colon || cur() == Tok::r_bracket) { // []T、[:0]T
                bool zero_end = zero_terminator();
                expect(Tok::r_bracket);
                bool is_const = accept(Tok::kw_const);
                Node *elem = type();
                auto *s = a_.make<SliceTypeExpr>(since(start), elem, is_const);
                s->zero_end = zero_end;
                return s;
            }
            Node *len = expr();
            expect(Tok::r_bracket);
            Node *elem = type();
            return a_.make<ArrayTypeExpr>(since(start), len, elem);
        }
        default: return primary(EXPR_NO_INIT);
        }
    }

    // #fn_box(分配器, [x, y] |e| …)：第二个实参前面是捕获的列表（只写在 #fn_box 里，syntax.md 第 13.3 节）
    Node *fn_box_call(size_t start, StringRef name) {
        advance(); // (
        llvm::SmallVector<Node *, 2> a;
        llvm::SmallVector<StringRef, 4> keep;
        llvm::SmallVector<Span, 4> spans;
        bool has_keep = false;
        if (cur() != Tok::r_paren) a.push_back(expr());
        if (accept(Tok::comma)) {
            if (accept(Tok::l_bracket)) {
                has_keep = true;
                while (cur() != Tok::r_bracket && cur() != Tok::eof) {
                    Span sp;
                    keep.push_back(expect_ident(&sp));
                    spans.push_back(sp);
                    if (!accept(Tok::comma)) break;
                }
                expect(Tok::r_bracket);
            }
            a.push_back(expr());
        }
        expect(Tok::r_paren);
        auto *b = a_.make<BuiltinCall>(since(start), name, copy(a));
        b->keep = copy(keep);
        b->keep_spans = copy(spans);
        b->has_keep = has_keep;
        return b;
    }

    llvm::ArrayRef<Node *> args() {
        llvm::SmallVector<Node *, 4> out;
        expect(Tok::l_paren);
        while (cur() != Tok::r_paren && cur() != Tok::eof) {
            out.push_back(expr());
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_paren);
        return copy(out);
    }

    // { .a = 1, .b = 2 } 或者 { 1, 2, 3 }；{ 已经吃掉
    llvm::ArrayRef<InitItem> init_items() {
        llvm::SmallVector<InitItem, 8> out;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            InitItem it{};
            if (cur() == Tok::dot && peek(1) == Tok::identifier && peek(2) == Tok::eq) {
                advance();
                it.name = expect_ident(&it.name_span);
                advance(); // =
            } else if (cur() == Tok::dot2) { // ..x：没写的字段照 x 的
                it.name_span = cur_span();
                advance();
                it.spread = true;
                it.value = expr();
                out.push_back(it);
                if (!accept(Tok::comma)) break;
                continue;
            }
            it.value = expr();
            out.push_back(it);
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_brace);
        return copy(out);
    }

    bool init_brace_ahead() const {
        return cur() == Tok::l_brace && ((peek(1) == Tok::dot && peek(2) == Tok::identifier && peek(3) == Tok::eq) || peek(1) == Tok::r_brace);
    }

    // 调用后面的 |参数| { … } 是尾随块：配对的 | 后面紧跟着 {（|| { … } 是没参数的）；否则 | 是按位或（f() | flag）
    bool capture_block_ahead() const {
        if (cur() == Tok::pipe2) return peek(1) == Tok::l_brace;
        int depth = 0; // 参数里的类型、解构带括号：|x: Map(K, V)|、|.{ .a, .b }|
        for (size_t i = 1;; i++) {
            Tok k = peek(i);
            if (k == Tok::eof || k == Tok::semicolon) return false;
            if (k == Tok::l_paren || k == Tok::l_bracket || k == Tok::l_brace || k == Tok::dot_brace) depth++;
            else if (k == Tok::r_paren || k == Tok::r_bracket || k == Tok::r_brace) {
                if (--depth < 0) return false;
            } else if (k == Tok::pipe && depth == 0) return peek(i + 1) == Tok::l_brace;
        }
    }

    Node *postfix(Node *e, u32 flags) {
        for (;;) {
            size_t start = pos_;
            Span from = e->span;
            switch (cur()) {
            case Tok::dot: {
                advance();
                Span ns = cur_span();
                StringRef name;
                if (cur() == Tok::int_lit) {
                    name = cur_text();
                    advance();
                } else if (cur() == Tok::float_lit) { // t.0.1：词法把 0.1 认成了浮点数
                    error_at(cur_span(), "write '(t.0).1' for an element of an element");
                    advance();
                    continue;
                } else {
                    name = expect_ident(&ns);
                }
                e = a_.make<Field>(from.to(ns), e, name, ns);
                continue;
            }
            case Tok::dot_star: advance(); e = a_.make<Deref>(from.to(span_of(start)), e); continue;
            case Tok::dot_question: advance(); e = a_.make<Unwrap>(from.to(span_of(start)), e); continue;
            case Tok::question_dot: {
                advance();
                Span ns = cur_span();
                StringRef name = expect_ident(&ns);
                auto *f = a_.make<Field>(from.to(ns), e, name, ns);
                f->opt = true;
                e = f;
                continue;
            }
            case Tok::l_bracket: {
                if (newline_before()) return e; // 下一行开头的 [ 不是下标
                advance();
                Node *idx = expr();
                if (cur() == Tok::dot2 || cur() == Tok::dot2_eq) {
                    if (cur() == Tok::dot2_eq) error_at(cur_span(), "slices take lo..hi (hi excluded); '..=' is for loops");
                    advance();
                    Node *hi = cur() != Tok::r_bracket ? expr() : nullptr;
                    expect(Tok::r_bracket);
                    e = a_.make<SliceExpr>(from.to(span_of(pos_ - 1)), e, idx, hi);
                } else {
                    llvm::SmallVector<Node *, 2> more; // g[x, y]：多个下标（只给 operator[]）
                    while (accept(Tok::comma) && cur() != Tok::r_bracket) more.push_back(expr());
                    expect(Tok::r_bracket);
                    auto *ix = a_.make<Index>(from.to(span_of(pos_ - 1)), e, idx);
                    ix->more = copy(more);
                    e = ix;
                }
                continue;
            }
            case Tok::l_paren: {
                if (newline_before()) return e;
                llvm::ArrayRef<Node *> a = args();
                Node *trailing = nullptr;
                // 尾随块：调用的 ) 后面同一行的 { … } 或 |参数| { … }（syntax.md 第 13.1 节）：写法同 lambda，体一定是块
                // 空的 {} 当尾随块（T(…){} 的空字面量在检查时认：被调的是类型构造器）
                bool init = init_brace_ahead() && peek(1) != Tok::r_brace;
                if (!(flags & (EXPR_NO_TRAILING | EXPR_NO_INIT)) && !newline_before() && !init &&
                    (cur() == Tok::l_brace || ((cur() == Tok::pipe || cur() == Tok::pipe2) && capture_block_ahead()))) {
                    size_t s = pos_;
                    if (cur() == Tok::l_brace) {
                        auto *l = a_.make<Lambda>(Span{});
                        l->body = block({});
                        l->span = since(s);
                        trailing = l;
                    } else {
                        trailing = lambda();
                    }
                }
                e = a_.make<Call>(from.to(span_of(pos_ - 1)), e, a, trailing);
                continue;
            }
            case Tok::l_brace:
                // T{ … }：只接在名字、成员路径、数组类型（[3]u8{ … }）、#Vector / #Matrix 后面、同一行；调用后面只接 { .名字 = … }
                if ((flags & EXPR_NO_INIT) || newline_before()) return e;
                if (e->kind != NK::ident && e->kind != NK::field && e->kind != NK::array_type && !is_vector_type(e) && !(e->kind == NK::call && init_brace_ahead())) return e;
                if (e->kind != NK::call && !init_brace_ahead() && !(peek(1) != Tok::r_brace && looks_like_positional_init())) return e;
                advance();
                {
                    llvm::ArrayRef<InitItem> items = init_items();
                    e = a_.make<TypedInit>(from.to(span_of(pos_ - 1)), e, items);
                }
                continue;
            default: return e;
            }
        }
    }

    // T{ 1, 2 }：花括号里第一个东西后面跟着逗号或 }（按位置的初始化）。块 { f(); } 第一个后面是 ; 或者别的
    // #Vector(4, f32) / #Matrix(4, 4, f32)：编译器认的类型，后面能接 { 1, 2, 3, 4 }
    static bool is_vector_type(const Node *e) {
        auto *b = llvm::dyn_cast<BuiltinCall>(e);
        return b && (b->name == "Vector" || b->name == "Matrix");
    }

    bool looks_like_positional_init() const {
        int depth = 0;
        for (size_t i = pos_ + 1; i < t_.size(); i++) {
            Tok k = t_[i].kind;
            if (depth == 0 && (k == Tok::comma || k == Tok::r_brace)) return true;
            if (depth == 0 && (k == Tok::semicolon || is_assign_op(k))) return false;
            depth += bracket_delta(k);
            if (depth < 0) return false;
        }
        return false;
    }

    Node *if_expr() {
        size_t start = pos_;
        advance(); // if
        expect(Tok::l_paren);
        Node *cond = expr();
        expect(Tok::r_paren);
        const Capture *cap = cur() == Tok::pipe ? capture() : nullptr;
        Node *then = branch();
        Node *otherwise = nullptr;
        const Capture *else_cap = nullptr;
        if (accept(Tok::kw_else)) {
            if (cur() == Tok::pipe) else_cap = capture();
            otherwise = cur() == Tok::kw_if ? if_expr() : branch();
        }
        auto *i = a_.make<If>(since(start), cond, then, otherwise);
        i->capture = cap;
        i->else_capture = else_cap;
        return i;
    }

    Node *while_loop(size_t start, StringRef label) {
        advance(); // while
        expect(Tok::l_paren);
        Node *cond = expr();
        expect(Tok::r_paren);
        const Capture *cap = cur() == Tok::pipe ? capture() : nullptr;
        Node *cont = nullptr;
        if (accept(Tok::colon)) {
            expect(Tok::l_paren);
            cont = assign_expr();
            expect(Tok::r_paren);
        }
        Node *body = branch();
        if (cur() == Tok::kw_else)
        return unsupported(start, "'while … else' isn't part of basalt: break out of a labeled block with the value ('blk: { while (…) { … break :blk x; } break :blk y; }')");
        auto *w = a_.make<While>(since(start), cond, cont, body, label);
        w->capture = cap;
        return w;
    }

    // |x|（if、while、catch、errdefer 的捕获）
    const Capture *capture() {
        expect(Tok::pipe);
        auto *c = a_.make<Capture>();
        capture_item(*c);
        expect(Tok::pipe);
        return c;
    }

    // 一个捕获（不含两边的 |）：*x、x、_、.{ .a, .b = c, .d = .{ … } }（按字段）、.{ a, b }（按位置，元组）
    void capture_item(Capture &c) {
        if (accept(Tok::star)) c.by_ref = true;
        if (cur() != Tok::dot_brace) {
            c.name = expect_ident(&c.span);
            return;
        }
        size_t ds = pos_;
        advance(); // .{
        c.destructure = true;
        llvm::SmallVector<PatField, 4> fields;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            PatField f;
            if (accept(Tok::dot)) {
                f.name = expect_ident(&f.span);
                if (accept(Tok::eq)) {
                    auto *sub = a_.make<Capture>();
                    capture_item(*sub);
                    f.sub = sub;
                }
            } else {
                c.positional = true;
                auto *sub = a_.make<Capture>();
                capture_item(*sub);
                f.sub = sub;
                f.span = sub->span;
            }
            fields.push_back(f);
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_brace);
        c.fields = copy(fields);
        c.span = since(ds);
    }

    // 数据源：表达式或者 lo..hi / lo..=hi（同 for 的）
    Node *range_or_expr() {
        size_t s = pos_;
        Node *e = expr();
        if (cur() == Tok::dot2 || cur() == Tok::dot2_eq) {
            bool inclusive = cur() == Tok::dot2_eq;
            advance();
            Node *hi = expr();
            e = a_.make<Range>(since(s), e, hi, inclusive);
        }
        return e;
    }

    // from x in xs [from … | let v = e | where c | join y in ys on kx equals ky | orderby k [descending], … | select e into y]…
    //   (select e [into list(a)] | group e by k [into map(a)])；子句的词是上下文关键字（只在查询里认）
    // switch 的一个分支项：常量、.名字、区间 a...b，或者元组的模式 .{ p0, p1, … }（每个位置又是一个分支项，区间也行，syntax.md 第 7 节）
    Node *prong_item() {
        size_t is = pos_;
        if (cur() == Tok::dot_brace) {
            advance();
            llvm::SmallVector<InitItem, 4> elems;
            while (cur() != Tok::r_brace && cur() != Tok::eof) {
                InitItem it{};
                it.value = prong_item();
                elems.push_back(it);
                if (!accept(Tok::comma)) break;
            }
            expect(Tok::r_brace);
            return a_.make<AnonInit>(since(is), copy(elems));
        }
        Node *item = expr();
        if (accept(Tok::dot3)) item = a_.make<SwitchRange>(since(is), item, expr());
        return item;
    }

    Node *query(size_t start) {
        llvm::SmallVector<QueryClause, 4> clauses;
        Node *select = nullptr, *group_key = nullptr, *alloc = nullptr;
        Query::Into into = Query::Into::none;
        Span select_span{}, into_span{};
        // 下一个词是不是查询的子句（into 后面的名字后面跟着子句时是续接，不是聚合）
        auto clause_next = [&]() {
            for (const char *w : {"from", "let", "where", "join", "orderby", "select", "group"})
                if (is_ident_at(1, w)) return true;
            return false;
        };
        auto into_target = [&]() { // into list(a) / map(a) / set(a) / count / sum / …
            into_span = cur_span();
            StringRef what = cur_text();
            if ((what == "list" || what == "map" || what == "set") && peek(1) == Tok::l_paren) {
                into = what == "list" ? Query::Into::list : what == "map" ? Query::Into::map : Query::Into::set;
                advance();
                llvm::ArrayRef<Node *> a = args();
                alloc = a.empty() ? nullptr : a[0];
                if (a.size() != 1) error_at(into_span, "'into list(a)' / 'into map(a)' / 'into set(a)' takes the allocator");
                return true;
            }
            static const std::pair<const char *, Query::Into> aggs[] = {{"count", Query::Into::count}, {"sum", Query::Into::sum}, {"min", Query::Into::min},
                                                                        {"max", Query::Into::max},     {"first", Query::Into::first}, {"last", Query::Into::last},
                                                                        {"any", Query::Into::any},     {"all", Query::Into::all},     {"avg", Query::Into::avg}};
            if (cur() == Tok::identifier && !clause_next())
                for (auto &[w, k] : aggs)
                    if (what == w) {
                        into = k;
                        advance();
                        return true;
                    }
            return false;
        };
        for (;;) {
            size_t cs = pos_;
            QueryClause c{};
            if (is_ident("from") || is_ident("join")) {
                bool join = is_ident("join");
                keyword();
                c.kind = join ? QueryClause::Kind::join : QueryClause::Kind::from;
                c.name = expect_ident(&c.name_span);
                if (!is_ident("in")) error_expected("'in'");
                else keyword();
                c.expr = range_or_expr();
                if (join) {
                    if (!is_ident("on")) error_expected("'on'");
                    else keyword();
                    c.key_l = expr();
                    if (!is_ident("equals")) error_expected("'equals'");
                    else keyword();
                    c.key_r = expr();
                }
            } else if (is_ident("let")) {
                keyword();
                c.kind = QueryClause::Kind::let;
                c.name = expect_ident(&c.name_span);
                expect(Tok::eq);
                c.expr = expr();
            } else if (is_ident("where")) {
                keyword();
                c.kind = QueryClause::Kind::where;
                c.expr = expr();
            } else if (is_ident("orderby")) {
                keyword();
                c.kind = QueryClause::Kind::orderby;
                llvm::SmallVector<OrderKey, 2> keys;
                for (;;) {
                    OrderKey k{expr()};
                    if (is_ident("descending")) k.desc = true, keyword();
                    else if (is_ident("ascending")) keyword();
                    keys.push_back(k);
                    if (!accept(Tok::comma)) break;
                }
                c.keys = copy(keys);
            } else if (is_ident("select")) {
                select_span = cur_span();
                keyword();
                Node *e = expr();
                if (is_ident("into")) {
                    keyword();
                    if (into_target()) {
                        select = e;
                        break;
                    }
                    c.kind = QueryClause::Kind::into; // select e into y …：续接
                    c.expr = e;
                    c.name = expect_ident(&c.name_span);
                } else {
                    select = e;
                    break;
                }
            } else if (is_ident("group")) {
                select_span = cur_span();
                keyword();
                select = expr();
                if (!is_ident("by")) error_expected("'by'");
                else keyword();
                group_key = expr();
                if (is_ident("into")) {
                    keyword();
                    if (!into_target()) error_expected("'map(a)'");
                }
                break;
            } else {
                error_expected("a query clause (from, let, where, join, orderby, select, group)");
                break;
            }
            c.span = since(cs);
            clauses.push_back(c);
            if (pos_ == cs) break;
        }
        auto *q = a_.make<Query>(since(start), copy(clauses));
        q->select = select;
        q->group_key = group_key;
        q->into = into;
        q->alloc = alloc;
        q->select_span = select_span;
        q->into_span = into_span;
        return q;
    }

    Node *for_loop(size_t start, StringRef label) {
        advance(); // for
        bool is_await = accept(Tok::kw_await); // for await (s) |x|：异步序列（syntax.md 第 19.1 节）
        expect(Tok::l_paren);
        llvm::SmallVector<Node *, 2> operands;
        while (cur() != Tok::r_paren && cur() != Tok::eof) {
            size_t s = pos_;
            if (is_ident("from") && peek(1) == Tok::identifier && is_ident_at(2, "in")) {
                operands.push_back(query(s));
                break;
            }
            Node *e = expr();
            if (cur() == Tok::dot2 || cur() == Tok::dot2_eq) {
                bool inclusive = cur() == Tok::dot2_eq;
                advance();
                Node *hi = (cur() != Tok::r_paren && cur() != Tok::comma) ? expr() : nullptr;
                e = a_.make<Range>(since(s), e, hi, inclusive);
            }
            operands.push_back(e);
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_paren);
        llvm::SmallVector<Capture, 2> caps;
        if (accept(Tok::pipe)) {
            while (cur() != Tok::pipe && cur() != Tok::eof) {
                Capture c;
                capture_item(c);
                caps.push_back(c);
                if (!accept(Tok::comma)) break;
            }
            expect(Tok::pipe);
        }
        Node *body = branch();
        if (cur() == Tok::kw_else)
        return unsupported(start, "'for … else' isn't part of basalt: break out of a labeled block with the value ('blk: { for (…) |x| { … break :blk x; } break :blk y; }')");
        auto *f = a_.make<For>(since(start), copy(operands), copy(caps), body, label);
        f->is_await = is_await;
        return f;
    }

    Node *istring() {
        size_t start = pos_;
        advance(); // $"
        llvm::SmallVector<IStringPart, 8> parts;
        while (cur() != Tok::istring_end && cur() != Tok::eof) {
            if (cur() == Tok::istring_text) {
                IStringPart p;
                p.span = cur_span();
                p.text = a_.copy(StringRef(unescape(cur_text(), true)));
                parts.push_back(p);
                advance();
            } else if (accept(Tok::hole_begin)) {
                IStringPart p;
                size_t s = pos_;
                p.expr = expr();
                if (cur() == Tok::format_spec) {
                    p.spec = cur_text();
                    advance();
                }
                p.span = since(s);
                expect(Tok::hole_end);
                parts.push_back(p);
            } else {
                error_expected("text or '{' in the interpolated string");
                break;
            }
        }
        accept(Tok::istring_end);
        return a_.make<IString>(since(start), copy(parts));
    }

    Node *primary(u32 flags) {
        size_t start = pos_;
        Span s = cur_span();
        switch (cur()) {
        case Tok::identifier: {
            // 标签：名字: { … } / while / for
            if (peek(1) == Tok::colon && (peek(2) == Tok::l_brace || peek(2) == Tok::kw_while || peek(2) == Tok::kw_for)) {
                StringRef label = cur_text();
                advance();
                advance();
                if (cur() == Tok::kw_while) return while_loop(start, label);
                if (cur() == Tok::kw_for) return for_loop(start, label);
                return block(label);
            }
            if (is_ident("packed") && peek(1) == Tok::kw_struct) { // packed struct(u8) { … }：按位排
                keyword();
                return container_type(ContainerKind::struct_, true);
            }
            if (is_ident("from") && peek(1) == Tok::identifier && is_ident_at(2, "in")) return query(start);
            StringRef name = cur_text();
            advance();
            if (name.starts_with("`")) name = name.drop_front().drop_back();
            return a_.make<Ident>(s, name);
        }
        case Tok::int_lit: advance(); return a_.make<IntLit>(s, text(start));
        case Tok::float_lit: advance(); return a_.make<FloatLit>(s, text(start));
        case Tok::char_lit: advance(); return a_.make<CharLit>(s, decode_char(text(start)));
        case Tok::string_lit: advance(); return a_.make<StringLit>(s, a_.copy(StringRef(unescape(text(start).drop_front().drop_back(), false))));
        case Tok::ml_string_line: {
            std::string value;
            bool first = true;
            while (cur() == Tok::ml_string_line) {
                if (!first) value += '\n';
                value += cur_text().drop_front(2).str();
                first = false;
                advance();
            }
            return a_.make<StringLit>(since(start), a_.copy(StringRef(value)));
        }
        case Tok::istring_begin: return istring();
        case Tok::kw_true: case Tok::kw_false: advance(); return a_.make<BoolLit>(s, text(start) == "true");
        case Tok::kw_null: advance(); return a_.make<NullLit>(s);
        case Tok::kw_undefined: advance(); return a_.make<UndefinedLit>(s);
        case Tok::kw_unreachable: advance(); return a_.make<UnreachableLit>(s);
        case Tok::kw_self_type: advance(); return a_.make<SelfType>(s);
        case Tok::l_paren: {
            advance();
            Node *e = expr();
            expect(Tok::r_paren);
            return e;
        }
        case Tok::dot_brace: {
            advance();
            llvm::ArrayRef<InitItem> items = init_items();
            return a_.make<AnonInit>(since(start), items);
        }
        case Tok::dot: {
            advance();
            Span ns;
            StringRef name = expect_ident(&ns);
            return a_.make<EnumLit>(since(start), name);
        }
        case Tok::builtin: {
            StringRef name = cur_text().drop_front();
            advance();
            if (name == "fn_box" && cur() == Tok::l_paren) return fn_box_call(start, name);
            if (name == "tail" && cur() != Tok::l_paren) { // return #tail f(x);：后面是一个调用（不带括号）
                llvm::SmallVector<Node *, 1> one{postfix(primary(flags), flags)};
                return a_.make<BuiltinCall>(since(start), name, copy(one));
            }
            llvm::ArrayRef<Node *> a = cur() == Tok::l_paren ? args() : llvm::ArrayRef<Node *>();
            return a_.make<BuiltinCall>(since(start), name, a);
        }
        case Tok::kw_struct: return container_type(ContainerKind::struct_);
        case Tok::kw_enum: return container_type(ContainerKind::enum_);
        case Tok::kw_union: return container_type(ContainerKind::union_);
        case Tok::kw_interface: return interface_type();
        case Tok::kw_opaque:
            return unsupported(start, "'opaque' types aren't part of basalt: a C handle is '*anyopaque' (or the type C headers bring in); your own type is a struct");
        case Tok::kw_error: {
            advance();
            if (accept(Tok::dot)) { // error.name
                Span ns;
                StringRef name = expect_ident(&ns);
                return a_.make<ErrorLit>(since(start), name);
            }
            // error { a, b }
            expect(Tok::l_brace);
            llvm::SmallVector<StringRef, 8> names;
            llvm::SmallVector<Span, 8> spans;
            while (cur() != Tok::r_brace && cur() != Tok::eof) {
                attach_docs();
                Span ns;
                names.push_back(expect_ident(&ns));
                spans.push_back(ns);
                if (!accept(Tok::comma)) break;
            }
            expect(Tok::r_brace);
            return a_.make<ErrorSetExpr>(since(start), copy(names), copy(spans));
        }
        case Tok::kw_distinct: {
            advance();
            Node *base = type();
            return a_.make<DistinctExpr>(since(start), base);
        }
        case Tok::kw_switch: return switch_expr();
        case Tok::kw_inline:
            if (peek(1) == Tok::kw_for) { // inline for (序列) |x| 体
                advance();
                Node *f = for_loop(start, {});
                if (auto *fl = llvm::dyn_cast_or_null<For>(f)) fl->is_inline = true;
                return f;
            }
            return unsupported(start, "'inline while' isn't part of basalt: use 'inline for' over a range or a compile-time array");
        case Tok::kw_fn: return fn_type(false);
        case Tok::pipe: case Tok::pipe2: return lambda();
        case Tok::infer: { // $T
            StringRef name = cur_text().drop_front();
            advance();
            return a_.make<InferTypeExpr>(since(start), name);
        }
        case Tok::kw_if: return if_expr();
        case Tok::kw_while: return while_loop(start, {});
        case Tok::kw_for: return for_loop(start, {});
        case Tok::l_brace: return block({});
        case Tok::kw_return: {
            advance();
            Node *v = can_start_expr() ? expr(flags) : nullptr;
            return a_.make<Return>(since(start), v);
        }
        case Tok::kw_break: {
            advance();
            StringRef label;
            if (accept(Tok::colon)) label = expect_ident();
            Node *v = can_start_expr() ? expr(flags) : nullptr;
            return a_.make<Break>(since(start), label, v);
        }
        case Tok::kw_continue: {
            advance();
            StringRef label;
            if (accept(Tok::colon)) label = expect_ident();
            return a_.make<Continue>(since(start), label);
        }
        default: break;
        }
        error_expected("an expression");
        return a_.make<ErrorNode>(s);
    }

    bool can_start_expr() const {
        switch (cur()) {
        case Tok::semicolon: case Tok::r_paren: case Tok::r_brace: case Tok::r_bracket: case Tok::comma: case Tok::eof:
        case Tok::kw_else: case Tok::hole_end:
            return false;
        default: return true;
        }
    }

    // interface { 方法（带体的是默认实现）、use Other;、const Item: type; }
    Node *interface_type() {
        size_t start = pos_;
        advance(); // interface
        auto *t = a_.make<InterfaceExpr>(Span{});
        expect(Tok::l_brace);
        llvm::SmallVector<FnDecl *, 8> methods;
        llvm::SmallVector<Node *, 2> uses;
        llvm::SmallVector<FieldDecl, 2> assoc;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            size_t s = pos_;
            attach_docs();
            llvm::ArrayRef<Attr> at = attrs();
            bool is_pub = accept(Tok::kw_pub);
            if (cur() == Tok::kw_fn || cur() == Tok::kw_inline) { // inline 的默认实现：w.print($"…") 这种贴在调用处的
                if (auto *f = llvm::dyn_cast_or_null<FnDecl>(fn_decl(s, is_pub, at))) methods.push_back(f);
            } else if (is_ident("use")) {
                keyword();
                uses.push_back(type());
                expect(Tok::semicolon);
            } else if (accept(Tok::kw_const)) {
                FieldDecl f{};
                f.name = expect_ident(&f.span);
                expect(Tok::colon);
                f.type = type();
                expect(Tok::semicolon);
                assoc.push_back(f);
            } else {
                error_expected("a method, 'use' or 'const' in the interface");
            }
            if (silenced_) recover_stmt();
            if (pos_ == s) advance();
        }
        expect(Tok::r_brace);
        t->methods = copy(methods);
        t->uses = copy(uses);
        t->assoc = copy(assoc);
        t->span = since(start);
        return t;
    }

    // struct { 字段 } / enum(u8) { 成员 } / union(enum) { 变体 }；成员和方法、常量可以混着写
    Node *container_type(ContainerKind kind, bool packed = false) {
        size_t start = pos_;
        advance(); // struct / enum / union
        Node *tag = nullptr;
        bool tag_enum = false;
        if (packed && cur() != Tok::l_paren) error_at(cur_span(), "a packed struct names its backing integer: 'packed struct(u8)'");
        if (cur() == Tok::l_paren) {
            if (kind == ContainerKind::struct_ && !packed) error_at(cur_span(), "only a 'packed struct(u8)' takes a backing integer");
            advance();
            if (kind == ContainerKind::union_ && accept(Tok::kw_enum)) tag_enum = true;
            else tag = type();
            expect(Tok::r_paren);
        }
        expect(Tok::l_brace);
        llvm::SmallVector<FieldDecl, 8> fields;
        llvm::SmallVector<Node *, 8> decls;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            size_t s = pos_;
            attach_docs();
            llvm::ArrayRef<Attr> at = attrs();
            if (test_only_ahead()) { // 只在文件顶层：报了以后当普通的声明分析
                error_at(cur_span(), "'test' declarations go at the top level of a file");
                advance();
            }
            bool is_pub = accept(Tok::kw_pub);
            if (cur() == Tok::kw_fn || cur() == Tok::kw_inline || cur() == Tok::kw_export || cur() == Tok::kw_extern || cur() == Tok::kw_async) {
                if (Node *f = fn_decl(s, is_pub, at)) decls.push_back(f);
            } else if (cur() == Tok::kw_const || cur() == Tok::kw_var) {
                if (Node *d = var_decl(s, is_pub, at, true)) decls.push_back(d);
            } else if (is_ident("use") && peek(1) == Tok::identifier && peek(2) != Tok::colon) { // 只在接口里，检查报
                keyword();
                Node *target = type();
                expect(Tok::semicolon);
                decls.push_back(a_.make<UseDecl>(since(s), target));
            } else if (cur() == Tok::identifier && (peek(1) == Tok::colon || kind != ContainerKind::struct_)) {
                // 字段 / 变体：名字 [: 类型] [= 值]；结构体的字段一定有类型，枚举的成员没有
                FieldDecl f{};
                f.name = expect_ident(&f.span);
                if (accept(Tok::colon)) f.type = type();
                llvm::SmallVector<Attr, 2> fat(at.begin(), at.end());
                if (cur() == Tok::annotation) for (const Attr &x : attrs()) fat.push_back(x); // 字段的属性写在类型后面
                f.attrs = copy(fat);
                if (accept(Tok::eq)) f.value = expr();
                fields.push_back(f);
                if (!accept(Tok::comma) && cur() != Tok::r_brace) expect(Tok::comma);
            } else {
                error_expected(kind == ContainerKind::struct_ ? "a field, method or constant" : "a member, method or constant");
            }
            if (silenced_) recover_stmt();
            if (pos_ == s) advance(); // 一个记号都没吃：跳过它，免得原地打转
        }
        expect(Tok::r_brace);
        auto *c = a_.make<ContainerTypeExpr>(since(start), kind, copy(fields), copy(decls));
        c->tag = tag;
        c->tag_enum = tag_enum;
        c->packed = packed;
        return c;
    }

    // switch (x) { 值, a...b => |捕获| where (守卫) 体, else => 体 }
    Node *switch_expr() {
        size_t start = pos_;
        advance(); // switch
        expect(Tok::l_paren);
        Node *operand = expr();
        expect(Tok::r_paren);
        expect(Tok::l_brace);
        llvm::SmallVector<Prong, 8> prongs;
        while (cur() != Tok::r_brace && cur() != Tok::eof) {
            size_t ps = pos_;
            Prong pr;
            if (accept(Tok::kw_else)) {
                pr.is_else = true;
            } else {
                llvm::SmallVector<Node *, 4> items;
                for (;;) {
                    Node *item = prong_item();
                    items.push_back(item);
                    if (cur() != Tok::comma || peek(1) == Tok::fat_arrow) break;
                    advance();
                }
                pr.items = copy(items);
            }
            if (!expect(Tok::fat_arrow)) {
                recover_stmt();
                continue;
            }
            if (accept(Tok::pipe)) {
                llvm::SmallVector<Capture, 1> caps;
                while (cur() != Tok::pipe && cur() != Tok::eof) {
                    Capture c;
                    capture_item(c);
                    caps.push_back(c);
                    if (!accept(Tok::comma)) break;
                }
                expect(Tok::pipe);
                pr.captures = copy(caps);
            }
            if (is_ident("where") && peek(1) == Tok::l_paren) { // 守卫；体要调叫 where 的函数时套一层括号
                keyword();
                expect(Tok::l_paren);
                pr.guard = expr();
                expect(Tok::r_paren);
            }
            pr.body = assign_expr();
            pr.span = since(ps);
            prongs.push_back(pr);
            if (silenced_) recover_stmt();
            if (!accept(Tok::comma)) break;
        }
        expect(Tok::r_brace);
        return a_.make<Switch>(since(start), operand, copy(prongs));
    }

    const SourceFile &src_;
    std::vector<Token> t_;
    AstArena &a_;
    Diags &d_;
    size_t pos_ = 0;
    bool silenced_ = false; // 这条语句已经报过语法错，别再接着报
    struct Doc {
        size_t tok; // 后面那个记号在 t_ 里的下标
        u32 begin, end;
        bool used = false;
    };
    std::vector<Doc> docs_; // 按 tok 排好（记号流的顺序）
};

} // namespace

Module parse(const SourceFile &src, const std::vector<Token> &tokens, AstArena &arena, Diags &diags) {
    return Parser(src, tokens, arena, diags).run();
}

// ---------------------------------------------------------------- 测试

static unsigned parse_errors(StringRef text) {
    Sources s;
    const SourceFile &f = s.add("t.bsl", text.str());
    Diags d(s);
    AstArena a;
    parse(f, lex(f, d), a, d);
    return d.errors();
}

TEST("语法：第一批的写法都能分析") {
    CHECK(parse_errors("import std.io;\n"
                       "const Vec2 = struct { x: i32, y: i32 = 0, pub fn len2(self: Vec2) i32 => self.x * self.x + self.y * self.y; };\n"
                       "var counter: u32 = 0;\n"
                       "fn f(xs: []const i32, n: *u32) u64 {\n"
                       "    var total: u64 = 0;\n"
                       "    for (xs, 0..) |x, i| { total += x; }\n"
                       "    while (n.* < 10) : (n.* += 1) total +%= 1;\n"
                       "    if (total > 3) return total else total = 1;\n"
                       "    defer counter += 1;\n"
                       "    const v = Vec2{ .x = 1 };\n"
                       "    const a: [3]u8 = .{ 1, 2, 3 };\n"
                       "    io.println($\"{v.x} {a[0..2].len}\");\n"
                       "    outer: for (0..3) |k| { if (k == 1) continue :outer; }\n"
                       "    return total;\n"
                       "}\n") == 0);
}

TEST("语法：缺返回类型、比较连写报错，出错后接着分析") {
    CHECK(parse_errors("fn f() { }") == 1);
    CHECK(parse_errors("fn f() bool { return 1 < 2 < 3; }") == 1);
    CHECK(parse_errors("fn f() void { const = 1; }\nfn g() void { var = 2; }") == 2);
}

TEST("语法：这一批不做的写法不报语法错") {
    CHECK(parse_errors("fn f() !void { try g(); switch (x) { .a => 1, else => 2 } const y = x orelse 0; }") == 0);
}

TEST("语法：当关键字用的上下文关键字记下位置，同名的变量不算") {
    Sources s;
    const SourceFile &f = s.add("t.bsl", "fn f(xs: []const u32) void {\n"
                                         "    const select: u32 = 1;\n"
                                         "    _ = from x in xs where x > select select x * 2 into count;\n"
                                         "}\n"
                                         "test \"t\" {}\n");
    Diags d(s);
    AstArena a;
    Module m = parse(f, lex(f, d), a, d);
    CHECK_EQ(d.errors(), 0u);
    std::string words;
    for (Span k : m.keywords) words += (words.empty() ? "" : " ") + StringRef(f.text).slice(k.begin, k.end).str();
    CHECK_EQ(words, std::string("from in where select into test"));
}

} // namespace bs
