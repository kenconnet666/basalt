// 后端：HIR → LLVM IR（emit_ir.cpp）、目标机器 / 优化 / 目标文件（target.cpp）、工具链：找 clang、编运行时、链接（toolchain.cpp）。
// 进程内跑 clang、和 C 互通在 cinterop/；文件多了再把 codegen 和 backend 分开（docs/compiler.md 第 1 节）。
#pragma once

#include "sema/hir.h"

#include <llvm/ADT/SmallVector.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/Target/TargetMachine.h>

namespace bs {

// 生成的 C main 跑什么：程序的 main、测试表（basalt test）、基准表（basalt bench）
enum class Entry : u8 { program, tests, benches };

struct CodegenOptions {
    bool release = false;    // release 档：-O2、不留 debug 档的检查（除以 0 照查）、溢出标 nsw / nuw
    bool debug_info = true;  // 调试信息指向 .bsl
    Entry entry = Entry::program;
    Sanitizer sanitize = Sanitizer::none; // 定义的函数标 sanitize_address / sanitize_thread，管线末尾加对应的 pass
};

// ---------------------------------------------------------------- emit_ir.cpp

// 程序里的一个模块（p.modules[module]，一个 .bsl 文件）生成一个 LLVM 模块：定义它自己的函数和全局变量，
// 用到的别的模块的声明成外部的；main 在它里面时加上 C 的 main 入口。只读 p 和 sources：不同的模块可以在不同的线程里生成
std::unique_ptr<llvm::Module> emit_module(const hir::Program &p, const Sources &sources, llvm::LLVMContext &ctx, llvm::TargetMachine &tm,
                                          const CodegenOptions &o, unsigned module);

// ---------------------------------------------------------------- target.cpp

const char *target_triple();
void init_llvm(); // 进程开头调一次：x86 目标
std::unique_ptr<llvm::TargetMachine> make_target_machine(bool release, std::string *error);
// 生成的 IR 先过校验：生成器的 bug 在这里变成一条报错，不会带进后端里崩
bool verify_module(llvm::Module &m, std::string *why);
void optimize_module(llvm::Module &m, llvm::TargetMachine &tm, const CodegenOptions &o);
// “优化完再过一遍 -O2”的自查（llvm.md 第 7 节）：在一份拷贝上再跑 O2，还能再省 10% 以上的函数列出来（前后的指令数），没有时为空。
// 变小说明生成的 IR 有 O2 一遍收拾不完的写法，要查生成器
std::string o2_again(const llvm::Module &m, llvm::TargetMachine &tm);
bool emit_object(llvm::Module &m, llvm::TargetMachine &tm, llvm::SmallVectorImpl<char> &out);

// ---------------------------------------------------------------- toolchain.cpp

struct Toolchain {
    std::string clang;   // 工具链里的 clang：进程内编 C 时 driver 按它的位置找 sysroot、资源目录；链接也用它
    std::string runtime; // runtime/ 目录（basalt_rt.c）
    std::string error;   // 找不到时的说明
    bool ok() const { return error.empty(); }
};
Toolchain find_toolchain(const char *argv0);
// 运行时编成目标文件（按内容缓存在 cache_dir）；返回目标文件的路径
bool runtime_objects(const Toolchain &tc, bool release, const std::string &cache_dir, std::vector<std::string> &out, std::string *error,
                     Sanitizer sanitize = Sanitizer::none);
// 消毒器给 clang 的参数（编 C 和链接都加）；没有是空
const char *sanitize_flag(Sanitizer s);
// clang driver + lld 链出可执行文件（Windows 出 PDB）
bool link_exe(const Toolchain &tc, const std::vector<std::string> &objs, const std::string &exe, std::string *output, const std::vector<std::string> &extra = {});
std::string exe_suffix();
// 起一个程序、等它结束（timeout_s > 0 时超时就杀掉），返回退出码；起不来 -1，超时 / 崩溃 -2，err 里是原因。
// 几个线程同时用是安全的（ExecuteAndWait 带超时时不是：Unix 上靠进程级的 alarm）
int run_process(llvm::StringRef program, llvm::ArrayRef<llvm::StringRef> args, llvm::ArrayRef<std::optional<llvm::StringRef>> redirects,
                unsigned timeout_s, std::string *err);

} // namespace bs
