// 词法：把源文件切成记号。出错时记诊断、出一个 invalid 记号接着切，不停。
// 插值字符串 $"…" 和 $\\ 行里的洞按代码切：用一个模式栈记"现在在字符串里还是在洞里"、洞里括号的深度。
// 照存档 basalt-c 的 compiler/syntax/lexer.c 改写（规则一样），加了 ..=。
#include "syntax/token.h"

#include "test.h"

#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/StringSwitch.h>
#include <llvm/Support/Format.h>

namespace bs {

const char *tok_text(Tok kind) {
    static const char *const names[] = {
#define X(name, text) text,
        BS_TOKEN_KINDS(X)
#undef X
    };
    return names[(int)kind];
}

const char *tok_id(Tok kind) {
    static const char *const ids[] = {
#define X(name, text) #name,
        BS_TOKEN_KINDS(X)
#undef X
    };
    return ids[(int)kind];
}

static Tok keyword_kind(StringRef word) {
    return llvm::StringSwitch<Tok>(word)
#define X(name, text) .Case(text, Tok::name)
        BS_KEYWORDS(X)
#undef X
        .Default(Tok::identifier);
}

bool is_keyword(StringRef word) { return keyword_kind(word) != Tok::identifier; }

namespace {

enum class Mode : u8 {
    code,       // 普通代码
    istring,    // $"…" 里的文字
    istring_ml, // $\\ 那一行里的文字
    hole,       // 插值的洞里（按代码切，depth 记括号深度）
};

bool is_ident_start(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }
bool is_ident_char(char c) { return is_ident_start(c) || (c >= '0' && c <= '9'); }

bool is_digit(char c, u32 base) {
    if (base == 16) return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
    if (base == 8) return c >= '0' && c <= '7';
    if (base == 2) return c == '0' || c == '1';
    return c >= '0' && c <= '9';
}

// 一个 UTF-8 码点的字节数；坏的字节返回 0
u32 utf8_len(const char *p, u32 left) {
    u8 c = (u8)p[0];
    u32 n = c < 0x80 ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 0;
    if (n == 0 || n > left) return 0;
    for (u32 i = 1; i < n; i++)
        if (((u8)p[i] & 0xC0) != 0x80) return 0;
    return n;
}

u32 decode_codepoint(const char *p, u32 n) {
    u8 c = (u8)p[0];
    if (n == 1) return c;
    u32 cp = c & (0xFF >> (n + 1));
    for (u32 i = 1; i < n; i++) cp = (cp << 6) | ((u8)p[i] & 0x3F);
    return cp;
}

class Lexer {
public:
    Lexer(const SourceFile &src, Diags &diags) : src_(src), s_(src.text.data()), len_((u32)src.text.size()), diags_(diags) {
        modes_.push_back({Mode::code, 0, Mode::code});
    }

    std::vector<Token> run() {
        // 整个文件先查一遍 UTF-8
        for (u32 i = 0; i < len_;) {
            u32 n = utf8_len(s_ + i, len_ - i);
            if (n == 0) {
                error("L001", i, i + 1, "invalid UTF-8 byte 0x" + llvm::utohexstr((u8)s_[i]));
                break;
            }
            i += n;
        }
        if (len_ >= 3 && StringRef(s_, 3) == "\xEF\xBB\xBF") pos_ = 3; // BOM
        while (pos_ < len_) {
            u32 before = pos_;
            Mode mode = modes_.back().mode;
            if (mode == Mode::istring || mode == Mode::istring_ml) istring_text(mode == Mode::istring_ml);
            else code_token();
            if (pos_ == before && modes_.back().mode == mode && pos_ < len_) {
                error("L001", pos_, pos_ + 1, "lexer made no progress"); // 词法器的 bug：保底前进
                pos_++;
            }
        }
        if (modes_.size() > 1) {
            if (modes_.back().mode == Mode::istring_ml) emit(Tok::istring_end, pos_, pos_);
            else error("L004", pos_, pos_, "unterminated interpolated string at end of file");
        }
        newline_before_ = true;
        emit(Tok::eof, pos_, pos_);
        return std::move(out_);
    }

private:
    struct ModeEntry {
        Mode mode;
        u32 depth;
        Mode hole_owner; // 洞属于哪种字符串（单行 / 多行）
    };

