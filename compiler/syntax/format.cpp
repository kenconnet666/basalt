// 格式化（basalt fmt、LSP 的 textDocument/formatting）：只有一种格式（syntax.md 第 1 节），只动空白——
// 记号之间的空格按记号的种类和它在语法树里的角色定、缩进 4 个空格（按没关上的括号和续行算）、连续的空行并成一行、
// 去掉行尾空白、文件结尾一个换行、BOM 去掉、CRLF 换成 LF。
// 换行和注释照原样留（不按行宽重排，同 gofmt 的思路：怎么断行是写的人的事），所以行号不变、用例里按行写的期望不受影响；
// 行尾注释前的空格照原样（至少一个），对齐过的注释不被打乱。
// 怎么分前缀和二元运算符（-x / a - b、*T / a * b）、T{ 和块的 {、捕获的 |x| 看语法树；其余看前后的记号。
// 格式化完再切一遍词和原文比：记号、换行的位置、注释都得一样，不一样（格式化器的错）就不给结果，绝不改坏代码。
// 从存档 basalt-llvm 的 syntax/format.c 移植：新的语法树只记 span，记号按位置找。
#include "syntax/ast.h"
#include "test.h"

#include <llvm/ADT/StringExtras.h>

#include <algorithm>

namespace bs {

using llvm::cast;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa;

namespace {

enum Role : u8 {
    none,
    prefix,        // 前缀运算符：-x、&x、!x、*T、?T、!T（任何错误）
    tight,         // 两边不留空格的二元运算符：E!T
    init_brace,    // T{ … }、error{ … } 的 {：前面不留空格
    call_paren,    // 调用的 (：前面不留空格
    capture_open,  // |x| 的第一个 |
    capture_close, // |x| 的第二个 |
    type_close,    // []T、[N]T、[*]T 的 ]：后面紧贴元素类型
    index,         // 下标、切片的 [：前面不留空格
    cond_close,    // if / while / for / switch 条件的 )：后面是新的表达式（if (c) .red else -x）
    name_part,     // fn operator==( 里名字的一部分：紧贴前面
    spaced_range,  // 两边留空格的 ..：界是中缀表达式时（xs[at .. at + n]，同 zig fmt）
    import_group,  // import std.core.{ … } 的 .{：紧贴前面的路径
    import_rel,    // import .helper / ..x 的第一个点：前面空一格
};

struct Open { // 没关上的括号
    Tok kind;
    u32 indent;    // 它所在那一行的缩进
    u32 code_line; // 它所在的代码行（第几行代码，注释行不算）
};

struct Comment {
    StringRef text;
    u32 newlines; // 和前一个东西（记号或注释）之间的换行数
    u32 spaces;   // 同一行时前面的空格数
};

// 两个记号之间的空白和注释（注释不出记号）；after 是最后一个东西到下一个记号之间的换行数
std::vector<Comment> gap_scan(StringRef text, u32 from, u32 to, u32 &after) {
    std::vector<Comment> out;
    u32 newlines = 0, spaces = 0;
    for (u32 i = from; i < to;) {
        char ch = text[i];
        if (ch == '\n') {
            newlines++, spaces = 0, i++;
        } else if (ch == '/' && i + 1 < to && text[i + 1] == '/') {
            u32 bol = i;
            while (bol > 0 && text[bol - 1] != '\n') bol--;
            if (block_mark(text, bol) == BlockMark::open) { // //* … *// 的块（能嵌套）：整块是一个，里面的换行不算
                std::optional<u32> end = block_comment_end(text, bol);
                u32 e = end ? std::min(*end, to) : to;
                out.push_back({text.slice(i, e), newlines, spaces});
                newlines = 0, spaces = 0, i = e;
                continue;
            }
            u32 end = i;
            while (end < to && text[end] != '\n') end++;
            u32 trim = end;
            while (trim > i && (text[trim - 1] == ' ' || text[trim - 1] == '\r' || text[trim - 1] == '\t')) trim--;
            out.push_back({text.slice(i, trim), newlines, spaces});
            newlines = 0, spaces = 0, i = end;
        } else {
            if (ch == ' ') spaces++;
            i++;
        }
    }
    after = newlines;
    return out;
}

// 比较用的注释：各行去掉行尾空白，续行去掉缩进（多行的注释跟着代码重新缩进）
std::string comment_key(StringRef text) {
    std::string out;
    bool first = true;
    for (StringRef l : llvm::split(text, '\n')) {
        if (!first) out += '\n';
        out += (first ? l : l.ltrim(" ")).rtrim(" \t\r").str();
        first = false;
    }
    return out;
}

bool is_open(Tok k) { return k == Tok::l_paren || k == Tok::l_bracket || k == Tok::l_brace || k == Tok::dot_brace; }
bool is_close(Tok k) { return k == Tok::r_paren || k == Tok::r_bracket || k == Tok::r_brace; }
bool infix(const Node *n) { return n && (isa<Binary>(n) || isa<AsExpr>(n) || isa<Catch>(n) || isa<InExpr>(n)); }

constexpr size_t npos = ~size_t(0);

class Formatter {
public:
    Formatter(StringRef text, const std::vector<Token> &t) : text_(text), t_(t), role_(t.size() + 1, none), snug_(t.size() + 1, 0) {}

