// 进程内的 clang（docs/plan.md「后端全靠 LLVM」⑥，用户 2026-12-19 定 clang 整个进程内）：编包里的 C / C++、C 模块的包装、JIT 的桩、
// Tracy，经驱动的链接，`-print-file-name` 这些都不起 clang 进程。做法同 clang 自己的“integrated cc1”（clang/tools/driver/driver.cpp）：
// 驱动照常拆出各步，cc1 那步经 Driver::CC1Main 回到这里在本进程里跑（CompilerInvocation + ExecuteCompilerInvocation，同 cc1_main.cpp），
// 链接那步是 lld 的转给进程内的 lld（lld.cpp），别的（汇编 .s 的 cc1as、系统的链接器）照旧起进程。
// 和独立的 clang 进程不同的几处：
// - 诊断、-print-* 的结果收进字符串交给调的人（独立进程时打到 stderr / stdout）；
// - 去掉驱动加给 cc1 的 -disable-free（独立进程退出时不析构、省时间；常驻进程里会漏内存）；
// - clang 有全局状态（llvm::cl 的选项、致命错误的处理）：同时只跑一个（锁），cc1 在 CrashRecoveryContext 里跑（崩了不带走常驻进程）。
// 目标（TargetRegistry）由调的人先登记（selfhost/llvm/target.bsl 的 init）：这里不调 InitializeAllTargets（会把没链进来的目标也拖进来）。
// clang 的库：Linux / macOS 用工具链包里的（CMakeLists.txt 找得到时定义 BASALT_HAS_CLANG），没有时 bs_clang_main 返回 -1，调的人照旧起 clang 进程
#include "basalt.h"
#include "native.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>

#if defined(BASALT_HAS_CLANG)
#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/ObjectFilePCHContainerWriter.h>
#include <clang/Driver/Compilation.h>
#include <clang/Driver/Driver.h>
#include <clang/Driver/Job.h>
#include <clang/Driver/ToolChain.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/TextDiagnosticBuffer.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <clang/FrontendTool/Utils.h>
#include <clang/Options/OptionUtils.h>
#include <clang/Serialization/ObjectFilePCHContainerReader.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/StringSaver.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/TargetParser/Host.h>

