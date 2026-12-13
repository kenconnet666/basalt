# 编译器工程：目录、构建、编码、测试（C++，2026-12-09 从头开始）

用户 2026-12-09 定：编译器用 **C++ 从头写**，**直接出 LLVM IR**（不经 C），仓库**重新 `git init`**。下面的目录、约定、第一批是自己拟的
（[daemon.md](daemon.md) 第 5 节的方案，用户回复时只定了仓库重新 init，别的没提异议），做的时候不合适就改这里。
语言的写法见 [syntax.md](syntax.md)，贴着 LLVM 的取舍见 [llvm.md](llvm.md)，常驻进程见 [daemon.md](daemon.md)，模块 / 包 / 构建的规则见 [build.md](build.md)。

## 1. 目录

```
AGENTS.md  README.md  LICENSE  .gitignore  .gitattributes
CMakeLists.txt  CMakePresets.json   编译器自己的构建（第一批写）
build.ps1  build.sh  ci.ps1         构建编译器、跑测试；提交前两个平台一起查（第一批写）
basalt.workspace.jsonc              工作区：std/ 下的包和 selfhost/，根目录 basalt test / check 跑全部成员

docs/          plan（进度）、syntax、llvm、build、std、daemon、compiler（这一篇）
compiler/      编译器（C++）
  syntax/      源文件和诊断（source）、记号（token.h）、词法（lexer）、语法树（ast.h）、语法（parser）
  sema/        类型表（types）、检查过的中间表示（hir.h：basalt 自己的，带类型、和写法一一对应）、对外的检查接口（check.h）、
               编译期求值（comptime：检查时解释 HIR）
    check/     检查器（语法树 → HIR）：checker.h 是一个模块一个 Checker 的声明，成员函数按领域分文件——module（名字和 import、入口）、
               resolve（声明的解析）、generics（泛型、接口）、types（类型表达式、常量、转换）、stmts（语句）、control（循环、switch、
               走不走得到）、exprs（表达式）、operators（运算符和重载）、attrs（属性、@derive、@delegate、位排）、format（插值字符串：fmt.Interp、#write 展开、洞的格式）、meta（编译期、内建、
               反射、类型函数）、lambdas（Fn、lambda、inline fn，含别的模块的贴入）、query（查询写法）、vectors（#Vector / #Matrix）、
               index（给 LSP 的索引和补全探针）；一个文件大到上千行时按领域再拆
  codegen/     中间表示 → LLVM IR 和调试信息（emit_ir，IRBuilder / DIBuilder，直接指向 .bsl）、TargetMachine 和优化管线、出目标文件 / ThinLTO 的 bitcode（target）、
               覆盖率的映射和报告（coverage）、找工具链、进程内编运行时、链接、起子进程（toolchain）
  cinterop/    和 C 互通：进程内跑 clang（clang：编 C、算链接命令）、C 的调用约定（abi）、读 C 头文件（cimport）
  build/       驱动（driver：顺着 import 读模块、一个模块一个目标文件并行生成、按内容缓存、链接）、包和依赖（package）、热重载（hot）、
               改写源码（fmt：basalt fmt / fix）、报错编号的说明（explain）、用例语料的运行器（cases）
  daemon/      常驻的那一组（daemon.md）：语言服务器（lsp）、给 AI 代理的 MCP（mcp），共用的分析和查询（queries）、消息和位置（protocol）
  capi/        共享库 basalt.dll / libbasalt.so：C 接口（capi，头文件 include/basalt.h）、Linux 上露出的符号（basalt_lib.map 的版本脚本、
               tools/gen_llvm_c.py 写的 llvm_c_symbols.txt：自举的后端用到的 LLVM C 接口）
  test.h / test.cpp  单元测试的登记和运行（basalt test-self）
  main.cpp     命令行（basalt 不带参数时打出全部子命令）
include/       编译器的 C 接口 basalt.h（共享库 basalt.dll / libbasalt.so 的头文件，第十三批“自举”的 ①）
runtime/       运行时（C，进程内编；panic、栈回溯、哈希）和它带的第三方库（libbacktrace、rapidhash）
std/           标准库（.bsl）：一个子目录一个包——core（std.core）、jsonrpc、lsp、mcp、compress、http、crypto、tls（std.md 第 6 节）
selfhost/      用 basalt 写的编译器（第十三批“自举”；build.ps1 / build.sh 编成 build/<预设>/basalt-selfhost，编辑器插件可选用它；不发布）：
               main（命令行）、load（装模块：包、依赖图、import 的落点，同 build/package.cpp 和 Frontend）、capi（运行时载进编译器的 C 接口的库：
               和 C++ 版对照的测试用）；syntax/（词法、语法树、语法分析、格式化、文档注释，和 C++ 版逐个记号、逐个节点、逐个字节对照）、
               sema/（检查器）、codegen/（经 llvm-c 和中间层生成 IR、调试信息、C 的调用约定、目标机器、覆盖率、找工具链）、cinterop/（libclang 读 C 头文件、
               导出的头文件）、driver/（构建：build、fuzz、run --hot 的 hot、外部包的 packages、工作区的 workspace）、
               ide/（给编辑器和代理的：analysis 分析和诊断、queries 悬停 / 跳转 / 改名这些查询、completion 补全、语言服务器 lsp、MCP 的 mcp）、commands/（别的命令：test-cases 的 cases、explain 和它的 explain.txt、fmt / fix 的 rewrite、doc 的 docgen）
engine/        用 basalt 重写的引擎模块（第十一批：diff、patch、rope / sum_tree）
tests/
  cases/       用例语料：一个 .bsl 一个用例，期望写在注释里；按 lex/、syntax/、sema/、run/ 分
  debug/       调试信息测试：lldb 脚本化地下断点、单步、看变量，确认落在 .bsl 的行上（两个平台共用）
tools/         toolchain.ps1（下载、校验固定版本的 llvm-mingw）、check_docs.py（文档检查）、lsp_coverage.py（LSP 每样功能的覆盖；`--server` 量别的服务器）、
               mcp_compare.py（C++ 版和 selfhost 的 MCP 同样的调用比回的文字）、
               jetbrains_colors.py（插件的 Rider 配色）、unlock_exe.cmake（链接前给占着的 exe 改名）
spikes/        一次性的验证程序，不进构建和 CI（daemon.md 第 2 节、llvm.md）：inproc_clang、ir_route、coro、hooks（`.ll` + FileCheck）
editors/       VS Code 和 JetBrains 插件（第九批）
```

