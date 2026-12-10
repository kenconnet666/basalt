// 目标机器、优化管线、出目标文件（做法和数字见 docs/daemon.md 第 2.2 节）。
#include "codegen/codegen.h"

#include "test.h"

#include <llvm/AsmParser/Parser.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/Support/SourceMgr.h>
#include <llvm/Transforms/Utils/Cloning.h>
#include <llvm/IR/Verifier.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Passes/PassBuilder.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/TargetParser/Triple.h>
#include <llvm/Transforms/IPO/GlobalDCE.h>

namespace bs {

const char *target_triple() {
#ifdef _WIN32
    return "x86_64-w64-windows-gnu";
#else
    return "x86_64-linux-gnu";
#endif
}

void init_llvm() {
    LLVMInitializeX86TargetInfo();
    LLVMInitializeX86Target();
    LLVMInitializeX86TargetMC();
    LLVMInitializeX86AsmPrinter();
    LLVMInitializeX86AsmParser();
}

std::unique_ptr<llvm::TargetMachine> make_target_machine(bool release, std::string *error) {
    llvm::Triple tt(target_triple());
    std::string err;
    const llvm::Target *t = llvm::TargetRegistry::lookupTarget(tt, err);
    if (!t) {
        if (error) *error = err;
        return nullptr;
    }
    llvm::TargetOptions opts;
    // Broadwell 的 AVX2（AGENTS.md）：x86-64-v3，和编运行时的 -march 一样
    return std::unique_ptr<llvm::TargetMachine>(t->createTargetMachine(tt, "x86-64-v3", "", opts, llvm::Reloc::PIC_, std::nullopt,
                                                                       release ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None));
}

bool verify_module(llvm::Module &m, std::string *why) {
    std::string msg;
    llvm::raw_string_ostream os(msg);
    bool broken = llvm::verifyModule(m, &os);
    if (why) *why = msg;
    return !broken;
}

// O0 也跑 O0 的管线：AlwaysInliner、协程的 pass 在里面（daemon.md 第 2.2 节第 7 条）
void optimize_module(llvm::Module &m, llvm::TargetMachine &tm, bool release) {
    llvm::LoopAnalysisManager lam;
    llvm::FunctionAnalysisManager fam;
    llvm::CGSCCAnalysisManager cgam;
    llvm::ModuleAnalysisManager mam;
    llvm::PassBuilder pb(&tm);
    pb.registerModuleAnalyses(mam);
    pb.registerCGSCCAnalyses(cgam);
    pb.registerFunctionAnalyses(fam);
    pb.registerLoopAnalyses(lam);
    pb.crossRegisterProxies(lam, fam, cgam, mam);
    llvm::ModulePassManager mpm = release ? pb.buildPerModuleDefaultPipeline(llvm::OptimizationLevel::O2)
                                          : pb.buildO0DefaultPipeline(llvm::OptimizationLevel::O0);
    // 最后再去一次没人用的内部函数和全局变量（很便宜）：
    // - debug 档：只在另一个平台的分支里用的辅助函数（std.io 的 wide_path）引用着那个平台的符号，留着就链接不上；不影响调试（删的都是没人调的）
    // - release 档：协程的帧放进调用方以后（调用处换成 .noalloc 的版本），原来的 ramp / resume 没人用了，
    //   O2 管线里的 GlobalDCE 在那之前跑过，留着就是白占地方（“再过一遍 O2”的自查报的）
    mpm.addPass(llvm::GlobalDCEPass());
    mpm.run(m, mam);
}

std::string o2_again(const llvm::Module &m, llvm::TargetMachine &tm) {
    std::unique_ptr<llvm::Module> twice = llvm::CloneModule(m);
    optimize_module(*twice, tm, true);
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
        // 再省超过 10% 才报（自己定的）：O2 本来就不保证再过一遍不变——循环展开以后留下的一串 gep、
        // 阶段先后的小便宜（std.hash.crc32 再省 6%）；漏了 pass 的会省一大截
        if (after < before && (u64)(before - after) * 10 > before)
            report += "    " + f.getName().str() + ": " + std::to_string(before) + " -> " + std::to_string(after) + " instructions\n";
    }
    return report;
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
    optimize_module(*m, *tm, true);
    CHECK_EQ(o2_again(*m, *tm), std::string(""));
}

} // namespace bs
