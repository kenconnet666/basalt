/* basalt 的 C++ 薄层的 C 接口（docs/compiler.md 第 1 节；用户 2026-12-12 定删掉 C++ 版的前端、检查器、后端，只留这层）：
   用 basalt 写的编译器（selfhost/llvm/emit.bsl 的 Ext）经 llvm-c 生成代码，llvm-c 没有的几样在这里（实现在 native/）。
   库是 basalt.dll（Windows）/ libbasalt.so（Linux），在 basalt 可执行文件旁边；返回的 char * 都是新分配的，用 bs_free 放 */
#ifndef BASALT_H
#define BASALT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#  if defined(BASALT_BUILDING_LIB)
#    define BASALT_API __declspec(dllexport)
#  else
#    define BASALT_API __declspec(dllimport)
#  endif
#else
#  define BASALT_API __attribute__((visibility("default")))
#endif

BASALT_API void bs_free(char *p);

/* ---------------------------------------------------------------- LLVM 的补充
   module 是 LLVMModuleRef，返回的 void * 是 LLVMMemoryBufferRef（用 LLVMDisposeMemoryBuffer 放）；进程里的 LLVM 和库链的是同一份
   （Windows 上 libLLVM-<版本>.dll，Linux 上静态链在 libbasalt.so 里） */

/* ThinLTO 的“目标文件”：带模块摘要（和模块哈希）的 bitcode，同 clang -flto=thin -c；模块先跑过 thinlto-pre-link 的管线 */
BASALT_API void *bs_llvm_thin_bitcode(void *module);
/* basalt fuzz：给模块加 libFuzzer 要的 SanitizerCoverage（边的 8 位计数、PC 表、间接调用、比较的两边，Linux 上记栈深；同 clang 的 -fsanitize=fuzzer）；
   放在优化管线的后面跑 */
BASALT_API void bs_llvm_fuzzer_coverage(void *module);

/* --coverage：一个区域（行、列从 1 数；file 是 files 的下标）；false_counter 不是 0xffffffff 时是分支区域：counter 数条件为真、false_counter 数为假 */
typedef struct bs_cov_region {
    unsigned counter, false_counter, file, line1, col1, line2, col2;
} bs_cov_region;
/* 插了计数的一个函数：name 是计数认的名字（LLVM 的函数名），hash 和 llvm.instrprof.increment 里给的一样 */
typedef struct bs_cov_function {
    const char *name;
    size_t name_len;
    unsigned long long hash;
    unsigned file;
    const bs_cov_region *regions;
    size_t region_count;
} bs_cov_function;
/* 生成完、优化以前：函数写成覆盖映射（每个函数一条 __llvm_covfun、模块一条 __llvm_covmap），llvm.instrprof.increment 降成计数器，
   程序退出时写进 profraw（绝对路径）；没有函数时只降计数 */
BASALT_API void bs_llvm_coverage(void *module, const bs_cov_function *fns, size_t n, const char *const *files, size_t file_count, const char *profraw);
/* 跑完插了计数的程序：合并 profraw（旁边留 .profdata）、读 exe 里的映射，按行报告 files 的覆盖、没跑到的行和分支，旁边写 .lcov；
   返回报告（bs_free 放）；出错时返回 null，*error 是说明（bs_free 放） */
BASALT_API char *bs_coverage_report(const char *exe, const char *profraw, const char *const *files, size_t n, char **error);

/* PGO（同 clang 的 -fprofile-generate / -fprofile-use）：生成完、优化以前调。generate 插计数、降成计数器，程序退出时写 profraw
   （可以带 %p 进程号 / %m）；use 按 .profdata 给分支标权重、函数标冷热；merge 把几个 .profraw / .profdata 合并成 out，
   出错时返回非 0、*error 是说明（bs_free 放） */
BASALT_API void bs_llvm_pgo_generate(void *module, const char *profraw);
BASALT_API void bs_llvm_pgo_use(void *module, const char *profdata);
BASALT_API int bs_pgo_merge(const char *const *inputs, size_t n, const char *out, char **error);

/* 优化备注（LSP 收、@vectorize(.require) 查没做成的）：给模块的 context 装上收备注的处理，之后优化这个模块时一条调一次 sink
   （只收对写代码的人有用的几个 pass：没做的 inline、loop-vectorize、slp-vectorizer、loop-unroll）。
   kind：0 做了、1 没做、2 分析；file 是调试信息里的路径，行列从 1 数；字符串只在调用里有效。sink 为 null 时换回默认的处理。
   几个模块在几个线程里优化：各自的 context 各装各的，sink 自己加锁 */
