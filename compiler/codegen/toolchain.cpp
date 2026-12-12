// 工具链：找 clang 和运行时、运行时的 C 编成目标文件（进程内，cinterop/clang.cpp；按内容缓存）、链接、起子进程。
// 链接：进程内的 clang driver 算出 ld.lld 的命令、直接起 ld.lld（工具链没有 lld 的库，进程内链接要自己编 lld，docs/plan.md 记着）。
#include "cinterop/cinterop.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/xxhash.h>

#include <algorithm>
#include <cstdlib>
#include <thread>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <llvm/ADT/StringExtras.h>
#include <windows.h>
#else
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstring>
#include <sys/wait.h>
#endif

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

// 起一个程序、等它结束，返回退出码；起不来是 -1，超时（被杀掉）、崩溃是 -2，err 里是原因。
// 不用 ExecuteAndWait 的超时（自己定的）：它在 Unix 上靠进程级的 alarm / SIGALRM，超时那条路还用 wait() 收“随便哪个”子进程，
// 几个线程同时跑用例时会收走别的线程的子进程（那边 wait4 得到 ECHILD、报 -1：程序其实跑完了），CI 在负载下偶发。
// Unix 自己按 pid 轮询 waitpid；Windows 直接等进程的句柄（LLVM 的 Wait 超时杀掉以后给的是退出码 1，分不出是超时）
// 重定向到文件的输出先删掉旧文件：LLVM 在 Unix 上按 O_WRONLY | O_CREAT 打开、不截断，旧文件长的话尾巴留着
static void fresh_outputs(llvm::ArrayRef<std::optional<llvm::StringRef>> redirects) {
    for (size_t i = 1; i < redirects.size(); i++)
        if (redirects[i] && !redirects[i]->empty()) fs::remove(*redirects[i]);
}

