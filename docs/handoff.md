# 交接（2026-12-15）

这一份给下一个接手的人（或下一次会话）：**现在做到哪、哪些没做完、踩过的坑、工作流程、下一阶段的规划**。
做到哪、哪些是临时实现的总账仍然只记在 [plan.md](plan.md)；这里是按“接手时要先知道的”重新排的，用户没说的取舍写“自己定的”，待用户定的写明。

## 1. 现在的状态（2026-12-15）

- 主线 `master` 在 `8836c53`（本地两个平台的 `ci.ps1 -Worktree -Snapshot` 全过）；GitHub 上 `master` 最新一次运行当时还没跑完。
- 上一轮目标“按推荐做好自己的 bsl 写的调试工具”：**Windows 和 Linux 的 x86_64 做完了第一版**，见第 2 节；没做完的在第 3 节。
- macOS：独立工作树 `C:\code\basalt-ports`、分支 `ports/macos-debug`、**PR #25**（用户 2026-12-15 要的“独立工作树、独立分支起 PR 快速验证 mac”）。
  已经在 GitHub 的 macOS 机器上跑通的：Mach-O 解析、读 `.dSYM` 里的 DWARF、dyld 的 slide，符号化的两个测试在 macOS 上也过（`std/diag` 14 个全过）。
  探路结果：**普通用户（uid 501）`task_for_pid` 返回 `KERN_FAILURE`（5）**。最新一次推送加了 CI 步骤“探路：task_for_pid 在什么权限下给”
  （`tools/mac_taskport_probe.c`：普通用户 / `sudo` / 临时签名带 `com.apple.security.cs.debugger` 四种情况），**结果还没看**：
  `gh run list --branch ports/macos-debug`，再看 `macos-arm64` job 的日志里 `== 普通用户` 开头的几段。
  拿到哪种权限能行，Mach 接口的调试器就按哪种写（见第 3 节）。
- 已知的 GitHub CI 不稳定（和我们的改动无关）：`cross (powerpc64le-linux)` 里 `run/threads`、`run/rwlocks` 在 qemu 下偶发被超时杀掉（退出码 137）；`macos-arm64` 是 `continue-on-error`。

## 2. 这一轮做完的（都在 master）

| 东西 | 在哪 | 验证 |
|---|---|---|
| 自己的符号读取：PE+PDB、ELF+DWARF、内联帧、macOS 的 Mach-O+dSYM（在 PR #25） | `std/diag/sym/{pe,pdb,elf,dwarf,macho,symbolizer,rt}.bsl` | 和 `llvm-symbolizer` 对拍：Windows 1845 个地址 1438 个一致（其余是导入桩），Linux 1427 个一致、42 个只差 `export fn` 的名字 |
| 运行时的 panic / 崩溃回溯用自己的符号化 + Windows x64 用自己的栈展开 | `runtime/basalt_rt.c`（`BS_SYM_BSL`、`BS_SYM_UNWIND`）、`std/diag/sym/unwind.bsl`、`rt_os.*.bsl` | `index_oob`、`stack_overflow`、`co_panic`、`async_stack` 等用例；DbgHelp 只做兜底 |
| 异步的逻辑调用栈（`async stack (the tasks awaiting this one)`） | `selfhost/codegen/coro.bsl`、运行时的 `bs_print_async_stack` | `tests/cases/run/async_stack.bsl` |
| minidump 写出（Windows；Linux 返回 unsupported） | `std/diag/minidump*.bsl` | LLDB `-c x.dmp` 看到完整栈和参数；DbgEng 引擎也能打开 |
| 调试器第一版（Windows、Linux x86_64）：函数 / 行断点、条件断点、忽略次数、观察点（硬件调试寄存器）、单步、按行单步、多线程、调用栈（Windows 按 `.pdata`，Linux 按 `.eh_frame`，没有 CFI 退回帧指针）、局部变量和形参（结构体按字段展开） | `std/diag/debugger.bsl` + `debugger_os.{windows,posix}.bsl`、`sym/eh_frame.bsl` | 同一份测试两个平台都过（`debuggee target` 起测试程序自己当被调试对象） |
| DWARF 5 写出（第 1～4 步：函数、行表、基本类型 / 指针 / 结构体 / 数组 / 枚举、形参和局部变量）和 `to_elf` | `std/diag/sym/dwarf_write.bsl` | 读回来对 + `llvm-dwarfdump --verify` 没有错误 + `llvm-symbolizer` 查得对；**还没接进编译器**（编译器仍用 LLVM 的 DIBuilder） |
| natvis 按程序生成（精确类型名） | `tools/gen_natvis.py` | 用 NuGet 的 `Microsoft.Debugging.Platform.DbgEng` + 一个小宿主打开自己写的 minidump 验证过：**通配对 basalt 的名字不起作用**，`[]T`、`?T`、`E!T` 登记不了（natvis 表达不了），WinDbg 的 `dx` 直接显示这几种的字段已经够读 |
| 热重载两个老 bug、测试 JIT 的线程局部量崩溃、安卓的 `bs_coro_current` 链接错、macOS 的 `dl_iterate_phdr` | 见 git log | |