- 只有 `codegen/`、`cinterop/`、`backend/` 引 LLVM IR / clang 的头文件（daemon.md 第 1.2 节）：前端改得最勤，不该每次背十几秒的头文件；这几个用预编译头。
- 每个项目的输出在 `basalt-out/`（不进 git）：`obj/`、`bin/`、`cache/`；`basalt dump tokens|ast|ir|llvm` 把每一层转成文字。
- 文件夹少于 3 个文件时合并或上提；一个组件在一个文件里讲完，单元测试写在被测文件的末尾（第 4 节）。

## 2. 工具链

- **Windows 只用 llvm-mingw**（build.md 第 5 节）：`tools/toolchain.ps1` 下载固定版本（20261202，LLVM 23.1.7），校验 SHA-256，解到 `%LOCALAPPDATA%\basalt\toolchain\`。
  编译器链它带的 `libLLVM-23.dll` / `libclang-cpp.dll`；开发用的头文件、导入库由 `toolchain.ps1 -Sdk` 补（同版本官方包的头文件、`gendef` + `llvm-dlltool` 生成导入库），`build.ps1` 会自己调。
  **编译器自己也用它编**，和用户的程序是同一套工具链。
- **Linux**：`tools/toolchain.sh` 下载、校验、解开 LLVM 23.1.7 的官方包（`LLVM-23.1.7-Linux-X64`，装到 `~/.local/share/basalt/toolchain/`）：clang、lld、lldb / lldb-dap、compiler-rt，
  编译器静态链包里的 LLVM / clang 库（包里没有 `libLLVM.so`，不混用 `libclang-cpp.so`）。官方的 lldb 是按 Python 3.14 编的、包里不带 libpython：
  另下一份现成的 CPython 3.14（python-build-standalone），把 `libpython3.14.so.1.0` 链进 LLVM 的 `lib/`（同 llvm-mingw 把 `libpython3.14.dll` 带在旁边）。
  `build.sh` 会自己调它；要 curl、zstd、cmake、ninja、python3。第九批从 apt.llvm.org 的包换过来（用户定的“只装我们的工具链”）。
- cmake、ninja 用本机装的；它们只用来编编译器自己，用户的程序不经过它们。
- basalt 找工具链的顺序：可执行文件旁边的 `toolchain/`（发布出去的布局）→ 本机缓存 → 报错并提示跑 `tools/toolchain.ps1`。

## 3. 构建和检查

```powershell
.\build.ps1                 # debug 构建编译器
.\build.ps1 -Test           # 构建后跑单元测试、用例、调试信息测试（-Filter 子串：只跑名字 / 路径里有它的单元测试和用例）
.\build.ps1 release         # 优化构建
.\build.ps1 -Linux -Test    # 在 WSL 里构建、测试
.\ci.ps1                    # 提交前：两个平台的构建、单元测试、用例、调试信息测试、文档检查（不跑 slow 标签的 / // #slow 的，build.md 第 3 节）；
                            # 每一步打用了几秒（---- 步骤: N s），用例和单元测试打最慢的几个
