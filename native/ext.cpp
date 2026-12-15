// C 入口（include/basalt.h 的“LLVM 的补充”）：llvm-c 没有的几样包成 C 函数，自举的编译器（selfhost/codegen/emit.bsl 的 Ext）按名字取。模块经 llvm-c 的句柄传进来：Windows 上自举的编译器载的 libLLVM-<版本>.dll 就是 basalt.dll 链的那个，
// Linux 上 LLVM 静态链在 libbasalt.so 里、两边取的是同一份——一个进程里只有一份 LLVM，句柄能直接 unwrap
#include "basalt.h"

#include "native.h"

#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/SmallVectorMemoryBuffer.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/Transforms/Instrumentation/InstrProfiling.h>
#include <llvm/Transforms/Instrumentation/PGOInstrumentation.h>
#include <llvm/Transforms/Instrumentation/SanitizerCoverage.h>

#include <cstdlib>
#include <cstring>
#include <mutex>

namespace {

llvm::Module &module_of(void *m) {
    return *llvm::unwrap(static_cast<LLVMModuleRef>(m));
}

// 一个模块过一遍 mpm（不要目标机器的 pass：插桩、降计数）
void run_module(llvm::Module &m, llvm::ModulePassManager &mpm) {
    llvm::LoopAnalysisManager lam;
    llvm::FunctionAnalysisManager fam;
    llvm::CGSCCAnalysisManager cgam;
    llvm::ModuleAnalysisManager mam;
    llvm::PassBuilder pb;
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);
    mpm.run(m, mam);
}

char *dup(const std::string &s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    std::memcpy(p, s.c_str(), s.size() + 1);
    return p;
}

} // namespace

