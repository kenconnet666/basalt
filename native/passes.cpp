// 优化备注的收法、libFuzzer 要的插桩、ThinLTO 的 bitcode（llvm-c 没有的：自举的编译器经 ext.cpp 的 C 入口调）
#include "native.h"

#include <llvm/Bitcode/BitcodeWriterPass.h>
#include <llvm/IR/DiagnosticInfo.h>
#include <llvm/IR/DiagnosticPrinter.h>
#include <llvm/Passes/PassBuilder.h>

namespace bs {

namespace {

// 模块的诊断：错和警告（后端、内联汇编）交给 error，自己定的（2026-12-17）：不印到进程的 stderr，由编译器当这个模块的错报；
// 优化备注只要对写代码的人有用的几个 pass（自己定的：GVN、LICM 的备注多而碎，内联只要没做的）；向量化做了的也要（“这个循环向量化成 8 宽”）
class Handler : public llvm::DiagnosticHandler {
public:
    Handler(RemarkSink remark, ErrorSink error) : sink_(std::move(remark)), error_(std::move(error)) {}
    bool isAnalysisRemarkEnabled(llvm::StringRef pass) const override { return sink_ && wanted(pass); }
    bool isMissedOptRemarkEnabled(llvm::StringRef pass) const override { return sink_ && wanted(pass); }
    bool isPassedOptRemarkEnabled(llvm::StringRef pass) const override { return sink_ && wanted(pass) && pass != "inline"; }
    bool isAnyRemarkEnabled() const override { return bool(sink_); }
    bool handleDiagnostics(const llvm::DiagnosticInfo &di) override {
        if (error_ && (di.getSeverity() == llvm::DS_Error || di.getSeverity() == llvm::DS_Warning)) {
            std::string text;
            llvm::raw_string_ostream os(text);
            llvm::DiagnosticPrinterRawOStream printer(os);
            di.print(printer);
            error_(di.getSeverity() == llvm::DS_Error ? 0 : 1, os.str());
            return true;
        }
        auto *r = llvm::dyn_cast<llvm::DiagnosticInfoOptimizationBase>(&di);
        if (!r || !sink_) return false; // 别的诊断照默认的处理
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
    ErrorSink error_;
};

} // namespace

std::unique_ptr<llvm::DiagnosticHandler> diagnostic_handler(RemarkSink remark, ErrorSink error) {
    return std::make_unique<Handler>(std::move(remark), std::move(error));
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

} // namespace bs