int run_process(llvm::StringRef program, llvm::ArrayRef<llvm::StringRef> args, llvm::ArrayRef<std::optional<llvm::StringRef>> redirects,
                unsigned timeout_s, std::string *err) {
    fresh_outputs(redirects);
    bool failed = false;
    llvm::sys::ProcessInfo pi = llvm::sys::ExecuteNoWait(program, args, std::nullopt, redirects, 0, err, &failed);
    if (failed || pi.Pid == llvm::sys::ProcessInfo::InvalidPid) return -1;
#ifdef _WIN32
    HANDLE h = pi.Process;
    DWORD wait = WaitForSingleObject(h, timeout_s ? timeout_s * 1000 : INFINITE), code = 0;
    int rc;
    if (wait == WAIT_TIMEOUT) {
        TerminateProcess(h, 1);
        WaitForSingleObject(h, INFINITE);
        if (err) *err = "timed out after " + std::to_string(timeout_s) + " s";
        rc = -2;
    } else if (wait != WAIT_OBJECT_0 || !GetExitCodeProcess(h, &code)) {
        if (err) *err = "can't wait for the child (error " + std::to_string(GetLastError()) + ")";
        rc = -1;
    } else if ((code & 0xC0000000u) == 0xC0000000u) { // NTSTATUS 的错误（0xC0000005 访问违例……）：崩了
        if (err) *err = "crashed (exception 0x" + llvm::utohexstr(code) + ")";
        rc = -2;
    } else {
        rc = (int)code;
    }
    CloseHandle(h);
    return rc;
#else
    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(timeout_s);
    auto nap = std::chrono::microseconds(500);
    int status = 0;
    for (;;) {
        pid_t r = ::waitpid(pi.Pid, &status, timeout_s ? WNOHANG : 0);
        if (r == pi.Pid) break;
        if (r < 0) {
            if (errno == EINTR) continue;
            if (err) *err = std::string("can't wait for the child: ") + std::strerror(errno);
            return -1;
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            ::kill(pi.Pid, SIGKILL);
            while (::waitpid(pi.Pid, &status, 0) < 0 && errno == EINTR) {}
            if (err) *err = "timed out after " + std::to_string(timeout_s) + " s";
            return -2;
        }
        std::this_thread::sleep_for(nap);
        nap = std::min(nap * 2, std::chrono::microseconds(20000));
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (err) *err = WIFSIGNALED(status) ? std::string("killed by signal: ") + strsignal(WTERMSIG(status)) : "stopped";
    return -2;
#endif
}

bool start_process(llvm::StringRef program, llvm::ArrayRef<llvm::StringRef> args, ChildProcess &out, std::string *err,
                   llvm::ArrayRef<std::optional<llvm::StringRef>> redirects) {
    fresh_outputs(redirects);
    bool failed = false;
    out.pi = llvm::sys::ExecuteNoWait(program, args, std::nullopt, redirects, 0, err, &failed);
    return !failed && out.pi.Pid != llvm::sys::ProcessInfo::InvalidPid;
}

void kill_process(ChildProcess &c) {
#ifdef _WIN32
    TerminateProcess(c.pi.Process, 1);
    WaitForSingleObject(c.pi.Process, INFINITE);
    CloseHandle(c.pi.Process);
#else
    ::kill(c.pi.Pid, SIGKILL);
    int status;
    while (::waitpid(c.pi.Pid, &status, 0) < 0 && errno == EINTR) {}
#endif
}

std::optional<int> poll_process(ChildProcess &c, std::string *err) {
#ifdef _WIN32
    DWORD code = 0;
    if (WaitForSingleObject(c.pi.Process, 0) == WAIT_TIMEOUT) return std::nullopt;
    if (!GetExitCodeProcess(c.pi.Process, &code)) return -1;
    CloseHandle(c.pi.Process);
    if ((code & 0xC0000000u) == 0xC0000000u) {
        if (err) *err = "crashed (exception 0x" + llvm::utohexstr(code) + ")";
        return -2;
    }
    return (int)code;
#else
    int status = 0;
    pid_t r = ::waitpid(c.pi.Pid, &status, WNOHANG);
    if (r == 0 || (r < 0 && errno == EINTR)) return std::nullopt;
    if (r < 0) return -1;
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (err) *err = WIFSIGNALED(status) ? std::string("killed by signal: ") + strsignal(WTERMSIG(status)) : "stopped";
    return -2;
#endif
}

std::string exe_suffix() {
#ifdef _WIN32
    return ".exe";
#else
    return "";
#endif
}

static bool exists(const std::string &p) { return fs::exists(p); }

// 只接不空的段：path::append 把空的 StringRef 也当一段（Twine 不是"平凡地空"），会在末尾多出一个分隔符
static std::string join(llvm::StringRef a, llvm::StringRef b, llvm::StringRef c = "", llvm::StringRef d = "") {
    llvm::SmallString<256> s(a);
    for (llvm::StringRef part : {b, c, d})
        if (!part.empty()) path::append(s, part);
    return std::string(s);
}

Toolchain find_toolchain(const char *argv0) {
    std::string exe = fs::getMainExecutable(argv0, (void *)&find_toolchain);
    return find_toolchain_in(std::string(path::parent_path(exe)));
}

Toolchain find_toolchain_in(const std::string &dir) {
    Toolchain tc;
    // 运行时：可执行文件往上找 runtime/basalt_rt.c（发布出去的布局、仓库里的 build/<预设>/ 都找得到）
    if (auto home = llvm::sys::Process::GetEnv("BASALT_HOME")) {
        if (exists(join(*home, "runtime", "basalt_rt.c"))) tc.runtime = join(*home, "runtime");
    }
    for (std::string d = dir; tc.runtime.empty() && !d.empty();) {
        if (exists(join(d, "runtime", "basalt_rt.c"))) tc.runtime = join(d, "runtime");
        std::string up = std::string(path::parent_path(d));
        if (up == d) break;
        d = up;
    }
    if (tc.runtime.empty()) {
        tc.error = "can't find runtime/basalt_rt.c above " + dir + " (set BASALT_HOME to the basalt directory)";
        return tc;
    }
    std::vector<std::string> candidates;
#ifdef _WIN32
    const char *name = "llvm-mingw-20261202-ucrt-x86_64"; // 和 tools/toolchain.ps1 里的版本一样
    candidates.push_back(join(dir, "..", "toolchain", name));
    if (auto local = llvm::sys::Process::GetEnv("LOCALAPPDATA")) candidates.push_back(join(*local, "basalt", "toolchain", name));
    for (const std::string &c : candidates)
        if (exists(join(c, "bin", "clang.exe"))) {
            tc.clang = join(c, "bin", "clang.exe");
            return tc;
        }
    tc.error = "llvm-mingw not found; run tools\\toolchain.ps1";
#else
    const char *name = "LLVM-23.1.7-Linux-X64"; // 和 tools/toolchain.sh 里的版本一样（LLVM 官方的 Linux 包）
    candidates.push_back(join(dir, "..", "toolchain", name));
    if (auto custom = llvm::sys::Process::GetEnv("BASALT_TOOLCHAIN_DIR")) candidates.push_back(join(*custom, name));
    if (auto home = llvm::sys::Process::GetEnv("HOME")) candidates.push_back(join(*home, ".local/share/basalt/toolchain", name));
    for (const std::string &c : candidates)
        if (exists(join(c, "bin", "clang"))) {
            tc.clang = join(c, "bin", "clang");
            return tc;
        }
    tc.error = std::string(name) + " not found; run tools/toolchain.sh";
#endif
    return tc;
}

void add_toolchain_to_path(const Toolchain &tc) {
    // 编译器的 C 接口库（include/basalt.h）：在 basalt 可执行文件旁边就告诉跑起来的程序（BASALT_LIB；selfhost 的外壳、它的测试按它找）
    {
        std::string exe = fs::getMainExecutable(nullptr, (void *)&add_toolchain_to_path);
#ifdef _WIN32
        std::string lib = join(std::string(path::parent_path(exe)), "basalt.dll");
        if (exists(lib)) _putenv_s("BASALT_LIB", lib.c_str());
#else
        std::string lib = join(std::string(path::parent_path(exe)), "libbasalt.so");
        if (exists(lib)) setenv("BASALT_LIB", lib.c_str(), 1);
#endif
    }
    if (tc.clang.empty()) return;
    std::string bin(path::parent_path(tc.clang));
    std::string cur = llvm::sys::Process::GetEnv("PATH").value_or("");
#ifdef _WIN32
    const char sep = ';';
#else
    const char sep = ':';
#endif
    for (llvm::StringRef rest = cur; !rest.empty();) { // 已经在里面就不加
        auto [part, tail] = rest.split(sep);
        if (part == bin) return;
        rest = tail;
    }
    std::string next = cur.empty() ? bin : cur + sep + bin;
#ifdef _WIN32
    _putenv_s("PATH", next.c_str());
#else
    setenv("PATH", next.c_str(), 1);
#endif
}

const char *sanitize_flag(Sanitizer s) {
    switch (s) {
    case Sanitizer::address: return "-fsanitize=address";
    case Sanitizer::thread: return "-fsanitize=thread";
    default: return nullptr;
    }
}

bool profiler_objects(const Toolchain &tc, const std::string &cache_dir, std::vector<std::string> &objs, std::vector<std::string> &link, std::string *error) {
    std::string dir = join(tc.runtime, "third_party", "tracy");
    // TRACY_TIMER_FALLBACK：CPU 没有 invariant TSC（WSL 这类虚拟机）时换慢一点的计时器，不然 Tracy 开局就退出；
    // TRACY_FIBERS：有栈协程切换时报纤程（std.core.prof.fiber_enter / leave），挂起前后的区段不和别的混在一起
    std::vector<std::string> flags = {std::string("--target=") + target_triple(), "-std=gnu++20", "-O2", "-g", "-w", "-march=x86-64-v3", "-DTRACY_ENABLE",
                                      "-DTRACY_TIMER_FALLBACK", "-DTRACY_FIBERS", "-I" + dir};
#ifdef _WIN32
    flags.push_back("-gcodeview");
#else
    flags.push_back("-fPIC");
#endif
    std::string obj, err;
    if (!compile_cached(tc, join(dir, "TracyClient.cpp"), flags, cache_dir, obj, &err)) {
        if (error) *error = "compiling Tracy's client failed:\n" + err;
        return false;
    }
    objs.push_back(obj);
    // Tracy 是 C++：按 C++ 链、运行时静态链进去（同包里的 C++ 源文件）；它要的系统库
    link.insert(link.end(), {"--driver-mode=g++", "-static-libstdc++", "-static-libgcc"});
#ifdef _WIN32
    link.insert(link.end(), {"-lws2_32", "-ldbghelp", "-ladvapi32", "-luser32", "-lsecur32"});
#else
    link.insert(link.end(), {"-lpthread", "-ldl"});
#endif
    return true;
}

std::vector<std::string> fuzzer_link_args(const Toolchain &tc) {
#ifdef _WIN32
    // mingw 的 clang 驱动不认 -fsanitize=fuzzer：直接链工具链里的 libFuzzer（它带 main，是 C++ 写的，按 C++ 链）
    std::string root = std::string(llvm::sys::path::parent_path(llvm::sys::path::parent_path(tc.clang)));
    std::error_code ec;
    for (llvm::sys::fs::directory_iterator it(join(root, "lib", "clang"), ec), end; it != end && !ec; it.increment(ec)) {
        std::string lib = join(it->path(), "lib", "windows", "libclang_rt.fuzzer-x86_64.a");
        if (exists(lib)) return {lib, "--driver-mode=g++"};
    }
    return {"-lclang_rt.fuzzer-x86_64", "--driver-mode=g++"}; // 找不到时让链接器报
#else
    (void)tc;
    return {"-fsanitize=fuzzer"};
#endif
}

bool runtime_objects(const Toolchain &tc, const std::string &cache_dir, std::vector<std::string> &out, std::string *error, Sanitizer sanitize,
                     bool hot) {
    std::vector<std::string> sources = {"basalt_rt.c"};
#ifndef _WIN32
    // Linux 上 panic 的栈回溯读 DWARF 用 libbacktrace（Windows 用系统的 DbgHelp）
    for (const char *n : {"atomic", "backtrace", "dwarf", "elf", "fileline", "mmap", "mmapio", "posix", "print", "simple", "sort", "state"})
        sources.push_back(std::string("third_party/libbacktrace/") + n + ".c");
#endif
    std::vector<std::string> flags = {std::string("--target=") + target_triple(), "-std=gnu23", "-O2", "-g", "-w", "-march=x86-64-v3",
                                      "-ffunction-sections", "-fdata-sections",
                                      "-I" + tc.runtime, "-I" + join(tc.runtime, "third_party", "libbacktrace")};
#ifdef _WIN32
    flags.push_back("-gcodeview"); // PDB 要的 CodeView
#else
    flags.push_back("-fPIC");
#endif
    if (const char *sf = sanitize_flag(sanitize)) flags.push_back(sf); // 消毒时运行时也插桩（它自己的崩溃处理让给消毒器）
    if (hot) flags.push_back("-DBS_HOT=1");                              // 热重载的线程
    // 按内容缓存（键里有每个源文件用到的头文件，cinterop/clang.cpp 的 compile_cached）
    for (const std::string &s : sources) {
        std::string obj, err;
        if (!compile_cached(tc, join(tc.runtime, s), flags, cache_dir, obj, &err)) {
            if (error) *error = "compiling the runtime (" + s + ") failed:\n" + err;
            return false;
        }
        out.push_back(obj);
    }
    return true;
}

bool link_exe(const Toolchain &tc, const std::vector<std::string> &objs, const std::string &exe, std::string *output, const std::vector<std::string> &extra) {
    std::vector<std::string> args = {std::string("--target=") + target_triple(), "-g", "-o", exe};
    args.insert(args.end(), objs.begin(), objs.end());
    args.insert(args.end(), extra.begin(), extra.end()); // 包里的 "libs" / "link"：-lz 这样
#ifdef _WIN32
    // 调试信息全在 PDB 里。mingw 的 CRT 目标文件带 DWARF，留在 exe 里的话 lldb 只读它、不看 PDB：--strip-debug 去掉
    args.push_back("-Wl,--pdb=" + exe.substr(0, exe.size() - 4) + ".pdb");
    args.push_back("-Wl,--strip-debug");
    args.push_back("-ldbghelp");        // panic 的栈回溯：DbgHelp 读 PDB（系统自带）
    args.push_back("-lsynchronization"); // std.core.sync 的 WaitOnAddress / WakeByAddress*（Windows 8 起系统自带）
    args.push_back("-lws2_32");         // std.core.io 的网络（Winsock，系统自带；没用到不拉进来）
    args.push_back("-lcrypt32");        // std.tls 读系统的根证书（CertOpenSystemStoreW，系统自带；没用到不拉进来）
#else
    args.push_back("-fuse-ld=lld");
    args.push_back("-lm");
#endif
    fs::create_directories(path::parent_path(exe));
    llvm::SmallString<128> log;
    fs::createTemporaryFile("basalt-link", "txt", log);
    std::optional<llvm::StringRef> redirects[] = {std::nullopt, llvm::StringRef(log), llvm::StringRef(log)};
    std::string err;
    int rc = run_driver(tc, args, redirects, &err); // 进程内的 clang 驱动算出 ld.lld 的命令、直接起它
    if (auto buf = llvm::MemoryBuffer::getFile(log)) {
        if (output) *output = (*buf)->getBuffer().str();
    }
    fs::remove(log);
    if (rc != 0 && output && output->empty()) *output = err;
    return rc == 0;
}

// ---------------------------------------------------------------- 测试

TEST("工具链：run_process 拿到退出码、超时会杀掉、几个线程同时等互不干扰") {
    // 快的：自己带不认识的命令（打用法、退出码 2）；慢的：ping 五秒 / sleep 5
    std::string self = fs::getMainExecutable(nullptr, nullptr);
#ifdef _WIN32
    auto sp = llvm::sys::findProgramByName("ping");
    if (!sp) return;
    std::vector<StringRef> slow = {*sp, "-n", "6", "127.0.0.1"};
#else
    auto sp = llvm::sys::findProgramByName("sh");
    if (!sp) return;
    std::vector<StringRef> slow = {*sp, "-c", "sleep 5"};
#endif
    std::vector<StringRef> quick = {self, "no-such-command"};
    std::optional<StringRef> quiet[] = {StringRef(""), StringRef(""), StringRef("")};
    std::string err;
    CHECK_EQ(run_process(quick[0], quick, quiet, 30, &err), 2);
    CHECK_EQ(run_process(slow[0], slow, quiet, 1, &err), -2);
    CHECK_EQ(err, std::string("timed out after 1 s"));
    // 一个线程超时的同时，别的线程的子进程照样拿得到自己的退出码（ExecuteAndWait 带超时时会被收走）
    std::vector<int> rcs(4, -100);
    std::vector<std::thread> ts;
    for (int i = 0; i < 4; i++)
        ts.emplace_back([&, i] { rcs[i] = i == 0 ? run_process(slow[0], slow, quiet, 1, nullptr) : run_process(quick[0], quick, quiet, 30, nullptr); });
    for (std::thread &t : ts) t.join();
    CHECK_EQ(rcs[0], -2);
    for (int i = 1; i < 4; i++) CHECK_EQ(rcs[i], 2);
}

} // namespace bs
