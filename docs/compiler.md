# 编译器工程：目录、构建、编码、测试

编译器是 **basalt 写的**（`selfhost/`，第十三批“自举”）：直接出 LLVM IR（经 llvm-c，不经 C），调试信息直接指向 `.bsl`。
历史：用户 2026-12-09 定 C++ 从头写、仓库重新 `git init`；2026-12-12 自举做完以后，用户定**删掉 C++ 版的前端、检查器、后端，只留调 clang、lld 的薄层**——
删掉以前的最后一版打了标签 `stage0-final`。现在的 C++ 只有 `native/`：llvm-c 没有的几样包成 C 函数。
语言的写法见 [syntax.md](syntax.md)，贴着 LLVM 的取舍见 [llvm.md](llvm.md)，常驻进程见 [daemon.md](daemon.md)，模块 / 包 / 构建的规则见 [build.md](build.md)。

## 1. 目录

```
AGENTS.md  README.md  LICENSE  .gitignore  .gitattributes
CMakeLists.txt  CMakePresets.json   C++ 薄层的构建（native/ → basalt.dll / libbasalt.so）
build.ps1  build.sh  ci.ps1         构建 basalt（种子 → 第一级 → 自己编自己）、跑测试；提交前两个平台一起查
basalt.workspace.jsonc              工作区：std/ 下的包和 selfhost/ 下编译器的几个包，根目录 basalt test / check 并行跑全部成员

docs/          plan（进度）、syntax、llvm、build、std、daemon、safety、toolchain、compiler（这一篇）
selfhost/      编译器（basalt）：分成几个包，按层往下依赖（第 1.1 节）；根包 basalt.cli 只有 main.bsl（basalt-core 的命令行）
native/        C++ 的薄层：ext（C 入口，头文件 basalt.h）、passes（优化备注、libFuzzer 的插桩、ThinLTO 的 bitcode）、coverage（覆盖映射和报告）、
               hot（热重载的补丁）；Linux 上露出的符号（basalt_lib.map 的版本脚本、tools/gen/llvm_c.py 写的 llvm_c_symbols.txt）
runtime/       运行时的 C 接口（basalt_rt.h：C / C++ 的库和工具对照的声明；实现都在 std 里）和 --profile 带的第三方库（Tracy）
std/           标准库（.bsl）：一个子目录一个包——底下几层 core、sys、heap、thread、io、diag、hooks（只能往下依赖，std.md 第 0.3 节），
               上面 jsonrpc、lsp、mcp、compress、http、crypto、tls（std.md 第 6 节）；用户代码 import std.xxx 不写 deps 也认
engine/        用 basalt 重写的引擎模块（第十一批：diff、patch、rope / sum_tree、svg 的路径）：压语言和 std 的移植样本
tests/
  cases/       用例语料：一个 .bsl 一个用例，期望写在注释里；按 lex/、syntax/、sema/、run/ 分
  debug/       调试信息测试：lldb 和自己的调试器脚本化地下断点、单步、看变量，确认落在 .bsl 的行上（两个平台共用）
  codegen/     函数体生成的回归（check.py）：样例按 debug、release 编、跑，核对输出、panic 位置、错误追踪、调试器的变量、IR 的要点、模块的增量缓存
tools/         toolchain/（toolchain.ps1 / .sh 校验、解开固定版本的工具链（Windows 用本地的包，不联网），seed.ps1 / .sh 种子，unlock_exe.cmake，build_llvm.sh / pack_llvm.sh 从 fork 编、打工具链的包）、
               check/（docs 文档检查、runtime_abi 运行时链接清单、components 组件探测、hot 热重载、lsp_coverage、lsp_complete 补全给得准不准、lsp_open 语言服务把一个仓库的文件都打开一遍看崩不崩、lsp_typing 往真实的文件里乱打半截代码看语言服务退不退、lsp_soak 连着改几千次看内存涨不涨、每种改法等多久、mutate 随机改用例看编译器自己崩不崩、release_cases 把没标 #release 的用例也按 release 跑一遍、move_names 随机挪声明以后整个包还干不干净、lsp_same / build_same 连着改很多次以后的分析 / 增量构建和从头来的一不一样、gpu_same 随机的算式显卡上（SPIR-V、WGSL）和处理器上算的一不一样、expr_same / float_same / stmt_same 随机的整数算式 / 浮点算式 / 语句程序编译期算的和 debug、release 跑的一不一样、place_same 同一个表达式放在三十多个位置和先存进变量一不一样、type_table 三十多种类型各打印 / 比相等 / 比先后 / 当键 / 存成 JSON 读回来……对不对、container_table 反过来：标准库每种容器、通道、池、线程的结果装没有 ==、要释放的、可能出错的东西、iter_table 能走一遍的每一种各用 for / 带下标 / 并着走 / 接流水线、compress / zstd / crypto / tls 和参考实现对拍）、
               gen/（llvm_c 的绑定、lsp 的协议类型、lang_docs、ucd 的 Unicode 表、libm_vectors、natvis、jetbrains_colors 配色、compress_fixtures）、
               ci/（android_run、mac_crash）、bench/（coroutines：有栈协程的对照程序；http_load：压一个网址，改了网络和服务器以后看最慢的那一次）
editors/       VS Code 和 JetBrains 插件（第九批）
.github/       GitHub 的 CI（两个平台、交叉编译到别的目标在 QEMU 里跑，plan.md 的“其他操作系统和 CPU 架构”）
```