    char peek(u32 ahead) const { return pos_ + ahead < len_ ? s_[pos_ + ahead] : 0; }
    char peek_at(u32 at, u32 ahead) const { return at + ahead < len_ ? s_[at + ahead] : 0; }

    void error(const char *code, u32 begin, u32 end, const llvm::Twine &msg) { diags_.error(code, {src_.id, begin, end}, msg); }

    void emit(Tok kind, u32 begin, u32 end) {
        out_.push_back({kind, newline_before_, begin, end});
        newline_before_ = false;
    }

    void push_mode(Mode m) {
        if (modes_.size() >= 64) {
            error("L010", pos_, pos_ + 1, "interpolated strings nested too deeply");
            return;
        }
        modes_.push_back({m, 0, Mode::code});
    }
    void pop_mode() {
        if (modes_.size() > 1) modes_.pop_back();
    }
    void reset_to_code() { modes_.resize(1); }

    // 转义，pos_ 指着反斜杠；成功时前进到转义之后
    bool escape() {
        u32 start = pos_;
        char c = peek(1);
        switch (c) {
        case 'n': case 'r': case 't': case '\\': case '\'': case '"': case '0':
            pos_ += 2;
            return true;
        case 'x':
            if (is_digit(peek(2), 16) && is_digit(peek(3), 16)) {
                pos_ += 4;
                return true;
            }
            error("L005", start, start + 2, "\\x needs exactly two hex digits");
            pos_ += 2;
            return false;
        case 'u': {
            if (peek(2) != '{') {
                error("L005", start, start + 2, "\\u needs braces: \\u{1F600}");
                pos_ += 2;
                return false;
            }
            u32 i = 3, digits = 0, cp = 0;
            while (is_digit(peek(i), 16)) {
                char d = peek(i);
                cp = cp * 16 + (u32)(d <= '9' ? d - '0' : (d | 0x20) - 'a' + 10);
                i++, digits++;
            }
            bool closed = peek(i) == '}';
            if (!closed || digits == 0 || digits > 6 || cp > 0x10FFFF || (cp >= 0xD800 && cp < 0xE000)) {
                error("L005", start, pos_ + i + closed, "invalid \\u{...} escape: 1-6 hex digits, a valid code point");
                pos_ += i + closed;
                return false;
            }
            pos_ += i + 1;
            return true;
        }
        default:
            error("L005", start, start + 2, "unknown escape sequence '\\" + std::string(1, c ? c : ' ') + "'");
            pos_ += c ? 2 : 1;
            return false;
        }
    }