    std::string run(const Module &m) {
        for (const Node *d : m.decls) walk(d, [&](const Node *n) { mark(n); });
        operator_names();
        u32 from = text_.starts_with("\xEF\xBB\xBF") ? 3 : 0; // BOM 不要
        for (size_t i = 0; i < t_.size(); i++) {
            bool fresh = emit_gap(from, i);
            if (kind(i) == Tok::eof) break;
            if (!fresh && last_ != npos) spaces(space_before(i));
            size_t j = kind(i) == Tok::istring_begin ? istring_end(i) : i;
            out_ += text_.slice(t_[i].begin, t_[j].end);
            Tok k = kind(i);
            if (is_open(k)) stack_.push_back({k, indent_, code_line_});
            else if (is_close(k) && !stack_.empty()) stack_.pop_back();
            after_open_ = is_open(k);
            last_ = j;
            from = t_[j].end;
            i = j;
        }
        out_ += "\n";
        if (out_ == "\n") out_.clear(); // 空文件还是空的
        return std::move(out_);
    }

private:
    Tok kind(size_t i) const { return t_[i].kind; }

    // 位置正好是记号开头的那个记号；不是的话 npos
    size_t at(u32 offset) const {
        auto it = std::lower_bound(t_.begin(), t_.end(), offset, [](const Token &t, u32 o) { return t.begin < o; });
        return it != t_.end() && it->begin == offset ? size_t(it - t_.begin()) : npos;
    }
    // offset 以后的第一个记号是 k 时返回它（节点后面紧跟着的括号、运算符），不然 npos
    size_t next_is(u32 offset, Tok k) const {
        auto it = std::lower_bound(t_.begin(), t_.end(), offset, [](const Token &t, u32 o) { return t.begin < o; });
        return it != t_.end() && it->kind == k ? size_t(it - t_.begin()) : npos;
    }
    // 同上，先跳过闭合的 )：加了括号的基址（(p as [*]T)[0..n]、(f)(x)）的 span 不含括号
    size_t after_parens(u32 offset, Tok k) const {
        auto it = std::lower_bound(t_.begin(), t_.end(), offset, [](const Token &t, u32 o) { return t.begin < o; });
        while (it != t_.end() && it->kind == Tok::r_paren) ++it;
        return it != t_.end() && it->kind == k ? size_t(it - t_.begin()) : npos;
    }
    // offset 起第一个 k（关键字前面可能有标签、属性）
    size_t first_from(u32 offset, Tok k) const {
        auto it = std::lower_bound(t_.begin(), t_.end(), offset, [](const Token &t, u32 o) { return t.begin < o; });
        for (; it != t_.end() && it->kind != Tok::eof; ++it)
            if (it->kind == k) return size_t(it - t_.begin());
        return npos;
    }
    // 配对的闭括号
    size_t matching(size_t i) const {
        u32 depth = 0;
        for (size_t k = i; k < t_.size(); k++) {
            if (is_open(kind(k))) depth++;
            else if (is_close(kind(k)) && --depth == 0) return k;
        }
        return t_.size() - 1;
    }
    void set(size_t i, Role r) {
        if (i != npos && i < t_.size()) role_[i] = r;
    }