namespace {

std::mutex clang_lock;
bs::AstRequest *ast = nullptr; // bs_clang_ast 正在要语法树：cc1 那步写它，不编

char *dup_string(const std::string &s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    std::memcpy(p, s.data(), s.size());
    p[s.size()] = 0;
    return p;
}

// 起一个进程跑（cc1as、系统的链接器……），输出接进 out
int spawn(llvm::ArrayRef<llvm::StringRef> argv, llvm::raw_ostream &out) {
    llvm::SmallString<128> log;
    if (llvm::sys::fs::createTemporaryFile("basalt-clang", "txt", log)) {
        out << "error: can't create a temporary file\n";
        return 1;
    }
    std::optional<llvm::StringRef> redirects[] = {std::nullopt, llvm::StringRef(log), llvm::StringRef(log)};
    std::string err;
    int rc = llvm::sys::ExecuteAndWait(argv[0], argv, std::nullopt, redirects, 0, 0, &err);
    if (auto buf = llvm::MemoryBuffer::getFile(log)) out << (*buf)->getBuffer();
    llvm::sys::fs::remove(log);
    if (rc < 0) out << "error: can't run " << argv[0] << ": " << err << "\n";
    return rc < 0 ? 1 : rc;
}

// cc1 那步（同 clang/tools/driver/cc1_main.cpp 的 cc1_main，诊断打进 out）
int run_cc1(llvm::SmallVectorImpl<const char *> &argv, llvm::raw_ostream &out) {
    llvm::cl::ResetAllOptionOccurrences(); // 同 driver.cpp 的 ExecuteCC1Tool：选项是全局的，上一次留下的计数清掉
    llvm::StringRef tool = argv.size() > 1 ? argv[1] : "";
    if (tool != "-cc1") { // -cc1as（汇编 .s）的入口不在 clang 的库里：起 clang 进程跑这一步
        llvm::SmallVector<llvm::StringRef, 32> args(argv.begin(), argv.end());
        return spawn(args, out);
    }
    llvm::SmallVector<const char *, 64> args;
    for (size_t i = 2; i < argv.size(); i++)
        if (llvm::StringRef(argv[i]) != "-disable-free") args.push_back(argv[i]);

    auto pch = std::make_shared<clang::PCHContainerOperations>();
    pch->registerWriter(std::make_unique<clang::ObjectFilePCHContainerWriter>());
    pch->registerReader(std::make_unique<clang::ObjectFilePCHContainerReader>());
    clang::DiagnosticOptions parse_opts;
    auto *buffer = new clang::TextDiagnosticBuffer; // 解析参数时的诊断先攒着，诊断引擎建好再放出来（同 cc1_main）
    clang::DiagnosticsEngine parse_diags(clang::DiagnosticIDs::create(), parse_opts, buffer);
    auto invocation = std::make_shared<clang::CompilerInvocation>();
    bool ok = clang::CompilerInvocation::CreateFromArgs(*invocation, args, parse_diags, argv[0]);
    clang::CompilerInstance ci(std::move(invocation), std::move(pch));
    if (ci.getHeaderSearchOpts().UseBuiltinIncludes && ci.getHeaderSearchOpts().ResourceDir.empty())
        ci.getHeaderSearchOpts().ResourceDir = clang::GetResourcesPath(argv[0]); // 照工具链里 clang 的路径找 lib/clang/<版本>
    ci.createVirtualFileSystem(llvm::vfs::getRealFileSystem(), buffer);
    ci.createDiagnostics(new clang::TextDiagnosticPrinter(out, ci.getDiagnosticOpts()), true);
    buffer->FlushDiagnostics(ci.getDiagnostics());
    if (!ok) return 1;
    if (ast) return bs::write_ast(ci, *ast) ? 0 : 1;
    return clang::ExecuteCompilerInvocation(&ci) ? 0 : 1;
}

bool is_lld(llvm::StringRef exe) {
    llvm::StringRef name = llvm::sys::path::filename(exe);
    name.consume_back_insensitive(".exe");
    return name == "ld.lld" || name == "ld64.lld" || name == "lld-link";
}

// -print-file-name= / -print-libgcc-file-name（同 Driver::HandleImmediateArgs，结果写进 out 而不是 stdout）
void print_immediate(clang::driver::Compilation &c, llvm::StringRef file_name, bool libgcc, llvm::raw_ostream &out) {
    const clang::driver::ToolChain &tc = c.getDefaultToolChain();
    if (!file_name.empty()) out << c.getDriver().GetFilePath(file_name, tc) << "\n";
    if (libgcc) {
        const llvm::Triple triple(tc.ComputeEffectiveClangTriple(c.getArgs()));
        c.getArgsForToolChain(&tc, clang::BoundArch(triple.getArchName()), clang::driver::Action::OFK_Host);
        clang::driver::RegisterEffectiveTriple raii(tc, triple);
        if (tc.GetRuntimeLibType(c.getArgs()) == clang::driver::ToolChain::RLT_CompilerRT)
            out << tc.getCompilerRT(c.getArgs(), "builtins") << "\n";
        else
            out << c.getDriver().GetFilePath("libgcc.a", tc) << "\n";
    }
}

int run_driver(int argc, const char *const *argv, std::string &text) {
    llvm::raw_string_ostream out(text);
    // 参数里的 @响应文件先展开（同 driver.cpp 的 main；链接常用它）
    llvm::BumpPtrAllocator alloc;
    llvm::StringSaver saver(alloc);
    llvm::SmallVector<const char *, 256> args(argv, argv + argc);
    llvm::cl::ExpansionContext ectx(alloc, llvm::cl::TokenizeGNUCommandLine);
    if (llvm::Error e = ectx.expandResponseFiles(args)) {
        out << "error: " << llvm::toString(std::move(e)) << "\n";
        return 1;
    }
    // -print-* 自己答：驱动答的话打到 stdout
    llvm::StringRef file_name;
    bool libgcc = false;
    llvm::SmallVector<const char *, 256> rest;
    for (const char *a : args) {
        llvm::StringRef s(a);
        if (s.consume_front("-print-file-name=") || s.consume_front("--print-file-name="))
            file_name = saver.save(s);
        else if (s == "-print-libgcc-file-name" || s == "--print-libgcc-file-name")
            libgcc = true;
        else
            rest.push_back(a);
    }
    const bool immediate = libgcc || !file_name.empty();

    clang::DiagnosticOptions diag_opts;
    auto *printer = new clang::TextDiagnosticPrinter(out, diag_opts);
    printer->setPrefix("clang");
    clang::DiagnosticsEngine diags(clang::DiagnosticIDs::create(), diag_opts, printer);
    clang::driver::Driver driver(argv[0], llvm::sys::getDefaultTargetTriple(), diags, "clang LLVM compiler",
                                 llvm::vfs::getRealFileSystem());
    driver.setTargetAndMode(clang::driver::ToolChain::getTargetAndModeFromProgramName(argv[0]));
    auto cc1 = [&out](llvm::SmallVectorImpl<const char *> &a) { return run_cc1(a, out); };
    driver.CC1Main = cc1; // 有它时驱动给 cc1 那步造 CC1Command（Execute 在 CrashRecoveryContext 里调它）

    std::unique_ptr<clang::driver::Compilation> c(driver.BuildCompilation(rest));
    if (!c) return 1;
    if (immediate) { // 没有输入文件的报错不算数
        text.clear();
        print_immediate(*c, file_name, libgcc, out);
        return 0;
    }
    if (c->containsError() || diags.hasErrorOccurred()) return 1;
    for (const clang::driver::Command &job : c->getJobs()) {
        int rc;
        // cc1 / cc1as 那步：驱动有 CC1Main 时造的是 CC1Command，Execute 回到 run_cc1（CC1Command 没有 classof，按参数认）
        const auto &job_args = job.getArguments();
        if (!job_args.empty() && llvm::StringRef(job_args[0]).starts_with("-cc1")) {
            std::string err;
            bool failed = false;
            rc = job.Execute({}, &err, &failed);
            if (failed) out << "error: " << err << "\n";
        } else {
            llvm::SmallVector<const char *, 128> cmd;
            cmd.push_back(job.getExecutable());
            cmd.append(job.getArguments().begin(), job.getArguments().end());
            rc = -1;
            if (is_lld(job.getExecutable())) { // 进程内的 lld（只编了宿主的风格；别的返回 -1）
                char *lld_out = nullptr;
                int again = 1;
                rc = bs_lld_link(static_cast<int>(cmd.size()), cmd.data(), &lld_out, &again);
                if (lld_out) {
                    out << lld_out;
                    bs_free(lld_out);
                }
            }
            if (rc == -1) {
                llvm::SmallVector<llvm::StringRef, 128> sargs(cmd.begin(), cmd.end());
                rc = spawn(sargs, out);
            }
        }
        if (rc != 0) return rc;
    }
    return 0;
}

} // namespace
#endif

