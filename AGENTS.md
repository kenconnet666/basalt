# basalt

用户 2026-12-06 定：做一门**新的编程语言** basalt，源文件扩展名 `.bsl`，编译器用 C23 写（12-09 改成 C++，见下）。
要的特性：并行编译、快速测试、热重载、无缝调用 C、强类型、写 DSL 方便、性能和 C 同一水平、调试方便（调用栈能进 C 代码和 DLL），写法参考 Zig。

**用户 2026-12-08 改了方向**：像 TS 之于 JS，产物是**可读的 C + 一个小运行时**，锁定 clang，调试器里默认直接看 `.bsl`（生成的 C 带 `#line`，用户 2026-12-09 定），要看生成的 C 加开关，热重载用 cr.h（产物是 C 这一条 12-09 改了，见下）；
语言变薄、贴近 C；**不追求内存安全**，要**显式的行为、看代码能猜出转成的 C**、**编译快**；热重载几秒到几十秒都能接受。
2026-12-09 第一版实现（直接接 LLVM）存档到 `C:\code\basalt-llvm`（标签 `llvm-final`），这个仓库从头搭（都是用户定的）。

**用户 2026-12-09 又改了方向**：生成 C 的这一版存档到 `C:\code\basalt-c`（标签 `c-final`）；做一个**常驻进程**，编译、测试、打包、lint 和格式化、LSP 都由它管，
clang / LLVM 在进程里跑（验证过，做法和数字在 [docs/daemon.md](docs/daemon.md)）；**优化指标不卡死**，只做合适的处理；可以大幅重构，但要合适，不为指标丢掉重要的东西。
同一天接着定：**编译器用 C++ 从头写，直接出 LLVM IR，不要 C 的中间产物**（12-08 的"产物是可读的 C"、`#line`、看生成的 C 的开关随之作废；调试信息由编译器直接指向 `.bsl`；验证在 daemon.md 第 2.2 节）；
语法和特性重新讨论、适当贴合 IR 的优化（[docs/llvm.md](docs/llvm.md)）；然后**重新 `git init`、删掉多余的东西从头开始**（第三次从头搭；C23 那版和之前的历史在存档里，见下）。
同一天又收窄了互通：**只要能调 C、能导出给 C**，不保证什么都对得上；C++ 一样只经 C 接口；C++ 库经**钩子**和我们共用线程池、内存、锁，不 fork（用户 2026-12-18 定：之前要 fork 的也不 fork 了；钩子不够的在调用这边补，补不上的自己用 basalt 写）（[docs/std.md](docs/std.md) 第 9 节）。

**用户 2026-12-11** 先定按内存安全的规则重新设计语言，讨论代价以后同一天收窄成几条、其他行为不变；做完字段级 `take` 后又定：**去掉 `scope` 和 `take`，资源照 Zig 写 `var` + `defer` / `errdefer`**，
留下明显的地址逃逸检查（S031）和资源的几条检查（[docs/safety.md](docs/safety.md)，第十四批）。**用户 2026-12-13**：静态的所有权（不可复制的类型、参数的借用 / 拿走）不做，相关的讨论删了。

**用户 2026-12-12**：自举做完以后**删掉 C++ 版的前端、检查器、后端，只留调 clang、lld 的薄层**（`native/`：llvm-c 没有的几样；删以前的最后一版是标签 `stage0-final`）；
编译器是 basalt 写的 `selfhost/`，拿上一版编好的 basalt（种子，`tools/toolchain/seed.ps1`）编自己（[docs/compiler.md](docs/compiler.md) 第 3 节）。之后改语言只在 basalt 这边做。

**做到哪了、哪些是临时实现、接下来做什么，只记在 [docs/plan.md](docs/plan.md)**（做完一件就改那一行）。

开工前先读：
- [docs/plan.md](docs/plan.md)：**总计划和进度**；
- [docs/syntax.md](docs/syntax.md)：**语法和等价的 C**（每个写法的语义照哪段 C、IR 要点，就是转译手册；用户 2026-12-08、12-09 定稿）；
- [docs/llvm.md](docs/llvm.md)：**直接出 IR 以后语言怎么贴着 LLVM 做**（用户 2026-12-09 定的、LLVM 现成的内建 / 属性 / pass / 运行时逐项核实、要先验证的）；
- [docs/build.md](docs/build.md)：模块和 import、包管理、测试、构建和缓存、工具链，以及明确不做的；
- [docs/std.md](docs/std.md)：标准库的组织、线程 / 锁 / 任务 / 协程 / IO、每块垫的 C 库和边界情况（用户 2026-12-09 定稿）；
- [docs/compiler.md](docs/compiler.md)：仓库的目录、构建（种子 → 第一级 → 自己编自己）、编码约定、测试；
- [docs/safety.md](docs/safety.md)：**内存安全**（用户 2026-12-11 定的：资源照 Zig、明显的地址逃逸、资源的几条检查；讨论过、不做的留了结论）；
- [docs/daemon.md](docs/daemon.md)：**常驻进程和进程内的 clang / LLVM**（用户 2026-12-09 定的方向、验证的数字、分层、崩溃怎么办、要用户定的）。

前身（只读参考）：
- **生成 C 的版本**：`C:\code\basalt-c`。标签 `c-final` 是那版的最后一版（两个平台的 CI 都过；工作区里没提交的 7 个改动也在），
  前端、语义、标准库的逻辑照着搬（compiler.md 第 6 节）；`after-c-final` 分支（标签 `pre-reinit`）是重新 init 之前这个仓库的全部历史（常驻进程和直接出 IR 的验证、生成 C 那条路的调研 `docs/c-route.md`）；