    void number() {
        u32 start = pos_, base = 10;
        bool ok = true;
        if (peek(0) == '0' && (peek(1) == 'x' || peek(1) == 'o' || peek(1) == 'b')) {
            base = peek(1) == 'x' ? 16 : peek(1) == 'o' ? 8 : 2;
            pos_ += 2;
        }
        // 一串数字，_ 只能夹在两个数字中间
        bool any = false, last_underscore = false;
        while (pos_ < len_) {
            char c = s_[pos_];
            if (c == '_') {
                if (!any || last_underscore) ok = false;
                last_underscore = true;
            } else if (is_digit(c, base)) {
                any = true;
                last_underscore = false;
            } else {
                break;
            }
            pos_++;
        }
        if (!any || last_underscore) ok = false;
        bool is_float = false;
        // 小数部分：. 后面紧跟数字才算（1..n 是区间，1.foo 是成员）
        if (peek(0) == '.' && is_digit(peek(1), base) && (base == 10 || base == 16)) {
            is_float = true;
            pos_++;
            last_underscore = false;
            while (pos_ < len_ && (is_digit(s_[pos_], base) || s_[pos_] == '_')) {
                if (s_[pos_] == '_' && (last_underscore || !is_digit(s_[pos_ - 1], base))) ok = false;
                last_underscore = s_[pos_] == '_';
                pos_++;
            }
            if (last_underscore) ok = false;
        }
        // 指数：十进制 e、十六进制 p
        char e = peek(0) | 0x20;
        if ((base == 10 && e == 'e') || (base == 16 && e == 'p')) {
            u32 save = pos_;
            pos_++;
            if (peek(0) == '+' || peek(0) == '-') pos_++;
            if (is_digit(peek(0), 10)) {
                is_float = true;
                while (is_digit(peek(0), 10)) pos_++;
            } else if (base == 10) {
                pos_ = save; // 1e 不是数字的一部分，后面报"数字后面紧跟字母"
            } else {
                ok = false;
            }
        }
        if (base != 10 && base != 16 && is_float) ok = false;
        // 数字后面紧跟字母或数字：16px、0b102
        if (pos_ < len_ && is_ident_char(s_[pos_])) {
            u32 bad = pos_;
            while (pos_ < len_ && is_ident_char(s_[pos_])) pos_++;
            error("L003", bad, pos_, "invalid character in number literal (no unit suffixes like 16px; write 16 or .em(1))");
            emit(Tok::invalid, start, pos_);
            return;
        }
        if (!ok) {
            error("L003", start, pos_, "malformed number literal ('_' only between digits, digits after the prefix)");
            emit(Tok::invalid, start, pos_);
            return;
        }
        emit(is_float ? Tok::float_lit : Tok::int_lit, start, pos_);
    }

    void char_lit() {
        u32 start = pos_++;
        u32 count = 0;
        bool ok = true;
        while (pos_ < len_ && s_[pos_] != '\'' && s_[pos_] != '\n') {
            if (s_[pos_] == '\\') ok &= escape();
            else {
                u32 n = utf8_len(s_ + pos_, len_ - pos_);
                pos_ += n ? n : 1;
            }
            count++;
        }
        if (peek(0) != '\'') {
            error("L004", start, pos_, "unterminated character literal");
            emit(Tok::invalid, start, pos_);
            return;
        }
        pos_++;
        if (count != 1) {
            error("L004", start, pos_, "a character literal holds exactly one code point; use \"...\" for strings");
            emit(Tok::invalid, start, pos_);
            return;
        }
        emit(ok ? Tok::char_lit : Tok::invalid, start, pos_);
    }

    void string_lit() {
        u32 start = pos_++;
        bool ok = true;
        while (pos_ < len_ && s_[pos_] != '"' && s_[pos_] != '\n') {
            if (s_[pos_] == '\\') ok &= escape();
            else pos_++;
        }
        if (peek(0) != '"') {
            error("L004", start, pos_, "unterminated string literal (strings cannot span lines; use \\\\ lines)");
            emit(Tok::invalid, start, pos_);
            return;
        }
        pos_++;
        emit(ok ? Tok::string_lit : Tok::invalid, start, pos_);
    }

    // 插值字符串里的一段文字，直到引号、洞、换行（单行的到行尾是错误，多行的到行尾就结束）
    void istring_text(bool multiline) {
        u32 start = pos_;
        for (;;) {
            char c = peek(0);
            if (pos_ >= len_ || c == '\n' || (c == '\r' && peek(1) == '\n')) {
                if (pos_ > start) emit(Tok::istring_text, start, pos_);
                if (!multiline) error("L004", start, pos_, "unterminated interpolated string");
                emit(Tok::istring_end, pos_, pos_);
                pop_mode();
                return;
            }
            if (c == '"' && !multiline) {
                if (pos_ > start) emit(Tok::istring_text, start, pos_);
                emit(Tok::istring_end, pos_, pos_ + 1);
                pos_++;
                pop_mode();
                return;
            }
            if (c == '\\' && !multiline) {
                escape();
                continue;
            }
            if (c == '{' || c == '}') {
                if (peek(1) == c) { // {{ }}：字面的花括号
                    pos_ += 2;
                    continue;
                }
                if (c == '}') {
                    error("L006", pos_, pos_ + 1, "unmatched '}' in interpolated string; write '}}' for a literal brace");
                    pos_++;
                    continue;
                }
                if (pos_ > start) emit(Tok::istring_text, start, pos_);
                emit(Tok::hole_begin, pos_, pos_ + 1);
                pos_++;
                push_mode(Mode::hole);
                modes_.back().hole_owner = multiline ? Mode::istring_ml : Mode::istring;
                return;
            }
            u32 n = utf8_len(s_ + pos_, len_ - pos_);
            pos_ += n ? n : 1;
        }
    }

