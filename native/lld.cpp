// 进程内的 lld（docs/daemon.md 第 1.1 节；用户 2026-12-13 定工具链必要时可以重编、做进程内链接）：
// 编译器已经载着 LLVM 时链接不再起 ld.lld 进程（起进程、再载一遍 LLVM 约 0.19 s，2026-12-13 量的）。lld::lldMain 本来就给当库用、能在一个进程里反复调
// （致命错误、崩溃由 CrashRecoveryContext 接住，canRunAgain 说还能不能再调）；它有全局状态：同时只能有一个在链（这里加锁）。
// 只编宿主的驱动（工具链只带宿主的 sysroot，别的风格本来链不了）：Windows 是 MinGW（经它的 COFF），Linux 是 ELF，macOS 是 Mach-O；
// 别的风格返回 -1，调的人照旧起进程。lld 的库：用工具链包里的
// （CMakeLists.txt 找得到时定义 BASALT_HAS_LLD）
#include "basalt.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>

#if defined(BASALT_HAS_LLD)
#include <lld/Common/Driver.h>
#include <llvm/ADT/StringRef.h>
#include <llvm/Support/CommandLine.h>
#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/raw_ostream.h>

#if defined(_WIN32)
LLD_HAS_DRIVER(coff)
LLD_HAS_DRIVER(mingw)
static const lld::DriverDef drivers[] = {{lld::WinLink, &lld::coff::link}, {lld::MinGW, &lld::mingw::link}};
#elif defined(__APPLE__)
LLD_HAS_DRIVER(macho)
static const lld::DriverDef drivers[] = {{lld::Darwin, &lld::macho::link}};
#else
LLD_HAS_DRIVER(elf)
static const lld::DriverDef drivers[] = {{lld::Gnu, &lld::elf::link}};
#endif

// 这条命令要哪种风格（同 lld 的 DriverDispatcher：看 argv[0] 的名字，ld.lld 再看 -m 是不是 PE 的仿真），编进来了没有
static bool have_driver(int argc, const char *const *argv) {
    llvm::StringRef name = llvm::sys::path::filename(argv[0]);
    name.consume_back_insensitive(".exe");
    lld::Flavor f = lld::Invalid;
    if (name == "lld-link") {
        f = lld::WinLink;
    } else if (name == "ld64.lld") {
        f = lld::Darwin;
    } else if (name == "ld.lld") { // 光一个 ld 可能是系统的链接器（macOS 的 ld64、GNU ld），不归这里
        f = lld::Gnu;
        for (int i = 1; i + 1 < argc; i++) {
            if (llvm::StringRef(argv[i]) != "-m") continue;
            llvm::StringRef m = argv[i + 1]; // i386pep、arm64pe……（lld 的 isPETargetName）
            if (m.ends_with("pe") || m.ends_with("pep")) f = lld::MinGW;
            break;
        }
    }
    for (const lld::DriverDef &d : drivers)
        if (d.f == f) return true;
    return false;
}

static char *dup_string(const std::string &s) {
    char *p = static_cast<char *>(std::malloc(s.size() + 1));
    std::memcpy(p, s.data(), s.size());
    p[s.size()] = 0;
    return p;
}
#endif

extern "C" BASALT_API int bs_lld_link(int argc, const char *const *argv, char **output, int *can_run_again) {
    *output = nullptr;
    *can_run_again = 1;
#if defined(BASALT_HAS_LLD)
    if (argc > 0 && have_driver(argc, argv)) {
        static std::mutex lock; // lld 有全局状态：同时只链一个（编译器那边、bs_clang_main 经驱动链接都会调）
        std::lock_guard<std::mutex> g(lock);
        std::string text;
        llvm::raw_string_ostream os(text);
        // lld 的致命错误（fatal、CHECK：写不了输出、坏的目标文件……）在库用法下要靠 CrashRecoveryContext 跳回 lldMain（lld 自己的 lld.cpp
        // 在一个进程里反复链接时也是先 Enable）；没开时 lld 当自己是独立的进程，直接 _exit，把整个常驻进程带走（2026-12-14 碰到的）。
        // 只在链接期间开着：开着时进程的崩溃处理换成 LLVM 的（Linux 上它的信号处理不在备用栈上跑，栈溢出报不出来），链完换回运行时自己的
        // （libclang 的 clang_createIndex 也会开它，下次建索引时自己再开）
        llvm::CrashRecoveryContext::Enable();
        // -plugin-opt=-mattr=…、-mllvm 这些选项设的是进程里全局的 cl::opt，链完不会自己还原：留着会改掉这个进程之后别的目标的代码生成
        // （交叉的用例设过 -mattr 以后，Windows 的 release 程序浮点参数传错；2026-12-19 CI 碰到的）。链前链后都还原成默认
        llvm::cl::ResetAllOptionOccurrences();
        lld::Result r = lld::lldMain(llvm::ArrayRef<const char *>(argv, static_cast<size_t>(argc)), os, os, drivers);
        llvm::CrashRecoveryContext::Disable();
        llvm::cl::ResetAllOptionOccurrences();
        os.flush();
        *output = dup_string(text);
        *can_run_again = r.canRunAgain ? 1 : 0;
        return r.retCode;
    }
#else
    (void)argc;
    (void)argv;
#endif
    return -1; // 没编进 lld 的库，或者不是宿主的风格：调的人照旧起 lld 进程
}
