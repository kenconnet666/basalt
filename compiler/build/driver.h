// 驱动：入口 .bsl 和它 import 的同文件夹的模块 → 词法 → 语法 → 检查 → 一个模块一个 LLVM 模块（线程并行）→ 目标文件 → 链接；
// 用例语料的运行器。先由命令行一次性跑；常驻进程（第二批）用的是同一套代码。
#pragma once

#include "codegen/codegen.h"
#include "sema/check.h"

namespace bs {

// 包（build.md 第 2 节，package.cpp）：有 package.jsonc 的目录；不在包里的散文件是只有它自己的隐式包
struct Package {
    std::string name, prefix; // prefix：符号名的前缀（package.jsonc 的 "prefix"，默认是 name）
    std::string dir;          // 包的目录（file_key 规整过）；隐式包是文件所在的目录
    bool implicit = false;
    u32 config = 0; // package.jsonc 在 Sources 里的编号（隐式包是 0）
};
// file 所在的包：往上找第一个有 package.jsonc 的目录并读它（错误报进 diags，指到 package.jsonc 的行列）；
// 一个也没有就是隐式包（名字是文件名）
Package find_package(StringRef file, Sources &sources, Diags &diags);

// 一次编译的前端：源文件、诊断、语法树、类型、HIR（命令行、用例、以后的常驻进程共用）
struct Frontend {
    Sources sources;
    Diags diags{sources};
    AstArena arena;
    TypeTable types;
    std::vector<ModuleUnit> units; // [0] 是入口
    std::unique_ptr<hir::Program> program;
    Package package; // 入口所在的包
    bool tests = false; // 测试构建：查 test / bench 块（CheckOptions::tests）

    // 读入口文件和它的包，顺着 import 读进用到的模块；在包里时还要读同文件夹的文件（它们 pub 的不写 import 就能用）
    // 和往上各层的 index.bsl（auto import），都解析好。入口读不了时返回 false（错误写进 diag），别的错误在 diags 里
    bool load(const std::string &input, llvm::raw_ostream &diag);
    // 检查整个程序，诊断写进 diag；没有错误时返回 true
    bool check_all(llvm::raw_ostream &diag);
    const SourceFile *root() const { return units.empty() ? nullptr : units[0].ast.src; }
};

struct BuildOptions {
    std::string input;
    bool release = false;
    std::string out_dir = "basalt-out";
    std::string exe; // 为空：out_dir/bin/<文件名>（测试是 <文件名>_test、基准是 <文件名>_bench）
    bool o2_again = false; // release 档优化完再过一遍 O2，还能变小就算失败（test-cases --o2-again）
    Entry entry = Entry::program;
    bool deny_warnings = false; // CI 和发布构建：有警告就算失败（build.md 第 4.5 节）
};

// 编出可执行文件；诊断写进 diag。成功时 exe 是产物的路径
bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag);

// basalt dump tokens|llvm <file>
int dump(const Toolchain &tc, StringRef what, const BuildOptions &o);

// basalt test-cases [--o2-again] [路径里的一段 …]：跑 tests/cases 的用例，返回失败的个数。
// o2_again：只把 run/ 的用例按 release 编一遍、做“再过一遍 O2”的自查，不跑
int run_cases(const Toolchain &tc, const std::string &root, const std::vector<std::string> &filters, bool o2_again = false);

// 显示用的路径：斜杠统一成 /（panic 报的位置、调试信息里的文件名两个平台一样）
std::string display_path(StringRef p);
// 判断两个路径是不是同一个文件用的键：真实路径（Windows 上大小写也规整了），取不到时用绝对路径
std::string file_key(StringRef p);
// 名字的一段：不是名字的字符换成 _，数字开头的前面加 _
std::string name_part(StringRef s);

} // namespace bs