    void identifier() {
        u32 start = pos_;
        while (pos_ < len_ && is_ident_char(s_[pos_])) pos_++;
        emit(keyword_kind(StringRef(s_ + start, pos_ - start)), start, pos_);
    }

    // 带前缀的名字 @x、#x、$x：前缀后面必须紧跟名字
    void prefixed(Tok kind, char prefix) {
        u32 start = pos_++;
        if (!is_ident_start(peek(0))) {
            error("L002", start, start + 1, "'" + std::string(1, prefix) + "' must be followed directly by a name");
            emit(Tok::invalid, start, pos_);
            return;
        }
        while (pos_ < len_ && is_ident_char(s_[pos_])) pos_++;
        emit(kind, start, pos_);
    }

    // 跳过空白和注释；文档注释出记号。洞里遇到换行是错误（洞不能跨行）
    void skip_trivia(bool in_hole) {
        while (pos_ < len_) {
            char c = s_[pos_];
            if (c == ' ') {
                pos_++;
            } else if (c == '\n' || (c == '\r' && peek(1) == '\n')) {
                if (in_hole) {
                    error("L006", pos_, pos_, "unterminated '{' in interpolated string (holes cannot span lines)");
                    reset_to_code();
                    return;
                }
                pos_ += c == '\r' ? 2 : 1;
                newline_before_ = true;
            } else if (c == '\r') {
                error("L001", pos_, pos_ + 1, "lone carriage return; use LF or CRLF line endings");
                pos_++;
            } else if (c == '\t') {
                error("L001", pos_, pos_ + 1, "tab characters are only allowed in comments and strings");
                pos_++;
            } else if (c == '/' && peek(1) == '/') {
                // 注释不出记号（不分普通注释和文档注释，文档按位置从原文里取，syntax/doc.h）。
                // 单独一行的 //* 开一个块注释，到配对的单独一行的 *// 为止（能嵌套）；别的 // 到行尾
                u32 start = pos_;
                u32 bol = start;
                while (bol > 0 && s_[bol - 1] != '\n') bol--;
                StringRef text(s_, len_);
                if (block_mark(text, bol) == BlockMark::open) {
                    std::optional<u32> end = block_comment_end(text, bol);
                    if (!end) error("L011", start, start + 3, "unterminated block comment: '//*' without a matching '*//' line (block comments nest)");
                    pos_ = end ? *end : len_;
                    if (in_hole) {
                        error("L006", start, start + 3, "unterminated '{' in interpolated string (holes cannot span lines)");
                        reset_to_code();
                        return;
                    }
                    newline_before_ = true;
                } else {
                    while (pos_ < len_ && s_[pos_] != '\n') pos_++;
                }
            } else {
                return;
            }
        }
    }