- 每个项目的输出在 `basalt-out/`（不进 git）：程序在 `bin/<档>`，目标文件在 `obj`，缓存在 `cache`（2027-01-01 以前多一层 `selfhost/`，是自举时留下的）；`basalt dump tokens|ast|check|c-import|index|llvm` 把每一层转成文字。
- 文件夹少于 3 个文件时合并或上提；一个组件在一个文件里讲完，单元测试写在被测文件的末尾（第 5 节）。

### 1.1 编译器的包（用户 2026-12-17 定照推荐拆的）

按依赖方向分层，上层只依赖下层（包的 `deps` 写明，别的包经它的 `index.bsl` import：`import basalt.front.types;`）。
这样“前端、检查器不依赖 LLVM”“libclang 是可选组件”由包的依赖强制保证，不靠自觉；测试按包并行跑。

| 包（`selfhost/` 下） | 管什么 | 依赖 |
|---|---|---|
| `platform/` | 目标平台的描述（三元组、数据布局、CPU 档：`target.bsl`）、找工具链（clang、lld、sysroot：`toolchain.bsl`）、各架构的 CPU 特性名（`cpu_features.bsl`） | 只有 std |
| `syntax/` | 词法、语法树、语法分析、格式化、文档注释 | 只有 std |
| `front/` | 装模块（`load/`：入口 `index` 是模块和 import 的落点、同文件夹的兄弟，`packages` 是包和依赖图，`targets` 按目标挑变体，`runtime` 是编译器自己要的 std 模块——看选项就要的和源码用到才读的一张表，`files` 是共用的解析结果）、语义检查（`sema/`：名字和 import、声明、表达式和语句、泛型、接口、编译期求值、查询写法、内建、十进制和定点、走得到的函数、安全检查、给 LSP 的索引、HIR）。读 C 头文件经上层给的 `load.CHeaders` | platform、syntax |
| `pkg/` | 外部包：下载（链接 + 哈希，https 经 std.http / std.tls）、解开（std.compress）、全机器一份的仓库，`basalt add / pack / update / deps / pkgs`；装模块经 `Program.fetcher` 用它，front 不碰网络（2026-12-18 从 front 拆出来） | front |
| `cinterop/` | libclang 读 C 头文件（`reader` 是 `CHeaders` 的实现、`cimport` 翻成 basalt）、导出的头文件（`cheader`）；可选（要 libclang） | front |
| `abi/` | 调用约定的分类，不碰 LLVM：C 的（`cconv`），LLVM 那边按它生成 | front |
| `link/` | 自己的链接器（ELF；Windows 的 PE / COFF 和 PDB：`pdb/`；收不了的退回 lld）。常驻时 PE 留着解析好的目标文件和合并好的 PDB 类型（`pe.Inputs`）：只重读变了的，所有 `.debug$T` 内容没变就整份接着用；ELF 还是每次从头读 | 只有 std |
| `llvm/` | 生成：HIR 出 LLVM IR（`emit` 管模块、全局变量和函数的声明，`body` 出函数体，`ops` / `intrinsics` 是运算和内建）、调试信息（`debug`）、C 调用约定的生成（`cabi`）、目标机器和优化管线（`target`）、覆盖率、SPIR-V | abi、front |
| `driver/` | 构建（`build/`：入口 `index` 按阶段走，`codegen` 并行出目标文件，`link` 先选链接器再链，`cache`、`tools`、`instrument`、`report` 是缓存、外部工具、插桩、报诊断；`bare`、`fuzz`、`run --hot` 的 `hot`、工作区的 `workspace`）、别的命令（`commands/`：build / run / test 这些的选项和接着做什么在 `program`，test-cases、explain、fmt / fix 的 rewrite、doc 的 docgen）、常驻进程（`daemon/`：client 是用户调的小客户端 basalt、server 是 basalt-core daemon、两头共用的 protocol；daemon.md 第 1.3 节） | 上面全部 |
| `ide/` | analysis 分析和诊断、queries 跳转 / 找引用 / 着色这些查询、hover 悬停、rename 改名、actions 快速修复和重构、completion 补全、语言服务器 lsp、MCP、调试适配器 dap | driver、cinterop |


