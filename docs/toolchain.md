# Basalt 工具链路线

用户 2026-12-15 要求写文档并按目标模式执行；**2026-12-19 改了方向：机器码全交给 LLVM**——去掉 BIR 中间层和自己的 x86_64 / AArch64 后端，
HIR 直接出 LLVM IR；对上游（LLVM、clang、lld、compiler-rt、运行时库）适当 fork，不 fork 的也自己从源码编，让工具链成为一个整体。
下文的分期、接口形状和优先级是自己定的建议，理由和验证方法写在各节。**进度、暂时保留的实现和待办只记在 [plan.md](plan.md)**。

## 1. 要成立的结果

1. **运行时独立。** 纯 Basalt 程序和标准库不编、不链任何 C：启动、TLS、`memcpy`、栈探测、数学函数、宽整数除法都在 `std.crt`；Windows 只导入系统的 DLL，
   Linux 静态链、直接系统调用（2026-12-18 做到，macOS 的 libSystem、安卓的 bionic 就是系统接口）。
2. **工具链是一个整体。** 编译器、clang、lld、compiler-rt、libc++ 和 Windows 的 mingw-w64 头文件与 CRT 出自同一份 fork、同一套补丁和构建选项，
   按宿主各打一个包；只有升级上游、改补丁、改构建选项时才在 CI 重编，平时按内容哈希下载（第 3 节）。
3. **自举可复现。** 种子编出第一级，第一级再编自己：第三级和第四级逐字节一样（两个平台的 CI 都查）。

每个结果分别验证冷启动、常驻服务、Debug、Release、测试与复用缓存。

## 2. 各部分的边界

| 部分 | 入口 | 自己做的 | 交给上游的 |
|---|---|---|---|
| 运行时 | std 的 `crt`、`diag.runtime`、`sys`、`core.context` | 启动、哈希、错误追踪、测试支持、崩溃报告、协程栈、libm | 系统接口 |
| 生成 | [HIR](../selfhost/front/sema/hir.bsl) → [函数体](../selfhost/llvm/body.bsl)、[模块](../selfhost/llvm/emit.bsl) | 语言语义到 LLVM IR、C 的调用约定分类（[cabi](../selfhost/llvm/cabi.bsl)、[abi](../selfhost/abi/cconv.bsl)）、调试信息的内容 | 优化、选指令、寄存器、目标文件、向量化、PGO、消毒器 |
| 链接 | [构建驱动](../selfhost/driver/build/index.bsl)、[进程内 lld](../native/lld.cpp)、[自己的链接器](../selfhost/link/) | x86_64 的 ELF / PE 小链接器（debug 档快，碰到不认的退回 lld） | lld（ThinLTO、Mach-O、别的架构） |
| 调试 | [调试器](../std/diag/debugger/)、[符号化](../std/diag/sym/) | 读 DWARF / PDB、按 basalt 显示变量和类型、CLI / DAP | 调试信息由 LLVM 的 DIBuilder 写 |
| C 互通 | [cimport](../selfhost/cinterop/cimport.bsl)、[cheader](../selfhost/cinterop/cheader.bsl)、[std.hooks](../std/hooks/index.bsl) | 常用声明子集自己读 | 复杂头文件、编 C / C++ 源码交给 clang |
| 分析工具 | [覆盖率](../native/coverage.cpp)、[插桩](../native/passes.cpp)、[性能接口](../std/core/prof.bsl) | 覆盖映射的区域、Tracy 的接入 | 插桩 pass、compiler-rt 的 profile、消毒器、libFuzzer |
| 发行和组件 | [工具链发现](../selfhost/platform/toolchain.bsl)、[种子](../tools/toolchain/seed.txt)、[安装](../tools/toolchain/toolchain.ps1) | 组件清单、按需发现、版本校验 | 第 3 节的统一工具链包 |

## 3. 计划（用户 2026-12-19 定方向，步骤照推荐）