    // 关键字后面的 ( … )：配对的 ) 不是操作数的结尾；返回它（没有是 npos）
    size_t mark_cond(size_t open) {
        if (open == npos || open >= t_.size() || kind(open) != Tok::l_paren) return npos;
        size_t close = matching(open);
        role_[close] = cond_close;
        return close;
    }
    // 列表只有一个按位置的元素：括号里不留空格（同 zig fmt；两个及以上的、.x = 的、同名字段的简写 .{ .x } 留）
    void mark_snug(size_t open, llvm::ArrayRef<InitItem> items) {
        if (open == npos || items.size() != 1 || !items[0].name.empty() || items[0].spread || llvm::isa_and_nonnull<EnumLit>(items[0].value)) return;
        snug_[open] = snug_[matching(open)] = 1;
    }
    // 捕获 |x|：open 是第一个 |，配对的 | 是这一层括号里的下一个
    void mark_capture_from(size_t open) {
        if (open == npos || kind(open) != Tok::pipe) return;
        role_[open] = capture_open;
        u32 depth = 0;
        for (size_t k = open + 1; k < t_.size(); k++) {
            Tok x = kind(k);
            if (is_open(x)) depth++;
            else if (is_close(x) && depth) depth--;
            else if (x == Tok::pipe && depth == 0) {
                role_[k] = capture_close;
                return;
            }
        }
    }
    // 捕获的 span 只是名字（或 .{ … }）：往前跳过 *，前面就是 |
    void mark_capture(const Capture *c) {
        if (!c) return;
        size_t i = at(c->span.begin);
        if (i == npos || i == 0) return;
        size_t o = i - 1;
        if (kind(o) == Tok::star && o > 0) o--;
        mark_capture_from(o);
    }

    // 按语法树给记号定角色
    void mark(const Node *n) {
        u32 b = n->span.begin;
        switch (n->kind) {
        case NK::if_expr: {
            auto *x = cast<If>(n);
            mark_cond(at(b) == npos ? npos : at(b) + 1);
            mark_capture(x->capture);
            mark_capture(x->else_capture);
            break;
        }
        case NK::while_loop: {
            auto *x = cast<While>(n);
            size_t k = first_from(b, Tok::kw_while);
            size_t close = k == npos ? npos : mark_cond(k + 1);
            if (close != npos && close + 2 < t_.size() && kind(close + 1) == Tok::colon) mark_cond(close + 2);
            mark_capture(x->capture);
            break;
        }
        case NK::for_loop: {
            auto *x = cast<For>(n);
            size_t k = first_from(b, Tok::kw_for);
            if (k != npos && k + 1 < t_.size() && kind(k + 1) == Tok::kw_await) k++;
            if (k != npos) mark_cond(k + 1);
            if (!x->captures.empty()) mark_capture(&x->captures[0]);
            break;
        }
        case NK::switch_expr: {
            size_t k = first_from(b, Tok::kw_switch);
            if (k != npos) mark_cond(k + 1);
            for (const Prong &p : cast<Switch>(n)->prongs)
                if (!p.captures.empty()) mark_capture(&p.captures[0]);
            break;
        }
        case NK::catch_expr: mark_capture(cast<Catch>(n)->capture); break;
        case NK::defer_stmt: mark_capture(cast<Defer>(n)->capture); break;
        case NK::test_decl: mark_capture(cast<TestDecl>(n)->fuzz); break;
        case NK::lambda: mark_capture_from(at(b)); break;
        case NK::index: set(after_parens(cast<Index>(n)->base->span.end, Tok::l_bracket), index); break;
        case NK::slice: {
            auto *s = cast<SliceExpr>(n);
            size_t open = after_parens(s->base->span.end, Tok::l_bracket);
            set(open, index);
            if (open == npos || !(infix(s->lo) || infix(s->hi))) break;
            size_t close = matching(open);
            u32 depth = 0;
            for (size_t k = open + 1; k < close; k++) { // 这一层的 ..
                Tok x = kind(k);
                if (is_open(x)) depth++;
                else if (is_close(x)) depth--;
                else if ((x == Tok::dot2 || x == Tok::dot2_eq) && depth == 0) role_[k] = spaced_range;
            }
            break;
        }
        case NK::range: {
            auto *r = cast<Range>(n);
            if (!infix(r->lo) && !infix(r->hi)) break;
            size_t dots = r->lo ? next_is(r->lo->span.end, r->inclusive ? Tok::dot2_eq : Tok::dot2) : at(b);
            set(dots, spaced_range);
            break;
        }
        case NK::anon_init: mark_snug(at(b), cast<AnonInit>(n)->items); break;
        case NK::typed_init: {
            auto *x = cast<TypedInit>(n);
            size_t brace = next_is(x->type->span.end, Tok::l_brace);
            set(brace, init_brace);
            mark_snug(brace, x->items);
            break;
        }
        case NK::import_decl: {
            size_t k = first_from(b, Tok::kw_import);
            if (k == npos) break;
            if (cast<ImportDecl>(n)->dots && k + 1 < t_.size()) role_[k + 1] = import_rel;
            for (size_t j = k + 1; j < t_.size() && kind(j) != Tok::semicolon && kind(j) != Tok::eof; j++) {
                if (kind(j) != Tok::dot_brace) continue;
                if (j != k + 1) role_[j] = import_group; // import .{a, b} 的 .{ 是相对路径的头，前面空一格
                snug_[j] = snug_[matching(j)] = 1;      // 自己定的：导入的一组括号里不留空格（std.core.{List, mem.Allocator}，同 Rust）
                break;
            }
            break;
        }
        case NK::unary: set(at(b), prefix); break;
        case NK::ptr_type: {
            size_t i = at(b);
            if (i == npos) break;
            if (kind(i) == Tok::star) role_[i] = prefix;
            else if (kind(i) == Tok::l_bracket) role_[matching(i)] = type_close; // [*]T
            break;
        }
        case NK::optional_type: set(at(b), prefix); break;
        case NK::error_union_type: {
            auto *e = cast<ErrorUnionTypeExpr>(n);
            if (e->set) set(next_is(e->set->span.end, Tok::bang), tight);
            else set(at(b), prefix);
            break;
        }
        case NK::call: {
            auto *c = cast<Call>(n);
            set(after_parens(c->callee->span.end, Tok::l_paren), call_paren);
            // 空的 {} 尾随块紧贴着 ) 写的是 T(…){} 的空字面量（检查时才认）：照原样不加空格
            if (auto *l = dyn_cast_or_null<Lambda>(c->trailing); l && l->params.empty()) {
                size_t brace = at(l->span.begin);
                if (brace != npos && brace > 0 && brace + 1 < t_.size() && kind(brace) == Tok::l_brace && kind(brace + 1) == Tok::r_brace &&
                    t_[brace].begin == t_[brace - 1].end)
                    role_[brace] = init_brace;
            }
            break;
        }
        case NK::slice_type: case NK::array_type: {
            size_t i = at(b);
            if (i != npos && kind(i) == Tok::l_bracket) role_[matching(i)] = type_close;
            break;
        }
        case NK::error_set_type: {
            size_t i = at(b);
            if (i == npos || i + 1 >= t_.size() || kind(i + 1) != Tok::l_brace) break;
            role_[i + 1] = init_brace;
            if (cast<ErrorSetExpr>(n)->names.size() == 1) snug_[i + 1] = snug_[matching(i + 1)] = 1;
            break;
        }
        default: break;
        }
    }

