// 记号：种类表和词法的接口（规则同存档 basalt-c 的 spec/lexical.md）。
#pragma once

#include "syntax/source.h"

namespace bs {

// X(名字, 显示文字)
#define BS_TOKEN_KINDS(X)                                                                                     \
    X(eof, "end of file")                                                                                    \
    X(invalid, "invalid token")                                                                              \
    X(identifier, "identifier")                                                                              \
    X(builtin, "builtin")                                                                                    \
    X(annotation, "annotation")                                                                              \
    X(infer, "$name")                                                                                        \
    X(int_lit, "integer")                                                                                    \
    X(float_lit, "float")                                                                                    \
    X(char_lit, "character")                                                                                 \
    X(string_lit, "string")                                                                                  \
    X(ml_string_line, "multiline string")                                                                    \
    X(istring_begin, "interpolated string")                                                                  \
    X(istring_text, "string text")                                                                           \
    X(istring_end, "end of string")                                                                          \
    X(hole_begin, "'{' in string")                                                                           \
    X(hole_end, "'}' in string")                                                                             \
    X(format_spec, "format spec")                                                                            \
    X(l_paren, "(")                                                                                          \
    X(r_paren, ")")                                                                                          \
    X(l_bracket, "[")                                                                                        \
    X(r_bracket, "]")                                                                                        \
    X(l_brace, "{")                                                                                          \
    X(r_brace, "}")                                                                                          \
    X(comma, ",")                                                                                            \
    X(semicolon, ";")                                                                                        \
    X(colon, ":")                                                                                            \
    X(fat_arrow, "=>")                                                                                       \
    X(dot, ".")                                                                                              \
    X(dot2, "..")                                                                                            \
    X(dot2_eq, "..=")                                                                                        \
    X(dot3, "...")                                                                                           \
    X(dot_star, ".*")                                                                                        \
    X(dot_question, ".?")                                                                                    \
    X(dot_bang, ".!")                                                                                        \
    X(question_dot, "?.")                                                                                    \
    X(dot_brace, ".{")                                                                                       \
    X(plus, "+")                                                                                             \
    X(plus_plus, "++")                                                                                             \
    X(minus, "-")                                                                                            \
    X(star, "*")                                                                                             \
    X(slash, "/")                                                                                            \
    X(percent, "%")                                                                                          \
    X(plus_percent, "+%")                                                                                    \
    X(minus_percent, "-%")                                                                                   \
    X(star_percent, "*%")                                                                                    \
    X(plus_pipe, "+|")                                                                                       \
    X(minus_pipe, "-|")                                                                                      \
    X(star_pipe, "*|")                                                                                       \
    X(shl, "<<")                                                                                             \
    X(shr, ">>")                                                                                             \
    X(shl_pipe, "<<|")                                                                                       \
    X(amp, "&")                                                                                              \
    X(pipe, "|")                                                                                             \
    X(caret, "^")                                                                                            \
    X(tilde, "~")                                                                                            \
    X(bang, "!")                                                                                             \
    X(eq_eq, "==")                                                                                           \
    X(bang_eq, "!=")                                                                                         \
    X(lt, "<")                                                                                               \
    X(gt, ">")                                                                                               \
    X(lt_eq, "<=")                                                                                           \
    X(gt_eq, ">=")                                                                                           \
    X(eq, "=")                                                                                               \
    X(plus_eq, "+=")                                                                                         \
    X(minus_eq, "-=")                                                                                        \
    X(star_eq, "*=")                                                                                         \
    X(slash_eq, "/=")                                                                                        \
    X(percent_eq, "%=")                                                                                      \
    X(plus_percent_eq, "+%=")                                                                                \
    X(minus_percent_eq, "-%=")                                                                               \
    X(star_percent_eq, "*%=")                                                                                \
    X(plus_pipe_eq, "+|=")                                                                                   \
    X(minus_pipe_eq, "-|=")                                                                                  \
    X(star_pipe_eq, "*|=")                                                                                   \
    X(shl_eq, "<<=")                                                                                         \
    X(shr_eq, ">>=")                                                                                         \
    X(shl_pipe_eq, "<<|=")                                                                                   \
    X(amp_eq, "&=")                                                                                          \
    X(pipe_eq, "|=")                                                                                         \
    X(caret_eq, "^=")                                                                                        \
    X(question, "?")                                                                                         \
    X(pipe2, "||")                                                                                           \
    BS_KEYWORDS(X)

// 保留关键字。上下文关键字词法上是 identifier，由语法层按位置认：scope、take、test、bench、fuzz、operator、packed、auto、
// 查询写法的 from in where select …（syntax.md 第 14 节），where 在泛型约束、switch 的守卫里也一样
#define BS_KEYWORDS(X)                                                                                        \
    X(kw_and, "and")                                                                                         \
    X(kw_as, "as")                                                                                           \
    X(kw_async, "async")                                                                                     \
    X(kw_await, "await")                                                                                     \
    X(kw_break, "break")                                                                                     \
    X(kw_catch, "catch")                                                                                     \
    X(kw_comptime, "comptime")                                                                               \
    X(kw_const, "const")                                                                                     \
    X(kw_continue, "continue")                                                                               \
    X(kw_defer, "defer")                                                                                     \
    X(kw_distinct, "distinct")                                                                               \
    X(kw_else, "else")                                                                                       \
    X(kw_enum, "enum")                                                                                       \
    X(kw_errdefer, "errdefer")                                                                               \
    X(kw_error, "error")                                                                                     \
    X(kw_export, "export")                                                                                   \
    X(kw_extern, "extern")                                                                                   \
    X(kw_false, "false")                                                                                     \
    X(kw_fn, "fn")                                                                                           \
    X(kw_for, "for")                                                                                         \
    X(kw_if, "if")                                                                                           \
    X(kw_import, "import")                                                                                   \
    X(kw_inline, "inline")                                                                                   \
    X(kw_interface, "interface")                                                                             \
    X(kw_null, "null")                                                                                       \
    X(kw_opaque, "opaque")                                                                                   \
    X(kw_or, "or")                                                                                           \
    X(kw_orelse, "orelse")                                                                                   \
    X(kw_pub, "pub")                                                                                         \
    X(kw_return, "return")                                                                                   \
    X(kw_self_type, "Self")                                                                                  \
    X(kw_struct, "struct")                                                                                   \
    X(kw_switch, "switch")                                                                                   \
    X(kw_threadlocal, "threadlocal")                                                                         \
    X(kw_true, "true")                                                                                       \
    X(kw_try, "try")                                                                                         \
    X(kw_undefined, "undefined")                                                                             \
    X(kw_union, "union")                                                                                     \
    X(kw_unreachable, "unreachable")                                                                         \
    X(kw_var, "var")                                                                                         \
    X(kw_while, "while")                                                                                     \
    X(kw_yield, "yield")

enum class Tok : u8 {
#define X(name, text) name,
    BS_TOKEN_KINDS(X)
#undef X
};

struct Token {
    Tok kind = Tok::eof;
    bool newline_before = false; // 和前一个记号之间有换行（尾随块要同行、下一行开头的 ( [ 不接上一行）
    u32 begin = 0;
    u32 end = 0;
};

const char *tok_text(Tok kind); // 显示文字："("、"identifier"、"fn"
const char *tok_id(Tok kind);   // 枚举名：l_paren、identifier、kw_fn（转储和测试用）
std::vector<Token> lex(const SourceFile &src, Diags &diags);
// word 是关键字（error、type 这样的不能当名字的）
bool is_keyword(StringRef word);

// 注释（syntax.md 第 1 节，用户 2026-12-10 定的）：// 到行尾；块注释是单独一行的 //* 到单独一行的 *//（前后只有空白），能嵌套。
// 不分普通注释和文档注释：贴在声明上面的就是它的文档（syntax/doc.h）。词法、格式化、LSP、覆盖率、文档都用这两个认
enum class BlockMark { none, open, close };
// text 里 [line_begin, 这一行结尾) 是不是块注释的开头 / 结尾那一行
BlockMark block_mark(llvm::StringRef text, u32 line_begin);
// 开头那一行从 open_line 起：配对的 *// 那一行里 *// 后面的位置；没关上给 nullopt
std::optional<u32> block_comment_end(llvm::StringRef text, u32 open_line);

} // namespace bs