## 2. 工具链

- **Windows 只用 llvm-mingw**（build.md 第 5 节）：`tools/toolchain/toolchain.ps1` 校验、解开本地的包（`-Zip` 或 `BASALT_TOOLCHAIN_ZIP`，不联网）——自己从 fork 编的包（llvm-mingw 20261202 的脚本编的，
  kenconnet666/llvm-project 的 releases，装成 `%LOCALAPPDATA%\basalt\toolchain\basalt-llvm-23.1.7-3`，`BASALT_TOOLCHAIN_DIR` 能改）：clang、lld、带 Python 的 lldb、
  全部目标的 `libLLVM-23.dll`、`libclang.dll`、mingw-w64，还有薄层要的头文件、静态库、导入库、CMake 包，`build.ps1` 会自己调。用户的程序和编译器自己用同一套工具链。
- **Linux**：`tools/toolchain/toolchain.sh` 下载、校验、解开 LLVM 23.1.7 的官方包（`LLVM-23.1.7-Linux-X64`，装到 `~/.local/share/basalt/toolchain/`）：clang、lld、lldb / lldb-dap、compiler-rt；
  包里没有 `libLLVM.so`：薄层 `libbasalt.so` 静态链 LLVM 的库，露出 basalt 要的 llvm-c 函数。官方的 lldb 是按 Python 3.14 编的、包里不带 libpython：
  另下一份现成的 CPython 3.14（python-build-standalone），把 `libpython3.14.so.1.0` 链进 LLVM 的 `lib/`。`build.sh` 会自己调它；要 curl、zstd、cmake、ninja、python3。
- cmake、ninja 用本机装的：只用来编薄层，用户的程序不经过它们。
- basalt 找工具链的顺序：可执行文件旁边的 `toolchain/`（发布出去的布局）→ 本机缓存 → 报错并提示跑 `tools/toolchain/toolchain.ps1`；运行时和 std 按 `BASALT_HOME`（没设时从可执行文件往上找）。

## 3. 构建和检查

```powershell
.\build.ps1                 # 编薄层，种子编 selfhost/ 出 build\win-debug\basalt-stage1.exe，它再编自己出 build\win-debug\basalt-core.exe 和小客户端 basalt.exe
.\build.ps1 -Test           # 构建后跑用例、工作区的检查和测试、调试信息测试（-Filter 子串：只跑路径里有它的用例）
.\build.ps1 -Test -Slow     # 另外跑慢的自查（test-cases --o2-again），平时和 CI 都不跑；ci.ps1、build.sh 同样有 -Slow / --slow
python -X utf8 tools/dev/release.py r442 说明.msg   # 发一版（在工作树里跑）：便宜的几步先过，按改动挑组同时跑，提交、推送、装到主检出；--dry 只预检
.\build.ps1 release         # 薄层按 release 编
.\build.ps1 -Linux -Test    # 在 WSL 里构建、测试（build.sh）
.\ci.ps1 -Worktree -Snapshot      # 提交前：没提交的改动做成快照提交（refs/ci/snapshot），Windows 在工作树 ..\basalt-ci、
                                  # Linux 在 WSL 自己磁盘上的克隆 ~/basalt-ci 同时跑（用户 2026-12-10 / 11 定）；每一步打用了几秒
```