量过的数字（记在 plan.md 里）：panic 带回溯的进程 release 54 → 35 ms、debug 53 → 41 ms（旧路径 DbgHelp 52 ms）；符号化微基准（读 exe + PDB + 查 6 个地址，30 轮）837 → 131 ms。

## 3. 没做完的（按接手顺序）

**调试工具**
1. **用户界面只做了一半**：命令解释器做好了（`std/diag/debugger_cli.bsl`：`break FUNC|FILE:LINE`、`cond`、`ignore`、`delete`、`continue`、`step`、`next`、`bt`、`locals`、`threads`、`thread`、`reg`、`watch`、`quit`，一行一条、结果写进缓冲区，Windows 和 Linux 同一份脚本化的测试）。**还没接成命令**（`basalt debug 程序`：读标准输入一行行 `execute`，要接进 `selfhost/commands/`）和 **DAP 服务端**（套在解释器外面，`std.jsonrpc` 已经有）；IDE 用不上它们之前都只能当库用。
2. **macOS 的调试器**：Mach 接口（`task_for_pid`、`mach_vm_read_overwrite` / `mach_vm_write`、`thread_get_state` / `thread_set_state`、异常端口接断点），权限见第 1 节的探路；符号侧已通。做的时候在 PR #25 这个分支上推一次让 macOS 机器验证一次。
3. **CodeView / PDB 写出**（“C 层”的另一半）：只有 DWARF 写出。参考 `C:\code\refs\llvm-project\llvm\lib\DebugInfo\PDB\Native`（`PDBFileBuilder`、`DbiStreamBuilder`、`TpiStreamBuilder`）、`raddebugger/src/linker`、`microsoft-pdb`；对拍工具 `llvm-pdbutil dump`。
4. **DWARF 写出接进编译器**：还缺联合、函数类型、内联、词法块、`.debug_aranges`、重定位（链接后才知道地址）。接进去的前提是第 5 节的“后端接口”，否则只能和 DIBuilder 并存。
5. 调试器的小缺口：寄存器里的变量（现在只认相对 RBP / RSP）、Linux 的全线程暂停（现在事件的线程停着，别的线程接着跑；对运行中的线程改调试寄存器会失败）、表达式求值、ARM64、`.eh_frame` 里用表达式的帧（PLT）和 `.eh_frame_hdr` 二分查找。
6. 符号化的缺口：只符号化主映像（不认 DLL / .so）、没有 PDB 的 `S_INLINESITE`、没有 ELF 的 `.symtab` 兜底、Mach-O 的通用二进制（fat）不认；Linux 的栈抓取仍用 libbacktrace（只有符号化是自己的）。
7. natvis：展开元素没验证（minidump 只带栈，堆上的内容不在里面）。

**性能（记在 plan.md 的 VTune 那一段）**
8. 空程序启动 30 ms，C 的 22 ms：去掉 `rand_s` 省了 3～7 ms，**剩下约 6 ms 在 `main` 之前，原因没找到**（排除了 dbghelp / ws2_32 的静态导入、运行时初始化的其他几步、体积）。VTune 的软件采样不跟子进程，测启动要用程序里自己量“进程创建 → main”（`GetProcessTimes`）。
9. 编译：冷编译一个 hello 约 0.88 s，**69% 的 CPU 在文件系统调用**（缓存里每个目标文件“建临时文件 + 改名”占 `CreateFileW` 33% + `MoveFileExW` 17%，加载 libLLVM 15%）；LLVM 代码生成只占约 10%。缓存的写法（少建文件、不改名、按包合并）还没定，先量“每个构建建了多少个文件”。

## 4. 经验（踩过的坑）

