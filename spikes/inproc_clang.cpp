// 验证：常驻进程里直接调 clang / LLVM 的库编 C（不起 clang 进程），结论和数字在 docs/daemon.md 第 2 节。
//   Windows：链 llvm-mingw 自带的 libLLVM-23.dll / libclang-cpp.dll（run.ps1 inproc_clang）
//   Linux：链 apt.llvm.org 的 libLLVM / libclang-cpp（run.sh inproc_clang）
//   inproc_clang bench  <clang> <out_dir>   进程内编 C、重复编计时、多线程并行、内存里的预编译开头
//   inproc_clang leak   <clang> <out_dir>   每种编法连编 150 次，看每次涨多少内存
//   inproc_clang robust <clang> <out_dir>   报错和崩溃后接着用、长跑看内存、产物是否确定、混着出错的高并发
//   inproc_clang hot    <clang> <out_dir>   热重载整条路：改源码 → 进程内编 → 链成 DLL / .so → 装进在跑的进程 → 调到新代码
//   最后加 --keep-disable-free：照 driver 的默认留着 -disable-free（对照组，看不关它漏多少）
// 测试用的 C 源码都由程序自己写进 out_dir（两个平台一样）。
#include "common.h"

#include <clang/Frontend/PrecompiledPreamble.h>
#include <clang/Serialization/PCHContainerOperations.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <thread>

using namespace spike;

// ---- 内存里的预编译开头 ----

// 文件开头的 #include 块预编译好放内存，之后每次编都复用（clangd 的做法）
struct Preamble {
    std::string path;
    std::unique_ptr<llvm::MemoryBuffer> source; // 建的时候的内容；之后只要开头那段不变就能复用
    clang::PreambleBounds bounds{0, false};
    std::optional<clang::PrecompiledPreamble> pch;
};

static bool build_preamble(const std::string &path, Preamble &p) {
    auto vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(path, d, vfs);
    auto buf = llvm::MemoryBuffer::getFile(path);
    if (!inv || !buf) return false;
    p.path = path;
    p.source = std::move(*buf);
    p.bounds = clang::ComputePreambleBounds(inv->getLangOpts(), p.source->getMemBufferRef(), 0);
    clang::PreambleCallbacks callbacks;
    auto built = clang::PrecompiledPreamble::Build(*inv, p.source.get(), p.bounds, d.engine, vfs,
                                                   std::make_shared<clang::PCHContainerOperations>(),
                                                   /*StoreInMemory=*/true, "", callbacks);
    if (!built) {
        std::fprintf(stderr, "preamble build failed: %s\n", built.getError().message().c_str());
        return false;
    }
    p.pch.emplace(std::move(*built));
    return true;
}

// 用预编译好的开头编 p.path，内容是 contents（空指针就用建的时候的内容）
static bool compile_with_preamble(const Preamble &p, llvm::SmallVectorImpl<char> &out,
                                  const std::string *contents = nullptr) {
    llvm::IntrusiveRefCntPtr<llvm::vfs::FileSystem> vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(p.path, d, vfs);
    if (!inv) return false;
    llvm::StringRef text = contents ? llvm::StringRef(*contents) : p.source->getBuffer();
    // 主文件按内存里的内容重映射；编译器实例接管这块内存，所以每次给一份拷贝
    std::unique_ptr<llvm::MemoryBuffer> main = llvm::MemoryBuffer::getMemBufferCopy(text, p.path);
    if (!p.pch->CanReuse(*inv, main->getMemBufferRef(), p.bounds, *vfs)) return false;
    p.pch->AddImplicitPreamble(*inv, vfs, main.release());
    return emit_obj(std::move(inv), d, vfs, out);
}

// ---- 测试源码 ----

// 头文件重的开头：Windows 是 windows.h，Linux 拿一串常用的系统头文件凑
static std::string heavy_includes() {
#ifdef _WIN32
    return "#include <windows.h>\n#include <stdio.h>\n";
#else
    return "#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <pthread.h>\n#include <math.h>\n"
           "#include <time.h>\n#include <signal.h>\n#include <sys/socket.h>\n#include <netinet/in.h>\n"
           "#include <arpa/inet.h>\n#include <sys/stat.h>\n#include <fcntl.h>\n#include <dirent.h>\n#include <wchar.h>\n";
#endif
}

