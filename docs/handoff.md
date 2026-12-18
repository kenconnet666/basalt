# 开发交接

进度、剩余限制和临时实现查 [plan.md](plan.md)。现在这一轮是完全自举：照 [自主工具链路线](toolchain.md) 第 3 节的“剩下的顺序”①～⑦ 做，中间表示叫 **BIR**，后端实现的对照入口见 [源码参考](backend-references.md)。
调试器命令、动态库与编辑器接口见 [build.md 第 4.1 节](build.md)，编译器自举和种子见 [compiler.md](compiler.md)。

## 实现与排查

- **先量再优化**：我猜过“重复读 PDB 模块流”，加了缓存，量下来没变化；VTune 一看真正的热点是读文件时 `realloc` + `append_slice`（77% 的 CPU），改成先问大小一次分配，微基准 837 → 131 ms。结论写进 plan.md 之前要有数字。
- **VTune**：这台机器硬件采样不认 CPU，用 `-collect hotspots -knob sampling-mode=sw`；不跟子进程；进程太短就在程序里放大 N 倍再采；报告用 `-report hotspots -group-by=function -format=csv -csv-delimiter=tab -report-output x.csv`，调用方用 `-report callstacks -filter function=名字`。采集卡住时 `taskkill /F /IM vtune.exe /IM amplxe-runss.exe`，结果目录还被占着就换个新目录名。
- **GitHub 的 Windows 机器上命令行参数按系统代码页解码**：测试里传给子进程的中文过滤名对不上，一个测试也没选中，子进程“0 passed”退出。测试用的名字片段、路径都用 ASCII。别把这种失败误判成“机器指令顺序不同”（我误判过一次）。
- **测试别依赖指令顺序 / 地址**：行断点测试改成“解析出的地址回头查就是这一行”。
- **Linux 的 `waitpid(-1)` 会偷同一个进程里别的调试器的事件**，几个调试器测试并行时互相卡死。被调试的子进程 `setpgid(0,0)` 自己一个进程组，按组等 `waitpid(-pgid, __WALL)`；关闭时要把所有被跟踪的线程都收掉，线程组长的退出才会报告。卡住时按进程和工作树核对所属任务，避免误停其他测试。
- **Windows 的文件操作贵**（杀毒的文件过滤）：建一个文件 1.5 ms、写临时文件再改名 3.4 ms，stat 0.3 ms；少建文件、不改名、别在循环里反复开关。
- **启动时的动态加载贵**：`rand_s`、`LoadLibrary` 都会过文件过滤，空程序里别碰。
- `basalt fmt` 负责排版。`basalt fix` 按诊断提供迁移，不缩写显式字段、下标或类型。`std/diag` 的 CI 使用 `--deny-warnings`，注意 S106、S110 和 S102。
- 含反斜杠的编辑用 Python 脚本或带引号的 heredoc；python heredoc 会吃掉一层转义。basalt 写法：`4 as u32`（没有 `@as`）、`#bit_cast`、`catch return error.x`、匿名结构体不能当返回类型、元组 `.{0} ** 15` 不行（写循环）。
- 工具输出常常**晚一轮才到**：长命令放后台，用输出文件读结果，不要重复起同一条命令。
- **自己的 x86_64 后端**（`selfhost/x64/`，debug 档默认走它）出错时：`--backend=llvm` 对照；`BASALT_X64_ONLY=子串,子串` / `BASALT_X64_SKIP=子串` 按符号名只收 / 不收，`BASALT_X64_LIST=1` 打出收了的和退回 LLVM 的函数（带原因）；常驻进程读这几个环境变量，换值前先停掉它。Linux 上 `tools/x64_bisect.sh 用例 期望的输出 [前缀]` 二分到生成错的函数（两个函数一起收才出错的——多半是调用约定对不上——也找得出另一个）。改了选指令跑 `test-cases`、`tests/debug/debug.py`、`tests/bir/compare.py` 三样。
- **先取地址、再算会往同一个列表里加东西的下标**（`self.list.items()[self.add(...)]`）读到的是旧的缓冲：先把下标算进一个 `const`。
- 参考实现在 `C:\code\refs`（见记忆 `debug-tooling-refs`）：`raddebugger`（最贴近）、`gimli`、`delve`、`microsoft-pdb`、`breakpad`、`zig`、`llvm-project`。

## 工作流程

- 小步做，验证后用中文提交。整理、功能和平台合并分开提交。已被取代的决定在原处改写。
- 改 BIR 后在仓库根目录执行 `python -B tests/bir/compare.py build/win-debug/basalt.exe`。Linux 用 `python3 -B tests/bir/compare.py build/linux-debug/basalt`。脚本会检查编译器自身有无回退、运行验证器测试，并在 x64 宿主实测优化档调试器。检查自举日志时把 `llvm fn basalt_selfhost.` 和其他 `llvm fn` 分开计数。
- 手工构建 `selfhost/main.bsl --test --bir` 后执行整包测试，测试程序应放在工具链动态库旁，确保能找到 `basalt.dll` 或 `libbasalt.so`。只筛选验证器测试时用 ASCII 参数 `BIR`，并确认通过数大于零。
- 先用 `basalt check selfhost --deny-warnings`、`basalt test std/diag/index.bsl` 或 `basalt test-cases 片段` 验证相应模块。改编译器或运行时时按 [构建步骤](compiler.md) 自举，保留编辑器正在使用的 LSP。
- 推送前在独立工作树后台跑 `.\ci.ps1 -Worktree`；有未提交改动时加 `-Snapshot`。核对 `refs/ci/snapshot` 和要发布的源码树，日志在 `basalt-out/ci-windows.log`、`ci-linux.log`。不要把其他提交的结果算到当前版本上。
- 其他平台在 `C:\code\basalt-ports` 里用 `ports/<平台>` 和 PR。先同步主线，完成本地能做的检查后再合回主线并同步两端。远端 CI 不阻塞本地工作，按提交号核查实际步骤，尤其留意可失败的任务和被取消的任务。
- 记录数据时说明机器、目标、构建档和缓存状态。涉及公共 API、跨模块重构或大的架构取舍先给用户方案。涉及 LLVM 上游的 PR #252594 和 issue #252595，评审回复先给用户看。
