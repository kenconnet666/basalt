// 用例语料的运行器（docs/compiler.md 第 5 节）：tests/cases 下一个 .bsl 一个用例，按子目录分——
//   lex/、syntax/  只词法 / 语法：诊断和 // #error 的期望一致；
//   sema/          整个检查：同上；
//   run/           编出来跑：诊断必须都有期望（一般是没有），退出码和输出对上 // #exit、// #output。
// 期望写在注释里：
//   // #error(S007): text   这一行要报一条诊断（警告也用它），代码可省，消息里要有 text
//   // #exit: 101           退出码（默认 0）
//   // #output: panic: …    标准输出 + 标准错误里要有这一段；可以写多行
//   // #release             release 档也编一遍跑，期望一样
//   // #slow：原因         不进默认的一遍（CI 跑的那遍）：长的、压测的、看时间的（比快慢、等超时）；test-cases --slow 才跑
//   // #test                按测试构建查 / 编（basalt test：查 test 块，run/ 的跑的是生成的测试 main）
//   // #o2-again: skip 原因  "再过一遍 O2"的自查跳过这个用例（变小的原因不在生成器、在 LLVM 的管线时用，原因写清楚）
//   // #sanitize: address    带消毒器编（thread 只在 Linux 跑）
//   // #coverage             插覆盖率计数编，跑完的报告接在输出后面（// #output 对它）
//   // #profile              按 --profile 编（std.core.prof 接 Tracy）
//   // #fuzz                 按 basalt fuzz 编，交给 libFuzzer 跑（固定的种子、至多一百万轮，语料用输出目录里空的）：
//                            找到崩溃是退出码 77，输出里有它的 panic
//   // #fuzz: minimize       同上，跑完以后再精简语料（basalt fuzz --minimize，libFuzzer 的 -merge），精简的说明接在输出后面
//   // #args: a b            程序的参数（空格分开；测试程序的是名字片段和 --format=json 这样的选项）
//   // #hot: 旧 => 新        按 basalt run --hot 跑（起一个 basalt 子进程）：程序打出第一行以后，把用例文件的拷贝里的“旧”
//                            换成“新”；可以写几行，一行是一次存盘（上一次的补丁打完、程序又多打了一行再改下一处）。
//                            输出是程序的和 hot: 的说明
// _ 开头的文件和目录是给别的用例 import 的模块，不单独跑；有 package.jsonc 的目录是一个包，只有它的 main.bsl 是用例（别的是包里的模块）。
#include "build/driver.h"
#include "cinterop/cinterop.h"

#include "sema/check.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/Format.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/Process.h>
#include <llvm/Support/Program.h>
#include <llvm/Support/ThreadPool.h>
#include <llvm/Support/Threading.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <mutex>
#include <optional>
#include <thread>