static void write_sources() {
    write_text(path_of("hello.c"),
               "#include <stdio.h>\n#include <stdint.h>\n"
               "typedef struct { const uint8_t *ptr; size_t len; } bs_str;\n"
               "static int64_t sum_bytes(bs_str s) { int64_t t = 0; for (size_t i = 0; i < s.len; i++) t += s.ptr[i]; return t; }\n"
               "int main(void) { bs_str s = { (const uint8_t *)\"basalt\", 6 };\n"
               "  printf(\"hello from in-process clang: sum=%lld\\n\", (long long)sum_bytes(s)); return 0; }\n");
    write_text(path_of("big.c"), big_source());
    write_text(path_of("heavy.c"), heavy_includes() + "int heavy_fn(int x) { return x * 3 + (int)sizeof(FILE); }\n");
    write_text(path_of("bad.c"), "int broken(void) { return undeclared_name + ; }\n");
    write_text(path_of("crash.c"), "#pragma clang __debug crash\nint after_crash;\n");
    write_text(path_of("fatal.c"), "#pragma clang __debug llvm_fatal_error\nint after_fatal;\n");
}

// ---- bench ----

using CompileFn = std::function<bool(llvm::SmallVectorImpl<char> &)>;

static void bench_serial(const char *label, int n, const CompileFn &compile) {
    llvm::SmallVector<char, 0> obj;
    std::printf("%-12s", label);
    for (int i = 0; i < n; i++) {
        double t0 = now_ms();
        bool ok = compile(obj);
        std::printf(" %6.1f%s", now_ms() - t0, ok ? "" : "(FAIL)");
    }
    std::printf("  ms  (%zu bytes)\n", obj.size());
}

static void bench_parallel(const char *label, int threads, int per_thread, const CompileFn &compile) {
    std::atomic<int> fails{0};
    std::atomic<uint64_t> first_hash{0};
    double t0 = now_ms();
    std::vector<std::thread> pool;
    for (int t = 0; t < threads; t++)
        pool.emplace_back([&] {
            llvm::SmallVector<char, 0> obj;
            for (int i = 0; i < per_thread; i++) {
                if (!compile(obj)) {
                    fails++;
                    continue;
                }
                uint64_t expect = 0, h = fnv1a(obj);
                first_hash.compare_exchange_strong(expect, h);
                if (h != first_hash.load()) fails++; // 同一份输入，产物应该一个字节都不差
            }
        });
    for (auto &th : pool) th.join();
    double wall = now_ms() - t0;
    std::printf("%-12s %2d threads x %d: wall %7.1f ms, %6.1f ms/job, fails %d\n", label, threads, per_thread, wall,
                wall / (threads * per_thread), fails.load());
}

static int cmd_bench() {
    llvm::SmallVector<char, 0> obj;
    double t0 = now_ms();
    if (!compile_c(path_of("hello.c"), obj) || !write_bytes(path_of("hello.o"), obj)) return 1;
    std::printf("hello.c -> hello.o: %.1f ms, %zu bytes\n", now_ms() - t0, obj.size());

    CompileFn big = [](llvm::SmallVectorImpl<char> &o) { return compile_c(path_of("big.c"), o); };
    CompileFn heavy = [](llvm::SmallVectorImpl<char> &o) { return compile_c(path_of("heavy.c"), o); };
    bench_serial("big.c", 6, big);
    bench_serial("heavy.c", 6, heavy);
    bench_parallel("big.c", 1, 8, big);
    bench_parallel("big.c", 8, 8, big);
    bench_parallel("big.c", 32, 4, big);

    Preamble pre;
    t0 = now_ms();
    if (!build_preamble(path_of("heavy.c"), pre)) return 1;
    std::printf("preamble of heavy.c: build %.1f ms\n", now_ms() - t0);
    CompileFn heavy_pre = [&](llvm::SmallVectorImpl<char> &o) { return compile_with_preamble(pre, o); };
    bench_serial("heavy.c+pre", 6, heavy_pre);
    bench_parallel("heavy.c+pre", 8, 8, heavy_pre);
    if (!heavy_pre(obj) || !write_bytes(path_of("heavy_pre.o"), obj)) return 1;
    return 0;
}

// ---- robust ----