typedef void (*bs_remark_sink)(void *user, int kind, const char *pass, const char *file, unsigned line, unsigned col, const char *message);
// LLVM 报的错和警告（后端、内联汇编的操作数和汇编）：severity 0 是错、1 是警告；message 带位置（<inline asm>:1:2: …）
typedef void (*bs_error_sink)(void *user, int severity, const char *message);
// 模块的 context 上的诊断处理：remark 不为空时收优化备注，error 收错和警告——不再印到进程的 stderr（常驻进程里没人看得见）、
// 也不当作没事（2026-12-17：AArch64 不认的内联汇编修饰被跳过、构建照样成功）。两个都为空时换回 LLVM 默认的处理
BASALT_API void bs_llvm_diagnostics(void *module, bs_remark_sink remark, bs_error_sink error, void *user);

/* --time-trace（同 clang 的 -ftime-trace）：LLVM 的 time trace 只有 C++ 接口，包在这里。每个要记的线程先调 time_trace_begin
   （granularity 微秒：短于它的段不记），scope_begin / scope_end 成对地记一段（detail 可以是 null；优化管线里的每个 pass 自己会记），
   工作线程退出前调 time_trace_thread_end；最后在主线程上 time_trace_write 把所有线程的写成 Chrome / Perfetto 看的 JSON（0 是成功）并收尾 */
BASALT_API int bs_time_trace_begin(unsigned granularity_us, const char *process); /* 1：这个线程是这次开始记的（它要调 thread_end） */
BASALT_API void bs_time_trace_scope_begin(const char *name, const char *detail);
BASALT_API void bs_time_trace_scope_end(void);
BASALT_API void bs_time_trace_thread_end(void);
BASALT_API int bs_time_trace_write(const char *path);

/* run --hot（按函数打补丁的热重载）：模块优化完先 prepare（Windows 上线程局部变量的取地址函数、私有常量按内容起名）；
   fingerprints 给每个外部可见函数的指纹和模块的样子（一行一个 "fn\t名字\t指纹"、"var\t名字\t样子"、"struct\t名字\t样子"，bs_free 放）；
   make_patch 把模块改成补丁：留下 keep 里的函数（一行一个名字），别的函数、可变的全局变量引用 exe 里的，常量抄一份 */
BASALT_API void bs_hot_prepare(void *module);
BASALT_API char *bs_hot_fingerprints(void *module);
BASALT_API void bs_hot_make_patch(void *module, const char *keep);

/* 进程内的 lld（native/lld.cpp）：argv 同 lld 进程的命令行（argv[0] 定风格：ld.lld 是 ELF、加 -m i386pep 这类是 MinGW，ld64.lld 是 Mach-O），
   lld 打的输出放进 *output（bs_free 放），返回退出码；*can_run_again 是 0 时 lld 的全局状态坏了，这个进程别再调。
   同时只链一个（里面加锁：bs_clang_main 经驱动链接时也调它）。只编了宿主的风格；库里没编进 lld、或者不是宿主的风格时返回 -1（调的人照旧起 lld 进程） */
BASALT_API int bs_lld_link(int argc, const char *const *argv, char **output, int *can_run_again);

/* 进程内的 clang（native/clang.cpp）：argv 同 clang 进程的命令行，argv[0] 是工具链里 clang 的路径（资源目录、mingw / sysroot 照它找）。
   诊断和 -print-file-name / -print-libgcc-file-name 的结果放进 *output（bs_free 放），返回退出码；同时只跑一个（里面加锁）。
   cc1 在本进程里跑，链接那步是 lld 的转给 bs_lld_link，别的步骤（cc1as、系统的链接器）起进程。库里没编进 clang 时返回 -1（调的人照旧起 clang 进程） */
BASALT_API int bs_clang_main(int argc, const char *const *argv, char **output);
/* 同上，不编，把语法树写成紧凑的一段字节给 tree（格式在 ast.cpp；basalt translate-c 读）；only 不是空的时只写名字这样开头的顶层声明。
   有错时也给得出能给的那部分 */
BASALT_API int bs_clang_ast(int argc, const char *const *argv, const char *only, char **tree, size_t *size, char **output);

#ifdef __cplusplus
}
#endif

#endif /* BASALT_H */
