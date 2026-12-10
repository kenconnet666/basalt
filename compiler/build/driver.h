// 驱动：一个 .bsl 文件 → 词法 → 语法 → 检查 → IR → 目标文件 → 链接（第一批：一个文件就是整个程序）；用例语料的运行器。
// 先由命令行一次性跑；常驻进程（第二批）用的是同一套代码。
#pragma once

#include "codegen/codegen.h"

namespace bs {

struct BuildOptions {
    std::string input;
    bool release = false;
    std::string out_dir = "basalt-out";
    std::string exe; // 为空：out_dir/bin/<文件名>
};

// 编出可执行文件；诊断写进 diag。成功时 exe 是产物的路径
bool build(const Toolchain &tc, const BuildOptions &o, std::string &exe, llvm::raw_ostream &diag);

// basalt dump tokens|llvm <file>
int dump(const Toolchain &tc, StringRef what, const BuildOptions &o);

// basalt test-cases [路径里的一段 …]：跑 tests/cases 的用例，返回失败的个数
int run_cases(const Toolchain &tc, const std::string &root, const std::vector<std::string> &filters);

// 显示用的路径：斜杠统一成 /（panic 报的位置、调试信息里的文件名两个平台一样）
std::string display_path(StringRef p);

} // namespace bs