    // fn operator==( / operator[]( / operator[..]( / operator()( … 的名字紧贴着写
    void operator_names() {
        for (size_t k = 1; k + 2 < t_.size(); k++) {
            if (kind(k - 1) != Tok::kw_fn || kind(k) != Tok::identifier || text_.slice(t_[k].begin, t_[k].end) != "operator") continue;
            size_t last = k + 1; // 名字的最后一个记号
            if (kind(k + 1) == Tok::l_bracket) last = matching(k + 1);
            else if (kind(k + 1) == Tok::l_paren && kind(k + 2) == Tok::r_paren) last = k + 2;
            for (size_t j = k + 1; j <= last && j < t_.size(); j++) role_[j] = name_part;
            if (last + 1 < t_.size() && kind(last + 1) == Tok::l_paren) role_[last + 1] = call_paren;
        }
    }

    // 这个记号能结束一个操作数（后面的 - * & 是二元的、. 是成员、[ 是下标）
    bool operand_end(size_t i) const {
        switch (kind(i)) {
        case Tok::identifier: case Tok::builtin: case Tok::infer: case Tok::int_lit: case Tok::float_lit: case Tok::char_lit:
        case Tok::string_lit: case Tok::ml_string_line: case Tok::istring_end: case Tok::r_brace: case Tok::dot_star:
        case Tok::dot_question: case Tok::dot_bang: case Tok::kw_true: case Tok::kw_false: case Tok::kw_null: case Tok::kw_undefined:
        case Tok::kw_unreachable: case Tok::kw_self_type: case Tok::kw_error:
            return true;
        case Tok::r_bracket: return role_[i] != type_close;
        case Tok::r_paren: return role_[i] != cond_close;
        default: return false;
        }
    }