namespace bs {

namespace fs = llvm::sys::fs;
namespace path = llvm::sys::path;

namespace {

struct Expect {
    u32 line;
    std::string code, text;
    bool matched = false;
};

struct CaseSpec {
    std::vector<Expect> errors;
    std::vector<std::string> outputs;
    int exit_code = 0;
    bool release = false;
    bool test = false;
    std::string o2_skip; // 不为空：自查跳过，这是原因
    Sanitizer sanitize = Sanitizer::none; // // #sanitize: address / thread（thread 只在 Linux 跑）
    bool coverage = false;
    bool profile = false;
    bool fuzz = false;
    bool fuzz_minimize = false;
    bool slow = false; // // #slow：test-cases --slow 才跑
    std::vector<std::string> args; // #args
    std::vector<std::pair<std::string, std::string>> hot_edits; // // #hot: 旧 => 新
};

// 旧 => 新（原样的文字，按 " => " 分开）
bool parse_edit(StringRef d, std::pair<std::string, std::string> &out) {
    auto [from, to] = d.trim().split(" => ");
    if (from.empty() || to.empty()) return false;
    out = {from.str(), to.str()};
    return true;
}

// 改一处：第一个不在 // #hot 那几行里的 from
void apply_edit(std::string &text, const std::pair<std::string, std::string> &e) {
    for (size_t at = text.find(e.first); at != std::string::npos; at = text.find(e.first, at + 1)) {
        size_t bol = text.rfind('\n', at);
        bol = bol == std::string::npos ? 0 : bol + 1;
        if (StringRef(text).substr(bol, at - bol).contains("// #hot")) continue;
        text.replace(at, e.first.size(), e.second);
        return;
    }
}

CaseSpec parse_spec(const SourceFile &f) {
    CaseSpec spec;
    for (u32 line = 1; line <= f.line_starts.size(); line++) {
        StringRef text = f.line_text(line);
        size_t at = text.find("// #");
        if (at == StringRef::npos) continue;
        StringRef d = text.substr(at + 4).trim();
        if (d.consume_front("error")) {
            Expect e{line, "", ""};
            if (d.consume_front("(")) {
                size_t close = d.find(')');
                e.code = d.substr(0, close).str();
                d = d.substr(close + 1);
            }
            d.consume_front(":");
            e.text = d.trim().str();
            spec.errors.push_back(e);
        } else if (d.consume_front("exit:")) {
            d.trim().getAsInteger(10, spec.exit_code);
        } else if (d.consume_front("output:")) {
            spec.outputs.push_back(d.trim().str());
        } else if (d == "release") {
            spec.release = true;
        } else if (d == "test") {
            spec.test = true;
        } else if (d == "coverage") {
            spec.coverage = true;
        } else if (d == "fuzz") {
            spec.fuzz = true;
        } else if (d == "fuzz: minimize") {
            spec.fuzz = spec.fuzz_minimize = true;
        } else if (d.consume_front("args:")) {
            llvm::SmallVector<StringRef, 4> parts;
            d.split(parts, ' ', -1, false);
            for (StringRef a : parts) spec.args.push_back(a.str());
        } else if (d == "profile") {
            spec.profile = true;
        } else if (d.consume_front("slow")) { // // #slow：原因
            spec.slow = true;
        } else if (d.consume_front("hot:")) {
            std::pair<std::string, std::string> e;
            if (parse_edit(d, e)) spec.hot_edits.push_back(e);
        } else if (d.consume_front("o2-again:")) {
            d = d.trim();
            if (d.consume_front("skip")) spec.o2_skip = d.trim().empty() ? "(no reason given)" : d.trim().str();
        } else if (d.consume_front("sanitize:")) {
            d = d.trim();
            spec.sanitize = d == "address" ? Sanitizer::address : d == "thread" ? Sanitizer::thread : Sanitizer::none;
        }
    }
    return spec;
}

// 诊断和期望对一遍；不对的写进 why
bool match_diags(const Diags &d, const SourceFile &f, CaseSpec &spec, std::string &why) {
    bool ok = true;
    for (const Diag &x : d.all()) {
        if (x.severity == Severity::note) continue;
        u32 line = x.span.file == f.id ? f.line_of(x.span.begin) : 0;
        bool found = false;
        if (x.span.file && x.span.file != f.id) {
            // import 进来的模块里的（std 的泛型实例里报的）：算在它的附注里第一个落在用例文件里的那行（“在这里造的实例”，
            // 用的人看的就是那里）；没有就算意外的（期望只写在用例文件里）
            for (const Diag &n : x.notes)
                if (n.span.file == f.id) {
                    line = f.line_of(n.span.begin);
                    break;
                }
            if (!line) {
                const SourceFile &other = d.sources().get(x.span.file);
                ok = false;
                why += "  unexpected: " + other.path + ":" + std::to_string(other.line_of(x.span.begin)) + ": " + x.code + " " + x.message + "\n";
                continue;
            }
        }
        for (Expect &e : spec.errors) {
            if (e.matched || e.line != line) continue;
            if (!e.code.empty() && e.code != x.code) continue;
            if (!e.text.empty() && x.message.find(e.text) == std::string::npos) continue;
            e.matched = found = true;
            break;
        }
        if (!found) {
            ok = false;
            why += "  unexpected: line " + std::to_string(line) + ": " + x.code + " " + x.message + "\n";
        }
    }
    for (Expect &e : spec.errors)
        if (!e.matched) {
            ok = false;
            why += "  missing: line " + std::to_string(e.line) + ": " + e.code + " " + e.text + "\n";
        }
    return ok;
}

// p 在不在用例目录里的一个包里（往上到 root 为止，有没有 package.jsonc）
bool in_package(StringRef p, StringRef root) {
    for (StringRef d = path::parent_path(p); !d.empty() && d.size() > root.size(); d = path::parent_path(d))
        if (fs::exists(d + "/package.jsonc")) return true;
    return false;
}

std::string read_all(StringRef p) {
    auto buf = llvm::MemoryBuffer::getFile(p);
    return buf ? (*buf)->getBuffer().str() : std::string();
}

// // #hot 的用例：拷一份用例文件，起 basalt run --hot 它；程序每多打一行改一处（第一行以后改第一处），等它结束（至多 2 分钟）
bool run_hot_case(const std::string &file, const std::string &out_dir, const CaseSpec &spec, std::string &why) {
    std::string dir = out_dir + "/hot-cases", copy = dir + "/" + path::filename(file).str();
    fs::create_directories(dir);
    std::string text = read_all(file);
    if (!write_file_atomic(copy, llvm::ArrayRef<char>(text.data(), text.size()))) {
        why += "  can't write " + copy + "\n";
        return false;
    }
    static int anchor;
    std::string self = fs::getMainExecutable(nullptr, &anchor), out = copy + ".stdout.txt", err = copy + ".stderr.txt";
    std::optional<StringRef> redirects[] = {StringRef(""), StringRef(out), StringRef(err)};
    std::string out_flag = "--out-dir=" + out_dir;
    std::vector<StringRef> args = {self, "run", "--hot", out_flag, copy};
    ChildProcess child;
    std::string exec_err;
    if (!start_process(self, args, child, &exec_err, redirects)) {
        why += "  can't start " + self + ": " + exec_err + "\n";
        return false;
    }
    size_t edits = 0;
    std::optional<int> rc;
    auto deadline = std::chrono::steady_clock::now() + std::chrono::minutes(2);
    while (!(rc = poll_process(child, &exec_err))) {
        if (std::chrono::steady_clock::now() > deadline) {
            kill_process(child);
            rc = -2, exec_err = "timed out after 2 minutes";
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        if (edits == spec.hot_edits.size()) continue;
        std::string printed = read_all(out);
        if ((size_t)std::count(printed.begin(), printed.end(), '\n') <= edits) continue; // 程序还没多打一行
        apply_edit(text, spec.hot_edits[edits++]);
        write_file_atomic(copy, llvm::ArrayRef<char>(text.data(), text.size()));
    }
    std::string got = read_all(out) + read_all(err);
    bool ok = true;
    if (*rc != spec.exit_code) {
        ok = false;
        why += "  hot: exit code " + std::to_string(*rc) + ", want " + std::to_string(spec.exit_code) + (exec_err.empty() ? "" : " (" + exec_err + ")") + "\n";
    }
    for (const std::string &want : spec.outputs)
        if (got.find(want) == std::string::npos) {
            ok = false;
            why += "  hot: output lacks: " + want + "\n";
        }
    if (!ok) why += "  --- output ---\n" + got + "  --------------\n";
    return ok;
}

// 编出来跑，对退出码和输出
// 用例各用各的输出目录（out_dir/case/<用例>：std 的模块每个用例只生成用到的函数，目标文件按模块名放，共用一个目录时并行跑会互相盖掉），
// 按内容的缓存共用（out_dir/cache）
std::string case_dir(StringRef out_dir, StringRef file) {
    StringRef rel = file;
    if (size_t at = rel.rfind("/cases/"); at != StringRef::npos) rel = rel.substr(at + 7);
    std::string tag = path::parent_path(rel).str() + "." + path::stem(rel).str();
    std::replace(tag.begin(), tag.end(), '/', '.');
    return (out_dir + "/case/" + tag).str();
}

// 各段加起来用了多久（全跑时打出来，看慢在编还是慢在跑）：debug 的构建、release 的构建、跑程序；微秒
std::atomic<long long> build_us[2], exec_us;

long long micros_since(std::chrono::steady_clock::time_point t0) {
    return std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0).count();
}

bool run_one(const Toolchain &tc, const std::string &file, const std::string &cases_dir, bool release, const CaseSpec &spec, std::string &why) {
    BuildOptions o;
    o.input = file;
    o.release = release;
    std::string out_dir = case_dir(cases_dir, file);
    o.out_dir = out_dir;
    o.cache_dir = cases_dir + "/cache";
    o.threads = 1; // 用例本来就同时跑很多个：一个构建里不再开线程池
    o.sanitize = spec.sanitize;
    o.coverage = spec.coverage;
    o.profile = spec.profile;
    if (spec.test) o.entry = Entry::tests;
    if (spec.fuzz) o.entry = Entry::fuzz, o.sanitize = Sanitizer::address;
    std::string exe, diag;
    llvm::raw_string_ostream ds(diag);
    BuildInfo info;
    auto t0 = std::chrono::steady_clock::now();
    bool built = build(tc, o, exe, ds, &info);
    build_us[release] += micros_since(t0);
    if (!built) {
        why += std::string("  build failed (") + (release ? "release" : "debug") + "):\n" + diag;
        return false;
    }
    if (diag.find("warning[") != std::string::npos) { // run/ 的用例不该有警告（要查警告的放 sema/）
        why += "  unexpected warnings:\n" + diag;
        return false;
    }
    llvm::SmallString<256> out = llvm::StringRef(exe), err = llvm::StringRef(exe);
    out += ".stdout.txt";
    err += ".stderr.txt";
    std::optional<llvm::StringRef> redirects[] = {llvm::StringRef(""), llvm::StringRef(out), llvm::StringRef(err)};
    std::string exec_err;
    if (spec.coverage) fs::remove(info.profile);
    t0 = std::chrono::steady_clock::now();
    int rc;
    std::string text;
    if (spec.fuzz) {
        std::string corpus = out_dir + "/fuzz-corpus/" + path::stem(file).str();
        fs::remove_directories(corpus);
        llvm::raw_string_ostream note(text);
        rc = run_fuzz(exe, info.fuzz_name, corpus, out_dir, {"-seed=1", "-runs=1000000"}, redirects, note);
        text = read_all(out) + read_all(err) + text;
        if (spec.fuzz_minimize && rc == 0) {
            std::string more;
            llvm::raw_string_ostream mn(more);
            rc = minimize_corpus(exe, info.fuzz_name, corpus, out_dir, mn, redirects);
            text += more;
        }
    } else {
        std::vector<StringRef> argv = {exe};
        for (const std::string &a : spec.args) argv.push_back(a);
        rc = run_process(exe, argv, redirects, 60, &exec_err);
        text = read_all(out) + read_all(err);
    }
    exec_us += micros_since(t0);
    if (spec.coverage) {
        llvm::raw_string_ostream rs(text);
        std::string cerr;
        if (!coverage_report(exe, info.profile, info.coverage_sources, rs, &cerr)) rs << "coverage report failed: " << cerr << "\n";
    }
    bool ok = true;
    const char *kind = release ? "release" : "debug";
    if (rc != spec.exit_code) {
        ok = false;
        why += "  " + std::string(kind) + ": exit code " + std::to_string(rc) + ", want " + std::to_string(spec.exit_code) +
               (exec_err.empty() ? "" : " (" + exec_err + ")") + "\n";
    }
    for (const std::string &want : spec.outputs)
        if (text.find(want) == std::string::npos) {
            ok = false;
            why += "  " + std::string(kind) + ": output lacks: " + want + "\n";
        }
    if (!ok) why += "  --- output ---\n" + text + "  --------------\n";
    return ok;
}

// 用例的输出目录：两个平台在同一个工作区里跑（WSL 读 Windows 的目录）、--o2-again 和普通的同时跑时各用各的，
// 不然一边写一半的目标文件会被另一边拿去链接（自己定的）
std::string cases_out(bool o2_again) {
#ifdef _WIN32
    std::string dir = "basalt-out/cases-windows";
#else
    std::string dir = "basalt-out/cases-linux";
#endif
    return o2_again ? dir + "-o2" : dir;
}

} // namespace

int run_cases(const Toolchain &tc, const std::string &root, const std::vector<std::string> &filters, bool o2_again, bool slow) {
    std::vector<std::string> files;
    std::error_code ec;
    for (fs::recursive_directory_iterator it(root, ec), end; it != end && !ec; it.increment(ec)) {
        std::string p = display_path(it->path());
        if (path::extension(p) != ".bsl") continue;
        if (StringRef(p).contains("/_")) continue; // 给别的用例 import 的模块
        bool package_main = path::filename(p) == "main.bsl" && fs::exists(path::parent_path(p) + "/package.jsonc");
        if (in_package(p, root) && !package_main) continue; // 包里的模块
        if (!filters.empty() && std::none_of(filters.begin(), filters.end(), [&](const std::string &f) { return StringRef(p).contains(display_path(f)); }))
            continue;
        files.push_back(p);
    }
    std::sort(files.begin(), files.end());
    // 一个用例的结果：kind 是过了 / 没过 / 跳过，text 是要打的行
    enum Kind { Pass, Fail, Skip };
    struct Result {
        Kind kind;
        std::string text;
    };
    auto one = [&](const std::string &file) -> Result {
        Sources sources;
        Diags diags(sources);
        std::string err;
        const SourceFile *f = sources.load(file, &err);
        if (!f) return {Fail, "FAIL " + file + ": can't read: " + err + "\n"};
        const_cast<SourceFile *>(f)->path = file;
        CaseSpec spec = parse_spec(*f);
#ifdef _WIN32
        if (spec.sanitize == Sanitizer::thread) return {Skip, ""}; // ThreadSanitizer 没有 Windows 的运行时
#endif
        if (spec.slow && !slow) return {Skip, ""}; // 长的、压测的、看时间的：不进默认的一遍（用户 2026-12-11：不适合每次跑的不进 CI）
        StringRef rel = StringRef(file).substr(display_path(root).size()).ltrim('/');
        StringRef category = rel.split('/').first;
        std::string why;
        bool ok = true;
        if (o2_again) {
            // 自查：run/ 的用例按 release 编，优化完再过一遍 O2 不该再变小；不跑（release 档不查越界，panic 的用例跑起来没意义）
            if (category != "run") return {Skip, "-"}; // "-"：不算进跳过的数（这一档只查 run/）
            if (spec.sanitize != Sanitizer::none || spec.coverage || spec.fuzz) return {Skip, "-"}; // 查的是插桩后的程序，不做自查
            if (!spec.o2_skip.empty()) return {Skip, "skip " + rel.str() + ": " + spec.o2_skip + "\n"};
            BuildOptions o;
            o.input = file;
            o.release = true;
            o.o2_again = true;
            if (spec.test) o.entry = Entry::tests;
            o.out_dir = case_dir(cases_out(true), file);
            o.cache_dir = cases_out(true) + "/cache";
            o.threads = 1;
            std::string exe, diag;
            llvm::raw_string_ostream ds(diag);
            ok = build(tc, o, exe, ds);
            why = diag;
        } else if (category == "lex" || category == "syntax") {
            AstArena arena;
            std::vector<Token> toks = lex(*f, diags);
            if (category == "syntax") parse(*f, toks, arena, diags);
            ok = match_diags(diags, *f, spec, why);
        } else if (category == "sema") {
            // 和 basalt build 同一个前端：顺着 import .x; 读进用例旁边的模块
            Frontend fe;
            fe.tests = spec.test;
            std::string rendered;
            llvm::raw_string_ostream rs(rendered);
            if (fe.load(file, rs)) {
                fe.check_all(rs);
                ok = match_diags(fe.diags, *fe.root(), spec, why);
            } else {
                ok = false;
                why = "  " + rendered;
            }
        } else if (category == "run") {
            std::string out_dir = cases_out(false);
            if (!spec.hot_edits.empty()) {
                ok = run_hot_case(file, out_dir, spec, why);
            } else {
                ok = run_one(tc, file, out_dir, false, spec, why);
                if (ok && spec.release) ok = run_one(tc, file, out_dir, true, spec, why);
            }
        } else {
            ok = false;
            why = "  unknown category '" + category.str() + "' (lex, syntax, sema, run)\n";
        }
        return ok ? Result{Pass, "ok   " + rel.str() + "\n"} : Result{Fail, "FAIL " + rel.str() + "\n" + why};
    };

    // 并行跑（用户 2026-12-11 定：CI 的测试适当并行；卡时间、压测的不进回归档）：线程池里一个用例一个任务，
    // 结果按名字的顺序打（前面的都做完了就打出来）。模糊测试的用例（精简语料时换进程的当前目录、libFuzzer 自己吃满一个核）
    // 和热重载的（等程序打出一行再改文件）放在最后一个一个跑。线程数：BASALT_TEST_JOBS，不然逻辑核数（每个构建里不再开线程池，
    // 见 run_one 的 o.threads；2026-12-11 量过：取一半时 CI 里 Windows 先跑完以后 Linux 只用得上半台机器，--o2-again 从 18 s 变成 80 s）
    std::vector<size_t> pooled, serial;
    for (size_t i = 0; i < files.size(); i++) {
        auto buf = llvm::MemoryBuffer::getFile(files[i]);
        StringRef text = buf ? (*buf)->getBuffer() : StringRef();
        bool alone = text.contains("// #fuzz") || text.contains("// #hot:");
        (alone ? serial : pooled).push_back(i);
    }
    unsigned jobs = std::max(1u, llvm::hardware_concurrency().compute_thread_count());
    if (auto env = llvm::sys::Process::GetEnv("BASALT_TEST_JOBS")) jobs = (unsigned)std::max(1, atoi(env->c_str()));
    unsigned passed = 0, failed = 0, skipped = 0;
    std::mutex mu;
    std::vector<std::optional<Result>> results(files.size());
    std::vector<double> seconds(files.size(), 0); // 每个用例用了多久：最后打最慢的几个（哪些该标 // #slow）
    auto timed = [&](size_t i) {
        auto t0 = std::chrono::steady_clock::now();
        Result r = one(files[i]);
        seconds[i] = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        return r;
    };
    size_t next = 0; // pooled 里下一个要打的
    auto count = [&](const Result &r) {
        if (r.kind == Pass) passed++;
        else if (r.kind == Fail) failed++;
        else if (r.text != "-") skipped++;
        if (r.text != "-") llvm::outs() << r.text;
        llvm::outs().flush();
    };
    {
        llvm::DefaultThreadPool pool(llvm::hardware_concurrency(jobs));
        for (size_t i : pooled)
            pool.async([&, i] {
                Result r = timed(i);
                std::lock_guard<std::mutex> lock(mu);
                results[i] = std::move(r);
                for (; next < pooled.size() && results[pooled[next]]; next++) count(*results[pooled[next]]);
            });
        pool.wait();
    }
    for (size_t i : serial) count(timed(i));
    if (files.size() > 20) { // 全跑的时候：最慢的几个（用了几秒以上的；看要不要标 // #slow、能不能变快）
        std::vector<size_t> order(files.size());
        for (size_t i = 0; i < order.size(); i++) order[i] = i;
        std::sort(order.begin(), order.end(), [&](size_t a, size_t b) { return seconds[a] > seconds[b]; });
        for (size_t k = 0; k < 10 && k < order.size() && seconds[order[k]] >= 2; k++)
            llvm::outs() << llvm::format("slow %5.1f s  ", seconds[order[k]]) << StringRef(files[order[k]]).substr(display_path(root).size()).ltrim('/') << "\n";
        llvm::outs() << llvm::format("stages (summed over cases, %u jobs): build debug %.1f s, build release %.1f s, run %.1f s\n", jobs,
                                     build_us[0] / 1e6, build_us[1] / 1e6, exec_us / 1e6);
    }
    llvm::outs() << "test-cases: " << passed << " passed, " << failed << " failed, " << skipped << " skipped\n";
    return (int)failed;
}

} // namespace bs
