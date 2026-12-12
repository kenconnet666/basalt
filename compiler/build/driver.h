// 驱动：入口 .bsl 和它 import 的同文件夹的模块 → 词法 → 语法 → 检查 → 一个模块一个 LLVM 模块（线程并行）→ 目标文件 → 链接；
// 用例语料的运行器。先由命令行一次性跑；常驻进程（第二批）用的是同一套代码。
#pragma once

#include "codegen/codegen.h"
#include "sema/check.h"

#include <set>

namespace bs {

// basalt 的版本（MCP 的 serverInfo、C 接口的 bs_version）
inline constexpr const char *kVersion = "0.9";

// 包（build.md 第 2 节，package.cpp）：有 package.jsonc 的目录；不在包里的散文件是只有它自己的隐式包
// package.jsonc 的 "c"（syntax.md 第 17.1 节）：和程序一起编的 C 源文件、头文件起名成模块。路径已经按包的目录变成绝对的；defines 是 NAME=VALUE
struct CModule {
    std::string name;
    std::vector<std::string> headers, strip_prefix, link, defines;
};
struct CConfig {
    std::vector<std::string> sources, include, libs, lib_dirs, defines; // lib_dirs：找 libs 的目录（-L，相对包的目录）
    std::vector<CModule> modules;
    bool hooks = false; // "hooks": true：包里的 C / C++ 经 basalt_std.h 用 std 的分配器、锁、任务池（std.core.hooks 编进来，std.md 第 9 节）
};

struct Package {
    std::string name, prefix; // prefix：符号名的前缀（package.jsonc 的 "prefix"，默认是 name）
    std::string dir;          // 包的目录（file_key 规整过）；隐式包是文件所在的目录
    bool implicit = false;
    bool external = false;    // 下载的包（url + hash）：它里面的警告不报（用户改不了它）
    std::string source;       // 来源：下载的是 url，本地的是目录（一个包两个版本时报出来）
    u32 config = 0;           // package.jsonc 在 Sources 里的编号（隐式包是 0）
    std::vector<std::pair<std::string, unsigned>> deps; // "deps"：名字 → Frontend::packages 里的下标
    // "warnings"：每种警告的级别（下标见 kWarningKinds；0 warn、1 error、2 off），只管这个包自己的代码
    u8 warn[kWarningKindCount] = {};
    CConfig c;     // "c"：C 源文件、头文件模块
    int state = 0; // 读依赖图时用：1 在读、2 读完（有环报 B003）
};

// 外部包的仓库：BASALT_PKGS_DIR，不然 Windows 是 %LOCALAPPDATA%\basalt\pkgs、Linux 是 ~/.local/share/basalt/pkgs
std::string package_store();
// 编译器自己（可执行文件的大小和修改时间）：换了编译器，按它算的缓存（目标文件、读 C 头文件的结果）就对不上
const std::string &compiler_stamp();
// 标准库的文件夹（BASALT_STD，不然从可执行文件往上找 std/core/index.bsl）；找不到是空
std::string std_dir();
// basalt explain：报错编号（S021、L004……，不分大小写）的说明和例子；不认识的是 nullopt（explain.cpp）
std::optional<std::string> explain_code(StringRef code);
// basalt add <url> [名字]：下载、算哈希、写进当前目录所在包的 package.jsonc 的 "deps"（别的文字、注释照原样）；返回退出码
// subdir（basalt add --dir=…）：包在压缩包里的哪个子目录，写成依赖的 "dir"
int add_dependency(StringRef url, StringRef name, StringRef store, llvm::raw_ostream &out, StringRef subdir = "");

// 一次编译的前端：源文件、诊断、语法树、类型、HIR（命令行、用例、以后的常驻进程共用）
struct Frontend {
    Sources sources;
    Diags diags{sources};
    AstArena arena;
    TypeTable types;
    std::vector<ModuleUnit> units; // [0] 是入口
    std::unique_ptr<hir::Program> program;
    std::vector<Package> packages; // [0] 是入口所在的包，后面是它（递归）的依赖
    std::vector<unsigned> unit_package; // units[i] 属于哪个包
    bool tests = false;   // 测试构建：查 test / bench 块（CheckOptions::tests），读进根包的全部文件
    bool test_runner = false; // 编测试程序：std 的测试运行器（std.core.diag.runner，导出 bs_test_main）读进来，测试的文件不一定 import 它
    bool release = false; // release 档（CheckOptions::release，builtin.mode）
    Sanitizer sanitize = Sanitizer::none; // builtin.sanitize
    bool profile = false;                 // builtin.profile
    CodeIndex *index = nullptr;           // LSP：检查时顺手记索引（CheckOptions::index）
    CompletionProbe *probe = nullptr;     // LSP 的补全（CheckOptions::probe）
    int std_package = -1; // packages 里标准库的下标（找不到 std/ 时是 -1，import std.… 报错）
    bool hooks = false;   // 有包写了 "c": { "hooks": true }：std.core.hooks 读进来了，生成 basalt_std.h
    const Toolchain *tc = nullptr; // 读 C 头文件要它（build / dump 在 load 前设上）
    std::set<u32> c_files;         // 读 C 头文件生成的源码：它们的警告不报
    struct CWrap {                 // static inline 函数的 C 包装：和程序一起编
        std::string name, text;
        std::vector<std::string> flags;
    };
    std::vector<CWrap> c_wraps;
    std::string store;  // 外部包的仓库（为空：package_store()）
    // 这个项目的缓存（build.md 第 4.3 节，每个项目一份）：读 C 头文件的结果放它的 c-import/。build 设成 输出目录/cache；
    // 为空时（LSP、MCP、doc）用根包下的 basalt-out/cache
    std::string cache_dir;