| 步 | 做什么 | 做完的标准 |
|---|---|---|
| ① 去掉自己的后端 | 删 `selfhost/x64`、`a64`、`mc`，`--backend`、`BASALT_A64` 这些开关和只为它们服务的测试、工具 | 两个平台全测过、自举两轮一致（2026-12-19 合进 master） |
| ② HIR 直接出 LLVM IR | [body.bsl](../selfhost/llvm/body.bsl)：局部变量都放栈槽，交给 LLVM 的 mem2reg / SROA（同 clang 的 CodeGen）；删 `selfhost/bir` 和 `--bir`；原来的双路径对照改成 [tests/codegen](../tests/codegen/check.py) | 两个平台全测过、自举两轮一致 |
| ③ 链接器 | 统一用进程内的 lld；自己的链接器先留给 debug 档的 x86_64（快：Linux 约 12 ms 对 lld 180 ms），fork 里修好 lld 在 Windows 上写输出慢以后再定去留 | — |
| ④ fork 上游 | `kenconnet666/llvm-project` 的 `basalt/<版本>` 分支：补丁和提给上游的 PR 都是提交，跟上游升级用 rebase | 补丁不再是仓库里的文件（2026-12-19 做到） |
| ⑤ 整个工具链从源码编 | 一个 CI 工作流按宿主编 LLVM（全部目标）、clang、lld、compiler-rt、libunwind、libc++abi、libc++，Windows 加 mingw-w64（照 llvm-mingw 的脚本）；打成一个包，`toolchain.ps1` / `.sh` 按哈希下载 | 不再依赖 llvm-mingw 和 LLVM 的官方包 |
| ⑥ 能进程内的都进程内 | 常驻进程里直接调 clang（编包里的 C）和 lld | 构建不起 clang 子进程 |
| ⑦ 其他宿主 | 编译器、clang、lld 换成自己编的，系统的头文件和库照旧从外面拿（下表） | 各宿主的用例在 CI 上用自己的包过 |

**各宿主**（用户 2026-12-19 定：编译器自己编，系统的那份照旧从外面拿）：

| 宿主 / 目标 | 自己编的 | 照旧从外面拿 | 为什么 |
|---|---|---|---|
| Linux x86_64 | 全部（`build_llvm.sh`） | — | |
| Windows x86_64 / ARM64 | 全部，mingw-w64 的头文件和 CRT 也是（llvm-mingw 的脚本；ARM64 的由 GitHub 交叉编） | — | |
| macOS（Apple Silicon） | LLVM、clang、lld、带 Python 的 lldb、compiler-rt（GitHub 的 macos-15 上编） | SDK（Xcode 命令行工具）、libc++（系统的）、debugserver | 苹果不许分发 SDK；debugserver 要苹果签名和权限。macos-15 只有 3 核、一个 job 限 6 小时：ccache 存进 actions/cache、分几次编完 |
| 安卓 | 编、链用自己的 clang、lld；安卓的 compiler-rt builtins | 先用 NDK 的 sysroot，以后自己生成最小的 bionic 桩（basalt 程序只用 libc、libm、libdl、liblog 的符号，同 macOS 读 `.tbd`）去掉 NDK | bionic 是系统接口，桩只为链接 |

**工具链怎么编**（用户 2026-12-19 定：编一次、用很久，只有改上游时才重编）：包名是 `basalt-llvm-<版本>-<fork 的提交号>-<系统>-<架构>`，发在 fork 的 releases 上（标签 `basalt-<版本>-<序号>`），
`toolchain.sh` / `.ps1` 按 SHA-256 下载。全部宿主的包都由 GitHub 编、由 GitHub 发布（用户 2026-12-22 定，取代 12-21 的“v3 在本机编”；`.github/workflows/toolchain.yml`），本机编的只用来试。
下一版起发在 basalt 自己的 releases 上（标签 `toolchain-<LLVM 版本>-<序号>`，自己定的：GITHUB_TOKEN 只写得了自己的仓库，这样不用另放密钥）：
PR 编出制品，再 `gh workflow run toolchain.yml -f tag=… -f from_run=…` 核对校验值、发布；发布过的包不改，要改就换序号。没编完的把 ccache 存进制品，重跑失败的任务接着编。
换版本：发布以后改 `toolchain.sh` / `.ps1` 的名字、SHA-256 和 `selfhost/platform/toolchain.bsl` 的目录名；种子不用先换（构建脚本给旧种子一个它认的名字的链接）。