static int cmd_robust() {
    int problems = 0;
    llvm::SmallVector<char, 0> obj;
    auto expect = [&](const char *what, Outcome got, Outcome want) {
        std::printf("  %-34s %-8s%s\n", what, outcome_name(got), got == want ? "" : "   <-- unexpected");
        if (got != want) problems++;
    };

    // 1. 报错、崩溃、report_fatal_error 之后进程照样能用
    std::printf("errors and crashes (each followed by a normal compile):\n");
    std::fprintf(stderr, "---- expected diagnostics below (bad.c / crash.c / fatal.c) ----\n");
    struct Case {
        const char *file;
        Outcome want;
    } cases[] = {{"bad.c", Outcome::error}, {"crash.c", Outcome::crashed}, {"fatal.c", Outcome::crashed}};
    for (auto &c : cases) {
        expect(c.file, run_safely([&] { return compile_c(path_of(c.file), obj); }), c.want);
        expect("  then big.c", run_safely([&] { return compile_c(path_of("big.c"), obj); }), Outcome::ok);
    }

    // 2. 长跑：300 次混着编（big.c、heavy.c+预编译开头、hello.c），看内存涨不涨、产物变不变
    Preamble pre;
    if (!build_preamble(path_of("heavy.c"), pre)) return 1;
    uint64_t hashes[3] = {0, 0, 0};
    int changed = 0;
    std::printf("long run (300 mixed compiles), private memory:\n  start %.1f MB", private_bytes() / 1048576.0);
    for (int i = 1; i <= 300; i++) {
        int kind = i % 3;
        bool ok = kind == 0   ? compile_c(path_of("big.c"), obj)
                  : kind == 1 ? compile_with_preamble(pre, obj)
                              : compile_c(path_of("hello.c"), obj);
        if (!ok) problems++;
        uint64_t h = fnv1a(obj);
        if (!hashes[kind]) hashes[kind] = h;
        else if (hashes[kind] != h) changed++;
        if (i % 50 == 0) std::printf(" | %d: %.1f MB", i, private_bytes() / 1048576.0);
    }
    std::printf("\n  outputs differing from the first compile of the same input: %d\n", changed);
    problems += changed;

    // 3. 高并发：32 个线程各 40 次；with_crashes 时每 20 次里 1 次崩，另有 1 次报错；别的照常且产物不变
    static const char *kKindName[3] = {"big.c", "heavy.c+pre", "hello.c"};
    auto stress = [&](bool with_crashes) {
        std::atomic<int> crashed{0}, errors{0}, ok_jobs{0}, wrong{0};
        std::mutex log_mutex;
        auto report_wrong = [&](const char *job, Outcome r, bool hash_ok) {
            std::lock_guard<std::mutex> lock(log_mutex);
            std::printf("    wrong: %s -> %s%s\n", job, outcome_name(r), r == Outcome::ok && !hash_ok ? " (output differs)" : "");
            wrong++;
        };
        double t0 = now_ms();
        std::vector<std::thread> pool;
        for (int t = 0; t < 32; t++)
            pool.emplace_back([&, t] {
                llvm::SmallVector<char, 0> o;
                for (int i = 0; i < 40; i++) {
                    int k = (t * 40 + i) % 20;
                    if (k == 7 && with_crashes) {
                        Outcome r = run_safely([&] { return compile_c(path_of("crash.c"), o); });
                        if (r == Outcome::crashed) crashed++;
                        else report_wrong("crash.c", r, true);
                    } else if (k == 13) {
                        Outcome r = run_safely([&] { return compile_c(path_of("bad.c"), o); });
                        if (r == Outcome::error) errors++;
                        else report_wrong("bad.c", r, true);
                    } else {
                        int kind = k % 3;
                        Outcome r = run_safely([&] {
                            return kind == 0   ? compile_c(path_of("big.c"), o)
                                   : kind == 1 ? compile_with_preamble(pre, o)
                                               : compile_c(path_of("hello.c"), o);
                        });
                        bool hash_ok = r == Outcome::ok && fnv1a(o) == hashes[kind];
                        if (hash_ok) ok_jobs++;
                        else report_wrong(kKindName[kind], r, hash_ok);
                    }
                }
            });
        for (auto &th : pool) th.join();
        std::printf("stress 32 threads x 40 (%s): wall %.1f ms; ok %d, crashed %d, errors %d, wrong %d; memory %.1f MB\n",
                    with_crashes ? "1/20 crash, 1/20 error" : "1/20 error, no crash", now_ms() - t0, ok_jobs.load(),
                    crashed.load(), errors.load(), wrong.load(), private_bytes() / 1048576.0);
        problems += wrong.load();
    };
    stress(false);
    stress(true);
    stress(false); // 崩过很多次以后，正常的编译还对不对
    std::printf("robust: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

// ---- leak：每种编法单独连编 150 次，看每次涨多少（前 30 次当预热不算） ----

static int cmd_leak() {
    Preamble pre;
    if (!build_preamble(path_of("heavy.c"), pre)) return 1;
    struct Kind {
        const char *name;
        CompileFn fn;
    } kinds[] = {
        {"hello.c", [](llvm::SmallVectorImpl<char> &o) { return compile_c(path_of("hello.c"), o); }},
        {"big.c", [](llvm::SmallVectorImpl<char> &o) { return compile_c(path_of("big.c"), o); }},
        {"heavy.c", [](llvm::SmallVectorImpl<char> &o) { return compile_c(path_of("heavy.c"), o); }},
        {"heavy.c+pre", [&](llvm::SmallVectorImpl<char> &o) { return compile_with_preamble(pre, o); }},
        {"bad.c", [](llvm::SmallVectorImpl<char> &o) { return !compile_c(path_of("bad.c"), o); }},
    };
    std::fprintf(stderr, "---- bad.c diagnostics expected ----\n");
    llvm::SmallVector<char, 0> obj;
    for (auto &k : kinds) {
        for (int i = 0; i < 30; i++) k.fn(obj);
        size_t m0 = private_bytes();
        for (int i = 0; i < 120; i++) k.fn(obj);
        size_t m1 = private_bytes();
        std::printf("%-12s after warm-up %.1f MB -> after 120 more %.1f MB: %+.1f KB per compile\n", k.name,
                    m0 / 1048576.0, m1 / 1048576.0, ((double)m1 - (double)m0) / 1024.0 / 120);
    }
    return 0;
}

// ---- hot ----

// 热补丁源码：开头的 #include 块不变（复用预编译开头），只改函数体
static std::string patch_source(int k) {
    return heavy_includes() + "int patch_compute(int x) { return x * " + std::to_string(k) +
           " + (int)(sizeof(FILE) > 0); }\n";
}

static int cmd_hot() {
    std::string src = path_of("patch.c");
    write_text(src, patch_source(1));
    Preamble pre;
    double t0 = now_ms();
    if (!build_preamble(src, pre)) return 1;
    std::printf("preamble for patch.c: %.1f ms (once per session)\n", now_ms() - t0);

    int problems = 0;
    std::printf("%-4s %9s %9s %9s %9s %9s  %s\n", "rev", "save", "compile", "link", "load", "total", "result");
    for (int rev = 2; rev <= 11; rev++) {
        double t_start = now_ms();
        std::string text = patch_source(rev);
        write_text(src, text); // 编辑器存盘
        double t_saved = now_ms();

        llvm::SmallVector<char, 0> obj;
        if (run_safely([&] { return compile_with_preamble(pre, obj, &text); }) != Outcome::ok) return 1;
        std::string obj_path = path_of("patch" + std::to_string(rev) + ".o");
        std::string lib_path = path_of("patch" + std::to_string(rev) + kDylibExt);
        write_bytes(obj_path, obj);
        double t_compiled = now_ms();

        // 链成动态库：这里还是起 clang driver + lld 两个进程；常驻进程里换成补丁专用的链接器（存档实测约 10 ms）
        ToolResult link = link_dylib({obj_path}, lib_path);
        if (link.rc != 0) {
            std::fprintf(stderr, "link failed (%d): %s\n", link.rc, link.text.c_str());
            return 1;
        }
        double t_linked = now_ms();

        void *lib = load_dylib(lib_path); // 装进在跑的进程（就是这个进程），换掉函数指针
        auto fn = lib ? (int (*)(int))find_symbol(lib, "patch_compute") : nullptr;
        double t_loaded = now_ms();
        int got = fn ? fn(10) : -1, want = 10 * rev + 1;
        if (got != want) problems++;
        std::printf("%-4d %9.1f %9.1f %9.1f %9.1f %9.1f  patch_compute(10) = %d%s\n", rev, t_saved - t_start,
                    t_compiled - t_saved, t_linked - t_compiled, t_loaded - t_linked, t_loaded - t_start, got,
                    got == want ? "" : "  <-- wrong");
    }
    std::printf("hot: %s\n", problems ? "FAILED" : "every revision ran the new code");
    return problems ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        std::fprintf(stderr, "usage: inproc_clang bench|leak|robust|hot <clang> <out_dir> [--keep-disable-free]\n");
        return 2;
    }
    std::string cmd = argv[1];
    g_clang = argv[2];
    g_out_dir = argv[3];
    g_keep_disable_free = argc > 4 && std::strcmp(argv[4], "--keep-disable-free") == 0;
    init_llvm();
    write_sources();
    if (cmd == "bench") return cmd_bench();
    if (cmd == "robust") return cmd_robust();
    if (cmd == "hot") return cmd_hot();
    if (cmd == "leak") return cmd_leak();
    std::fprintf(stderr, "unknown command %s\n", cmd.c_str());
    return 2;
}