- **种子**（自己定的，2026-12-12 删掉 C++ 版以后）：basalt 要拿 basalt 编。种子是上一版编好的 basalt（和它旁边的库），放在工具链的目录里
  （Windows `%LOCALAPPDATA%\basalt\toolchain\seed`，Linux `~/.local/share/basalt/toolchain/seed`），本机的构建和 CI 的工作树共用。
  `build.ps1` / `build.sh` 设 `BASALT_HOME` 指到仓库（种子用仓库的运行时和 std），种子编出第一级，第一级再编自己出最终的 `basalt`——编得出来、能编自己才算数。
  （按内容的缓存键里有编译器自己的大小和修改时间，第二遍不会拿第一遍的目标文件凑数）。
  **发布的种子在 GitHub Releases**（用户 2026-12-12 定，标签 `seed-日期`），版本和每个平台的包的 SHA-256 记在 `tools/toolchain/seed.txt`：构建脚本没有种子时
  按它下载、核对、换上（新机器、GitHub 的 CI）；`tools\toolchain\seed.ps1 -Download` / `tools/toolchain/seed.sh --download` 也能手动下。
  **换种子由 GitHub 的机器产出**（用户 2026-12-25 要的：发布的东西不从本机传）：`gh workflow run seed.yml -f tag=seed-年-月-日`——`.github/workflows/seed.yml`
  这个仓库没开“允许 Actions 开 PR”：它只推一个 `seed/seed-年-月-日` 的分支，直接把那个分支合进来，再 `seed.ps1 -Download`（2026-12-26 这么换的）。
  在 GitHub 的 Windows、Linux 机器上各按通用基线（x86-64）和 x86-64-v4 编、跑完整的测试、打包（v4 那一档分到的机器没有 AVX-512 时不出），核对校验值后发 Release，
  再开一个改 `seed.txt` 的 PR（仓库没开“允许 Actions 开 PR”时照 Release 说明里那几行手工改）；不给 `tag` 只编、测，不发布。
  本机只换自己的：`tools\toolchain\seed.ps1 -Update`（Linux `tools/toolchain/seed.sh --update`）把编好的拷成本机的种子，`-Pack` / `--pack` 打一个包出来验。
  `seed-2026-12-25` 是流程写好以前最后一个本机编了发的（Windows、Linux 两个通用基线的包，各在本机 / WSL 跑过完整测试）。
  **编译器要用种子还不认的写法时分两步**：先提交让编译器认得新写法、换种子（发布、改 `seed.txt`），再在 `selfhost/` 里用。
- 长的跑法（两个平台全量、调试信息测试）放后台跑；回归 CI 里不放卡时间的测试（用户 2026-12-08，打 slow 标签，build.md 第 3 节）。
- IDE（CLion、clangd）看薄层用 `win-ide` 预设（构建目录 `build/win-ide`，和命令行的 `build/win-debug` 分开）。
- 薄层的库只露出 `basalt.h` 里标了 `BASALT_API` 的函数（`-fvisibility=hidden`），Linux 上另外露出 basalt 用到的 LLVM C 接口
  （`native/llvm_c_symbols.txt` 每个加 `--undefined`，版本脚本 `basalt_lib.map` 只露出 `bs_*` 和 `LLVM*`）。
  basalt 跑编出来的程序（run / test / test-cases）以前，库在可执行文件旁边就设环境变量 `BASALT_LIB` 指向它（测试按它找库）。
- Windows 上正在跑的程序写不进去（编辑器开着 `basalt lsp` 时的 `basalt.exe`，用户重编一个还在跑的程序）：编译器自己让路
  （`driver/build/link.bsl` 的 `make_way`，2026-12-25 自己定的）——输出的文件打不开写时把它改名成 `<程序>.old-<时刻>`（Windows 允许给正在跑的程序改名，
  跑着的进程照旧用改了名的那份），新的写到原来的名字上；没人跑着的不动（链接没成时旧的还在），以前让开的旧文件下次编到这里时删（还在跑的删不掉、再留着）。
  build.ps1 以前一开头就把编译器改名让开：种子编第一级、第一级编自己的一两分钟里没有编译器可用（这时候的 `basalt fmt`、MCP 的 format 报找不到），编失败了旧的也没了；后来空窗只剩链接的那一会儿——带 ThinLTO 的 `basalt-core.exe` 要链一分多钟，还是会撞上，所以经 lld 链的程序
  先写到旁边的临时文件夹（`.next-<号>/`，文件名不变——导出表里记着程序名，补丁靠它找回主程序），链好了再让路、换上去（`put_on`，2026-12-26）：从头到尾都有一个能跑的。
  CMake 链 / 拷 `basalt.dll` 以前还是 `tools/toolchain/unlock_exe.cmake`（载着的 DLL 同样改名让开，名字的写法两边一样、互相清理）；插件看到 exe 变了会重启服务。