.\ci.ps1 -Worktree -Snapshot -Platform windows   # 长测试不占主目录（用户 2026-12-10 定）：没提交的改动做成快照提交（refs/ci/snapshot），
.\ci.ps1 -Worktree -Snapshot -Platform linux     #   Windows 在工作树 ..\basalt-ci 跑，Linux 在 WSL 自己磁盘上的克隆 ~/basalt-ci 跑（不走 /mnt/c）；主目录接着改
```

- 长的跑法（两个平台全量、调试信息测试）放后台跑；回归 CI 里不放卡时间的测试（用户 2026-12-08）。
- IDE（CLion、clangd）用 `win-ide` 预设：继承 `win-debug`，构建目录是 `build/win-ide`、带 `compile_commands.json`，和命令行 / CI 的 `build/win-debug` 分开，
  IDE 重新配置 CMake（它带自己的 CMake）时不会撞上正在跑的构建（自己定的）。CLion 里只启用这个配置文件，调试配置文件用 LLDB。
- **`basalt` 是 basalt 写的编译器**（第十三批“自举”）：C++ 版编成引导用的第 0 级 `basalt-stage0`，build.ps1 / build.sh 拿它编 `selfhost/`
  （release 档、按内容缓存），编出来的放在旁边叫 `basalt`；CI 的用例、工作区、调试信息测试都用它跑，`test-self`（C++ 自己的单元测试）用第 0 级跑。
  C++ 版冻结：只修引导要的问题，不加功能。
- C++ 版的代码编一次（CMake 的 OBJECT 库 `basalt_obj`，除了 `main.cpp` 全在里面），可执行文件 `basalt-stage0` 和 C 接口的共享库 `basalt_lib`
  （`basalt.dll` / `libbasalt.so`，头文件是仓库根目录的 `include/basalt.h`，实现在 `compiler/capi/capi.cpp`）都链它（第十三批“自举”的 ①）。
  库只露出 `basalt.h` 里标了 `BASALT_API` 的函数（编译选项 `-fvisibility=hidden`），Linux 上另外露出自举的后端用到的 LLVM C 接口
  （官方包没有 libLLVM.so，LLVM 静态链在库里：`compiler/capi/llvm_c_symbols.txt` 每个加 `--undefined`，版本脚本 `basalt_lib.map` 只露出 `bs_*` 和 `LLVM*`）；
  单元测试在可执行文件里直接调这些函数，另一条把旁边的库载进来调一下（Linux 上顺带查出缺的符号）。
  basalt 跑编出来的程序（run / test / test-cases）以前，库在可执行文件旁边就设环境变量 `BASALT_LIB` 指向它（自己定的：selfhost 和它的测试按它找库，
  不用把库拷到程序旁边或改 PATH）。
- Windows 上编辑器开着 `basalt lsp` 时 `build/win-debug/basalt.exe` 被占着、链接器写不进去：build.ps1 编它以前（和 C++ 的链接前一样）`tools/unlock_exe.cmake` 把它改个名
  （Windows 允许给正在跑的程序改名），没人跑着的当场删、删不掉的留到下次链接前删；插件看到 exe 变了会重启服务（自己定的，2026-12-11）。

## 4. 编码约定（C++23）

- **语言和开关**：C++23，clang 23（Windows 是 llvm-mingw 的），`-fno-rtti -fno-exceptions`（和 LLVM 一致）；`-Wall -Wextra -Werror`；
  编译器自己的 ASan 是 CMake 的 `BASALT_ASAN` 开关（预设 `win-asan` / `linux-asan`，第十二批两个平台都跑过自测和全部用例；平时的 debug 档不开，编得慢、跑得慢）。
  LLVM 的库没带 ASan：`Allocator.h` 这样的头文件里的内联函数在我们这边插了桩、给新内存块手动下毒，到 LLVM 库里分配时不解毒，报假的 use-after-poison，
  所以 ASan 版的编译器默认 `allow_user_poisoning=0`（`main.cpp` 的 `__asan_default_options`）。Windows 上 mingw 只有动态的 ASan 运行时，构建时拷到 exe 旁边。
- **基础设施直接用 LLVM 的 `ADT` / `Support`**：`SmallVector`、`DenseMap`、`StringMap`、`BumpPtrAllocator`、`raw_ostream`、`vfs`、`sys::path`、线程池、`Error` / `Expected`——
  反正链着 libLLVM、成熟、不花钱，不再自己写 base 库；LLVM 没有的（诊断的格式、内容哈希的缓存、JSONC）才自己写。
- **节点类型**（语法树、类型、检查过的中间表示）用 LLVM 式的 `isa` / `dyn_cast`（`classof`），不用 RTTI。
- **内存**：语法树、类型、中间表示按模块放在一块 arena（`BumpPtrAllocator`）里，文件改了整块扔——LSP、热重载、增量编译都按这个粒度；不单个释放。
- **错误**：编译器内部的不变量用 `assert` / `report_fatal_error`（失败就是编译器的 bug，带位置报）；用户代码的错误走诊断（build.md 第 4.5 节：编号、片段、改法、JSON），不用异常。
- **生成的 IR 先过 `verifyModule`**：生成器的 bug 变成一条报错，不带进后端里崩（daemon.md 第 2.2 节）。
- **一个模块一个 LLVM 模块、一个目标文件**，线程并行生成（各自的 `LLVMContext` 和 `TargetMachine`，HIR 只读）。链接（自己定的）：只有别的模块用到的（检查时标 `used_outside`）、
  `extern` / `export` 的是外部链接，其余 internal，优化器能内联、删掉没用到的；跨模块的内联以后靠 release 档的 ThinLTO（有了按内容缓存再做）。
- **类型在 IR 里的样子和 basalt 之间的调用约定**（自己定的）：整数 `iN`（内存里扩到整字节）、`bool` 是 `i1`（内存里 `i8`）、枚举就是它的标签整数、切片 `{ ptr, i64 }`、
  结构体 / 数组是命名的结构体 / 数组；带标签的联合是 `{ 标签, 载荷 }`，载荷放对齐要求最高的变体的类型、再补到最大的载荷（同 clang 放 C 的 union），
  读写载荷在第 1 个字段的地址上按变体自己的类型；含联合的常量按 DataLayout 拼成 packed 的结构体。
  可选：`?*T` 就是可以为空的指针；标量的 `?T` 是"成对"的（值, 有没有：`i1`，内存里 `{ T, i8 }`），没有值时值是 0（不是 undef，参数能标 `noundef`）；
  切片、结构体这类的 `?T` 是内存里的 `{ T, i8 }`。
  错误：错误集的值是 `i16`（全程序按名字排序从 1 编号，检查完才定，HIR 里记名字、生成时查）；`E!void` 就是错误编号（0 是没错），
  标量的 `E!T` 是成对的（值, 错误编号），别的是内存里的 `{ T, i16 }`；出错时值那一半是 0。`errdefer` 按出口分：正常离开不跑、
  返回错误时跑、不知道的（`return f()`）按返回值里的错误编号判。
  调用：标量直接传（`noundef`），成对的（切片、标量的 `?T`）拆成两个参数、返回两个值的结构体（放寄存器），
  结构体 / 数组 / 联合 / 内存里的 `?T` 传调用方拷贝的地址、返回走 `sret`。
- **生成 IR 照 [llvm.md](llvm.md) 第 7 节的规矩**（LLVM 给前端作者的建议逐条对照）：alloca 都在入口块、不造聚合类型的值、不整字节的类型在内存里扩成整字节、
  属性能说的不发 `assume`、参数 `noundef`、冷路径标权重；钩子按第 6 节标（放进 `mem.Allocator` 函数表的函数标 `allockind`，带同步的不标）。
- **输出确定**：同样的输入产物一字不差（顺序、名字、编号都稳定），不带时间戳和路径以外的环境信息（并行编也一样，验证过）。
- **平台相关的只在 `*_win32.cpp` / `*_linux.cpp`**，CMake 按后缀只编本机的；能用 LLVM `Support` 的就不自己分平台。
- **命名**：类型 `PascalCase`，函数和变量 `snake_case`，文件 `snake_case.cpp` / `.h`，常量也是 `snake_case`。
- **单元测试写在被测文件的末尾**（只在测试构建里编），用中文起名；注释、测试名用中文，标识符、文件名、运行时的报错和日志用英文（AGENTS.md）。

## 5. 测试

| 种类 | 在哪 | 怎么写 | 怎么跑 |
|---|---|---|---|
| 编译器的单元测试 | 各 `.cpp` 的末尾 | `TEST("…") { … }` | `build.ps1 -Test` |
| 用例语料 | `tests/cases/` | 一个 `.bsl` 一个用例（run/ 的不许有警告，查警告的放 sema/）；期望写在注释里：`// #error(S007): 消息里的一段`（警告也用它）、`// #exit: 101`、`// #output: 55`、`// #release`、`// #test`（按测试构建查 / 编） | `build.ps1 -Test`；`basalt test-cases [路径里的一段]`。并行跑（用户 2026-12-11 定）：线程池里一个用例一个任务（`BASALT_TEST_JOBS`，默认物理核数、最多 8 个），结果按名字的顺序打；用例各用各的输出目录（`case/<用例>`）、共用按内容的缓存；模糊测试和热重载的放最后一个一个跑。卡时间、压测的测试不进这里 |
| 包的测试 | `std/` 下的包、`selfhost/` 里各文件的末尾 | `test "…" { … }` | `build.ps1 -Test`；仓库根目录 `basalt test` 跑工作区全部成员（约 11 s） |
| 调试信息 | `tests/debug/` | lldb 脚本：在 `.bsl` 的某行断下、单步、进函数、看变量和调用栈、panic 时的调用栈 | `ci.ps1` 两个平台都跑 |
| 两个平台 | — | — | `ci.ps1` 跑 Windows，`-Linux` 在 WSL 里跑同一套；`-Worktree -Snapshot` 时两个平台在各自的工作树里同时跑（用户 2026-12-11 定） |
| 模糊测试 | `tests/fuzz/`（第二批起） | 随机程序 → 编译器不崩、生成的 IR 过校验 | 单独跑，不进回归 |