extern "C" {

BASALT_API void bs_free(char *p) { std::free(p); }

// 出目标文件，同 llvm-c 的 LLVMTargetMachineEmitToMemoryBuffer（设数据布局、搭代码生成的管线、跑），只是搭管线这一步在 LLVM 的读写锁是
// libc++ 的 shared_mutex 时（Windows 上我们用 llvm-mingw 编的 LLVM）串起来：
// 搭管线（addPassesToEmitFile）每加一个 pass 都要查全局的 PassRegistry，每查一次拿一次它的读锁（sys::SmartRWMutex，就是 std::shared_mutex）。
// llvm-mingw 的 libc++ 里 shared_mutex 是互斥锁 + 条件变量拼的（libcxx/src/shared_mutex.cpp），lock_shared / unlock_shared 各要独占一下内部的互斥锁：
// 几十个线程同时搭管线就排着队（2026-12-14 VTune 量的：99 个模块、36 个线程，这把锁上阻塞 1.2 万次、合计 3.7 s，98% 在搭管线里；
// 每个模块出目标文件的中位数从 4 个线程时的 7 ms 变成 36 ms）。整个搭管线拿一把锁，里面的读锁就没人抢（没人抢时很便宜），跑还是并行。
// 读写锁读和读不互斥的不串（串了反而慢：每个模块搭管线约 1 ms，一百个模块排成一队）：Linux 的 LLVM 是 libstdc++ 编的（shared_mutex 是
// pthread_rwlock，2026-12-14 查过 libbasalt.so 的依赖；36 个线程时每个模块出目标文件 1.2 ms），macOS 上 LLVM 自己不用 shared_mutex
// （RWMutex.h 在 __APPLE__ 上打开 LLVM_USE_RW_MUTEX_IMPL，直接用 pthread_rwlock）
BASALT_API void *bs_llvm_emit_object(void *target_machine, void *module, char **error) {
    auto *tm = reinterpret_cast<llvm::TargetMachine *>(target_machine);
    llvm::Module &m = module_of(module);
    m.setDataLayout(tm->createDataLayout());
    llvm::SmallVector<char, 0> out;
    llvm::raw_svector_ostream os(out);
    llvm::legacy::PassManager pm;
    bool unsupported;
    {
#if defined(_LIBCPP_VERSION) && !defined(__APPLE__)
        static std::mutex building;
        std::lock_guard<std::mutex> g(building);
#endif
        unsupported = tm->addPassesToEmitFile(pm, os, nullptr, llvm::CodeGenFileType::ObjectFile);
    }
    if (unsupported) {
        if (error) *error = dup("TargetMachine can't emit a file of this type");
        return nullptr;
    }
    pm.run(m);
    return llvm::wrap(std::make_unique<llvm::SmallVectorMemoryBuffer>(std::move(out), "object", false).release());
}

BASALT_API void *bs_llvm_thin_bitcode(void *module) {
    llvm::SmallVector<char, 0> out;
    bs::emit_bitcode(module_of(module), out);
    return llvm::wrap(llvm::MemoryBuffer::getMemBufferCopy(llvm::StringRef(out.data(), out.size())).release());
}

BASALT_API void bs_llvm_remarks(void *module, bs_remark_sink sink, void *user) {
    llvm::LLVMContext &ctx = module_of(module).getContext();
    if (!sink) {
        ctx.setDiagnosticHandler(std::make_unique<llvm::DiagnosticHandler>());
        return;
    }
    ctx.setDiagnosticHandler(bs::remark_handler([sink, user](bs::Remark r) {
        sink(user, (int)r.kind, r.pass.c_str(), r.file.c_str(), r.line, r.col, r.message.c_str());
    }));
}

BASALT_API int bs_time_trace_begin(unsigned granularity_us, const char *process) {
    if (llvm::timeTraceProfilerEnabled()) return 0;
    llvm::timeTraceProfilerInitialize(granularity_us, process ? process : "basalt");
    return 1;
}

BASALT_API void bs_time_trace_scope_begin(const char *name, const char *detail) {
    if (llvm::timeTraceProfilerEnabled()) llvm::timeTraceProfilerBegin(name, detail ? detail : "");
}

BASALT_API void bs_time_trace_scope_end(void) {
    if (llvm::timeTraceProfilerEnabled()) llvm::timeTraceProfilerEnd();
}

BASALT_API void bs_time_trace_thread_end(void) {
    if (llvm::timeTraceProfilerEnabled()) llvm::timeTraceProfilerFinishThread();
}

BASALT_API int bs_time_trace_write(const char *path) {
    if (!llvm::timeTraceProfilerEnabled()) return 1;
    llvm::Error e = llvm::timeTraceProfilerWrite(path, path);
    llvm::timeTraceProfilerCleanup();
    if (e) {
        llvm::consumeError(std::move(e));
        return 1;
    }
    return 0;
}

BASALT_API void bs_llvm_fuzzer_coverage(void *module) {
    llvm::Module &m = module_of(module);
    llvm::ModulePassManager mpm;
    mpm.addPass(llvm::SanitizerCoveragePass(bs::fuzzer_coverage(llvm::Triple(m.getTargetTriple()))));
    run_module(m, mpm);
}

BASALT_API void bs_llvm_coverage(void *module, const bs_cov_function *fns, size_t n, const char *const *files, size_t file_count, const char *profraw) {
    llvm::Module &m = module_of(module);
    std::vector<bs::CoverageFunction> list;
    for (size_t i = 0; i < n; i++) {
        bs::CoverageFunction f;
        f.name.assign(fns[i].name, fns[i].name_len);
        f.file = fns[i].file;
        f.hash = fns[i].hash;
        for (size_t k = 0; k < fns[i].region_count; k++) {
            const bs_cov_region &r = fns[i].regions[k];
            f.regions.push_back(bs::CoverageRegion{r.counter, r.file, r.line1, r.col1, r.line2, r.col2, r.false_counter});
        }
        list.push_back(std::move(f));
    }
    bs::emit_coverage_map(m, list, [&](uint32_t file) { return file < file_count ? std::string(files[file]) : std::string(); });
    // 降计数：同 C++ 版的后端（clang 的 -fprofile-instr-generate）在管线开头做，这里在优化以前
    llvm::InstrProfOptions po;
    po.InstrProfileOutput = profraw;
    llvm::ModulePassManager mpm;
    mpm.addPass(llvm::InstrProfilingLoweringPass(po, false));
    run_module(m, mpm);
}

// PGO（build.md 第 4.6 节）：同 clang 的 -fprofile-generate / -fprofile-use（IR 层的 PGO）。插桩和用数据都在优化以前、同一份没优化的 IR 上做，
// 函数的名字和 CFG 的校验和对得上；插桩的计数降成计数器，程序退出时写进 profraw（compiler-rt 的写法，可以带 %p / %m）
BASALT_API void bs_llvm_pgo_generate(void *module, const char *profraw) {
    llvm::ModulePassManager mpm;
    mpm.addPass(llvm::PGOInstrumentationGen());
    llvm::InstrProfOptions po;
    po.InstrProfileOutput = profraw;
    mpm.addPass(llvm::InstrProfilingLoweringPass(po, false));
    run_module(module_of(module), mpm);
}

// 按 .profdata 给分支标 !prof、函数标冷热（函数改了、对不上的跳过，LLVM 发警告的诊断）。文件名直接给 pass：
// 文本管线的 pgo-instr-use 只能经全局的命令行选项拿文件名，常驻进程里几个构建同时跑会串
BASALT_API void bs_llvm_pgo_use(void *module, const char *profdata) {
    llvm::ModulePassManager mpm;
    mpm.addPass(llvm::PGOInstrumentationUse(profdata));
    run_module(module_of(module), mpm);
}

BASALT_API int bs_pgo_merge(const char *const *inputs, size_t n, const char *out, char **error) {
    std::string err;
    if (bs::merge_profiles(std::vector<std::string>(inputs, inputs + n), out, &err)) return 0;
    if (error) *error = dup(err);
    return 1;
}

BASALT_API char *bs_coverage_report(const char *exe, const char *profraw, const char *const *files, size_t n, char **error) {
    std::vector<std::string> list(files, files + n);
    std::string out, err;
    llvm::raw_string_ostream os(out);
    if (!bs::coverage_report(exe, profraw, list, os, &err)) {
        if (error) *error = dup(err);
        return nullptr;
    }
    return dup(out);
}

BASALT_API void bs_hot_prepare(void *module) {
    bs::hot_prepare(module_of(module));
}

BASALT_API char *bs_hot_fingerprints(void *module) {
    return dup(bs::hot_fingerprints(module_of(module)));
}

BASALT_API void bs_hot_make_patch(void *module, const char *keep) {
    std::set<std::string> names;
    for (llvm::StringRef rest = keep; !rest.empty();) {
        auto [line, tail] = rest.split('\n');
        if (!line.empty()) names.insert(line.str());
        rest = tail;
    }
    bs::hot_make_patch(module_of(module), names);
}

} // extern "C"