- **先量再优化**：我猜过“重复读 PDB 模块流”，加了缓存，量下来没变化；VTune 一看真正的热点是读文件时 `realloc` + `append_slice`（77% 的 CPU），改成先问大小一次分配，微基准 837 → 131 ms。结论写进 plan.md 之前要有数字。
- **VTune**：这台机器硬件采样不认 CPU，用 `-collect hotspots -knob sampling-mode=sw`；不跟子进程；进程太短就在程序里放大 N 倍再采；报告用 `-report hotspots -group-by=function -format=csv -csv-delimiter=tab -report-output x.csv`，调用方用 `-report callstacks -filter function=名字`。采集卡住时 `taskkill /F /IM vtune.exe /IM amplxe-runss.exe`，结果目录还被占着就换个新目录名。
- **GitHub 的 Windows 机器上命令行参数按系统代码页解码**：测试里传给子进程的中文过滤名对不上，一个测试也没选中，子进程“0 passed”退出。测试用的名字片段、路径都用 ASCII。别把这种失败误判成“机器指令顺序不同”（我误判过一次）。
- **测试别依赖指令顺序 / 地址**：行断点测试改成“解析出的地址回头查就是这一行”。
- **Linux 的 `waitpid(-1)` 会偷同一个进程里别的调试器的事件**，几个调试器测试并行时互相卡死。被调试的子进程 `setpgid(0,0)` 自己一个进程组，按组等 `waitpid(-pgid, __WALL)`；关闭时要把所有被跟踪的线程都收掉，线程组长的退出才会报告。卡住时在 WSL 里 `pkill -9 -f std.diag_test`。
- **Windows 的文件操作贵**（杀毒的文件过滤）：建一个文件 1.5 ms、写临时文件再改名 3.4 ms，stat 0.3 ms；少建文件、不改名、别在循环里反复开关。
- **启动时的动态加载贵**：`rand_s`、`LoadLibrary` 都会过文件过滤，空程序里别碰。
- `basalt fmt` 会改写法（`x[x.len - 1]` → `x[^1]`），用字符串替换改文件时先看 fmt 之后的样子；`basalt fix` 再 `fmt` 再提交；`std/diag` 的 CI 检查带 `--deny-warnings`（`S106` 没释放、`S110` 释放会被跳过、`S114` 可以简写、`S102` 没用的 import）。
- 含反斜杠的编辑用 Python 脚本或带引号的 heredoc；python heredoc 会吃掉一层转义。basalt 写法：`4 as u32`（没有 `@as`）、`#bit_cast`、`catch return error.x`、匿名结构体不能当返回类型、元组 `.{0} ** 15` 不行（写循环）。
- 工具输出常常**晚一轮才到**：长命令放后台，用输出文件读结果，不要重复起同一条命令。
- 参考实现在 `C:\code\refs`（见记忆 `debug-tooling-refs`）：`raddebugger`（最贴近）、`gimli`、`delve`、`microsoft-pdb`、`breakpad`、`zig`、`llvm-project`。

## 5. 工作流程（用户 2026-12-15 又强调过）

1. 小步做，做完一小步就提交（中文提交说明，末尾带 `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`；PR 描述末尾 `🤖 Generated with [Claude Code](https://claude.com/claude-code)`）。整理和功能分开提交。
2. **推送 master 前跑本地 CI，而且放工作树后台跑**：`.\ci.ps1 -Worktree -Snapshot`（Windows 在 `C:\code\basalt-ci`，Linux 在 WSL 的 `~/basalt-ci`，两边并行约 4～5 分钟，日志在 `basalt-out/ci-windows.log`、`ci-linux.log`）。命令末尾带 `if ($LASTEXITCODE -eq 0) { git push origin master }` 就通过后自动推送。
   **不要停在那里等**：起了以后主线接着做别的；快照在它打出 `ci: 测 …` 之后才取稳，那之前别改文件。用户 2026-12-15 说“下一轮 ci 就不等了”时，交接完就结束。
