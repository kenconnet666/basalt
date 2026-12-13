// 目标机器、优化管线、出目标文件（做法和数字见 docs/daemon.md 第 2.2 节）。
#include "codegen/codegen.h"

#include "test.h"

#include <llvm/AsmParser/Parser.h>
#include <llvm/Bitcode/BitcodeWriterPass.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Transforms/Utils/Cloning.h>
#include <llvm/IR/Verifier.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Passes/StandardInstrumentations.h>
#include <llvm/Support/TimeProfiler.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/Transforms/IPO/GlobalDCE.h>
#include <llvm/Transforms/Instrumentation/AddressSanitizer.h>
#include <llvm/Transforms/Instrumentation/InstrProfiling.h>
#include <llvm/Transforms/Instrumentation/SanitizerCoverage.h>
#include <llvm/Transforms/Instrumentation/ThreadSanitizer.h>
#include <mutex>

namespace bs {

const char *target_triple() {
#ifdef _WIN32
    return "x86_64-w64-windows-gnu";
#else
    return "x86_64-linux-gnu";
#endif
}

const char *target_cpu() { return "x86-64-v3"; }

void init_llvm() {
    static std::once_flag once; // 可执行文件的 main、C 接口的库（bs_session_new）都调：只做一次
    std::call_once(once, [] {
        LLVMInitializeX86TargetInfo();
        LLVMInitializeX86Target();
        LLVMInitializeX86TargetMC();
        LLVMInitializeX86AsmPrinter();
        LLVMInitializeX86AsmParser();
    });
}

std::unique_ptr<llvm::TargetMachine> make_target_machine(bool release, std::string *error) {
    // 先 normalize：Triple 按位置解析，x86_64-linux-gnu 的第二段当成 vendor、OS 成了 unknown
    // （ASan 因此没用 Linux 的影子偏移，第八批踩过）；clang 驱动的 --target 自己会 normalize
    llvm::Triple tt(llvm::Triple::normalize(target_triple()));
    std::string err;
    const llvm::Target *t = llvm::TargetRegistry::lookupTarget(tt, err);
    if (!t) {
        if (error) *error = err;
        return nullptr;
    }
    llvm::TargetOptions opts;
    // ELF 的模块构造函数放 .init_array（同 clang）：默认的 .ctors 现在的 glibc 不跑，SanitizerCoverage 登记计数、
    // ASan 登记全局变量的构造函数在 Linux 上都没跑（第八批做模糊测试时查到的）
    opts.UseInitArray = true;
    // 一个函数 / 一个全局变量一个段（同 clang 的 -ffunction-sections -fdata-sections）：链接时 --gc-sections 删掉没用到的，
    // import 了整个 std.core.io 也只链用到的（build.md 第 1 节）
    opts.FunctionSections = true;
    opts.DataSections = true;
    // Broadwell 的 AVX2（AGENTS.md）：x86-64-v3，和编运行时的 -march 一样
    return std::unique_ptr<llvm::TargetMachine>(t->createTargetMachine(tt, target_cpu(), "", opts, llvm::Reloc::PIC_, std::nullopt,
                                                                       release ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None));
}

bool verify_module(llvm::Module &m, std::string *why) {
    std::string msg;
    llvm::raw_string_ostream os(msg);
    bool broken = llvm::verifyModule(m, &os);
    if (why) *why = msg;
    return !broken;
}

namespace {

// 优化备注：只要对写代码的人有用的几个 pass（自己定的：GVN、LICM 的备注多而碎，内联只要没做的）；
// 向量化做了的也要（“这个循环向量化成 8 宽”）
class RemarkHandler : public llvm::DiagnosticHandler {
public:
    explicit RemarkHandler(RemarkSink sink) : sink_(std::move(sink)) {}
    bool isAnalysisRemarkEnabled(llvm::StringRef pass) const override { return wanted(pass); }
    bool isMissedOptRemarkEnabled(llvm::StringRef pass) const override { return wanted(pass); }
    bool isPassedOptRemarkEnabled(llvm::StringRef pass) const override { return wanted(pass) && pass != "inline"; }
    bool isAnyRemarkEnabled() const override { return true; }
    bool handleDiagnostics(const llvm::DiagnosticInfo &di) override {
        auto *r = llvm::dyn_cast<llvm::DiagnosticInfoOptimizationBase>(&di);
        if (!r) return false; // 别的诊断照默认的处理
        if (!r->isEnabled() || !r->isLocationAvailable()) return true;
        // 定义在别的模块里（一个 .bsl 一个 LLVM 模块，跨模块内联要等 ThinLTO）、写了 @inline(.never) 的：不是写代码的人能改的
        if (r->getRemarkName() == "NoDefinition" || r->getRemarkName() == "NeverInline") return true;
        Remark x;
        x.kind = di.getKind() == llvm::DK_OptimizationRemark ? Remark::Kind::passed
                 : di.getKind() == llvm::DK_OptimizationRemarkMissed ? Remark::Kind::missed
                                                                      : Remark::Kind::analysis;
        x.pass = r->getPassName().str();
        llvm::DiagnosticLocation loc = r->getLocation();
        x.file = loc.getAbsolutePath();
        x.line = loc.getLine(), x.col = loc.getColumn();
        x.message = r->getMsg();
        sink_(std::move(x));
        return true;
    }

private:
    static bool wanted(llvm::StringRef pass) { return pass == "inline" || pass == "loop-vectorize" || pass == "slp-vectorizer" || pass == "loop-unroll"; }
    RemarkSink sink_;
};

} // namespace

std::unique_ptr<llvm::DiagnosticHandler> remark_handler(RemarkSink sink) { return std::make_unique<RemarkHandler>(std::move(sink)); }

// O0 也跑 O0 的管线：AlwaysInliner、协程的 pass 在里面（daemon.md 第 2.2 节第 7 条）
void optimize_module(llvm::Module &m, llvm::TargetMachine &tm, const CodegenOptions &o) {
    bool release = o.release;
    if (o.remarks) m.getContext().setDiagnosticHandler(remark_handler(o.remarks));
    llvm::LoopAnalysisManager lam;
    llvm::FunctionAnalysisManager fam;
    llvm::CGSCCAnalysisManager cgam;
    llvm::ModuleAnalysisManager mam;
    // --time-trace：每个 pass 一段（同 clang 的 -ftime-trace）
    llvm::PassInstrumentationCallbacks pic;
    llvm::TimeProfilingPassesHandler pass_times;
    if (llvm::timeTraceProfilerEnabled()) pass_times.registerCallbacks(pic);
    llvm::PassBuilder pb(&tm, llvm::PipelineTuningOptions(), std::nullopt, &pic);
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);
    // 消毒器（--sanitize=address / thread）：同 clang，放在优化管线的最后（O2 在 OptimizerLast，O0 接在管线后面）；只插标了 sanitize_* 的函数
    auto add_sanitizer = [&](llvm::ModulePassManager &p) {
        if (o.entry == Entry::fuzz) p.addPass(llvm::SanitizerCoveragePass(fuzzer_coverage(llvm::Triple(m.getTargetTriple()))));
        if (o.sanitize == Sanitizer::address) p.addPass(llvm::AddressSanitizerPass(llvm::AddressSanitizerOptions{}));
        if (o.sanitize == Sanitizer::thread) {
            p.addPass(llvm::ModuleThreadSanitizerPass());
            p.addPass(llvm::createModuleToFunctionPassAdaptor(llvm::ThreadSanitizerPass()));
        }
    };
    // 覆盖率：计数的 intrinsic 在管线开头降成全局变量的加法、登记给 profile 运行时（同 clang 的 -fprofile-instr-generate，O0 也跑）
    if (o.coverage) {
        llvm::InstrProfOptions po;
        po.InstrProfileOutput = o.profile;
        pb.registerPipelineStartEPCallback([po](llvm::ModulePassManager &p, llvm::OptimizationLevel) { p.addPass(llvm::InstrProfilingLoweringPass(po, false)); });
    }
    if (release && (o.sanitize != Sanitizer::none || o.entry == Entry::fuzz))
        pb.registerOptimizerLastEPCallback([&](llvm::ModulePassManager &p, llvm::OptimizationLevel, llvm::ThinOrFullLTOPhase) { add_sanitizer(p); });
    // ThinLTO：这里只跑 pre-link 的一半（同 clang -flto=thin），内联和后半的优化在链接时跨模块做
    llvm::ModulePassManager mpm = release && o.thin_lto ? pb.buildThinLTOPreLinkDefaultPipeline(llvm::OptimizationLevel::O2)
                                  : release            ? pb.buildPerModuleDefaultPipeline(llvm::OptimizationLevel::O2)
                                                       : pb.buildO0DefaultPipeline(llvm::OptimizationLevel::O0);
    if (!release) add_sanitizer(mpm);
    // 最后再去一次没人用的内部函数和全局变量（很便宜）：
    // - debug 档：只在另一个平台的分支里用的辅助函数（std.core.io 的 wide_path）引用着那个平台的符号，留着就链接不上；不影响调试（删的都是没人调的）
    // - release 档：协程的帧放进调用方以后（调用处换成 .noalloc 的版本），原来的 ramp / resume 没人用了，
    //   O2 管线里的 GlobalDCE 在那之前跑过，留着就是白占地方（“再过一遍 O2”的自查报的）
    mpm.addPass(llvm::GlobalDCEPass());
    mpm.run(m, mam);
    if (o.remarks) m.getContext().setDiagnosticHandler(std::make_unique<llvm::DiagnosticHandler>()); // 不再引用 o.remarks
    // 热重载：留下来的我们的函数（含协程拆出来的）都外部可见——补丁按名字引用没改的、热重载的线程按名字找入口。
    // 先按内部链接生成、GlobalDCE 删过再改：只在别的平台的分支里用到的函数（引用着那个平台的符号）先删掉
    if (o.hot)
        for (llvm::Function &f : m)
            if (f.hasLocalLinkage() && f.hasFnAttribute("basalt-hot")) f.setLinkage(llvm::GlobalValue::ExternalLinkage);
}

