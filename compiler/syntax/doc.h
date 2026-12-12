// 文档注释（syntax.md 第 1.2 节）：不分普通注释和文档注释（用户 2026-12-10 定的）——贴在声明（函数、类型、字段、成员、常量）
// 上面的一段注释就是它的文档（一串整行的 //，或者 //* … *// 的块；中间可以隔着属性行，隔了空行就不是），
// 文件第一行代码之前最后一段没贴着声明的是模块的说明。块的正文去掉共同的缩进。
// 正文是 Markdown，第一段是概要（补全、列表里只显示它）；行首的 @标签 是块标签（自己定的，照 TSDoc / KDoc）：
//   @param 名字 说明      参数（类型构造器的类型参数也是）
//   @return 说明          返回值（@returns 一样）
//   @error 名字 说明      会返回的错误（写错误集里的名字，不带 error.）
//   @example              下面几行是例子的代码（到下一个标签为止）
//   @see 名字             相关的声明
// 名字和说明之间可以有 - 或 :（@param w - 宽度）。``` 围起来的代码块里的 @ 不算标签；
// 别的 @词开头的行是正文（普通注释常这样说 @derive 之类的属性），只有像拼错了的标签（@parm、@throws）算不认识的标签。
// 检查器核对标签（S108：没有的参数、返回 void 却写 @return、不在错误集里的 @error、拼错了的标签），
// LSP 的悬停、补全、签名提示和 basalt doc 都从这里取。产物里不带。
#pragma once

#include "syntax/source.h"

#include <optional>
#include <string>
#include <vector>

namespace bs {

struct DocTag {
    std::string tag;  // param / return / error / example / see / deprecated，别的是拼错了的（检查时警告）
    std::string name; // @param、@error 的名字
    std::string text; // 说明（几行的用 \n 连；@example 是原样的代码）
    Span span;        // 标签那一行（警告报在这）
};

struct DocComment {
    Span span;
    std::string summary; // 第一段
    std::string body;    // 后面的段落（Markdown），不含标签
    std::vector<DocTag> tags;

    const DocTag *param(llvm::StringRef name) const;
    const DocTag *first(llvm::StringRef tag) const;
    // 给悬停、basalt doc：正文，再 Parameters / Returns / Errors / Example / See also
    std::string markdown() const;
};

// 从 decl_begin 那一行往上紧挨着的一段注释（中间的属性行跳过）；没有是 nullopt
std::optional<DocComment> doc_before(const SourceFile &f, u32 decl_begin);
// 模块的说明：第一行代码之前最后一段注释（紧贴着声明的不算，紧贴着 import 的算）
std::optional<DocComment> module_doc(const SourceFile &f);
// 像拼错了的标签（@parm、@throws、@retrun）给出想写的那个；认识的、不像的给空
llvm::StringRef suggest_doc_tag(llvm::StringRef word);

struct FnDecl;
// 函数在源码里的签名（pub fn area(w: u32, h: u32) u32，空白合成一个）；params 不为空时记下每个参数在签名里的 [起, 止)
std::string fn_signature(const SourceFile &src, const FnDecl *fd, std::vector<std::pair<u32, u32>> *params = nullptr);
// 一段源码，空白（含换行）合成一个空格
std::string collapsed(llvm::StringRef s);

struct Module;
// 转储（C 接口的 bs_docs；用 basalt 写的 selfhost/syntax/doc.bsl 拿它逐行对照）：模块的说明，然后每个函数、变量、字段、
// 接口的关联类型的文档（概要、正文、标签、Markdown），函数另带签名和每个参数在签名里的位置
std::string dump_docs(const SourceFile &f, const Module &m);

} // namespace bs
