// 后端：HIR → LLVM IR（emit_ir.cpp）、目标机器 / 优化 / 目标文件（target.cpp）、工具链：找 clang、编运行时、链接（toolchain.cpp）。
// 进程内跑 clang、和 C 互通在 cinterop/；文件多了再把 codegen 和 backend 分开（docs/compiler.md 第 1 节）。
#pragma once

#include "sema/hir.h"

#include <llvm/ADT/SmallVector.h>
#include <llvm/IR/DiagnosticHandler.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/Support/Program.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Transforms/Utils/Instrumentation.h>

#include <functional>
#include <set>

namespace bs {

// 生成的入口跑什么：程序的 main、测试表（basalt test）、基准表（basalt bench）、一个模糊测试块（basalt fuzz：
// 没有 main，生成 libFuzzer 要的 LLVMFuzzerTestOneInput）
enum class Entry : u8 { program, tests, benches, fuzz };

// 优化备注（llvm.md 第 5 节）：O2 里内联、向量化、循环展开说做了 / 没做什么、为什么，位置是调试信息里的 .bsl
struct Remark {
    enum class Kind : u8 { passed, missed, analysis } kind = Kind::missed;
    std::string pass;    // inline、loop-vectorize、slp-vectorizer、loop-unroll
    std::string file;    // 调试信息里的路径（就是 .bsl 的）
    u32 line = 0, col = 0; // 从 1 数
    std::string message;
};
using RemarkSink = std::function<void(Remark)>; // 几个模块在几个线程里同时优化：接的一方自己加锁

struct CodegenOptions {
    bool release = false;    // release 档：-O2、不留 debug 档的检查（除以 0 照查）、溢出标 nsw / nuw
    bool debug_info = true;  // 调试信息指向 .bsl
    Entry entry = Entry::program;
    Sanitizer sanitize = Sanitizer::none; // 定义的函数标 sanitize_address / sanitize_thread，管线末尾加对应的 pass
    // --coverage：插覆盖率计数的源文件（Sources 的编号；用户自己的包，std 和下载的包不插），空指针是不插；
    // profile 是程序退出时计数写到哪（.profraw，环境变量 LLVM_PROFILE_FILE 能改）
    const std::set<u32> *coverage = nullptr;
    std::string profile;
    // basalt fuzz：跑哪个模糊测试块（Program::tests 的下标）；所有模块加 SanitizerCoverage（libFuzzer 要的插桩）
    unsigned fuzz_target = 0;
    // basalt run --hot（syntax.md 第 20 节）：定义的函数入口前留 16 字节、入口留 2 字节的空指令（热重载线程改成跳到补丁），
    // 函数和全局变量都是外部可见的（补丁按名字引用程序里没改的函数和原地的全局变量）
    bool hot = false;
    // 不为空时收优化备注（basalt build --release --remarks、LSP）；只收有位置的
    RemarkSink remarks;
    // release 档交给 lld 做 ThinLTO（llvm.md 第 5 节）：优化只跑 pre-link 的管线，出带摘要的 bitcode（emit_bitcode），
    // 链接时 lld 认出 bitcode 自己跨模块优化（std 里不是泛型的函数也能内联进来）
    bool thin_lto = false;
};

// ---------------------------------------------------------------- emit_ir.cpp

// 程序里的一个模块（p.modules[module]，一个 .bsl 文件）生成一个 LLVM 模块：定义它自己的函数和全局变量，
// 用到的别的模块的声明成外部的；main 在它里面时加上 C 的 main 入口。只读 p 和 sources：不同的模块可以在不同的线程里生成
std::unique_ptr<llvm::Module> emit_module(const hir::Program &p, const Sources &sources, llvm::LLVMContext &ctx, llvm::TargetMachine &tm,
                                          const CodegenOptions &o, unsigned module);

// ---------------------------------------------------------------- coverage.cpp

// 一个函数的覆盖率计数（emit_ir 插计数时记下）：第 counter 个计数管 file 里 [line1:col1, line2:col2) 这段代码。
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
// 跑完插了计数的程序：合并 profraw（旁边留 .profdata）、读 exe 里的映射，按行打印 files（coverage_path）的覆盖、
// 没跑到的行，旁边写 .lcov（编辑器、LSP 标没跑到的行）
bool coverage_report(const std::string &exe, const std::string &profraw, const std::vector<std::string> &files, llvm::raw_ostream &out,
                     std::string *err);

// ---------------------------------------------------------------- target.cpp

const char *target_triple();
const char *target_cpu(); // x86-64-v3（Broadwell 的 AVX2，AGENTS.md）；也标在每个函数上（LTO 的后端在 lld 里，靠函数属性定指令集）
void init_llvm(); // 注册 x86 目标（只做一次，几处调都行）：要生成代码以前调
std::unique_ptr<llvm::TargetMachine> make_target_machine(bool release, std::string *error);
// 生成的 IR 先过校验：生成器的 bug 在这里变成一条报错，不会带进后端里崩
bool verify_module(llvm::Module &m, std::string *why);
void optimize_module(llvm::Module &m, llvm::TargetMachine &tm, const CodegenOptions &o);
// 收优化备注的诊断处理（装到模块的 context 上；optimize_module 收 o.remarks 时用它，自举的后端经 bs_llvm_remarks 用它）
std::unique_ptr<llvm::DiagnosticHandler> remark_handler(RemarkSink sink);
// “优化完再过一遍 -O2”的自查（llvm.md 第 7 节）：在一份拷贝上再跑 O2，还能再省 10% 以上的函数列出来（前后的指令数），没有时为空。
// 变小说明生成的 IR 有 O2 一遍收拾不完的写法，要查生成器
std::string o2_again(const llvm::Module &m, llvm::TargetMachine &tm);
bool emit_object(llvm::Module &m, llvm::TargetMachine &tm, llvm::SmallVectorImpl<char> &out);
// ThinLTO 的“目标文件”：带模块摘要的 bitcode（同 clang -flto=thin -c 出的）
void emit_bitcode(llvm::Module &m, llvm::SmallVectorImpl<char> &out);
// basalt fuzz：libFuzzer 要的插桩（同 clang 的 -fsanitize=fuzzer）；自举的后端经 C 接口（capi/llvm.cpp）用同一份
llvm::SanitizerCoverageOptions fuzzer_coverage(const llvm::Triple &tt);

// ---------------------------------------------------------------- toolchain.cpp

struct Toolchain {
    std::string clang;   // 工具链里的 clang：进程内编 C 时 driver 按它的位置找 sysroot、资源目录；链接也用它
    std::string runtime; // runtime/ 目录（basalt_rt.c）
    std::string error;   // 找不到时的说明
    bool ok() const { return error.empty(); }
};
Toolchain find_toolchain(const char *argv0);
// 从 dir 往上找 runtime/、按 dir 找工具链（C 接口用：库被别的程序载进来，按库所在的目录找）
Toolchain find_toolchain_in(const std::string &dir);
// 跑编出来的程序以前：编译器的 C 接口库在旁边时设 BASALT_LIB；工具链的 bin/ 接到 PATH 末尾（消毒器的运行时在 PATH 里找 llvm-symbolizer 把地址翻成 .bsl 的行；
// 接在末尾，不遮住用户自己的同名工具）
void add_toolchain_to_path(const Toolchain &tc);
// 运行时编成目标文件（按内容缓存在 cache_dir）；返回目标文件的路径
// hot：basalt run --hot 的程序（编进热重载的线程，BS_HOT）
bool runtime_objects(const Toolchain &tc, const std::string &cache_dir, std::vector<std::string> &out, std::string *error,
                     Sanitizer sanitize = Sanitizer::none, bool hot = false);
// 消毒器给 clang 的参数（编 C 和链接都加）；没有是空
const char *sanitize_flag(Sanitizer s);
// --profile：Tracy 的客户端（runtime/third_party/tracy，TRACY_ENABLE）编成目标文件（按内容缓存）、要加的链接参数
bool profiler_objects(const Toolchain &tc, const std::string &cache_dir, std::vector<std::string> &objs, std::vector<std::string> &link, std::string *error);
// basalt fuzz 链上 libFuzzer 的参数（Linux 是 -fsanitize=fuzzer；mingw 的驱动不认，直接链工具链里的库）
std::vector<std::string> fuzzer_link_args(const Toolchain &tc);
// clang driver + lld 链出可执行文件（Windows 出 PDB）
bool link_exe(const Toolchain &tc, const std::vector<std::string> &objs, const std::string &exe, std::string *output, const std::vector<std::string> &extra = {});
std::string exe_suffix();
// 起一个程序、等它结束（timeout_s > 0 时超时就杀掉），返回退出码；起不来 -1，超时 / 崩溃 -2，err 里是原因。
// 几个线程同时用是安全的（ExecuteAndWait 带超时时不是：Unix 上靠进程级的 alarm）
int run_process(llvm::StringRef program, llvm::ArrayRef<llvm::StringRef> args, llvm::ArrayRef<std::optional<llvm::StringRef>> redirects,
                unsigned timeout_s, std::string *err);
// 起一个程序不等它（热重载的会话：程序跑着、编译器一边打补丁）；继承这个进程的环境和标准输入输出。
// poll_process 看它结束没有：没结束是 nullopt，结束了是退出码（崩了是 -2，err 里是原因）
struct ChildProcess {
    llvm::sys::ProcessInfo pi;
};
bool start_process(llvm::StringRef program, llvm::ArrayRef<llvm::StringRef> args, ChildProcess &out, std::string *err,
                   llvm::ArrayRef<std::optional<llvm::StringRef>> redirects = {});
std::optional<int> poll_process(ChildProcess &c, std::string *err);
void kill_process(ChildProcess &c);

} // namespace bs