    // 运算符和标点，按最长匹配；不是运算符返回 false
    bool op(Tok &kind, u32 &len) const {
        char c0 = peek(0), c1 = peek(1), c2 = peek(2), c3 = peek(3);
#define OP(n, k) return (kind = Tok::k, len = (n), true)
        switch (c0) {
        case '(': OP(1, l_paren);
        case ')': OP(1, r_paren);
        case '[': OP(1, l_bracket);
        case ']': OP(1, r_bracket);
        case '{': OP(1, l_brace);
        case '}': OP(1, r_brace);
        case ',': OP(1, comma);
        case ';': OP(1, semicolon);
        case ':': OP(1, colon);
        case '~': OP(1, tilde);
        case '.':
            if (c1 == '.' && c2 == '.') OP(3, dot3);
            if (c1 == '.' && c2 == '=') OP(3, dot2_eq);
            if (c1 == '.') OP(2, dot2);
            if (c1 == '*') OP(2, dot_star);
            if (c1 == '?') OP(2, dot_question);
            if (c1 == '!') OP(2, dot_bang);
            if (c1 == '{') OP(2, dot_brace);
            OP(1, dot);
        case '?':
            if (c1 == '.' && c2 != '.') OP(2, question_dot);
            OP(1, question);
        case '=':
            if (c1 == '=') OP(2, eq_eq);
            if (c1 == '>') OP(2, fat_arrow);
            OP(1, eq);
        case '!':
            if (c1 == '=') OP(2, bang_eq);
            OP(1, bang);
        case '<':
            if (c1 == '<' && c2 == '|' && c3 == '=') OP(4, shl_pipe_eq);
            if (c1 == '<' && c2 == '|') OP(3, shl_pipe);
            if (c1 == '<' && c2 == '=') OP(3, shl_eq);
            if (c1 == '<') OP(2, shl);
            if (c1 == '=') OP(2, lt_eq);
            OP(1, lt);
        case '>':
            if (c1 == '>' && c2 == '=') OP(3, shr_eq);
            if (c1 == '>') OP(2, shr);
            if (c1 == '=') OP(2, gt_eq);
            OP(1, gt);
        case '+':
            if (c1 == '%' && c2 == '=') OP(3, plus_percent_eq);
            if (c1 == '|' && c2 == '=') OP(3, plus_pipe_eq);
            if (c1 == '%') OP(2, plus_percent);
            if (c1 == '|') OP(2, plus_pipe);
            if (c1 == '=') OP(2, plus_eq);
            if (c1 == '+') OP(2, plus_plus);
            OP(1, plus);
        case '-':
            if (c1 == '%' && c2 == '=') OP(3, minus_percent_eq);
            if (c1 == '|' && c2 == '=') OP(3, minus_pipe_eq);
            if (c1 == '%') OP(2, minus_percent);
            if (c1 == '|') OP(2, minus_pipe);
            if (c1 == '=') OP(2, minus_eq);
            OP(1, minus);
        case '*':
            if (c1 == '%' && c2 == '=') OP(3, star_percent_eq);
            if (c1 == '|' && c2 == '=') OP(3, star_pipe_eq);
            if (c1 == '%') OP(2, star_percent);
            if (c1 == '|') OP(2, star_pipe);
            if (c1 == '=') OP(2, star_eq);
            OP(1, star);
        case '/':
            if (c1 == '=') OP(2, slash_eq);
            OP(1, slash);
        case '%':
            if (c1 == '=') OP(2, percent_eq);
            OP(1, percent);
        case '&':
            if (c1 == '=') OP(2, amp_eq);
            OP(1, amp);
        case '|':
            if (c1 == '=') OP(2, pipe_eq);
            if (c1 == '|') OP(2, pipe2);
            OP(1, pipe);
        case '^':
            if (c1 == '=') OP(2, caret_eq);
            OP(1, caret);
        default: return false;
        }
#undef OP
    }

