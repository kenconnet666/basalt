// basalt 命令行（第一批）：
//   basalt run <文件.bsl> [--release] [-- 参数…]   编出来跑
//   basalt build <文件.bsl> [--release] [--tests] [--deny-warnings] [--sanitize=address|thread] [-o 产物]   编出可执行文件（--tests：测试程序）
//                （--release --remarks：打出优化备注，内联、向量化、循环展开做了 / 没做什么，位置在 .bsl）
//                （--deny-warnings：有警告就失败；消毒器：address 两个平台、thread 只在 Linux；--profile：std.core.prof 接 Tracy；run / test 也收）
//   basalt test <文件.bsl> [--release] [-- 名字片段…] 跑测试块（build.md 第 3 节）
//                run / test 加 --coverage：用户自己的包插覆盖率计数，跑完打印每个文件跑到的行、写 lcov（第八批）
//                run 加 --hot：跑起来以后存盘一次打一次补丁（按函数换，syntax.md 第 20 节）
//   basalt bench <文件.bsl> [-- 名字片段…]       跑基准块（-O2）
//   basalt fuzz <文件.bsl> [--time=秒] [-- 名字片段]  把一个模糊测试块交给 libFuzzer 跑（语料在 包/fuzz/<名字>/）
//   basalt fuzz <文件.bsl> --minimize [-- 名字片段]   精简语料：只留增加覆盖的输入（libFuzzer 的 -merge）
//   basalt debug <文件.bsl> [-- 参数…]            编 debug 档、在 lldb 里起（装好 runtime/basalt_lldb.py 的格式化器）
//   basalt add <链接> [名字]                       下载外部包、算哈希、写进 package.jsonc 的 deps
//   basalt fmt [--check] [路径…]                  格式化（只动空白；--check 列出要改的、退出码 1）
//   basalt doc [路径] [--out=目录]                 把包里 pub 的声明和文档注释生成 Markdown（默认 basalt-out/doc）
//   basalt fix [--check] [路径…]                  把诊断里带的改法改进文件（没用的 import、局部变量、返回值……）
//   basalt lsp                                     语言服务器（标准输入输出，编辑器插件起它）
//   basalt mcp                                     给 AI 代理的 MCP（标准输入输出，一行一条 JSON-RPC）
//   basalt clean [--out-dir=…]                    删产物目录（默认 basalt-out）
//   basalt explain <编号>                         报错编号的说明和例子（S021、L004……）
//   basalt env                                     工具链的各个路径（JSON，同 zig env；编辑器插件从这里拿 lldb-dap 和格式化器）
//   basalt dump tokens|ast|names|decls|llvm|c-import <文件.bsl> [--release]  转储记号 / 语法树 / 收完的名字 / 解析完的声明 / 生成的 LLVM IR / C 头文件翻成的 basalt 源码
//   basalt test-cases [--o2-again] [--slow] [路径里的一段 …] 跑 tests/cases 的用例语料（--o2-again：只做“再过一遍 O2”的自查；--slow：// #slow 的也跑）
//   basalt test-self [名字里的一段]                 跑编译器自己的单元测试
#include "build/driver.h"
#include "daemon/daemon.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/InitLLVM.h>
#include <llvm/Support/JSON.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/Threading.h>
#include <llvm/Support/TimeProfiler.h>

#include <algorithm>
#include <thread>

using namespace bs;