- 不做生成的 IR 的快照（太脆，LLVM 一升级就全变）；要看的时候 `basalt dump llvm`。

## 6. 从存档拿什么

C23 那版整个在 `C:\code\basalt-c`（标签 `c-final`；常驻进程和直接出 IR 的验证在 `after-c-final` 分支，标签 `pre-reinit`）。逻辑照着搬，不逐行翻：

| 存档里的 | 怎么用 |
|---|---|
| `compiler/syntax/`（词法、语法、语法树） | 结构和处理的边界情况照搬成 C++；新加的写法按 syntax.md |
| `compiler/sema/`（约 1.4 万行：名字和 import、类型、检查、泛型、接口、lambda、查询、编译期、插值……） | 结构照搬，中间表示改成为生成 IR 设计；报错编号（S001～）照用 |
| `compiler/cgen/` | 不要了，换成 `codegen/`（生成 IR）；各个写法该生成什么照 syntax.md 的"等价的 C" |
| `compiler/driver/`（构建、包、缓存、用例的运行器） | 流程照搬：包的下载和内容哈希、用例语料的格式 |
| `compiler/base/` | 不要：换成 LLVM 的 `ADT` / `Support` |
| `build.ps1`、`build.sh`、`ci.ps1`、`CMakePresets.json` | 照着重写成编 C++ 的 |
| `tests/snapshots/` | 不要（生成 C 的快照） |