    bool is_prefix(size_t i) const {
        switch (kind(i)) {
        case Tok::minus: case Tok::minus_percent: case Tok::bang: case Tok::tilde: case Tok::amp: case Tok::star: case Tok::question: case Tok::caret:
            if (role_[i] == prefix) return true;
            if (role_[i] == tight) return false;
            return i == 0 || !operand_end(i - 1); // 语法树没标到的（模式里的 *x）：前面不是操作数就是前缀
        default: return false;
        }
    }

    bool innermost_is(Tok k) const { return !stack_.empty() && stack_.back().kind == k; }

    // 同一行上 i - 1 和 i 之间放几个空格
    u32 space_before(size_t i) const {
        Tok p = kind(i - 1), k = kind(i);
        Role pr = (Role)role_[i - 1], r = (Role)role_[i];
        if (is_prefix(i - 1) || pr == tight || r == tight || r == name_part || r == import_group) return 0;
        if (r == import_rel) return 1;
        if (k == Tok::comma || k == Tok::semicolon) return 0;
        // break :blk 值、continue :sw 值：标签后面空一格（标签不是操作数，.done 不接在它上面）；break :outer; 照旧不空
        if (i >= 3 && p == Tok::identifier && kind(i - 2) == Tok::colon && (kind(i - 3) == Tok::kw_break || kind(i - 3) == Tok::kw_continue)) return 1;
        if (p == Tok::comma || p == Tok::semicolon) // 多行的列表里对齐用的空格照原样（至少一个）
            return !stack_.empty() && stack_.back().code_line < code_line_ ? std::max(t_[i].begin - t_[i - 1].end, 1u) : 1;
        if (r == capture_close || pr == capture_open) return 0;
        if (p == Tok::l_paren || p == Tok::l_bracket) return 0;
        if (k == Tok::r_paren || k == Tok::r_bracket) return 0;
        if (k == Tok::r_brace) return p == Tok::l_brace || p == Tok::dot_brace || snug_[i] ? 0 : 1; // { … }，空的是 {}
        if (p == Tok::l_brace || p == Tok::dot_brace) return snug_[i - 1] ? 0 : 1;
        if (k == Tok::l_brace) return r == init_brace ? 0 : 1;
        if (pr == type_close) return 0; // []u8、[4]u32、[*]const T
        if (r == spaced_range || pr == spaced_range) return 1; // xs[at .. at + n]
        if (p == Tok::dot2 || p == Tok::dot2_eq || p == Tok::dot3 || k == Tok::dot2 || k == Tok::dot2_eq || k == Tok::dot3) return 0; // 0..n、1...5
        if (p == Tok::dot || p == Tok::question_dot) return 0;
        if (k == Tok::dot && p == Tok::annotation) return 0; // @orm.primary_key
        if (k == Tok::dot || k == Tok::dot_star || k == Tok::dot_question || k == Tok::dot_bang || k == Tok::question_dot) return operand_end(i - 1) ? 0 : 1; // a.b；= .red
        if (k == Tok::l_paren) {
            if (p == Tok::identifier && text_.slice(t_[i - 1].begin, t_[i - 1].end) == "where" && !(i >= 2 && t_[i - 2].kind == Tok::kw_fn))
                return 1; // switch 分支的守卫 where (…)；fn where(…) 是函数名
            if (r == call_paren || p == Tok::identifier || p == Tok::builtin || p == Tok::annotation || p == Tok::kw_union || p == Tok::kw_enum ||
                p == Tok::kw_struct || p == Tok::kw_pub)
                return 0; // f(、#embed_file(、@inline(、union(enum)、packed struct(u8)
            return 1;     // if (、fn (、) (
        }
        if (r == index) return 0; // 下标、切片
        if (k == Tok::colon) {
            if (innermost_is(Tok::l_bracket)) return 0; // [*:0]u8、[N:0]T
            // while (…) : (…)、while (it.next()) |x| : (…)、break :blk
            return p == Tok::r_paren || pr == capture_close || p == Tok::kw_break || p == Tok::kw_continue;
        }
        if (p == Tok::colon) {
            if (innermost_is(Tok::l_bracket)) return 0;
            if (i >= 2 && (kind(i - 2) == Tok::kw_break || kind(i - 2) == Tok::kw_continue)) return 0;
            return 1;
        }
        return 1;
    }