| 宿主 | 怎么编 | 要点 |
|---|---|---|
| Linux | `tools/toolchain/build_llvm.sh` → `pack_llvm.sh` | WSL 里要 cmake、ninja、ccache、swig；lldb 的 Python 是 python-build-standalone 的，打进包里 |
| Windows | `tools/toolchain/build_mingw.sh`，用 llvm-mingw 20261202 的脚本：`build-all.sh` 编 Linux 上的 llvm-mingw，再 `build-cross-tools.sh … --thinlto --with-python --full-llvm` 交叉编 Windows 版 | 源码换成 fork（`LLVM_REPOSITORY` / `LLVM_VERSION`）；脚本只编 4 个后端，`LLVM_CMAKEFLAGS` 改成全部目标、加版本信息；`--full-llvm` 带头文件、静态库、CMake 包（薄层要的）。交叉编 Python 要 autoconf、automake、libtool、autoconf-archive，不能导出 `CC` / `CXX`（会盖掉 mingw 的编译器） |
| macOS | `build_llvm.sh` 在 macos-15 上 | 见上一张表 |

优化开满：`-O3`（写进 `CMAKE_*_FLAGS_RELEASE`）、ThinLTO，量过再定要不要两段式 PGO、BOLT。版本信息是 `basalt clang version …` 加 fork 的地址和提交号。
**CPU 档**（用户 2026-12-21 定，取代 12-19 的“通用基线”）：x86_64 的工具、LLVM 的库和 Windows 宿主自己用的 `libc++.dll`、`libunwind.dll`、`mimalloc.dll` 按 x86-64-v3（AVX2）在本机编；
x86-64-v4（AVX-512）的由 GitHub 编，安装脚本有 AVX-512 时自动挑。链进用户程序的运行时（compiler-rt、libc++、mingw-w64 的 CRT）仍是通用 x86-64，`--cpu=x86-64` 的程序照样能用。arm64 按 armv8。
**带行号的调试信息**（用户 2026-12-21 定）：`-gline-tables-only`，拆出来单独打一个包（Linux 是 `.debug`，Windows 是 PDB），崩在 LLVM 里时调用栈也有文件和行。
用户程序的 CPU 档是 `--cpu=`（默认 x86-64-v3），要兼顾老机器的用 `@target` + `#cpu_supports` 在运行时分派。

## 4. 运行时和组件发现

先给每个 `bs_*` 入口标出调用方、链接名、目标、异常上下文和旧种子是否依赖。保持导出符号和参数布局，逐组替换后用同一批输入对拍。

| 顺序 | 实现位置与工作 | 删除旧路径前的证据 |
|---|---|---|
| 1 | `std.core.hash` 持有 rapidhash V3；`#hash`、容器、显式种子接口复用算法 | 上游固定版本对照，空输入、短尾、非对齐、长块边界、不同种子、大小端和编译期；检查生成的对象和链接符号 |
| 2 | `std.core.fmt` 补慢路径十进制解析与定点显示；优先复用已存在的精确算术 | 与高精度参考逐位比较，覆盖次正规数、半途舍入、最值、负零、无穷、NaN、极端指数和格式精度 |
| 3 | `std.diag` 组织错误链、panic 文本、异步帧、断言与测试输出；`std.io` 处理一般输出 | 比较 stderr、退出码、线程隔离、重入、内存不足、栈溢出。信号或崩溃上下文只保留能可靠执行的最小入口 |
| 4 | `std.sys` 处理系统调用、时间、线程和启动适配；`std.heap`、`std.thread` 复用现有分配与同步能力 | 比较每个 ABI 的结构尺寸、对齐、错误码、TLS 初始化与退出；无标准库、裸机和交叉构建单独验证 |
| 5 | 栈展开与协程分开处理；先补足运行时栈抓取与符号化，再考虑独立汇编表达 | 对照现有展开器、递归和异步调用栈、动态库、切栈、非易失寄存器和 ASan；新汇编语法先评审 |
| 6 | 编译器只引入用到的运行时能力。拆分查找标准库、运行时、C 前端、后端、链接器、调试器的条件 | 用空目录逐个撤掉组件，记录哪些命令应成功、哪些应明确报缺失；将 clang 路径及 C 源码哨兵从无关路径排除 |