## 7. 第一批：打通 `.bsl` → IR → exe

目标：用一个小子集，把整条链路（解析 → 检查 → 生成 IR + 调试信息 → 进程内出目标文件 → lld → 跑）在两个平台上走通，能在调试器里按 `.bsl` 的行单步。
做法是"每层都先做窄、整条先打通"，后面一批批往宽里加。先由命令行一次性跑（和以后常驻进程用的是同一套代码）。

| 步 | 内容 |
|---|---|
| 1 工程 | 目录（第 1 节）、CMake 和预设、`build.ps1` / `build.sh` / `ci.ps1`、`toolchain.ps1` 补上开发用的头文件和导入库 |
| 2 词法、语法 | 子集：文件即模块、`import`（std 和同一个文件夹）、`pub`、`const` / `var`、函数（含 `=>`）、结构体和方法、整数 / 浮点 / `bool` / 字符串字面量、算术和比较（含 `+%`）、`if` / `while` / `for`（区间、切片）、`break` / `continue`、`return`、`defer`、调用、下标和切片；报错按 build.md 第 4.5 节的格式 |
| 3 语义 | 名字和 import、类型（整数含任意位宽、浮点、`bool`、结构体、指针、切片、数组）、方法的自动取址、整数规则（syntax.md 第 2.2 节：溢出是非法行为、混符号比较报错、除以 0、移位）、产出中间表示 |
| 4 生成 IR | 每个模块一个 LLVM 模块、符号名用 basalt 的写法、`defer` 在每个出口、调试信息（序言不带位置，daemon.md 第 2.2 节）、debug 档的检查（溢出、下标、除以 0）、basalt 之间的调用约定（第 4 节） |
| 5 运行时和 std 的一小块 | 运行时：panic（打消息和 `.bsl` 的位置、栈回溯）；`std/core/io` 的 `print` |
| 6 驱动 | `basalt build` / `basalt run x.bsl`（散文件当隐式包）、线程并行出目标文件、lld 链接出 exe（Windows 带 PDB）、跑；按内容缓存 |
| 7 测试 | 用例语料（lex / syntax / sema / run）、调试信息测试；Windows 和 WSL 都过 |

**做完的标准**：
- `tests/cases/run/` 里至少有：斐波那契、结构体和方法、切片循环、`defer` 在多个出口、整数除以 0 和溢出的 panic、`+%` 的回绕，两个平台输出都对；
- 在 `hello.bsl` 上用 lldb 下断点能停，单步按 `.bsl` 的行走，局部变量照原名能看；
- `ci.ps1` 两个平台全过；用例优化完的 IR 再过一遍 O2 不再变小（llvm.md 第 7 节的自查）。

**不在第一批**（后面按批加，记在 plan.md）：错误和可选的全套、枚举 / 联合 / `switch`、泛型、接口、lambda 和尾随块、查询写法、插值字符串、编译期、
`@derive`、包和依赖、读 C 头文件和导出给 C、钩子、std 的其余部分、协程、热重载、常驻进程、LSP。