    // 记号 i 结束一行时，下一行不是续行（语句、成员、元素到头了，或者开了括号）
    bool ends_line(size_t i) const {
        Tok k = kind(i);
        return k == Tok::comma || k == Tok::semicolon || is_open(k) || k == Tok::r_brace;
    }

    // 原文里 offset 所在那一行的缩进
    u32 orig_indent_at(u32 offset) const {
        u32 b = offset;
        while (b > 0 && text_[b - 1] != '\n') b--;
        u32 n = 0;
        while (b + n < offset && text_[b + n] == ' ') n++;
        return n;
    }

    // 以记号 i 开头的代码行缩进多少；cont 是它算不算续行
    u32 line_indent(size_t i, bool &cont) const {
        cont = false;
        const Open *top = stack_.empty() ? nullptr : &stack_.back();
        if (is_close(kind(i))) return top ? top->indent : 0;
        u32 base = top ? top->indent + 4 : 0;
        // 续行：上一行没把语句写完、最里面的括号不是上一行开的，并且写的人把它缩进了（或者接着上一个续行）
        if (last_ != npos && !ends_line(last_) && !(top && top->code_line == code_line_)) {
            u32 orig = orig_indent_at(t_[i].begin);
            cont = orig > orig_indent_ || (cont_ && orig >= orig_indent_);
        }
        return base + (cont ? 4 : 0);
    }

    void spaces(u32 n) { out_.append(n, ' '); }

    // 一个注释（原文里的 [begin, end)）：//* … *// 的块，后面的行（正文和 *//）跟着 //* 那一行挪了多少列就挪多少
    //（只动开头的空格，写在最左边的正文不往左挪），各行去掉行尾空白
    void comment(u32 begin, u32 end) {
        StringRef text = text_.slice(begin, end);
        if (!text.contains('\n')) {
            out_ += text.rtrim(" \t\r");
            return;
        }
        u32 bol = begin;
        while (bol > 0 && text_[bol - 1] != '\n') bol--;
        size_t nl = out_.rfind('\n');
        int shift = (int)(out_.size() - (nl == std::string::npos ? 0 : nl + 1)) - (int)(begin - bol);
        bool first = true;
        for (StringRef l : llvm::split(text, '\n')) {
            l = l.rtrim(" \t\r");
            if (!first) {
                out_ += '\n';
                size_t lead = l.size() - l.ltrim(" ").size();
                if (!l.empty()) spaces((u32)std::max<int>(0, (int)lead + shift)), l = l.drop_front(lead);
            }
            out_ += l;
            first = false;
        }
    }

    // 另起一行（newlines 是原文里的换行数，多的并成一个空行）；next 是这一行之后（或这一行开头）的记号
    void new_line(u32 newlines, size_t next, bool comment_line) {
        if (!out_.empty()) { // 括号刚开的下一行、括号要关的上一行不留空行
            bool blank = newlines >= 2 && !after_open_ && (comment_line || !is_close(kind(next)));
            out_ += blank ? "\n\n" : "\n";
        }
        if (comment_line) after_open_ = false;
        bool cont;
        u32 indent = line_indent(next, cont);
        if (comment_line) {
            if (is_close(kind(next))) indent += 4; // 块里最后的注释跟着块里的缩进
        } else {
            code_line_++;
            indent_ = indent;
            cont_ = cont;
            orig_indent_ = orig_indent_at(t_[next].begin);
        }
        spaces(indent);
    }

    // 两个记号之间的注释和换行；返回下一个记号是不是另起一行
    bool emit_gap(u32 from, size_t next) {
        u32 after;
        std::vector<Comment> cs = gap_scan(text_, from, t_[next].begin, after);
        for (const Comment &c : cs) {
            if (c.newlines == 0 && !out_.empty()) spaces(std::max(c.spaces, 1u)); // 行尾注释：空格照原样（至少一个）
            else new_line(c.newlines, next, true);
            comment((u32)(c.text.data() - text_.data()), (u32)(c.text.data() - text_.data() + c.text.size()));
        }
        if ((after == 0 && !out_.empty()) || kind(next) == Tok::eof) return false; // 文件尾：最后只补一个换行
        new_line(after, next, false);
        return true;
    }

