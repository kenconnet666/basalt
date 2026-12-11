// 文档注释（syntax.md 第 1.2 节）：/// 写在声明（函数、类型、字段、成员、常量）前、//! 写在文件开头（模块的说明）。
// 正文是 Markdown，第一段是概要（补全、列表里只显示它）；行首的 @标签 是块标签（自己定的，照 TSDoc / KDoc）：
//   @param 名字 说明      参数（类型构造器的类型参数也是）
//   @return 说明          返回值（@returns 一样）
//   @error 名字 说明      会返回的错误（写错误集里的名字，不带 error.）
//   @example              下面几行是例子的代码（到下一个标签为止）
//   @see 名字             相关的声明
// 名字和说明之间可以有 - 或 :（@param w - 宽度）。``` 围起来的代码块里的 @ 不算标签。
// 检查器核对标签（S108：没有的参数、返回 void 却写 @return、不在错误集里的 @error、不认识的标签），
// LSP 的悬停、补全、签名提示和 basalt doc 都从这里取。产物里不带。
#pragma once

#include "syntax/source.h"

#include <optional>
#include <string>
#include <vector>

namespace bs {

struct DocTag {
    std::string tag;  // param / return / error / example / see，别的是不认识的（检查时警告）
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

// 从 decl_begin 那一行往上紧挨着的 /// 行（中间的属性行、声明前的空行跳过）；没有是 nullopt
std::optional<DocComment> doc_before(const SourceFile &f, u32 decl_begin);
// 文件开头的 //! 行
std::optional<DocComment> module_doc(const SourceFile &f);

struct FnDecl;
// 函数在源码里的签名（pub fn area(w: u32, h: u32) u32，空白合成一个）；params 不为空时记下每个参数在签名里的 [起, 止)
std::string fn_signature(const SourceFile &src, const FnDecl *fd, std::vector<std::pair<u32, u32>> *params = nullptr);
// 一段源码，空白（含换行）合成一个空格
std::string collapsed(llvm::StringRef s);

} // namespace bs
