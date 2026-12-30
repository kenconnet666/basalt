// C++ 的薄层（docs/compiler.md 第 1 节；用户 2026-12-12 定删掉 C++ 版的前端、检查器、后端，只留这层）：
// llvm-c 没有的几样包成 C 函数（native/basalt.h 的“LLVM 的补充”），自举的编译器（selfhost/llvm/emit.bsl 的 Ext）经 basalt.dll / libbasalt.so 调；
// Linux 上这个库还静态链着 LLVM、露出自举的编译器要的 llvm-c 函数（llvm_c_symbols.txt）。
// 这个头文件是这几个文件之间的：ext.cpp（C 入口）、passes.cpp（备注、模糊测试插桩、ThinLTO 的 bitcode）、coverage.cpp、hot.cpp。
#pragma once

#include <llvm/ADT/STLFunctionalExtras.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/IR/DiagnosticHandler.h>
#include <llvm/IR/Module.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/Transforms/Utils/Instrumentation.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <set>
#include <string>
#include <vector>

namespace clang { class CompilerInstance; }

namespace bs {

using u8 = uint8_t;
using u32 = uint32_t;
using u64 = uint64_t;

// ---------------------------------------------------------------- passes.cpp

// 优化备注（llvm.md 第 5 节）：O2 里内联、向量化、循环展开说做了 / 没做什么、为什么，位置是调试信息里的 .bsl
struct Remark {
    enum class Kind : u8 { passed, missed, analysis } kind = Kind::missed;
    std::string pass;    // inline、loop-vectorize、slp-vectorizer、loop-unroll
    std::string file;    // 调试信息里的路径（就是 .bsl 的）
    u32 line = 0, col = 0; // 从 1 数
    std::string message;
};
using RemarkSink = std::function<void(Remark)>; // 几个模块在几个线程里同时优化：接的一方自己加锁
using ErrorSink = std::function<void(int severity, const std::string &message)>; // 0 错、1 警告

// 模块的 context 上的诊断处理：备注给 remark（空的不收），错和警告给 error（空的照 LLVM 默认的处理）
std::unique_ptr<llvm::DiagnosticHandler> diagnostic_handler(RemarkSink remark, ErrorSink error);
// ThinLTO 的“目标文件”：带模块摘要的 bitcode（同 clang -flto=thin -c 出的）
void emit_bitcode(llvm::Module &m, llvm::SmallVectorImpl<char> &out);
// basalt fuzz：libFuzzer 要的插桩（同 clang 的 -fsanitize=fuzzer）
llvm::SanitizerCoverageOptions fuzzer_coverage(const llvm::Triple &tt);

// ---------------------------------------------------------------- coverage.cpp

// 一个函数的覆盖率计数（生成时插计数记下）：第 counter 个计数管 file 里 [line1:col1, line2:col2) 这段代码。
// 一个函数的区域可以在几个文件里（别的文件的 inline fn 贴进来的代码）；同一段代码在几个函数里都有时，报告里的次数是加起来的
struct CoverageRegion {
    u32 counter, file, line1, col1, line2, col2;
    u32 false_counter = ~0u; // 不是 ~0u 时是分支区域：counter 数条件为真、false_counter 数为假（按分支的覆盖率）
    bool is_branch() const { return false_counter != ~0u; }
};
struct CoverageFunction {
    std::string name; // 计数认的名字（LLVM 函数名）
    u32 file = 0;     // 函数写在哪个文件里
    u64 hash = 0;     // 按区域算的：和计数里的一样，改了代码对不上旧的计数
    u32 counters = 0;
    std::vector<CoverageRegion> regions;
};
// 覆盖映射里的文件名：绝对路径、斜杠统一成 /（写映射和出报告用同一个）
std::string coverage_path(llvm::StringRef p);
// 一个模块里插了计数的函数写成 LLVM 的覆盖映射（__llvm_covfun / __llvm_covmap）；path_of：区域里的文件编号 → 源文件的路径
void emit_coverage_map(llvm::Module &m, const std::vector<CoverageFunction> &fns, llvm::function_ref<std::string(u32)> path_of);
// 几个 .profraw / .profdata 合并成一个索引过的 .profdata（同 llvm-profdata merge）：覆盖率的报告、PGO 用
bool merge_profiles(const std::vector<std::string> &inputs, const std::string &out, std::string *err, std::string *warning = nullptr);
// 跑完插了计数的程序：合并 profraw（旁边留 .profdata）、读 exe 里的映射，按行打印 files（coverage_path）的覆盖、
// 没跑到的行，旁边写 .lcov（编辑器、LSP 标没跑到的行）
bool coverage_report(const std::string &exe, const std::string &profraw, const std::vector<std::string> &files, llvm::raw_ostream &out,
                     std::string *err);

// ---------------------------------------------------------------- hot.cpp

// basalt run --hot（syntax.md 第 20 节）：优化完先 prepare；每个外部可见函数的指纹和模块的样子；模块改成补丁（只留 keep 里的）
void hot_prepare(llvm::Module &m);
std::string hot_fingerprints(llvm::Module &m);
void hot_make_patch(llvm::Module &m, const std::set<std::string> &keep);

// ---------------------------------------------------------------- ast.cpp

// clang 的语法树写成紧凑的一段字节（basalt translate-c）；only 不空时只写名字这样开头的顶层声明
struct AstRequest {
    std::string only, tree;
};
bool write_ast(clang::CompilerInstance &ci, AstRequest &want);

} // namespace bs