3. 只跑刚改部分的测试（`basalt test std/diag/index.bsl -- 名字片段`、`basalt test-cases 名字`），Linux 用 `wsl -d Debian --exec bash -c "TAILN=20 bash ~/lin.sh -- 名字片段"`（它把 `std/diag` rsync 到 `~/basalt-ci` 再跑）。整套测试在阶段末跑。
4. 改了编译器 / 运行时 / `selfhost/` 要重编：`.\build.ps1`（约 2～3 分钟，放后台）；**只停 `basalt-core.exe` 的常驻进程，不要结束用户 IDE 里的 `basalt lsp`**（记忆 `rebuild-dont-kill-lsp`）。
5. **其他平台走独立工作树 + 分支 + PR**：`C:\code\basalt-ports`（分支 `ports/<名字>`），先 `git merge origin/master` 再推；GitHub 的 CI 验证；PR 本地测过了就合回 master（用户 2026-12-13 定）。macOS 本机检查：`basalt check std/diag/index.bsl --target=aarch64-macos --deny-warnings`。
6. 看 GitHub CI：`gh run list --branch <分支>`、`gh run view <id> --json jobs`、`gh api repos/kenconnet666/basalt/actions/jobs/<job id>/logs --allow-escape-sequences`（去掉终端转义再 grep）。PR 用 `gh pr checks <号>`。
7. 量过再下结论：性能结论记数字进 plan.md；“用户定”只写用户自己说过的，自己的决定写“自己定的”和理由。
8. 大的架构取舍、改公共接口、跨模块的重构，**先给方案和取舍等用户定**（第 6 节就是这样一份方案）。
9. 对外的东西（给 LLVM 上游的 PR #252594 和 issue #252595）：评审回复先给用户看，不替用户回复。

## 6. 下一阶段（用户 2026-12-15 提的）：进一步减少 LLVM 和 clang，自己的 IR 后端，LLVM / clang 仍可用

**下面是我（自己）的规划建议，用户还没定；每一阶段做之前先给用户看当时的数字再定。**

### 6.1 现状：到底依赖了什么

| 依赖 | 现在用在哪里 | 量到的数 |
|---|---|---|
| LLVM（libLLVM-23，`llvm-c` + `native/` 的 C++ 薄层） | IR 构建、优化 pass、所有目标的指令选择和目标码、进程内 lld 链接、测试用的 ORC LLJIT、DIBuilder 调试信息、覆盖率插桩、热补丁、SPIR-V | `libLLVM-23.dll` 155.5 MB；`selfhost/codegen/` 11822 行，`llvm.bsl` 绑了 948 个 C 接口，**代码生成实际调用到的只有 367 种**；`native/` 薄层 964 行（`passes`、`lld`、`coverage`、`hot`、`ext`） |
| clang / libclang | ① 编运行时的 C（`basalt_rt.c`、libbacktrace、rapidhash、Tracy）② 链接的驱动（消毒器运行时、compiler-rt、C++ 运行时）③ **libclang 读 C 头文件**（无缝调用 C 的基础，`load.CReader`）④ 编用户包里的 C 源码 ⑤ 交叉目标的 sysroot（安卓用 NDK 的 clang） | 工具链目录合计约 2.5 GB（`llvm-mingw` 738 MB、下载缓存 542 MB、`llvm-sdk` 三份 388 + 376 + 179 MB） |
| 时间 | 冷编译 hello 约 0.88 s：LLVM 代码生成只占 CPU 的约 10%，69% 是文件系统；冷启动加载 libLLVM 约 0.37 s CPU（常驻进程起着就没有） | VTune，见 plan.md |

结论：**把 LLVM 换掉不能指望省编译时间**（代码生成本来就只占一成）；值得换掉的理由是 ① debug 档 / 测试 / 热重载用不着 LLVM 的优化，自己的快速后端能让这些路径不载入 155 MB 的 libLLVM，冷启动和体积都变好；② 调试信息（DWARF / CodeView / PDB）自己写才能和自己的调试器一起演进，不受 DIBuilder 限制；③ 少一个外部大依赖，发行包变小。**release 档的优化质量、非 x86 的各个目标仍然要靠 LLVM**，所以是“多一条后端”，不是“替换”。

### 6.2 分阶段（从便宜、可独立验证的开始）

**阶段 A：不改后端，先瘦身（低风险，随时可做）**
- 清理工具链目录：`llvm-sdk-23.1.7.bak-20261214`（179 MB）、`llvm-sdk-23.1.7.local-patched-20261214`（388 MB）是 12-14 打补丁时留的备份，确认没用了再删（删之前看一眼，别误删正在用的）。
- 运行时的 C 继续换成 basalt 写（已经换了：符号化、minidump、栈展开）。能换的先换：panic / 崩溃的报告、哈希、`bs_print_async_stack`。**不能指望这条路让 clang 消失**（见 6.3），但每换一块，运行时的 C 就少一块、clang 编运行时的时间就少一点。
- 冷启动不载 LLVM：`check`、LSP、`fmt`、`lint` 这些路径确认不载 libLLVM（`--time-trace` 已经是先载的例外）。