std::string o2_again(const llvm::Module &m, llvm::TargetMachine &tm) {
    std::unique_ptr<llvm::Module> twice = llvm::CloneModule(m);
    CodegenOptions o2;
    o2.release = true;
    optimize_module(*twice, tm, o2);
    std::string report;
    for (const llvm::Function &f : m) {
        if (f.isDeclaration()) continue;
        // 协程拆出来的函数（ramp 和它的 .resume / .destroy / .cleanup / .noalloc）不算：第一遍的 CoroSplit 以后才看得出能把帧
        // 放进调用方（CoroAnnotationElide），第二遍接着消——LLVM 协程管线本来的先后（clang 一样），不是我们漏了 pass
        llvm::StringRef name = f.getName();
        if (name.ends_with(".resume") || name.ends_with(".destroy") || name.ends_with(".cleanup") || name.ends_with(".noalloc") ||
            m.getFunction((name + ".resume").str()))
            continue;
        unsigned before = f.getInstructionCount();
        const llvm::Function *g = twice->getFunction(f.getName());
        unsigned after = g && !g->isDeclaration() ? g->getInstructionCount() : 0;
        // 第二遍把它内联进了所有调用处、整个没了：第一遍推出的属性（nofree、writeonly……）让内联的代价变小，LLVM 的内联本来不保证一遍到位；
        // 第一遍以后没人用却还留着的才是漏了（GlobalDCE 跑早了这类），照报
        if (after == 0 && !f.use_empty()) continue;
        // 再省超过 10% 才报（自己定的）：O2 本来就不保证再过一遍不变——循环展开以后留下的一串 gep、
        // 阶段先后的小便宜（std.core.hash.crc32 再省 6%）；漏了 pass 的会省一大截
        if (after < before && (u64)(before - after) * 10 > before) {
            report += "    " + f.getName().str() + ": " + std::to_string(before) + " -> " + std::to_string(after) + " instructions\n";
            // 查原因用：BASALT_O2_DUMP=文件夹 时把这个函数两遍以后的 IR 写成 名字.1.ll / 名字.2.ll
            if (auto dir = llvm::sys::Process::GetEnv("BASALT_O2_DUMP"); dir && !dir->empty()) {
                for (int k = 1; k <= 2; k++) {
                    std::error_code ec;
                    llvm::raw_fd_ostream os(*dir + "/" + f.getName().str() + "." + std::to_string(k) + ".ll", ec);
                    if (!ec) (k == 1 ? f : *g).print(os);
                }
            }
        }
    }
    return report;
}