## 4. 编码约定

- 选择系统 API 时按 [标准库原则](std.md) 比较层级；更底层接口综合更优时优先使用。每批改动审查可复用的方法和库，按[自主工具链路线](toolchain.md)归入合适的 std 模块，保持包的依赖方向。

- **basalt 的代码**（`selfhost/`、`std/`、`engine/`）：照 syntax.md 的写法；命名约定由检查器查（类型 `PascalCase`，函数、变量、常量、文件 `snake_case`）；
  格式由 `basalt fmt` 定（CI 查 `fmt --check`；一行最多 120 列，超宽怎么拆在 [build.md](build.md) 的命令表后面）；工作区 `check --deny-warnings` 不许有警告；注释、测试名、文档用中文，标识符、文件名、运行时的报错和日志用英文（AGENTS.md）。
  编译器里大块的、按模块的数据放 arena（文件改了整块扔：LSP、热重载、增量编译都按这个粒度）；用户代码的错误走诊断（build.md 第 4.5 节：编号、片段、改法、JSON）。
- **解析出来的语法树只读**（编辑器里开着的文件单独一份，增量检查在上面换新的内容，daemon.md 第 1.4 节）：语言服务的几份分析、常驻进程的几次请求共用同一棵（`load.SharedParses`，按文件和内容认、引用计数），泛型函数的几个实例也查同一份体。
  检查器要改写的（链式查询拼成查询）先 `ast.clone`、改自己那份，原节点改成了什么记在最外层的 `Body.rewrites`（2026-12-21 以前是原地改的：新节点在这次分析的 arena 里，
  分析放掉以后别的分析读到放掉的内存；第二个实例的类型不是数据源也照查询查）。
- **实例的名字定长**：符号名里实参那一段最多 256 字节，再长的留开头 96 字节、接整段的 128 位哈希（`types.bounded`）；给人看的名字截到 512（`types.shown`）。方法、lambda、别的实例的名字里又带着它，
  不设上限会一层层放大（basalt-query 的一个测试文件：最长的符号名 27 万字节；定长以后检查 4.8 → 2.2 s，目标文件 579 → 36 MB，exe 205 → 15 MB，PDB 502 → 18 MB）。
  泛型实例化自己没完的按层数发现（64 层，S028），不靠名字变长。
- **C++ 的薄层**（`native/`）：C++23、clang 23，`-fno-rtti -fno-exceptions`（和 LLVM 一致）、`-Wall -Wextra -Werror`；只放 llvm-c 没有、basalt 够不着的东西，
  能用 llvm-c 的不往这里加；入口都是 `native/basalt.h` 里的 C 函数（返回的字符串用 `bs_free` 放）。
- **生成的 IR 先过 `verifyModule`**：生成器的 bug 变成一条报错，不带进后端里崩（daemon.md 第 2.2 节）。
- **一个模块一个 LLVM 模块、一个目标文件**，线程并行生成（各自的 `LLVMContext` 和 `TargetMachine`，检查完的 World 只读）。链接：只有别的模块用到的（检查时标 `used_outside`）、
  `extern` / `export` 的是外部链接，其余 internal，优化器能内联、删掉没用到的；跨模块的内联靠 release 档的 ThinLTO。
  外部链接里我们自己的（不是 `extern` 的 C 名字、不是 `export` 导出的名字）标 hidden（同 `-fvisibility=hidden`；LLVM 当它在这个产物里，调用不经 PLT、取地址不经 GOT，
  ppc64le 上同模块的调用共用 TOC，编出的动态库也不导出它们；热重载、测试的 JIT 要按名字找，照旧；Windows 的 COFF 不用。自己定的，2026-12-14）。依赖包里的 `export fn` 只在它的模块有人要时当根（build.md 第 4 节）。