extern "C" BASALT_API int bs_clang_main(int argc, const char *const *argv, char **output) {
    *output = nullptr;
#if defined(BASALT_HAS_CLANG)
    if (argc < 1) return -1;
    std::lock_guard<std::mutex> g(clang_lock);
    std::string text;
    // 同 lld.cpp：只在跑的期间开着 CrashRecoveryContext（开着时进程的崩溃处理换成 LLVM 的），跑完换回运行时自己的
    llvm::CrashRecoveryContext::Enable();
    int rc = run_driver(argc, argv, text);
    llvm::CrashRecoveryContext::Disable();
    *output = dup_string(text);
    return rc;
#else
    (void)argc;
    (void)argv;
    return -1;
#endif
}

// 同上（参数里写着 -fsyntax-only），把语法树写给 tree（ast.cpp；bs_free 放）；没有进程内的 clang 时返回 -1
extern "C" BASALT_API int bs_clang_ast(int argc, const char *const *argv, const char *only, char **tree, size_t *size, char **output) {
    *tree = nullptr;
    *size = 0;
    *output = nullptr;
#if defined(BASALT_HAS_CLANG)
    if (argc < 1) return -1;
    std::lock_guard<std::mutex> g(clang_lock);
    std::string text;
    bs::AstRequest want{only, {}};
    ast = &want;
    llvm::CrashRecoveryContext::Enable();
    int rc = run_driver(argc, argv, text);
    llvm::CrashRecoveryContext::Disable();
    ast = nullptr;
    *output = dup_string(text);
    *tree = dup_string(want.tree);
    *size = want.tree.size();
    return rc;
#else
    (void)argc;
    (void)argv;
    (void)only;
    return -1;
#endif
}