// libFuzzer 要的插桩：边的 8 位计数、PC 表、间接调用、比较的两边
llvm::SanitizerCoverageOptions fuzzer_coverage(const llvm::Triple &tt) {
    llvm::SanitizerCoverageOptions sc;
    sc.CoverageType = llvm::SanitizerCoverageOptions::SCK_Edge;
    sc.Inline8bitCounters = sc.PCTable = sc.IndirectCalls = sc.TraceCmp = true;
    sc.StackDepth = tt.isOSLinux(); // 同 clang：TLS 的缘故只在 Linux 上记栈深
    return sc;
}

void emit_bitcode(llvm::Module &m, llvm::SmallVectorImpl<char> &out) {
    out.clear();
    llvm::raw_svector_ostream os(out);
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
    llvm::ModulePassManager mpm;
    // 摘要由 ModuleSummaryIndexAnalysis 算（同 clang）；模块哈希不能少：提升成外部的内部符号叫 名字.llvm.<哈希>（全是 0 就重名），
    // lld 的 ThinLTO 缓存也按它算键
    mpm.addPass(llvm::BitcodeWriterPass(os, false, /*EmitSummaryIndex=*/true, /*EmitModuleHash=*/true));
    mpm.run(m, mam);
}

bool emit_object(llvm::Module &m, llvm::TargetMachine &tm, llvm::SmallVectorImpl<char> &out) {
    out.clear();
    llvm::raw_svector_ostream os(out);
    llvm::legacy::PassManager pm;
    if (tm.addPassesToEmitFile(pm, os, nullptr, llvm::CodeGenFileType::ObjectFile)) return false;
    pm.run(m);
    return !out.empty();
}

// ---------------------------------------------------------------- 测试

TEST("生成：再过一遍 O2 的自查报得出没优化完的函数") {
    llvm::LLVMContext ctx;
    llvm::SMDiagnostic err;
    std::unique_ptr<llvm::Module> m = llvm::parseAssemblyString("define i32 @f(i32 %x) {\n  %a = add i32 %x, 0\n  ret i32 %a\n}\n", err, ctx);
    CHECK(m != nullptr);
    std::string why;
    std::unique_ptr<llvm::TargetMachine> tm = make_target_machine(true, &why);
    CHECK(tm != nullptr);
    if (!m || !tm) return;
    CHECK_EQ(o2_again(*m, *tm), std::string("    f: 2 -> 1 instructions\n"));
    CodegenOptions o2;
    o2.release = true;
    optimize_module(*m, *tm, o2);
    CHECK_EQ(o2_again(*m, *tm), std::string(""));
}

} // namespace bs
