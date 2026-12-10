// 语义检查：语法树 → HIR。名字和类型、整数规则（syntax.md 第 2.1、2.2 节）、结构体和方法、for 拆成 while。
#pragma once

#include "sema/hir.h"
#include "syntax/ast.h"

#include <llvm/ADT/DenseMap.h>

namespace bs {

// 一个模块（一个 .bsl 文件）的输入：语法树、符号名前缀、它的 import .x; 各指向哪个模块
struct ModuleUnit {
    Module ast;
    std::string prefix; // 入口是文件名（hello），别的是 入口.路径（hello.geo、hello._lib.geo；build.md 第 1.1 节）
    llvm::DenseMap<const ImportDecl *, unsigned> imports{}; // import .x; → units 里的下标；找不到的不在里面（加载时报过了）
};

struct CheckOptions {
    bool tests = false; // 测试构建：查 test / bench 块、登记进 Program::tests，不找 main（普通构建里跳过它们）
};

// 检查一个程序：units[0] 是入口（main 在它里面），模块之间按名字互相引用、可以互相 import。
// 出错时 diags 里有错误，返回的 Program 不完整，不能拿去生成。
std::unique_ptr<hir::Program> check(llvm::ArrayRef<ModuleUnit> units, TypeTable &types, Diags &diags, const CheckOptions &opts = {});

// 只有一个文件的程序（单元测试用）
std::unique_ptr<hir::Program> check(const Module &root, StringRef prefix, TypeTable &types, Diags &diags);

// 检查器内部（handover.cpp）：一个有 scope 变量的函数查完以后，按路径查交出去的变量，
// 分支汇合时只有一部分路交了的在没交的路上补释放（改 HIR）
void check_handover(hir::Program &prog, hir::Function &fn, Diags &diags);

} // namespace bs