**阶段 B：给代码生成立一层“后端接口”（关键的一步，LLVM 仍是唯一实现）**
- 现在 `codegen/*.bsl` 直接调 `api.xxx`（367 种）。先把它们收敛成一层 `Builder` 接口（类型、常量、基本块、算术 / 比较 / 内存 / 调用 / 控制流、全局、函数属性、调试位置），**LLVM 作为第一个实现**。
- 验证办法：生成的 IR 文本和重构前逐个用例相同（`basalt dump ir` 对拍），全部用例两个平台都过。这一步纯重构，不改行为，可以单独提交。
- 这一步做完才谈得上第二个后端；也是 DWARF 写出能接进编译器的前提（调试信息位置走接口）。
- 选择：**(A) 薄接口**（贴着 LLVM 的 IR 形状，实现快、第二个后端要自己消化 LLVM 的概念）还是 **(B) 自己的 SSA IR**（先降成自己的 IR，再分别翻成 LLVM IR 和机器码，干净但多一层、要给 IR 定语义和验证器）。**建议先 (A)，量过第二个后端的实际需要再决定要不要升 (B)**；这个要用户定。

**阶段 C：快速后端（x86-64，只用于 debug 档、测试 JIT、热重载）**
- 不做优化：线性扫描（或更简单的栈槽）寄存器分配，直接出 COFF / ELF 目标文件，调试信息用自己的写出（DWARF 已经有；Windows 要先补 CodeView / PDB 写出，第 3 节第 3 条）。
- 参考：`C:\code\refs\zig\src\codegen\x86_64`（Zig 的自托管 x86_64 后端：`CodeGen.zig`、`Lower.zig`、`Encoding.zig`、`Emit.zig`，默认用在 debug 档）；还有 QBE、Cranelift、TinyCC（`C:\code\refs` 里没有的先下载）。
- 要自己实现的、LLVM 现在替我们做的事：**C 调用约定**（`cabi.bsl` 已经 1606 行，把“按 clang 算的调用约定”自己落到寄存器和栈上，Windows x64 / SysV 两套）、溢出检查和 `nsw` 语义、协程降级之后的状态机（已经是前端自己降的，没问题）、`#asm`、SIMD 向量类型（debug 档可以先标量化）、TLS、异常展开表（`.pdata` / `.eh_frame`，自己写的 `unwind.bsl` / `eh_frame.bsl` 是读，这里要写）。
- 验证：**差分测试**——同一份用例用 LLVM 后端和快速后端各编一遍，输出必须一样（`tests/cases` 全跑）；再加模糊测试生成的程序对拍。两条后端语义分叉是最大的风险，对拍是唯一的防线。
- 成功的判据（先量后定）：debug 构建不载入 libLLVM；冷编译 hello 的时间、冷启动、发行包体积三项都要有可量的改善，没有就不继续。

**阶段 D：自己的链接和调试信息收尾**
- 进程内的 lld 已经很快（链接 0.12 s），自己写链接器的收益小，**排最后、可以不做**；真要做，PE 和 ELF 的小程序（只依赖系统库）先做。
- CodeView / PDB 写出（调试器、WinDbg、VS 都靠它）在阶段 C 之前就要有。

**阶段 E：clang / libclang**
- 读 C 头文件是最难替的（预处理器 + 声明 + 宏常量 + 各平台头文件的怪写法）。**建议最后做，且保留 libclang 作为可选组件（按需下载）**：不读 C 头文件的项目不需要它。折中做法是只认常见子集，不认的退回 libclang。
- 编用户包里的 C 源码、消毒器和 compiler-rt、交叉目标的 sysroot：这些本来就是“用 clang 的理由”，保留，作为工具链里的可选件。

### 6.3 明确不做 / 风险

- **不做**：替换 release 档的优化（LLVM 的优化器不可能追上）；自己实现 ARM64 / RISC-V 等非 x86 的后端（交给 LLVM）；自己的 C 预处理器（先不做）。
- **风险**：两条后端的语义分叉（对拍）；C ABI 细节（结构体按值传递、浮点、可变参数，各平台不同）；`#asm` 和向量在快速后端上的支持程度；维护成本——**只有在阶段 B 做完、量到阶段 C 确有收益时才开阶段 C**，这是第一个要用户定的关口。

### 6.4 接手顺序建议

1. 先看 PR #25 的探路结果，把 macOS 的调试器往前推一步（第 1 节）。
2. 阶段 A 的清理和瘦身（半天内能做完）。
3. 阶段 B 的“后端接口”：先统计 `api.xxx` 的 367 种调用按类别归并成接口的草案，给用户看，等用户在 (A) 薄接口和 (B) 自己的 IR 之间定。
4. 同时可以并行做的、不依赖后端的：CodeView / PDB 写出，调试器的 DAP 前端。
