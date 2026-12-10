// 语义检查：语法树 → HIR。名字和类型、整数规则（syntax.md 第 2.1、2.2 节）、结构体和方法、for 拆成 while。
#pragma once

#include "sema/hir.h"

namespace bs {

// 检查一个程序（这一批：一个入口文件 + std.io 的临时部分）。module_name 是符号名的前缀（文件名去掉 .bsl）。
// 出错时 diags 里有错误，返回的 Program 不完整，不能拿去生成。
std::unique_ptr<hir::Program> check(const Module &root, StringRef module_name, TypeTable &types, Diags &diags);

} // namespace bs