种子迁移按 [compiler.md 第 3 节](compiler.md) 执行。旧编译器仍会编当前的运行时和 std。先证明旧种子能编第一级、第二级能重编自己，再删除兼容入口。不要让运行时反向导入依赖它的完整标准库。

## 5. 调试器读调试信息

读取内联栈时，`Debugger.stack` 保留实际的寄存器快照，`source_stack` 按最内层在前展开源码帧。函数体断点优先使用 DWARF 的 `prologue_end`，优化后的叶函数可以直接停在入口。没有标记时按函数范围过滤行记录。DWARF 5 位置列表按编译单元的 `loclists_base`、地址表基址及实际 PC 解析，地址落在空洞或位置表达式不支持时不猜测变量值。CLI、DAP 用源码帧编号选中变量和源码行，仍按实体帧判断是否需要回退返回地址以及能否读取当前寄存器。内联层用 DWARF 的 DIE 偏移或 PDB 模块符号流中的调用点偏移区分。PDB 由 IPI 提供函数名，C13 的内联行表提供初始位置，[CodeView 标注解码](../std/diag/sym/codeview.bsl) 同时用于地址查行和行断点。分离代码段的基址变更还未实现，遇到未知标注时停止解释。LLVM 路径中，只要初始化表达式包含直接、间接或接口调用，接收变量就限定在初始化结束后的词法范围内，防止在被调用者中停下时看到尚未写入的栈槽。

同一个源文件行在同一映像里可能有多个机器码位置。按行下断点时先找到不早于目标的最近可执行行，再对每个实体函数和每个内联调用点分别布点。同一实例被检查、清理或恢复代码拆成多段时，只取这一行的首地址。它们共享一个编号、命中计数、忽略次数和条件。继续执行时只越过当前地址，删除时清除整组。多个映像都匹配时沿用主程序优先的查找顺序。

协程只有有栈的（用户 2026-12-17 定，syntax.md 第 19.1 节）：编译器不拆帧，协程里的变量就是那段栈上的普通变量，调试信息、调用栈和别的函数一样；
调试器把每个协程看成一段独立的栈，展开到运行时的入口跳板（`bs_ctx_start`）为止（[协程样例](../tests/debug/coroutine.bsl)：两个生成器交错着停、读形参和跨让出的局部变量）。
以前给无栈协程做的帧变量重定位、`.frame` 虚拟字段随之去掉。

## 6. 贯穿各阶段的工作

- **C 互通**。libclang 的翻译结果按内容缓存（键是请求、目标、工具链、编译器，条目记着读到的每个文件；`cinterop/reader.bsl`）。常用声明子集自己读（2026-12-18，`cinterop/cpp.bsl`、`cinterop/cdecl.bsl`）：预处理、typedef、自然布局的结构体、枚举、函数原型、函数指针、extern 变量、对象式宏的值，翻出来和 libclang 的逐字一样（`tests/cimport/` 对照）；要 clang 算布局或者出 C 包装的（联合、packed、位域、static inline、`__attribute__`）和别的系统头文件退回 libclang。完整 C++ 前端不列入本轮目标。
- **工具**。把采样、计数器、分配和调度事件与源码映射解耦。先保证 Tracy、LCOV、PGO 能共同验证同一段程序，再考虑替换采集端。比较自研分配器和 mimalloc 时区分用户程序与编译器进程。
- **性能**。同一机器、目标、构建选项和样例分别跑冷、热、单函数变更、公共接口变更；记录中位数、尾部耗时、峰值内存、文件与进程数、安装和输出体积。优化无收益时留下数据，允许撤回。
- **代码整理**。同一算法的接口、类型、内部辅助和测试放在一起。多处确实共享，或者本来就是独立稳定的库，才下沉到 std。先查现有包及依赖方向，整理和功能分开提交。保留第三方署名、许可、版本和对照来源。