- **basalt 第一版实现**：`C:\code\basalt-llvm`（标签 `llvm-final`，CI 工作树 `C:\code\basalt-llvm-ci`）——base 库、词法和语法、语义、
  C 头文件导入（`compiler/cimport.c`）、守护进程、LSP、MCP、标准库、测试用例都能拷过来按新语法改；它的 `docs/` 是旧路线的完整设计
  （README 总览、types、concurrency、ui-syntax、styles、props、orm、validation、stdlib、lessons），`docs/compiler.md` 是工程约定和量过的数字，`spec/` 是旧的条款；
- C++ 版的引擎和编辑器：`C:\code\basalt-cpp`（标签 `cpp-final`，工作树在 `C:\code\basalt-cpp-worktrees`）——新语言要支撑的就是它；
- Zig 版 zig-world：`C:\code\zig-world`；再往前是 Rust 的 world_engine、C# 的 WorldEngine、TS 的 stride-ts；
- 用户自己的 TS 项目（写法和习惯的参考）：`C:\Users\lionheart\IdeaProjects\vue-tsx-pro`（组件库、TSX 符文）、`C:\Users\lionheart\IdeaProjects\easy-query-ts`（ORM）。

项目约定（用户另有指示时以新指示为准）：
- 和用户用中文沟通。Git 提交说明、代码注释、项目文档、测试名用中文；标识符、文件名、运行时的报错和日志用英文。保留上游原始署名和许可声明。
- 目标平台两个：**Windows 11 x64**（这台电脑）和 **x86_64 Linux**（用户 2026-12-07 定；在 WSL 的 Debian 13 里构建、测试），Broadwell 的 AVX2；
  锁定 clang / LLVM（用户 2026-12-08 定；12-09 起常驻进程链着它们的库）；**只装我们的工具链就能编 basalt 程序**（用户 2026-12-08 定；12-09 定打包现成的发布版、不从源码编）；**Windows 只用 llvm-mingw**（用户 2026-12-09 定，唯一的目标），只认 MSVC 的库只用它的 C / COM 接口，用不了的自己写或者不用（用户 2026-12-18 定不 fork，取代 12-09 的 fork 改）；**第三方库：中小的、std 底下重要的自己用 basalt 写（参考原库），太大的直接调 C、经它们自己的钩子接上我们的分配器 / 锁 / 日志**（用户 2026-12-10 定，取代 12-09 的“尽量 fork”；build.md 第 5.1 节）；
  其他操作系统和 CPU 架构（用户 2026-12-12 定，取代 12-07 的“别的平台留接口，不写实现”）：放 GitHub 的 CI/CD 验证（要模拟的也在那里跑），不挡当前两个平台的后续任务，空闲时做、在后台看 CI 的结果；代码照抽象层写（目标按三元组参数化、只认某个架构的内建分开），还没实现的平台不付运行时代价；**只在自举的版本上做，C++ 版不加别的目标、只留薄的适配层**（用户同一天定）。GitHub 仓库是 `kenconnet666/basalt`（公开，用户同一天要建；原来同名的 Zig 版后端改名 `basalt-zig` 归档了）。
  用户 2026-12-13 定做法：**独立的工作树 `C:\code\basalt-ports`、分支 `ports/<平台>`、PR，靠 GitHub 的 CI 验证**（不在主目录做、不直接推 master）；要注意分支之间互相合并：回到 ports 工作树先把 origin/master 合进来；开的 PR 本地测试过了就合回 master（用户同一天定）。
  同一天又定：安卓、macOS 也做（macOS 不交叉编译，开 PR 靠 GitHub 的 macOS 机器探路）；**LLVM 支持的目标都做**（RISC-V、Windows ARM64、各种 Linux 的系统……），顺序和分类在 docs/plan.md 的“其他操作系统和 CPU 架构”一行。
- 编辑器插件（用户 2026-12-07 定）：VS Code 和 JetBrains 各一个（`editors/`），接 `basalt lsp`，参考成熟的语言插件。
- 读写搜索用 `nat` MCP（`search`、`read_many`、`edit_many`），C / C++ 的跳转、引用、诊断用 `nat` 的 `lsp`，调试用 `nat` 的 `debug_*`；跑命令用自带的 PowerShell。构建、测试放后台。工具不顺手时改进 `C:\code\new-agent-tools`。
- 先弄清现状再动手，参考成熟实现（`C:\code\refs`：zig、llvm-project、rust、c3c、typescript-go……；LLVM / clang 的接口以 `%LOCALAPPDATA%\basalt\toolchain\llvm-sdk-23.1.7\include` 里的头文件为准），查官方文档和源码，不凭印象；修根因；看到的问题顺手修，在总结里列出。
- 大的架构取舍、改公共接口、跨模块的重构，先给方案和取舍，等用户定。
- "用户定"只写用户自己说过的；自己做的决定写"自己定的"，记进文档并写理由。
- 说完成之前要实际跑过、看过、量过；性能结论记数字（数字是方向，不为数字牺牲别的方面）。
- 截图、转储等大文件**不进 git**（放 `shots/`，已忽略）；需要下载、安装的工具和依赖直接做，事后在总结里说明。
- 文档只留结论，被取代的内容改写原处；整理和功能改动分开提交；做到一个阶段就提交。
- 按组件和职责整理文件；一个组件在一个文件里讲完；文件夹里少于 3 个文件时合并或上提。