static int usage() {
    llvm::errs() << "usage:\n"
                    "  basalt run <file.bsl> [--release] [--coverage | --hot] [-- args...]\n"
                    "  basalt build <file.bsl> [--release [--remarks]] [--tests] [--deny-warnings] [--sanitize=address|thread] [--profile] [-o output]\n"
                    "  basalt test <file.bsl> [--release] [--deny-warnings] [--coverage] [--slow] [-- name-part...]\n"
                    "  basalt check [path] [--deny-warnings]\n"
                    "  basalt bench <file.bsl> [-- name-part...]\n"
                    "  basalt fuzz <file.bsl> [--time=seconds | --minimize] [-- name-part]\n"
                    "  basalt debug <file.bsl> [-- args...]\n"
                    "  basalt add <url> [name] [--dir=folder-in-the-archive]\n"
                    "  basalt fmt [--check] [path...]\n"
                    "  basalt doc [path] [--out=dir]\n"
                    "  basalt fix [--check] [path...]\n"
                    "  basalt lsp\n"
                    "  basalt mcp\n"
                    "  basalt env\n"
                    "  basalt explain <code>\n"
                    "  basalt clean [--out-dir=dir]\n"
                    "  basalt dump tokens|ast|names|decls|llvm|c-import <file.bsl> [--release]\n"
                    "  basalt test-cases [--o2-again] [--slow] [path-part...]\n"
                    "  basalt test-self [name-part]\n"
                    "run / build / test / bench / fuzz also take --format=json: diagnostics as one JSON object per line\n"
                    "and --hints: also show weak warnings (suggestions such as S111)\n"
                    "test / check / build on a folder with basalt.workspace.jsonc (or no path in one) run every member\n";
    return 2;
}

// basalt env：工具链找不到也打（error 里说原因），调试器的几个程序和工具链里的 clang 放在一起
static int print_env(const char *argv0) {
    Toolchain tc = find_toolchain(argv0);
    auto native = [](const llvm::Twine &p) { // 本机的分隔符（找工具链时拼出来的路径斜杠混着）
        llvm::SmallString<256> s;
        llvm::sys::path::native(p, s);
        return std::string(s);
    };
    llvm::json::Object env{{"exe", native(llvm::sys::fs::getMainExecutable(argv0, (void *)&print_env))}, {"target", target_triple()}};
    if (!tc.runtime.empty()) {
        env["runtime"] = native(tc.runtime);
        env["lldb_formatters"] = native(tc.runtime + "/basalt_lldb.py");
    }
    if (!tc.clang.empty()) {
        llvm::StringRef bin = llvm::sys::path::parent_path(tc.clang);
        env["clang"] = native(tc.clang);
        env["lldb"] = native(bin + "/lldb" + exe_suffix());
        env["lldb_dap"] = native(bin + "/lldb-dap" + exe_suffix());
    }
    if (!tc.ok()) env["error"] = tc.error;
    llvm::outs() << llvm::formatv("{0:2}", llvm::json::Value(std::move(env))) << "\n";
    return tc.ok() ? 0 : 1;
}

#if LLVM_ADDRESS_SANITIZER_BUILD
// 编译器自己带 ASan（CMake 的 BASALT_ASAN）时 ASan 的默认选项（环境变量 ASAN_OPTIONS 还能改）：LLVM 的库没带 ASan，
// Allocator.h 这样的头文件里的内联函数在我们这边插了桩、给新的内存块手动下毒，到了 LLVM 库里（没插桩的那份）分配时不解毒，
// 报假的 use-after-poison（Linux 的 StringSaver::save 踩过）。关掉手动下毒：分配器块里的越界查不到了，别的照查
extern "C" const char *__asan_default_options() { return "allow_user_poisoning=0"; }
#endif