| 适合复用的内容 | 首选归属 | 留在使用方的部分 |
|---|---|---|
| 字节序、宽乘、哈希、格式化、集合 | `std.core` 的现有模块 | 编译器常量折叠与具体诊断 |
| 系统句柄、路径、文件、进程、时钟、并发 | `std.sys`、`std.io`、`std.thread` | 命令行选项、构建缓存策略 |
| 符号、栈展开、调试记录、转储 | `std.diag`，通用二进制读写在多方实际使用时再定公开边界 | 语言类型到调试类型的映射、IDE 会话 |
| 目标文件、重定位 | 链接器里做完整；有第二个真实使用者时再整合 | 语言 ABI 降低、工具链发现 |

每次提交前检查是否出现第二份相同方法、是否增加不必要的标准库依赖、是否改变公共 API、是否让未使用它的程序多付成本。新增公共包、重排依赖或改调用约定需先评审。

### 系统接口的选择

沿用 [std.md 第 0 节](std.md) 的系统 API 选层原则。自己定的首个比较样例是 Windows 文件操作。现有 [fs_os.windows.bsl](../std/io/fs/fs_os.windows.bsl) 用 `CreateFileW` 和 `FindFirstFileW`，Zig 的 `lib/std/Io/Threaded.zig` 在相应路径直接调 `ntdll.NtCreateFile`、`NtQueryDirectoryFile`。这是可比较的实现，不能据此预设 Basalt 更换接口后一定更快。

先拿构建缓存和模块扫描的真实路径，测打开相对路径、枚举大目录、文件不存在和并发创建。核对 Unicode、长路径、重解析点、大小写、共享删除、权限与失败时的句柄释放；区分一次调用变快和整个构建变快。能利用目录句柄或批量返回等能力时，优先在平台层使用它们。直接调用导出接口与硬编码系统调用号是两种做法，后者有版本维护成本。Linux 的 libc、vDSO 和系统调用也按相同标准选择。

## 7. 阶段交付

在 [总计划](plan.md) 对应行记明变更、测试平台、基准条件、剩余限制及决定来源。跨平台工作按 [编译器约定](compiler.md) 在独立工作树做。
本地先跑针对性检查，阶段结束用 `ci.ps1 -Worktree` 验证提交；有未提交改动时用 `-Snapshot`，提交前比较树。同步分支时先合入主线，本地能力范围内验证后再合回，真机 CI 结果另记，排队不阻塞其他工作。

## 8. 宿主运行时的链接清单

### 只保留系统接口和指令的验收范围

分别检查用户程序、编译器进程、实际构建时使用的工具。先用 `--objects` 对所有输入的外部引用取并集，再减去同批目标已经定义的名称。继续检查最终产物的导入表、静态链接输入、运行中加载的库和启动的进程。动态装载的 LLVM、静态链接的 C 代码和系统启动对象都可能不出现在第一份清单里。

按职责逐项核对。宽整数除法和取模、数学函数、字节复制和比较由 `std.crt` 和基础库提供。堆、线程、时间和文件操作应标记最后一层依赖。Windows 的 UCRT 和 Linux 的 libc 即使随系统提供，也应与直接平台接口分开列明。Linux 的 pthread、TLS、信号处理和动态加载器涉及用户态协议，需要分别验收，不能靠更换调用名称推断已经独立。

### 宽整数辅助函数

x86_64 的 128 位除法共用标准库的商余实现。先按补码取无符号幅值，商向零截断，余数跟随被除数的符号。小除数先把高半部减到小于除数，保证 `divq` 的商能放入 64 位寄存器。大除数按前导零对齐后移位相减。除零仍由运算符在调用前检查。实现不使用 128 位除法或取模，以免 LLVM 生成递归调用。

检查器沿已实例化的 HIR 识别普通运算、复合赋值、定点除法和可能需要宽取模的移位。宿主在加载时先读辅助函数的签名，有需求时再检查函数体。导出转接复用目标的 C ABI，Win64 的两个操作数通过地址传入，返回值使用 XMM0。其他架构沿用目标原有实现。

### Basalt 运行时入口

以 `selfhost/main.bsl` 为输入，分别用 [发布种子](../tools/toolchain/seed.txt)（`seed-2026-12-14c`）和本仓库生成的编译器编译同一份源码、同一份 std。只读链接前的目标文件。这样能区分编译器直接生成的定义、从 std 带入的定义和仍要由 C 补齐的符号。旧种子列描述它编出第一级时的需求，不代表种子程序本身的导入表。