    // 一个插值字符串从开头到结尾的记号：里面（包括洞里的代码）照原样输出
    size_t istring_end(size_t i) const {
        u32 depth = 0;
        for (size_t k = i; k < t_.size(); k++) {
            if (kind(k) == Tok::istring_begin) depth++;
            else if (kind(k) == Tok::istring_end && --depth == 0) return k;
        }
        return t_.size() - 2;
    }

    StringRef text_;
    const std::vector<Token> &t_;
    std::vector<u8> role_;
    std::vector<u8> snug_;
    std::string out_;
    std::vector<Open> stack_;
    u32 code_line_ = 0;   // 已经开始的代码行数
    u32 indent_ = 0;      // 当前代码行的缩进
    u32 orig_indent_ = 0; // 当前代码行在原文里的缩进
    bool cont_ = false;   // 当前代码行是续行
    size_t last_ = npos;  // 最后输出的记号
    bool after_open_ = false;
};

// 两份文本只差在空白：记号（种类、文字、前面有没有换行）和普通注释都一样
bool same_code(const SourceFile &x, const std::vector<Token> &tx, StringRef y) {
    Sources s;
    const SourceFile &ys = s.add(x.path, y.str());
    Diags d(s);
    std::vector<Token> ty = lex(ys, d);
    if (d.errors() || tx.size() != ty.size()) return false;
    StringRef xt = x.text, yt = ys.text;
    for (size_t i = 0; i < tx.size(); i++) {
        if (tx[i].kind != ty[i].kind || tx[i].newline_before != ty[i].newline_before) return false;
        if (xt.slice(tx[i].begin, tx[i].end) != yt.slice(ty[i].begin, ty[i].end)) return false;
        u32 ax, ay;
        std::vector<Comment> cx = gap_scan(xt, i ? tx[i - 1].end : 0, tx[i].begin, ax);
        std::vector<Comment> cy = gap_scan(yt, i ? ty[i - 1].end : 0, ty[i].begin, ay);
        if (cx.size() != cy.size()) return false;
        for (size_t k = 0; k < cx.size(); k++) { // 行尾注释还在行尾、单独一行的还单独（文件开头的总是单独一行）
            bool x_trailing = cx[k].newlines == 0 && (i || k), y_trailing = cy[k].newlines == 0 && (i || k);
            if (comment_key(cx[k].text) != comment_key(cy[k].text) || x_trailing != y_trailing) return false;
        }
    }
    return true;
}

} // namespace

std::optional<std::string> format_source(const SourceFile &src) {
    Sources s;
    const SourceFile &f = s.add(src.path, src.text);
    Diags d(s);
    std::vector<Token> tokens = lex(f, d);
    AstArena arena;
    Module m = parse(f, tokens, arena, d);
    if (d.errors()) return std::nullopt; // 语法错的不格式化
    std::string out = Formatter(f.text, tokens).run(m);
    if (!same_code(f, tokens, out)) return std::nullopt;
    return out;
}

// ---------------------------------------------------------------- 测试

static std::string fmt_text(StringRef text) {
    Sources s;
    std::optional<std::string> r = format_source(s.add("t.bsl", text.str()));
    return r ? *r : "<format failed>";
}

TEST("格式化：记号之间的空格（运算符、前缀、类型、初始化、捕获、标签）") {
    CHECK_EQ(fmt_text("const   x=1+2*-3;"), std::string("const x = 1 + 2 * -3;\n"));
    CHECK_EQ(fmt_text("fn f( a:u32,b : []const u8 )!void{return;}"), std::string("fn f(a: u32, b: []const u8) !void { return; }\n"));
    CHECK_EQ(fmt_text("const p=Point{.x=1,.y=2};const q=.{1,2};const z=.{};const e=error{A,B};const o=.{x};"),
             std::string("const p = Point{ .x = 1, .y = 2 }; const q = .{ 1, 2 }; const z = .{}; const e = error{ A, B }; const o = .{x};\n"));
    CHECK_EQ(fmt_text("const T=struct{p:*const u8,q:?*T,r:[*:0]const u8,s:[4]u32,t:E!u32,u:[]*T};"),
             std::string("const T = struct { p: *const u8, q: ?*T, r: [*:0]const u8, s: [4]u32, t: E!u32, u: []*T };\n"));
    CHECK_EQ(fmt_text("fn g(xs:[]u32)void{var y=&xs[0];y.*=xs[1..2].len;for(0..3)|i|{_=i;}while(i<n):(i+=1){}}"),
             std::string("fn g(xs: []u32) void { var y = &xs[0]; y.* = xs[1..2].len; for (0..3) |i| { _ = i; } while (i < n) : (i += 1) {} }\n"));
    CHECK_EQ(fmt_text("fn h()u32{const v=blk:{break :blk 1;};return switch(c){.red=>v,else=>v-1};}"),
             std::string("fn h() u32 { const v = blk: { break :blk 1; }; return switch (c) { .red => v, else => v - 1 }; }\n"));
    // 加了括号的基址、捕获后面的 : (…)、守卫 where (…)、T(…){} 的空字面量
    CHECK_EQ(fmt_text("fn m()void{_=(p as [*]u8)[0..n];while(it.next())|x|:(i+=1){}var d=Deque(u32){};_=switch(s){.a=>|v|where(v>1) 1,else=>2};}"),
             std::string("fn m() void { _ = (p as [*]u8)[0..n]; while (it.next()) |x| : (i += 1) {} var d = Deque(u32){}; _ = switch (s) { .a => |v| where (v > 1) 1, else => 2 }; }\n"));
    CHECK_EQ(fmt_text("fn k()void{_=xs.map(|x|x+1);for(xs)|*x|x.*=0;print($\"a {x+1} b\");_=!ok and -%n==~m;const s=xs[i..i+n];}"),
             std::string("fn k() void { _ = xs.map(|x| x + 1); for (xs) |*x| x.* = 0; print($\"a {x+1} b\"); _ = !ok and -%n == ~m; const s = xs[i .. i + n]; }\n"));
    CHECK_EQ(fmt_text("const U=union(enum){a:u32};const L=std.List(u32);import std.core.{List,mem};import .x;import ..y.{z};pub import .geo.{a,b};"),
             std::string("const U = union(enum) { a: u32 }; const L = std.List(u32); import std.core.{List, mem}; import .x; import ..y.{z}; pub import .geo.{a, b};\n"));
}

TEST("格式化：缩进按括号和续行、空行并成一个、注释跟着走、幂等") {
    // 缩进乱的块、括号里的元素、续行（写的人缩进了的）
    std::string x = fmt_text("fn f() void {\n  if (a) {\n        call(\n   1,\n   2,\n );\n  }\n  const total = a +\n      b;\n  const r = xs\n   .filter(p)\n   .map(m);\n}\n");
    CHECK_EQ(x, std::string("fn f() void {\n    if (a) {\n        call(\n            1,\n            2,\n        );\n    }\n    const total = a +\n        b;\n    const r = xs\n        .filter(p)\n        .map(m);\n}\n"));
    CHECK_EQ(fmt_text(x), x);
    // 空行：连续的并成一个，块开头和结尾的去掉；注释：行尾的空格照原样，单独一行的跟着下一行缩进，块尾的跟着块里
    x = fmt_text("\n\n// 头\nconst a = 1;    // 行尾\n\n\n\nfn f() void {\n\n      // 说明\n  g();\n\n  // 最后\n\n}\n\n");
    CHECK_EQ(x, std::string("// 头\nconst a = 1;    // 行尾\n\nfn f() void {\n    // 说明\n    g();\n\n    // 最后\n}\n"));
    CHECK_EQ(fmt_text(x), x);
    // 多行字符串、CRLF 换成 LF、行尾空白去掉
    x = fmt_text("// 文档\r\nconst s =\r\n      \\\\一行\r\n      \\\\两行\r\n;   \r\n");
    CHECK_EQ(x, std::string("// 文档\nconst s =\n    \\\\一行\n    \\\\两行\n;\n"));
    CHECK_EQ(fmt_text(""), std::string(""));
    CHECK_EQ(fmt_text("const x = ;"), std::string("<format failed>")); // 语法错的不动
    // 块注释：//* 和 *// 跟着代码缩进，正文跟着一起挪（写在最左边的不往左挪）；块里长得像代码的不动
    x = fmt_text("fn f() void {\n      //*\n      说明 x=1+2\n        缩进的一行\n      *//\n  g(1);\n}\nconst S = struct {\n//*\n字段\n*//\n  x: u32,\n};\n");
    CHECK_EQ(x, std::string("fn f() void {\n    //*\n    说明 x=1+2\n      缩进的一行\n    *//\n    g(1);\n}\nconst S = struct {\n    //*\n    字段\n    *//\n    x: u32,\n};\n"));
    CHECK_EQ(fmt_text(x), x);
}

} // namespace bs