int main(int argc, char **argv) {
    llvm::InitLLVM init(argc, argv);
    init_llvm();
    if (argc < 2) return usage();
    StringRef cmd = argv[1];
    std::vector<std::string> args(argv + 2, argv + argc);

    if (cmd == "test-self") return test::run_all(args.empty() ? "" : args[0]) ? 1 : 0;
    if (cmd == "lsp") { // 语言服务器（标准输入输出）：工具链找不到也跑（只是读不了 C 头文件）
        Toolchain tc = find_toolchain(argv[0]);
        return daemon::run_lsp(tc.ok() ? &tc : nullptr);
    }
    if (cmd == "mcp") { // 给 AI 代理的 MCP（标准输入输出，一行一条）：工具链找不到也跑（只是 build / run / test 用不了）
        Toolchain tc = find_toolchain(argv[0]);
        if (tc.ok()) add_toolchain_to_path(tc);
        return daemon::run_mcp(tc.ok() ? &tc : nullptr);
    }
    if (cmd == "env") return print_env(argv[0]);
    if (cmd == "explain") { // basalt explain S021
        if (args.size() != 1) return usage();
        if (std::optional<std::string> text = explain_code(args[0])) {
            llvm::outs() << *text;
            return 0;
        }
        report(llvm::errs()) << "no error code '" << args[0] << "' (codes look like S021, L004, P001, B002, C001)";
        return 1;
    }
    if (cmd == "clean") { // basalt clean [--out-dir=…]：删产物目录
        std::string dir = BuildOptions{}.out_dir;
        for (const std::string &a : args)
            if (StringRef(a).starts_with("--out-dir=")) dir = a.substr(10);
            else return usage();
        if (std::error_code ec = llvm::sys::fs::remove_directories(dir)) {
            report(llvm::errs()) << "can't remove " << dir << ": " << ec.message();
            return 1;
        }
        return 0;
    }
    // 工作区（std.md 第 6 节）：fmt / fix 不写路径、或者路径是带 basalt.workspace.jsonc 的文件夹时，换成它的每个成员（同 check）
    auto expand_workspace = [](std::vector<std::string> &paths) {
        if (paths.size() > 1) return true;
        std::string dir = paths.empty() ? std::string(".") : paths[0];
        if (!llvm::sys::fs::is_directory(dir)) return true;
        std::optional<std::vector<std::string>> members = workspace_members(dir, llvm::errs());
        if (!members) return true;
        if (members->empty()) return false;
        paths.clear();
        for (const std::string &m : *members) paths.push_back(path_join(dir, m));
        return true;
    };
    if (cmd == "fmt") { // basalt fmt [--check] [路径…]：不要工具链
        bool check = std::find(args.begin(), args.end(), "--check") != args.end();
        std::vector<std::string> paths;
        for (const std::string &a : args)
            if (a != "--check") paths.push_back(a);
        if (!expand_workspace(paths)) return 1;
        return format_paths(paths, check, llvm::errs());
    }
    if (cmd == "doc") { // basalt doc [路径] [--out=目录]：入口所在的包的文档（Markdown），默认写到 basalt-out/doc；标准库的是 basalt doc std/core
        Toolchain tc = find_toolchain(argv[0]);
        std::string input = ".", out = BuildOptions{}.out_dir + "/doc";
        for (const std::string &a : args)
            if (StringRef(a).starts_with("--out=")) out = a.substr(6);
            else input = a;
        return doc_paths(tc.ok() ? &tc : nullptr, input, out, llvm::errs());
    }
    if (cmd == "fix") { // basalt fix [--check] [路径…]：工具链找不到也跑（只是读不了 C 头文件）
        Toolchain tc = find_toolchain(argv[0]);
        bool check = std::find(args.begin(), args.end(), "--check") != args.end();
        std::vector<std::string> paths;
        for (const std::string &a : args)
            if (a != "--check") paths.push_back(a);
        if (!expand_workspace(paths)) return 1;
        return fix_paths(tc.ok() ? &tc : nullptr, paths, check, llvm::errs());
    }
    if (cmd == "add") { // basalt add <url> [名字] [--dir=子目录]：不要工具链
        std::string subdir;
        std::vector<std::string> pos;
        for (const std::string &a : args)
            if (StringRef(a).starts_with("--dir=")) subdir = a.substr(6);
            else pos.push_back(a);
        if (pos.empty() || pos.size() > 2) return usage();
        return add_dependency(pos[0], pos.size() > 1 ? pos[1] : "", package_store(), llvm::outs(), subdir);
    }

    Toolchain tc = find_toolchain(argv[0]);
    if (!tc.ok()) {
        report(llvm::errs()) << tc.error;
        return 1;
    }
    add_toolchain_to_path(tc); // 下面的命令会跑编出来的程序：消毒器要找得到 llvm-symbolizer
    if (cmd == "test-cases") {
        std::string root = "tests/cases";
        bool o2 = false, slow = false; // --o2-again：再过一遍 O2 的自查；--slow：// #slow 的也跑
        while (!args.empty() && (args[0] == "--o2-again" || args[0] == "--slow")) {
            (args[0] == "--slow" ? slow : o2) = true;
            args.erase(args.begin());
        }
        return run_cases(tc, root, args, o2, slow) ? 1 : 0;
    }

    BuildOptions o;
    std::vector<std::string> rest; // run 的 -- 后面的参数
    std::vector<std::string> fuzz_args; // basalt fuzz 给 libFuzzer 的
    bool minimize = false;
    bool slow = false;                  // basalt test --slow：@slow 的测试也跑
    bool hot = false;                   // basalt run --hot
    bool remarks = false;               // basalt build --release --remarks
    bool time_trace = false;            // --time-trace：各阶段的时间写成 Chrome / Perfetto 看的 JSON
    std::string what;
    for (size_t i = 0; i < args.size(); i++) {
        const std::string &a = args[i];
        if (a == "--") {
            rest.assign(args.begin() + (long)i + 1, args.end());
            break;
        }
        if (a == "--release") o.release = true;
        else if (a == "--deny-warnings") o.deny_warnings = true;
        else if (a == "--sanitize=address") o.sanitize = Sanitizer::address;
        else if (a == "--sanitize=thread") {
#ifdef _WIN32
            report(llvm::errs()) << "--sanitize=thread only works on Linux (ThreadSanitizer has no Windows runtime)";
            return 1;
#else
            o.sanitize = Sanitizer::thread;
#endif
        }
        else if (a == "--coverage" && (cmd == "run" || cmd == "test")) o.coverage = true;
        else if (a == "--hot" && cmd == "run") hot = true;
        else if (a == "--tests" && cmd == "build") o.entry = Entry::tests; // 只编测试程序（编辑器里调试一个测试）
        else if (a == "--remarks" && cmd == "build") remarks = true;
        else if (a == "--time-trace") time_trace = true;
        else if (a == "--profile") o.profile = true; // std.core.prof 接 Tracy
        else if (StringRef(a).starts_with("--out-dir=")) o.out_dir = a.substr(10); // 产物放哪（默认 basalt-out）
        else if (StringRef(a).starts_with("--cache-dir=")) o.cache_dir = a.substr(12); // 按内容的缓存放哪（默认 <out-dir>/cache）
        else if (StringRef(a).starts_with("--time=") && cmd == "fuzz") fuzz_args.push_back("-max_total_time=" + a.substr(7));
        else if (a == "--format=json") set_diag_format(DiagFormat::json); // 诊断一条一行 JSON（给 CI 和别的工具读）
        else if (a == "--format=text") set_diag_format(DiagFormat::text);
        else if (a == "--hints") set_show_hints(true); // 也显示弱警告（S111 这类）
        else if (a == "--minimize" && cmd == "fuzz") minimize = true; // 只精简语料（libFuzzer 的 -merge），不跑新的
        else if (a == "--slow" && cmd == "test") slow = true;
        else if (StringRef(a).starts_with("--threads=")) o.threads = (unsigned)std::max(1, atoi(a.c_str() + 10)); // 一个构建里同时编几个模块
        else if (a == "-o" && i + 1 < args.size()) o.exe = args[++i];
        else if (cmd == "dump" && what.empty()) what = a;
        else if (o.input.empty()) o.input = a;
        else return usage();
    }
    // 按一个路径跑一个命令（工作区里每个成员跑一遍）
    auto run_input = [&](BuildOptions o) -> int {
        if (cmd == "check") return check(tc, o, llvm::errs());
        if (remarks) { // 优化备注来自 -O2 的 pass：要写明 release（显式，不悄悄换档）
            if (!o.release) {
                report(llvm::errs()) << "--remarks shows what the optimizer did and didn't do; it needs --release";
                return 1;
            }
            o.on_remark = [](const Remark &r) {
                llvm::errs() << display_path(r.file) << ":" << r.line << ":" << r.col << ": remark[" << r.pass << "]: " << r.message << "\n";
            };
        }

        if (time_trace) llvm::timeTraceProfilerInitialize(500, "basalt"); // 只记超过 0.5 ms 的段
        // 写出 --time-trace 的结果（同 clang 的 -ftime-trace）：产物目录下的 time-trace.json
        auto write_trace = [&] {
            if (!time_trace) return;
            std::string file = (llvm::Twine(o.out_dir) + "/time-trace.json").str();
            llvm::sys::fs::create_directories(o.out_dir);
            if (llvm::Error e = llvm::timeTraceProfilerWrite(file, file)) report(llvm::errs()) << "writing " << file << ": " << llvm::toString(std::move(e));
            else llvm::errs() << "time trace: " << file << " (open it in https://ui.perfetto.dev or chrome://tracing)\n";
            llvm::timeTraceProfilerCleanup();
        };
        if (cmd == "dump") return dump(tc, what, o);
        if (cmd == "test") o.entry = Entry::tests;
        if (cmd == "bench") o.entry = Entry::benches, o.release = true;
        if (hot) return run_hot(tc, o, rest);
        if (cmd == "debug") { // 编 debug 档，用工具链里的 lldb 起（装好 basalt 的格式化器）；-- 后面是给程序的参数
            std::string exe;
            if (!build(tc, o, exe, llvm::errs())) return 1;
            std::string lldb = (llvm::sys::path::parent_path(tc.clang) + "/lldb" + exe_suffix()).str();
            std::string import = "command script import \"" + (llvm::Twine(tc.runtime) + "/basalt_lldb.py").str() + "\"";
            std::vector<StringRef> argv = {lldb, "-o", import, "--", exe};
            for (const std::string &r : rest) argv.push_back(r);
            std::string err;
            int rc = run_process(lldb, argv, {}, 0, &err);
            if (rc < 0) report(llvm::errs()) << "running " << lldb << " failed: " << err;
            return rc;
        }
        if (cmd == "fuzz") { // libFuzzer 加 ASan（同 clang 的 -fsanitize=fuzzer,address）；-- 后面是模糊测试块名字的一段
            o.entry = Entry::fuzz;
            o.sanitize = Sanitizer::address;
            if (!rest.empty()) o.fuzz = rest[0];
        }
        if (cmd == "build" || cmd == "run" || cmd == "test" || cmd == "bench" || cmd == "fuzz") {
            std::string exe;
            BuildInfo info;
            bool built = build(tc, o, exe, llvm::errs(), &info);
            write_trace(); // 只记构建（跑程序的时间不算）
            if (!built) return 1;
            if (cmd == "build") {
                llvm::outs() << exe << "\n"; // 产物的路径（脚本拿它接着用）
                return 0;
            }
            if (cmd == "fuzz" && minimize) return minimize_corpus(exe, info.fuzz_name, info.fuzz_corpus, o.out_dir, llvm::errs());
            if (cmd == "fuzz") return run_fuzz(exe, info.fuzz_name, info.fuzz_corpus, o.out_dir, fuzz_args, {}, llvm::errs());
            if (o.coverage) llvm::sys::fs::remove(info.profile); // 上一次的计数
            std::vector<StringRef> argv2 = {exe};
            for (const std::string &r : rest) argv2.push_back(r);
            if (cmd == "test" && diag_format() == DiagFormat::json) argv2.push_back("--format=json"); // 测试的结果也是一行一个 JSON 事件（bs_test_main）
            if (cmd == "test" && slow) argv2.push_back("--slow"); // @slow 的也跑
            std::string test_threads = "--test-threads=" + std::to_string(o.threads);
            if (cmd == "test" && o.threads) argv2.push_back(test_threads); // 工作区里各成员同时跑时分到的线程数（测试程序里几个测试同时跑）
            std::string err;
            int rc = run_process(exe, argv2, {}, 0, &err);
            if (rc < 0) report(llvm::errs()) << "running " << exe << " failed: " << err;
            if (o.coverage && rc >= 0) {
                llvm::outs().flush();
                if (!coverage_report(exe, info.profile, info.coverage_sources, llvm::outs(), &err)) report(llvm::errs()) << err;
            }
            return rc;
        }
        return usage();
    };
    // 工作区（std.md 第 6 节，第十三批）：test / check / build 的路径是带 basalt.workspace.jsonc 的文件夹（不写路径时是当前文件夹）时，
    // 每个成员跑一遍（build 时成员的文件夹里有 main.bsl 的编它，别的只查），有一个没过退出码就是 1
    if (cmd == "test" || cmd == "check" || cmd == "build") {
        std::string dir = o.input.empty() ? std::string(".") : o.input;
        if (llvm::sys::fs::is_directory(dir))
            if (std::optional<std::vector<std::string>> members = workspace_members(dir, llvm::errs())) {
                if (members->empty()) return 1;
                // test / check：每个成员起一个子进程同时跑（用户 2026-12-11：CI 的测试能并行就并行），各自的输出攒在临时文件里、
                // 按成员的先后打；子进程各自的构建分到几个线程。build 照旧一个个来
                if (cmd == "test" || cmd == "check") {
                    std::string self = llvm::sys::fs::getMainExecutable(argv[0], (void *)&main);
                    unsigned per = std::max(1u, llvm::hardware_concurrency().compute_thread_count() / (unsigned)members->size());
                    std::vector<std::string> out(members->size()), err(members->size());
                    std::vector<int> rcs(members->size(), 0);
                    std::vector<std::thread> ts;
                    for (size_t k = 0; k < members->size(); k++)
                        ts.emplace_back([&, k] {
                            llvm::SmallString<128> o_path, e_path;
                            llvm::sys::fs::createTemporaryFile("basalt-member", "out", o_path);
                            llvm::sys::fs::createTemporaryFile("basalt-member", "err", e_path);
                            // 各用各的输出目录（目标文件同名，一起写会互相盖掉），共用按内容的缓存（写缓存是原子的）
                            std::string sub = (*members)[k];
                            std::replace(sub.begin(), sub.end(), '/', '_');
                            std::vector<std::string> cargs = {self, cmd.str(), path_join(dir, (*members)[k]), "--threads=" + std::to_string(per),
                                                              "--out-dir=" + path_join(path_join(o.out_dir, "members"), sub),
                                                              "--cache-dir=" + cache_root(o)};
                            for (const std::string &a : args)
                                if (a != o.input && !StringRef(a).starts_with("--threads=") && !StringRef(a).starts_with("--out-dir=") &&
                                    !StringRef(a).starts_with("--cache-dir="))
                                    cargs.push_back(a);
                            std::vector<StringRef> refs(cargs.begin(), cargs.end());
                            std::optional<StringRef> redirects[] = {StringRef(""), StringRef(o_path), StringRef(e_path)};
                            std::string why;
                            rcs[k] = run_process(self, refs, redirects, 0, &why);
                            if (auto b = llvm::MemoryBuffer::getFile(o_path)) out[k] = (*b)->getBuffer().str();
                            if (auto b = llvm::MemoryBuffer::getFile(e_path)) err[k] = (*b)->getBuffer().str();
                            if (rcs[k] < 0) err[k] += "running the member failed: " + why + "\n";
                            llvm::sys::fs::remove(o_path);
                            llvm::sys::fs::remove(e_path);
                        });
                    for (std::thread &t : ts) t.join();
                    int rc = 0;
                    for (size_t k = 0; k < members->size(); k++) {
                        llvm::outs() << "== " << (*members)[k] << "\n" << out[k];
                        llvm::outs().flush();
                        llvm::errs() << err[k];
                        llvm::errs().flush();
                        if (rcs[k] != 0) rc = 1;
                    }
                    return rc;
                }
                int rc = 0;
                for (const std::string &m : *members) {
                    llvm::outs() << "== " << m << "\n";
                    llvm::outs().flush();
                    BuildOptions mo = o;
                    std::string mdir = path_join(dir, m), main_file = path_join(mdir, "main.bsl");
                    bool has_main = llvm::sys::fs::exists(main_file);
                    mo.input = cmd == "build" && has_main ? main_file : mdir;
                    if ((cmd == "build" && !has_main ? check(tc, mo, llvm::errs()) : run_input(mo)) != 0) rc = 1;
                }
                return rc;
            }
    }
    if (o.input.empty()) return usage();
    return run_input(o);
}