    // 代码里（含洞里）的一个记号
    void code_token() {
        bool in_hole = modes_.back().mode == Mode::hole;
        skip_trivia(in_hole);
        if (pos_ >= len_) return;
        if (in_hole && modes_.back().mode != Mode::hole) return; // 洞没配上，已经回到代码
        u32 start = pos_;
        char c = s_[pos_];
        if (in_hole) {
            u32 &depth = modes_.back().depth;
            if (c == '}' && depth == 0) {
                emit(Tok::hole_end, start, start + 1);
                pos_++;
                pop_mode();
                return;
            }
            if (c == ':' && depth == 0) { // 格式：到洞结束都原样交给格式化
                pos_++;
                u32 spec = pos_;
                while (pos_ < len_ && s_[pos_] != '}' && s_[pos_] != '\n') pos_++;
                emit(Tok::format_spec, spec, pos_);
                return;
            }
            if (c == '(' || c == '[' || c == '{' || (c == '.' && peek(1) == '{')) depth++; // .{ 是一个记号（结构体字面量），也开一层
            else if ((c == ')' || c == ']' || c == '}') && depth > 0) depth--;
        }
        if (is_ident_start(c)) return identifier();
        if (c >= '0' && c <= '9') return number();
        if (c == '"') return string_lit();
        if (c == '\'') return char_lit();
        if (c == '@') return prefixed(Tok::annotation, '@');
        if (c == '#') return prefixed(Tok::builtin, '#');
        if (c == '$') {
            if (peek(1) == '"') {
                emit(Tok::istring_begin, start, start + 2);
                pos_ += 2;
                push_mode(Mode::istring);
                return;
            }
            if (peek(1) == '\\' && peek(2) == '\\') {
                emit(Tok::istring_begin, start, start + 3);
                pos_ += 3;
                push_mode(Mode::istring_ml);
                return;
            }
            return prefixed(Tok::infer, '$');
        }
        if (c == '\\' && peek(1) == '\\') {
            while (pos_ < len_ && s_[pos_] != '\n') pos_++;
            u32 end = pos_ > start && s_[pos_ - 1] == '\r' ? pos_ - 1 : pos_;
            emit(Tok::ml_string_line, start, end);
            return;
        }
        if (c == '`') {
            pos_++;
            while (pos_ < len_ && s_[pos_] != '`' && s_[pos_] != '\n') pos_++;
            if (peek(0) != '`' || pos_ == start + 1) {
                error("L002", start, pos_, "unterminated or empty `quoted` identifier");
                emit(Tok::invalid, start, pos_);
                return;
            }
            pos_++;
            emit(Tok::identifier, start, pos_);
            return;
        }
        Tok kind;
        u32 len;
        if (op(kind, len)) {
            pos_ += len;
            emit(kind, start, pos_);
            return;
        }
        // 别的字符：多半是全角标点或者写在代码里的中文；连着的非 ASCII 字符合成一条错误
        u32 n = utf8_len(s_ + pos_, len_ - pos_);
        if (n > 1) {
            u32 first = decode_codepoint(s_ + pos_, n);
            u32 end = start + n;
            for (u32 m; end < len_ && (u8)s_[end] >= 0x80 && (m = utf8_len(s_ + end, len_ - end)) > 0;) end += m;
            error("L001", start, end,
                  "unexpected character U+" + llvm::utohexstr(first, false, 4) + " '" + StringRef(s_ + start, end - start) +
                      "' (identifiers are ASCII; Chinese goes in comments and strings)");
            pos_ = end;
            emit(Tok::invalid, start, end);
            return;
        }
        error("L001", start, start + 1, "unexpected character '" + std::string(1, c >= 0x20 && c < 0x7F ? c : '?') + "'");
        pos_ += n ? n : 1;
        emit(Tok::invalid, start, pos_);
    }