    // 读入口所在的包和它的依赖图（package.cpp）：缺的外部包下载进仓库；错误报进 diags
    void load_packages(StringRef entry);

    // 读入口文件和它的包，顺着 import 读进用到的模块；在包里时还要读同文件夹的文件（它们 pub 的不写 import 就能用）
    // 和往上各层的 index.bsl（auto import），都解析好。入口读不了时返回 false（错误写进 diag），别的错误在 diags 里
    bool load(const std::string &input, llvm::raw_ostream &diag);
    // 检查整个程序，诊断写进 diag（按包的 "warnings" 调警告的级别、外部包的警告不报）；没有错误时返回 true
    bool check_all(llvm::raw_ostream &diag);
    bool plan_c(const Toolchain &tc, llvm::raw_ostream &diag); // extern / export 的 C 传法（检查完、生成前）
    const SourceFile *root() const { return units.empty() ? nullptr : units[0].ast.src; }
};

struct BuildOptions {
    std::string input;
    bool release = false;
    std::string out_dir = "basalt-out";
    std::string cache_dir; // 按内容的缓存（目标文件、C 源文件、读 C 头文件、ThinLTO）放哪；为空：out_dir/cache（并行跑用例时各用各的输出目录、共用缓存）
    std::string exe; // 为空：out_dir/bin/<文件名>（测试是 <文件名>_test、基准是 <文件名>_bench）
    // 一个构建里同时编几个模块（0：机器的逻辑核数）。test-cases 这种自己就同时跑很多个构建的给 1，不然几十个线程池叠在一起
    // 抢核（实测 CI 里一个用例慢了十倍）；命令行 --threads=n
    unsigned threads = 0;
    bool o2_again = false; // release 档优化完再过一遍 O2，还能变小就算失败（test-cases --o2-again）
    Entry entry = Entry::program;
    bool deny_warnings = false; // CI 和发布构建：有警告就算失败（build.md 第 4.5 节）
    Sanitizer sanitize = Sanitizer::none; // --sanitize=address / thread
    bool coverage = false; // --coverage：用户自己的包插覆盖率计数（第八批）
    bool profile = false;  // --profile：std.core.prof 接 Tracy（builtin.profile，编进 Tracy 的客户端）
    std::string fuzz;      // basalt fuzz：名字里含这段的那个模糊测试块（为空：程序里只有一个时就是它）
    // basalt run --hot（hot.cpp）：hot 是可打补丁的开发档（入口留补丁位、符号都导出、编进热重载的线程）。
    // on_module 在每个模块优化完、出目标文件前在生成它的线程里调（记函数的指纹、改成补丁），返回 false 时这个模块不出目标文件；
    // patch 不为空时出补丁：只链 on_module 留下的目标文件，链成 DLL / .so（路径就是 patch）、链到 exe 上，不编运行时和包里的 C
    bool hot = false;
    std::function<bool(unsigned module, llvm::Module &m)> on_module;
    std::string patch;
    // 优化备注（--remarks，要 release 档）：用户自己的包里的，按位置排好、去了重（泛型实例会报几次）交给它；
    // compile_only：只生成和优化，不出目标文件、不链接（LSP 收备注用）
    std::function<void(const Remark &)> on_remark;
    bool compile_only = false;
};

// 按内容的缓存的目录：cache_dir，为空时 out_dir/cache
std::string cache_root(const BuildOptions &o);

// 编完跑的时候要的：--coverage 的 .profraw 和插了计数的源文件（coverage_path；报告只列它们），
// basalt fuzz 的模糊测试块名字和语料文件夹
struct BuildInfo {
    std::string profile;
    std::vector<std::string> coverage_sources;
    std::string fuzz_name, fuzz_corpus;
    // 热重载要的：读进来的源文件（看它们变没变）、入口模块的 on_reload 的符号（没有是空）、错误表（变了就打不了补丁）、
    // 包里的 C / C++ 源文件（不热重载，改了要重起）
    std::vector<std::string> sources, c_sources;
    std::string on_reload;
    std::vector<std::string> error_names;
};

// 编出可执行文件；诊断写进 diag。成功时 exe 是产物的路径，info 里是跑的时候要的
bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag, BuildInfo *info = nullptr);
// 拼路径（llvm::sys::path::append）；空的一段会留下结尾的斜杠，所以三段的是单独一个重载、不用默认参数
std::string path_join(StringRef a, StringRef b);
std::string path_join(StringRef a, StringRef b, StringRef c);
// basalt check：只查（读、检查、C 的传法），不生成不链接；test 块也查（同测试构建），--deny-warnings 照样管。返回退出码
int check(const Toolchain &tc, const BuildOptions &o, llvm::raw_ostream &diag);
// 工作区（std.md 第 6 节）：dir 下有 basalt.workspace.jsonc（{ "members": ["std/core", …] }）时给出成员的文件夹（相对 dir）；
// 没有这个文件是 nullopt；写错了报出来、给空的列表
std::optional<std::vector<std::string>> workspace_members(StringRef dir, llvm::raw_ostream &diag);
// basalt doc [路径] [--out=目录]（doc.cpp）：入口所在的包里各模块 pub 的声明和文档注释生成 Markdown；tc 可以为空。返回退出码
int doc_paths(const Toolchain *tc, const std::string &input, const std::string &out_dir, llvm::raw_ostream &out);
// basalt fmt [--check] [路径…]（fmt.cpp）：格式化 .bsl 文件；--check 不改、列出要改的。返回退出码
int format_paths(const std::vector<std::string> &paths, bool check, llvm::raw_ostream &out);
// basalt fix [--check] [路径…]（fmt.cpp）：把诊断里带的改法（Diag::fixes）改进用户自己的文件；tc 可以为空（读不了 C 头文件）
int fix_paths(const Toolchain *tc, const std::vector<std::string> &paths, bool check, llvm::raw_ostream &out);
// basalt run --hot（hot.cpp）：编出可打补丁的程序、起来，存盘一次打一次补丁，直到程序结束；返回程序的退出码
int run_hot(const Toolchain &tc, const BuildOptions &o, const std::vector<std::string> &args);
// 热重载对 IR 的处理（hot.cpp；自举的驱动经中间层 capi/llvm.cpp 用同一份）：
// prepare：优化完先做（Windows 上线程局部变量的取地址函数、私有常量按内容起名）；
// fingerprints：每个外部可见函数的指纹和模块的样子，一行一个 "fn\t名字\t指纹"、"var\t名字\t样子"、"struct\t名字\t样子"；
// make_patch：模块改成补丁，留下 keep 里的函数
void hot_prepare(llvm::Module &m);
std::string hot_fingerprints(llvm::Module &m);
void hot_make_patch(llvm::Module &m, const std::set<std::string> &keep);
// 模糊测试块的语料放在哪：包/fuzz/<名字>（文件名里不能有的字符换成 _）
std::string fuzz_dir_name(StringRef name);
// 跑 basalt fuzz 编出来的程序：corpus 交给 libFuzzer（新找到的输入写进去），出事的输入先写到 out_dir/fuzz/<名字>/、跑完拷进 corpus
// （basalt test 一直拿它跑，直到修好），说明写进 note；extra 是给 libFuzzer 的参数（-max_total_time=60）。返回 libFuzzer 的退出码
// 精简语料：libFuzzer 的 -merge=1 把语料里增加覆盖的输入挑到一个新目录，成功后换掉语料（N → M 个打在 note 上）
int minimize_corpus(const std::string &exe, StringRef name, StringRef corpus, StringRef out_dir, llvm::raw_ostream &note,
                    llvm::ArrayRef<std::optional<StringRef>> redirects = {});
int run_fuzz(const std::string &exe, StringRef name, StringRef corpus, StringRef out_dir, const std::vector<std::string> &extra,
             llvm::ArrayRef<std::optional<StringRef>> redirects, llvm::raw_ostream &note);

// basalt dump tokens|llvm|c-import <file>
int dump(const Toolchain &tc, StringRef what, const BuildOptions &o);

// basalt test-cases [--o2-again] [路径里的一段 …]：跑 tests/cases 的用例，返回失败的个数。
// o2_again：只把 run/ 的用例按 release 编一遍、做“再过一遍 O2”的自查，不跑
int run_cases(const Toolchain &tc, const std::string &root, const std::vector<std::string> &filters, bool o2_again = false, bool slow = false);

// 显示用的路径：斜杠统一成 /（panic 报的位置、调试信息里的文件名两个平台一样）
std::string display_path(StringRef p);
// 判断两个路径是不是同一个文件用的键：真实路径（Windows 上大小写也规整了），取不到时用绝对路径
std::string file_key(StringRef p);
// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _
std::string name_part(StringRef s);

} // namespace bs