- **类型在 IR 里的样子和 basalt 之间的调用约定**：整数 `iN`（内存里扩到整字节）、`bool` 是 `i1`（内存里 `i8`）、枚举就是它的标签整数、切片 `{ ptr, i64 }`、
  结构体 / 数组是命名的结构体 / 数组；带标签的联合是 `{ 标签, 载荷 }`，载荷放对齐要求最高的变体的类型、再补到最大的载荷（同 clang 放 C 的 union），
  读写载荷在第 1 个字段的地址上按变体自己的类型；含联合的常量按 DataLayout 拼成 packed 的结构体。
  可选：`?*T` 就是可以为空的指针；标量的 `?T` 是“成对”的（值, 有没有：`i1`，内存里 `{ T, i8 }`），没有值时值是 0（不是 undef，参数能标 `noundef`）；
  切片、结构体这类的 `?T` 是内存里的 `{ T, i8 }`。
  错误：错误值（`anyerror`）是 `u16`（全程序按名字排序从 1 编号，检查完才定，HIR 里记名字、生成时查）；`!void` 就是错误编号（0 是没错），
  标量的 `!T` 是成对的（值, 错误编号），别的是内存里的 `{ T, u16 }`；出错时值那一半是 0。
  调用：标量直接传（`noundef`），成对的（切片、标量的 `?T`）拆成两个参数、返回两个值的结构体（放寄存器），
  结构体 / 数组 / 联合 / 内存里的 `?T` 传调用方拷贝的地址、返回走 `sret`。
- **生成 IR 照 [llvm.md](llvm.md) 第 7 节的规矩**（LLVM 给前端作者的建议逐条对照）：alloca 都在入口块、不造聚合类型的值、不整字节的类型在内存里扩成整字节、
  属性能说的不发 `assume`、参数 `noundef`、冷路径标权重；钩子按第 6 节标（`mem.Allocator.alloc` 只标大小和对齐，带同步的不标）。
- **输出确定**：同样的输入产物一字不差（顺序、名字、编号都稳定），不带时间戳和路径以外的环境信息（并行编也一样）。

## 5. 测试

| 种类 | 在哪 | 怎么写 | 怎么跑 |
|---|---|---|---|
| 用例语料 | `tests/cases/` | 一个 `.bsl` 一个用例（run/ 的不许有警告，查警告的放 sema/）；期望写在注释里：`// #error(S007): 消息里的一段`（警告也用它）、`// #note: 附注里的一段`（这一行上要有这条附注）、`// #exit: 101`、`// #output: 55`（输出里有这一段；`// #not-output: …` 是不该有的）、`// #release`（release 档再跑一遍）、`// #checks`（那一遍带 `--checks`）、`// #test`（按测试构建查 / 编）、`// #tags: slow`、`// #only: windows`、`// #bench`、`// #fuzz` | `build.ps1 -Test`；`basalt test-cases [--tags=…] [路径里的一段]`。并行跑（用户 2026-12-11 定）：线程池里一个用例一个任务（`BASALT_TEST_JOBS`），结果按名字的顺序打；用例各用各的输出目录、共用按内容的缓存；模糊测试和热重载的放最后一个一个跑 |
| 包的测试 | `std/` 下的包、`selfhost/` 里各文件的末尾 | `test "…" { … }`（`@tag(.slow, .serial, …)`） | `build.ps1 -Test`；仓库根目录 `basalt test` 跑工作区全部成员 |
| 生成的检查 | `selfhost/llvm/emit.bsl` 的末尾 | LLJIT 在进程里把生成的模块编成机器码、按名字取函数直接调（`TestJit`），也看 IR 里有没有某段 | 同上 |
| 调试信息 | `tests/debug/` | lldb 脚本：在 `.bsl` 的某行断下、单步、进函数、看变量和调用栈、panic 时的调用栈 | `ci.ps1` 两个平台都跑 |
| 两个平台 | — | — | `ci.ps1 -Worktree -Snapshot` 时两个平台在各自的工作树里同时跑（用户 2026-12-11 定） |

- 不做生成的 IR 的快照（太脆，LLVM 一升级就全变）；要看的时候 `basalt dump llvm`。
- 以前拿 C++ 版逐行对照的测试（词法、语法、文档注释、格式化、装模块、收名字、解析声明）随 C++ 版一起删了：自举阶段的脚手架（用户 2026-12-12：规范是用例），
  回归靠用例语料和各文件末尾的测试。