    const SourceFile &src_;
    const char *s_;
    u32 len_;
    u32 pos_ = 0;
    Diags &diags_;
    std::vector<Token> out_;
    bool newline_before_ = false;
    std::vector<ModeEntry> modes_;
};

} // namespace

std::vector<Token> lex(const SourceFile &src, Diags &diags) { return Lexer(src, diags).run(); }

BlockMark block_mark(StringRef text, u32 line_begin) {
    size_t eol = text.find('\n', line_begin);
    StringRef t = text.slice(line_begin, eol == StringRef::npos ? text.size() : eol).trim(" \t\r");
    return t == "//*" ? BlockMark::open : t == "*//" ? BlockMark::close : BlockMark::none;
}

std::optional<u32> block_comment_end(StringRef text, u32 open_line) {
    unsigned depth = 0;
    for (u32 ls = open_line; ls < text.size();) {
        size_t eol = text.find('\n', ls);
        u32 le = eol == StringRef::npos ? (u32)text.size() : (u32)eol;
        BlockMark m = block_mark(text, ls);
        if (m == BlockMark::open) depth++;
        else if (m == BlockMark::close && --depth == 0) return (u32)text.find("*//", ls) + 3;
        ls = le + 1;
    }
    return std::nullopt;
}

// ---------------------------------------------------------------- 测试

static std::string dump(StringRef text, unsigned *errors = nullptr) {
    Sources s;
    const SourceFile &f = s.add("t.bsl", text.str());
    Diags d(s);
    std::vector<Token> t = lex(f, d);
    std::string out;
    for (size_t i = 0; i + 1 < t.size(); i++) {
        if (i) out += " ";
        out += tok_id(t[i].kind);
        out += ":";
        out += StringRef(f.text).slice(t[i].begin, t[i].end).str();
    }
    if (errors) *errors = d.errors();
    return out;
}

TEST("词法：声明、关键字和上下文关键字") {
    CHECK(dump("pub const x: u32 = 10_000;") == "kw_pub:pub kw_const:const identifier:x colon:: identifier:u32 eq:= int_lit:10_000 semicolon:;");
    CHECK(dump("where from test") == "identifier:where identifier:from identifier:test");
    CHECK(dump("`error` Self") == "identifier:`error` kw_self_type:Self");
}

TEST("词法：运算符按最长匹配") {
    CHECK(dump("a.? b.* c?.d .{ 0..n 1..=n ... <<|= +%= || |") ==
          "identifier:a dot_question:.? identifier:b dot_star:.* identifier:c question_dot:?. identifier:d dot_brace:.{ int_lit:0 dot2:.. "
          "identifier:n int_lit:1 dot2_eq:..= identifier:n dot3:... shl_pipe_eq:<<|= plus_percent_eq:+%= pipe2:|| pipe:|");
}

TEST("词法：数字、区间和后缀错误") {
    unsigned errors = 0;
    CHECK(dump("0xFF_FF 1.5e3 2e-8 0x1.8p3 1..n", &errors) ==
          "int_lit:0xFF_FF float_lit:1.5e3 float_lit:2e-8 float_lit:0x1.8p3 int_lit:1 dot2:.. identifier:n");
    CHECK(errors == 0);
    dump("16px", &errors);
    CHECK(errors == 1);
    dump("1__0 1_", &errors);
    CHECK(errors == 2);
}

TEST("词法：插值字符串的洞里可以有不转义的引号，格式原样切出来") {
    unsigned errors = 0;
    CHECK(dump("$\"按 {Kbd(\"Ctrl N\")} 新建 {n:.2}{{x}}\"", &errors) ==
          "istring_begin:$\" istring_text:按  hole_begin:{ identifier:Kbd l_paren:( string_lit:\"Ctrl N\" r_paren:) hole_end:} "
          "istring_text: 新建  hole_begin:{ identifier:n format_spec:.2 hole_end:} istring_text:{{x}} istring_end:\"");
    CHECK(errors == 0);
    dump("$\"a } b\"", &errors);
    CHECK(errors == 1);
    // 洞里的结构体字面量 .{ … }：.{ 也开一层，它的 } 不当洞的结束
    CHECK(dump("$\"{f(.{ 1 })}\"", &errors) ==
          "istring_begin:$\" hole_begin:{ identifier:f l_paren:( dot_brace:.{ int_lit:1 r_brace:} r_paren:) hole_end:} istring_end:\"");
    CHECK(errors == 0);
}

TEST("词法：文档注释出记号、普通注释不出；代码里的中文和制表符报错") {
    CHECK(dump("// 注释\n/// 也是\nx // 行尾") == "identifier:x");
    // 块注释：单独一行的 //* 到单独一行的 *//，能嵌套，里面的中文、制表符、/* 都不算；后面跟了字的 //* 是行注释
    CHECK(dump("a\n  //*\n外\n  //*\n\t里 /* */\n  *//\n还在外\n*//\nb\n//* 只是行注释\nc") == "identifier:a identifier:b identifier:c");
    unsigned open = 0;
    dump("a\n//*\n没关上\n//*\n*//\n", &open);
    CHECK(open == 1);
    unsigned errors = 0;
    dump("const 变量 = 1;\tx", &errors);
    CHECK(errors == 2);
}

} // namespace bs
