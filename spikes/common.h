// spikes 共用的：平台（目标三元组、内存、装动态库）、计时、文件、进程内编 C、起进程（链接、调试器）
#pragma once
#include <clang/Basic/Diagnostic.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/CreateInvocationFromArgs.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/TextDiagnosticPrinter.h>
#include <llvm/ADT/SmallVector.h>
#include <llvm/Support/CrashRecoveryContext.h>
#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/VirtualFileSystem.h>
#include <llvm/Support/raw_ostream.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <fstream>
#include <functional>
#include <optional>
#include <string>
#include <vector>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <psapi.h>
#else
#include <dlfcn.h>
#endif

namespace spike {

// ---- 平台 ----

#ifdef _WIN32
inline const char *kTriple = "x86_64-w64-windows-gnu";
inline const std::vector<std::string> kTargetArgs = {"--target=x86_64-w64-windows-gnu"};
inline const char *kDebugFormatArg = "-gcodeview"; // 只在带 -g 时加：单独的 -gcodeview 也会打开调试信息
inline const char *kDylibExt = ".dll";
inline const char *kExeExt = ".exe";
// 私有提交的内存（任务管理器的"提交大小"）
inline size_t private_bytes() {
    PROCESS_MEMORY_COUNTERS_EX pmc{};
    GetProcessMemoryInfo(GetCurrentProcess(), (PROCESS_MEMORY_COUNTERS *)&pmc, sizeof pmc);
    return pmc.PrivateUsage;
}
inline void *load_dylib(const std::string &p) { return (void *)LoadLibraryA(p.c_str()); }
inline void *find_symbol(void *lib, const char *name) { return (void *)GetProcAddress((HMODULE)lib, name); }
#else
inline const char *kTriple = "x86_64-linux-gnu";
inline const std::vector<std::string> kTargetArgs = {"--target=x86_64-linux-gnu", "-fPIC"};
inline const char *kDebugFormatArg = nullptr;
inline const char *kDylibExt = ".so";
inline const char *kExeExt = "";
// 常驻的匿名内存（/proc/self/status 的 RssAnon）
inline size_t private_bytes() {
    std::ifstream f("/proc/self/status");
    std::string line;
    while (std::getline(f, line))
        if (line.rfind("RssAnon:", 0) == 0) return std::stoull(line.substr(8)) * 1024;
    return 0;
}
inline void *load_dylib(const std::string &p) { return dlopen(p.c_str(), RTLD_NOW | RTLD_LOCAL); }
inline void *find_symbol(void *lib, const char *name) { return dlsym(lib, name); }
#endif

inline std::string g_clang;   // 工具链里的 clang：driver 按它的位置找 sysroot、资源目录，链接时也用它
inline std::string g_out_dir; // 测试源码和产物放这里
inline bool g_keep_disable_free = false; // 对照组：照 driver 默认留着 -disable-free

// 和 clang 同一个目录里的工具（lldb……）
inline std::string tool_path(const char *name) {
    llvm::SmallString<256> p(llvm::sys::path::parent_path(g_clang));
    llvm::sys::path::append(p, std::string(name) + kExeExt);
    return std::string(p);
}

// ---- 计时、文件 ----

inline double now_ms() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

inline double mb(size_t bytes) { return bytes / 1048576.0; }

inline uint64_t fnv1a(llvm::StringRef data) {
    uint64_t h = 1469598103934665603ull;
    for (char c : data) h = (h ^ (uint8_t)c) * 1099511628211ull;
    return h;
}
inline uint64_t fnv1a(const llvm::SmallVectorImpl<char> &data) { return fnv1a(llvm::StringRef(data.data(), data.size())); }

inline std::string path_of(const std::string &name) { return g_out_dir + "/" + name; }

inline void write_text(const std::string &path, const std::string &text) {
    std::ofstream f(path, std::ios::binary);
    f << text;
}

inline bool write_bytes(const std::string &path, const llvm::SmallVectorImpl<char> &data) {
    std::ofstream f(path, std::ios::binary);
    f.write(data.data(), (std::streamsize)data.size());
    return (bool)f;
}

inline std::string read_text(const std::string &path) {
    auto buf = llvm::MemoryBuffer::getFile(path);
    return buf ? (*buf)->getBuffer().str() : std::string();
}

// ---- 进程内编 C：一次编译一个 CompilerInstance，诊断打到 stderr ----

// DiagnosticsEngine 只引用 DiagnosticOptions，两个放一起保证寿命
struct Diags {
    clang::DiagnosticOptions opts;
    llvm::IntrusiveRefCntPtr<clang::DiagnosticsEngine> engine;
    explicit Diags(llvm::vfs::FileSystem &vfs)
        : engine(clang::CompilerInstance::createDiagnostics(
              vfs, opts, new clang::TextDiagnosticPrinter(llvm::errs(), opts), /*ShouldOwnClient=*/true)) {}
};

// 开发档的参数（和 basalt-c 的 build.md 第 4.2 节一样）
inline const std::vector<std::string> kDevFlags = {"-O0", "-g", "-std=gnu23", "-fwrapv", "-fno-strict-aliasing"};

// 按普通的 clang 命令行算出 cc1 的参数（driver 找 sysroot、资源目录）
inline std::shared_ptr<clang::CompilerInvocation> make_invocation(const std::string &path, Diags &d,
                                                                  llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs,
                                                                  const std::vector<std::string> &flags = kDevFlags) {
    // createInvocation 自己加 -fsyntax-only 取出 cc1 的参数；做什么由 FrontendAction 定，所以不写 -c / -o
    std::vector<const char *> args = {g_clang.c_str()};
    for (auto &a : flags) args.push_back(a.c_str());
    for (auto &a : kTargetArgs) args.push_back(a.c_str());
    if (kDebugFormatArg && std::find(flags.begin(), flags.end(), "-g") != flags.end()) args.push_back(kDebugFormatArg);
    args.push_back(path.c_str());
    clang::CreateInvocationOptions opts;
    opts.Diags = d.engine;
    opts.VFS = vfs;
    std::shared_ptr<clang::CompilerInvocation> inv = clang::createInvocation(args, opts);
    // driver 给 cc1 加了 -disable-free（一次性的编译器进程靠退出回收内存，故意不释放 AST、代码生成的东西）；
    // 常驻进程里必须关掉，不然每编一次漏一大块
    if (inv && !g_keep_disable_free) {
        inv->getFrontendOpts().DisableFree = false;
        inv->getCodeGenOpts().DisableFree = false;
    }
    return inv;
}

// 跑一个前端动作（编目标文件、出 IR、读头文件……）；out 不为空时目标文件写进它（内存里，不落盘）
inline bool run_action(std::shared_ptr<clang::CompilerInvocation> inv, Diags &d,
                       llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs, clang::FrontendAction &act,
                       llvm::SmallVectorImpl<char> *out = nullptr) {
    clang::CompilerInstance ci(std::move(inv));
    ci.setDiagnostics(d.engine);
    ci.setVirtualFileSystem(vfs);
    ci.createFileManager();
    if (out) {
        out->clear();
        ci.setOutputStream(std::make_unique<llvm::raw_svector_ostream>(*out));
    }
    return ci.ExecuteAction(act) && !d.engine->hasErrorOccurred() && (!out || !out->empty());
}

inline bool emit_obj(std::shared_ptr<clang::CompilerInvocation> inv, Diags &d,
                     llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs, llvm::SmallVectorImpl<char> &out) {
    clang::EmitObjAction act;
    return run_action(std::move(inv), d, std::move(vfs), act, &out);
}

inline bool compile_c(const std::string &path, llvm::SmallVectorImpl<char> &out,
                      const std::vector<std::string> &flags = kDevFlags) {
    auto vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(path, d, vfs, flags);
    return inv && emit_obj(std::move(inv), d, vfs, out);
}

// 照生成的 C 的样子造的 400 个函数（3605 行）：ir_route 生成的 IR 和它一一对应，两条路径拿它比
inline std::string big_source() {
    std::string s = "#include <stdint.h>\n#include <stddef.h>\n"
                    "typedef struct { float x, y, z; } geo_Vec3;\n"
                    "typedef struct { const geo_Vec3 *ptr; size_t len; } bs_slice_geo_Vec3;\n"
                    "typedef struct { float value; uint16_t err; } bs_result_f32;\n";
    for (int i = 0; i < 400; i++) {
        std::string n = std::to_string(i);
        s += "bs_result_f32 geo_total_" + n + "(bs_slice_geo_Vec3 xs) {\n    float sum = 0;\n"
             "    for (size_t i = 0; i < xs.len; i++) {\n        geo_Vec3 v = xs.ptr[i];\n"
             "        sum += v.x * v.x + v.y * v.y + v.z * v.z + " + n + ".0f;\n    }\n"
             "    if (sum > 1e9f) return (bs_result_f32){ .err = 1 };\n"
             "    return (bs_result_f32){ .value = sum };\n}\n";
    }
    return s;
}

// 在崩溃恢复里跑：编译器里崩了（访问违例、report_fatal_error）只算这次失败，进程接着用
enum class Outcome { ok, error, crashed };
inline const char *outcome_name(Outcome o) {
    return o == Outcome::ok ? "ok" : o == Outcome::error ? "error" : "crashed";
}

inline Outcome run_safely(const std::function<bool()> &compile) {
    llvm::CrashRecoveryContext crc;
    bool ok = false;
    if (!crc.RunSafely([&] { ok = compile(); })) return Outcome::crashed;
    return ok ? Outcome::ok : Outcome::error;
}

// ---- 起进程：链接、跑产物、调试器 ----

struct ToolResult {
    int rc;
    std::string text; // stdout + stderr
};

// 起一个进程等它结束；输出落到 out_dir 里的 <log>.out.txt / .err.txt 再读回来
inline ToolResult run_tool(const std::string &program, const std::vector<std::string> &args, const std::string &log) {
    std::string out_path = path_of(log + ".out.txt"), err_path = path_of(log + ".err.txt");
    llvm::SmallVector<llvm::StringRef, 16> argv = {program};
    for (auto &a : args) argv.push_back(a);
    std::optional<llvm::StringRef> redirects[3] = {llvm::StringRef(""), llvm::StringRef(out_path),
                                                   llvm::StringRef(err_path)};
    std::string err;
    int rc = llvm::sys::ExecuteAndWait(program, argv, std::nullopt, redirects, 0, 0, &err);
    std::string text = read_text(out_path) + read_text(err_path);
    if (rc < 0) text += err;
    return {rc, text};
}

inline std::string target_arg() { return kTargetArgs[0]; }

// clang driver + lld 链出可执行文件（带调试信息：Windows 出 PDB，去掉 mingw 的 CRT 带进来的 DWARF，lldb 才读 PDB）
// cxx：有 C++ 的目标文件时用 clang++ 链（带上 C++ 标准库和异常的运行时）
inline ToolResult link_exe(const std::vector<std::string> &objs, const std::string &exe, bool cxx = false) {
    std::vector<std::string> args = {target_arg(), "-g", "-o", exe};
    args.insert(args.end(), objs.begin(), objs.end());
#ifdef _WIN32
    args.push_back("-Wl,--pdb=" + exe.substr(0, exe.size() - 4) + ".pdb");
    args.push_back("-Wl,--strip-debug");
#endif
    return run_tool(cxx ? tool_path("clang++") : g_clang, args, llvm::sys::path::filename(exe).str() + ".link");
}

inline ToolResult link_dylib(const std::vector<std::string> &objs, const std::string &lib) {
    std::vector<std::string> args = {target_arg(), "-shared", "-o", lib};
    args.insert(args.end(), objs.begin(), objs.end());
    return run_tool(g_clang, args, llvm::sys::path::filename(lib).str() + ".link");
}

// 进程开头调一次：本机目标、整个进程的崩溃恢复
inline void init_llvm() {
    llvm::InitializeNativeTarget();
    llvm::InitializeNativeTargetAsmPrinter();
    llvm::InitializeNativeTargetAsmParser();
    llvm::CrashRecoveryContext::Enable();
}

} // namespace spike