每格左侧是 Windows x64，右侧是 Linux x86_64 glibc。D 表示目标文件中有定义，U 表示只有未解析的外部引用，— 表示这次自举没有出现。表中模块名省略 `std.` 前缀。Windows 上也可能发出 POSIX 兼容入口的空实现。调试器、测试、模糊测试、无标准库和其他目标要另测；单有链接名不能证明调用约定、布局和运行行为。

| 用途 | 链接名 | 发布种子 | 当前编译器 | 调用方、目标和异常上下文 |
|---|---|---|---|---|
| 系统块 | `bs_sys_alloc`、`bs_sys_free` | D/D | D/D | `core.mem.system`，通用堆、测试分配和 C ABI。分配失败返回空指针，高对齐释放要配对 |
| 128 位整数商和余数 | `__divti3`、`__modti3`、`__udivti3`、`__umodti3` | U/U | D/D | x86_64 Windows、Linux 宿主使用 [soft_int_abi](../std/core/math/soft/soft_int_abi.bsl) 和 [soft_int](../std/core/math/soft/soft_int.bsl)。按已定型的运算选择入口，单独导出的对象库由最终链接方提供。 |
| 测试块 | `bs_test_alloc_state`、`bs_test_alloc`、`bs_test_resize`、`bs_test_free` | D/D | D/D | `core.testing` → `diag.runtime.test_alloc`，按测试记账，核对释放与处理异常回收 |
| 栈分配 | `bs_stack_alloc`、`bs_stack_free` | D/D | D/D | `core.co` → `sys.pages`，按页检查大小、保护和复用，`sys.startup` 的信号备用栈绕过缓存 |
| 上下文切换 | （不经 C 的入口） | —/— | —/— | `core.co` → `core.context`：各架构一份 basalt 的裸函数加汇编（x86_64、AArch64、RISC-V、LoongArch、PPC64LE、s390x、MIPS64、i686、ARMv7；Windows 的 x64、ARM64 另一份，帧里带 TEB 的栈范围、FiberData 和保证量，协程做完时从最后的帧取回提交到哪，按需提交的栈缓存用；Win64 的跳板 bs_ctx_start 带 SEH 的处理）。布局按 ABI，切换过程不分配。对不上的目标（裸机、GPU）用到就 panic |
| 栈恢复 | `bs_co_after_panic` | D/D | D/D | `diag.runner` → `core.co`：测试接住 panic 后清掉“当前协程” |
| panic 消息 | `bs_panic_bytes`、`bs_panic_unwrap`、`bs_panic_index`、`bs_panic_from_end`、`bs_panic_slice`、`bs_panic_same_len` | D/D | D/D | 生成的检查 → `diag.runtime`，固定容量缓冲，不依赖堆 |
| 终止 | `bs_panic`、`bs_exit_now`、`bs_panic_stack` | D/D | D/D | 诊断或生成的代码 → `diag.runtime`：头、调用栈（`diag.runtime.crash` 同崩溃处理按平台走栈）、调试器停点，在跑测试经运行器登记的 `test_abort` 切回，不然写出攒着的输出、`bs_exit_now(101)`（不跑 atexit 和析构） |
| 崩溃处理、装信号处理函数 | `bs_crash_install`、`bs_signal_set`、`bs_signal_put` | D/D | D/D | `sys.startup` → `diag.runtime.crash`：Windows 的未处理异常过滤器（另起线程报，按 CONTEXT 用系统的 `RtlLookupFunctionEntry` / `RtlVirtualUnwind` 走栈，不用 DbgHelp）；POSIX 的 `sigaction`（备用栈上，先经展开器跨过信号帧，跨不过按出事时的帧指针、回链或 `.eh_frame` 走；经函数指针跳到坏地址上的先把上下文改回调用的那条指令（`back_to_caller`：返回地址在栈顶或返回地址寄存器里），哪种走法都从跳的那个函数起；信号上下文、`sigaction` 的布局按系统、架构、C 库列表）。开了消毒器时只把标准输出改成不缓冲。`bs_signal_*` 给 `std.sys.signals`（接住 Ctrl+C、`kill`）用同一张布局表 |
| 宿主入口 | `bs_rt_init`、`bs_rt_args` | D/D | D/D | 生成的 main → `sys.startup`，保存参数并初始化哈希种子。Windows 的参数另读宽字符命令行 |
| 热重载 | `bs_hot_start` | —/— | —/— | `basalt run --hot` 的构建才读进 `diag.hot`（`builtin.hot`），`sys.startup` 调：起等补丁的线程，按名字改函数入口的补丁位（页保护、原子地改跳转） |
| 线程 | `bs_thread_init`、`bs_thread_exit` | D/D | D/D | 主线程、`thread` 和 C 钩子 → `sys.startup`，线程注册与备用栈释放 |
| 环境 | `bs_environ` | D/D | D/D | `sys.startup`，枚举和启动子进程前重新取当前环境表，Windows 经宽字符接口 |
| 诊断 | `bs_trace_reset`、`bs_err_trace`、`bs_trace_hold`、`bs_trace_release`、`bs_report_error` | D/D | D/D | 生成的错误路径及 C → `diag.runtime`，区分线程和重新进入的输出回调 |
| 抓栈 | `bs_capture_stack` | D/D | D/D | `diag.runtime.frames` 直接调用 Windows 的 `RtlCaptureStackBackTrace` 或平台展开器，ARMv7 用 EHABI，采集不初始化符号库 |
| 失败报告 | `bs_panic_header`、`bs_crash_header`、`bs_print_frames` | D/D | D/D | C → `diag.runtime`，先写头部，再展开内联或合并崩溃栈中的连续重复帧 |
| 单帧查询 | `bs_symbolize` | D/D | D/D | `diag.runtime.frames` 提供兼容入口，异步帧及泄漏位置共用 |
| 符号化 | `bs_symbolize_frames` | D/D | D/D | `diag.runtime.frames` → `diag.sym.rt`（自己的锁、去掉当前目录前缀，按容量填入 `BsFrameInfo`）。PE + PDB、ELF 主程序和共享库的 DWARF（大端小端）、独立调试文件、macOS 的 dSYM 与函数名都由 basalt 读；没有调试信息的地址（系统库、别人的动态库）写成 `模块!最近的导出函数`（`ntdll.dll!RtlUserThreadStart`、`libsystem_pthread.dylib!_pthread_start`：Windows 读内存里的导出表，和调试器共用 `unwind.export_name`；macOS 问 dyld 的 `dladdr`；Linux 的共享库照旧读符号表），没有导出符号的写 `模块+0x偏移`，哪个模块都不在的（JIT 的代码、卸掉的库、坏地址）给 `?`；不用 DbgHelp、libbacktrace（2026-12-17 删了）。JIT 的测试程序不读 `sym.rt`，用测试给的查不到的那份 |
| 反向查询 | `bs_sym_lookup_frames`、`bs_sym_lookup` | D/D | D/D | `diag.sym.rt`，同一地址的内联层只查询一次，旧的单层入口仍返回总层数 |
| 测试入口 | `bs_test_main` | —/— | —/— | 测试构建的入口 → `diag.runner`，运行器调度和输出顺序 |
| 测试调度 | `bs_test_call` | —/— | —/— | `diag.runner`，进入和关闭独立的分配状态，合并 panic 与泄漏标志 |
| 测试边界 | `bs_test_invoke`、`bs_current_test` | —/— | —/— | `diag.runner`：测试跑在自己的栈上（`core.context` 的切换）；开始时把“切回运行器”“正在跑的测试名”设进 `diag.runtime`（panic 用；C 的崩溃报告调 `bs_current_test`），不用弱符号。不再要各架构一份的 `jmp_save` / `jmp_restore` |
| 输出捕获 | `bs_capture_begin`、`bs_capture_end`、`bs_capture_free`、`bs_capture_dump`、`bs_set_output_sink` | D/D | D/D | `diag.runner`、`io` → `diag.runtime.streams`，线程局部捕获优先于进程接收器，释放返回的缓冲 |
| 标准输出 | `bs_write_stdout`、`bs_flush_stdout`、`bs_write_stderr`、`bs_flush_stderr` | D/D | D/D | `io`、诊断 → `diag.runtime.streams`，错误输出先刷新标准输出 |
| 输出状态 | `bs_output_redirected` | D/D | D/D | `diag.runtime.streams` 判断刷新是否直达系统 stdio，保留 C 查询入口 |
| 标准输入 | `bs_read_stdin` | D/D | D/D | `io`，Windows 通过 `_read` 按二进制读，POSIX 复用 `read_retry` 处理信号中断 |
| 目标能力 | `bs_cpu_has_arm` | —/— | —/— | aarch64 的 `#cpu_supports` → `sys.cpu`（宿主运行时的一部分）：Linux / 安卓读 `AT_HWCAP`、macOS 问 `sysctlbyname`、Windows 问 `IsProcessorFeaturePresent`；x86_64 自举不覆盖，ARM 目标的分派在 CI 验证 |
| 模糊测试 | `bs_fuzz_init`、`bs_fuzz_one` | —/— | —/— | `diag.fuzz_run`：初始化进程、panic 交给 libFuzzer（abort），逐份输入重置错误状态、检查泄漏 |
| 调试会话 | `bs_debugger_present`、`bs_stop_in_debugger` | D/D | D/D | `diag.runner`、`diag.expect` 和 C panic → `sys.debugging` 与 `diag.runtime`，调试时串行执行测试，断言或 panic 触发停点 |
| 断言 | `bs_expect`、`bs_expect_i64`、`bs_expect_u64`、`bs_expect_f64`、`bs_expect_bool`、`bs_expect_str`、`bs_expect_ptr`、`bs_expect_error_cmp`、`bs_expect_error` | —/— | D/D | 生成的断言 → `diag.expect`，当前编译器额外定义，输出和错误号共用同一 ABI |
| POSIX 文件 | `bs_stat_path`、`bs_touch_path`、`bs_dir_open`、`bs_dir_next`、`bs_dir_close`、`bs_mmap`、`bs_pread`、`bs_pwrite` | D/D | D/D | `sys.posix`、`sys.pages`，文件元数据、目录流、映射和偏移读写，保留 errno |
| 睡眠 | `bs_sleep_ns` | D/D | D/D | `thread`、`io` → `sys.posix`，按剩余时长重试 |
| 时钟 | `bs_monotonic_ns`、`bs_unix_time` | —/D | —/D | `core.time` 的 POSIX 实现，单调时钟与墙上时间分离 |
| 本地时差 | `bs_local_offset` | —/— | —/— | `core.time` 的 POSIX 实现，time64 和夏令时由 `run/time64` 单验 |
| 字节哈希 | `bs_hash_bytes` | D/D | D/D | 哈希内建 → `core.hash.rapid`，读取当前进程的种子 |
| 哈希种子 | `bs_hash_seed`、`bs_test_init` | D/D | D/D | `core.hash.rapid` 和整数内建读取 `sys.startup` 的全局量，测试与模糊测试共用固定种子 |
| 错误名 | `bs_debug_error_names` | D/D | D/D | 代码生成器给调试器的全局数据，平台的符号节类别可以不同 |

对照方法见 [检查脚本](../tools/check/runtime_abi.py)。在仓库根目录将 `BASALT_HOME` 指到当前目录、`BASALT_STD` 指到 `std/core`，两次分别运行 `<编译器> build selfhost/main.bsl --objects=<空目录>`，不加发布或测试选项。再按宿主把两份目录传给脚本。只有名称覆盖检查时不传参数。

```text
python tools/check/runtime_abi.py --target windows --seed build/runtime-abi/win-seed --current build/runtime-abi/win-local
python3 tools/check/runtime_abi.py --target linux --seed build/runtime-abi/linux-seed --current build/runtime-abi/linux-local
```

当前编译器会为普通辅助函数里的断言引入 `diag.expect`，例如 `selfhost/driver/commands/rewrite.bsl` 的 `run_fix`。由语法标记触发，发生在删除未调用的函数之前。测试块仍按测试构建过滤。不同阶段的定义差异由上表逐项保留，替换运行时入口要同时复核两列。
