// 和 C 互通（syntax.md 第 17 节）：进程内跑 clang（clang.cpp）、extern / export 的函数按 C 的调用约定传参（abi.cpp）。
// 读 C 头文件、生成 C 头文件跟着放在这里（第五批）。
#pragma once

#include "codegen/codegen.h"
#include "syntax/source.h"

#include <clang/Frontend/FrontendAction.h>

namespace bs {

// 进程内跑一次 clang 的前端动作：args 是 driver 的参数（不含 clang 自己和源文件，driver 找 sysroot、资源目录）；
// 源文件是磁盘上的 src，或者 text 不为空时是内存里的这段（名字仍叫 src）。out 不为空时输出（目标文件）写进它；
// 失败时 error 是 clang 的报错
bool run_clang(const Toolchain &tc, const std::vector<std::string> &args, const std::string &src, const std::string *text, clang::FrontendAction &act,
               llvm::SmallVectorImpl<char> *out, std::string *error);

// C 源文件进程内编成目标文件
bool compile_c(const Toolchain &tc, const std::string &src, const std::vector<std::string> &flags, llvm::SmallVectorImpl<char> &out, std::string *error);

// 检查完、生成前：extern / export 的函数按 C 的调用约定传参——签名翻成一段 C 原型交给 clang，照它算的记下每个参数怎么传
// （Function::c_plan）；签名里有 C 里没有的类型时报 S030。没有这样的函数时什么也不做
bool plan_c_calls(const Toolchain &tc, hir::Program &P, Diags &D);

} // namespace bs
