# 直接出 LLVM IR：语言怎么贴着 LLVM 做（2026-12-09）

直接出 IR 以后，语法里当初为了 C 定的要重定；LLVM 已经做好的语言设施（协程、检查、插桩、全程序优化……）直接拿来用，不自己再做一遍。
这一篇记用户定的和逐项核实的结论（对照 LLVM 23.1.7 的头文件、两个工具链实际带的运行时库）；写法本身定稿后进 [syntax.md](syntax.md)，在那之前以这里为准。

## 0. 用户定的（2026-12-09）

- **无栈协程用 LLVM 的协程 pass**，不在前端自己做状态机（第 2 节）。取代 syntax.md 第 19.1 节"编译器生成帧结构体 + 恢复函数"。**用户 2026-12-13 改了**：改回前端自己降级（plan.md“无栈协程改成前端自己降级”一行），第 2 节做完以后改写成新的结论。
- 其余"大概按建议"（原话"其他大概按照建议"），建议是下面这些，细节改 syntax.md 时再过一遍：
  1. **整数溢出是非法行为**：debug 档查（`llvm.sadd.with.overflow` 这类，溢出停在 `.bsl` 那一行），release 档标 `nsw` / `nuw`；要回绕写 `+%`，饱和 `+|`、检查 `#checked_add` 留着。
     取代 syntax.md 第 2.2 节的"回绕（`-fwrapv`）"：回绕时 LLVM 不能假设下标不溢出，拓宽下标、算循环次数、向量化这些都受影响。
  2. **不做按类型的别名规则（TBAA）**；加回显式的 `noalias` 参数修饰，编译器自己生成的拷贝自动标 `noalias`。
  3. **参数在语言上不可改**；basalt 之间调用时大结构体传"调用方拷贝的地址"（`readonly noalias captures(none)`），LLVM 能证明原值在调用期间没变时去掉拷贝
     （拿到 Zig"编译器决定按值还是按引用"的好处，没有它直接传原值地址的别名坑）；大返回值直接写进目标位置（`var x = make()` 不经临时）。
     basalt 之间的调用不守 C ABI（切片拆成两个参数，`E!T` / `?T` 两个寄存器返回）；`export`、C 的函数指针、给 C 的回调走 C ABI（[daemon.md](daemon.md) 第 2.2 节验证过的那套）。
  4. **泛型实例用 `linkonce_odr` + COMDAT**（C++ 模板的做法：能内联、链接时去重），取代"每个文件一份 `static` + `--icf=all`"。
  5. **符号名用 basalt 的写法**（`geo.dot`、`std.List(u32).push`），调试器、调用栈、性能分析里就是源码里的名字，也不再有撞 C 宏的问题；给 C 的照 `@export` 起名。
  6. **加回任意位宽整数**（`u3`、`i24`，LLVM 原生）**和按位精确的 `packed struct`**（Zig 同，两个平台布局一样），取代照 C 位域排的 `@bits`；C 头文件里的位域照 clang 的布局读写。
  7. **热重载按函数打补丁**：开发档不跨函数内联、函数入口留补丁位（`patchable-function-entry` 属性）；release 档整个程序一起优化，不导出的函数内部化。cr.h 那套去掉。
  8. **syntax.md 改成"看代码能猜出等价的 C 和大致的机器码"**：每节右边留"等价的 C"讲语义，影响优化的写法加"IR 要点"；数组包结构体、`#line`、头文件、运行时宏这些 C 才有的东西去掉。
  9. 第 1 节表里标"加"的写法。
- 接着又定（原话"加 #Matrix 类型，建议加的几个也加，其他按照建议"）：**加 `#Matrix(R, C, T)` 类型**；第 1 节标"加"的写法都加；第 3 节标"做"的照做；
  先做第 5 节的协程和 JITLink 两个验证（它们会改 syntax.md 第 19、20 节的写法），其余的并着改 syntax.md。
- 再定（原话"目标改为能调用 c，能导出给 c 用就可以，但是不保证对应很多东西都能完全对应，至于 c++ 那边也是一样"）：
  **互通只要能调 C、能导出给 C**，对不上的不保证；C++ 只经 C 接口。之前做的"编译器生成 C++ 转接层、反向生成 C++ 头"不做了（第 6 节）。
  C++ 库这样用：basalt 把一些操作导出成符合钩子的 C 操作，C++ 库用它们自己留的钩子接上，**共用同一套线程池、内存、锁**（[std.md](std.md) 第 9 节；用户 2026-12-10 定中小的库自己写、大的直接调，不再 fork，build.md 第 5.1 节）。
  其它方面也适当贴合 LLVM 的 IR：钩子怎么标实测在第 6 节，对照 LLVM 给前端作者的建议在第 7 节。

## 1. 写法直接对上 LLVM 的指令、内建函数、属性

都在 LLVM 23 的 `IR/Intrinsics.td`、`IR/Attributes.td`、`IR/CallingConv.h` 里核过。

| basalt | LLVM | 说明 |
|---|---|---|
| 整数 `+ - *` | release：`add nsw` / `nuw`；debug：`llvm.{s,u}{add,sub,mul}.with.overflow` + 停 | 第 0 节第 1 条 |
| `+%` `-%` `*%` | 不带 `nsw` 的 `add` / `sub` / `mul` | 要回绕时显式写 |
| `+\|` `-\|` `<<\|` | `llvm.{s,u}{add,sub,shl}.sat` | 原来要运行时的小函数 |
| `#checked_add` 这类 | `with.overflow` 的两个结果 → `?T` | |
| 浮点转整数 `as` | `llvm.fptosi.sat` / `fptoui.sat` | 饱和、NaN 变 0，和 syntax.md 第 2.1 节定的语义一模一样，不要运行时的小函数 |
| `#pop_count` `#clz` `#ctz` `#bit_reverse` `#byte_swap` `#rotl` `#abs` `#min` `#max` | `llvm.ctpop` / `ctlz` / `cttz` / `bitreverse` / `bswap` / `fshl` / `abs` / `smin` / `umax`…… | |
| 结构体、数组的拷贝和清零 | `llvm.memcpy` / `memset`；运行时和热补丁里用 `.inline` 版 | `.inline` 保证展开、不调 libc |
| `unreachable`、穷举过的 `switch` 的默认分支 | release：`unreachable` 指令；debug：panic | LLVM 据此删分支 |
| `#assume(c)`（加） | `llvm.assume` | |
| `#likely`、`#expect(x, v, p)`（加） | `llvm.expect` / `expect.with.probability`，`!prof` 分支权重 | |
| `@cold` / `@hot` | `cold` / `hot` 函数属性 | |
| `#is_constant(x)`（加） | `llvm.is.constant` | 优化后是常量就走快路径（clang 的 `__builtin_constant_p`），std 的 `fmt`、`mem` 用 |
| `#prefetch(p, …)`（加） | `llvm.prefetch` | |
| `#return_address()` / `#frame_address()` | `llvm.returnaddress` / `frameaddress` | 错误返回追踪、栈回溯 |
| `#trap()` / `#breakpoint()` | `llvm.trap` / `llvm.debugtrap` | |
| `return #tail f(x)`（加） | `musttail`；需要时配 `tailcc` 或 `preserve_none` 调用约定 | 保证尾调用（C 保证不了），解释器的分派、状态机用 |
| `threadlocal var` | `thread_local` 全局，**每次访问都经 `llvm.threadlocal.address`** | 协程可能在别的线程恢复，不经它 LLVM 会把 TLS 地址缓存过让出点（clang 也这样生成） |
| 非空指针 `*T` 的参数 | `nonnull` + `dereferenceable(大小)` + `align` | 类型系统保证的，直接告诉 LLVM |
| 枚举、`bool` 的值 | `range`、`noundef` | |
| `undefined` | 不写初始值；debug 档填 `0xAA` | 帮着查读了没初始化的值 |
| 块里的局部变量 | `llvm.lifetime.start` / `end` | 栈槽能复用 |
| 语言没有异常 | 所有函数 `nounwind` | 不生成展开表；C++ 的异常不许穿过 basalt 的帧（在 C++ 的转接文件、钩子里接住，syntax.md 第 17.5 节） |
| `@float_mode(.fast)` 块（加） | 这块里的浮点运算带 fast-math 标志（`nnan` `ninf` `nsz` `arcp` `contract` `afn` `reassoc` 能分开开） | 默认严格 IEEE |
| `@unroll(n)` / `@vectorize`（以后加） | `llvm.loop` 元数据 | 同 clang 的 `#pragma clang loop` |
| `#Vector(N, T)` 和它的内建（这些内建加） | LLVM 的向量类型；`#reduce_add` 这类 → `llvm.vector.reduce.*`；`#masked_load` / `#gather` → `llvm.masked.*`（第六批做了类型、运算符和除 masked / gather 以外的内建，syntax.md 第 6.2 节） | AVX2 有对应的指令 |
| `#Matrix(R, C, T)`（加，用户定） | 按列主序放（内存里是数组、值是向量，同 clang 的 `matrix_type`）；`*` 和转置在生成时拆成 `shufflevector` + `fmuladd`（同 LowerMatrixIntrinsics 的拆法；不出 `llvm.matrix.*`，因为那个 pass 只在进程级的 `-enable-matrix` 开着时进流水线，第六批自己定的）；带步长的读写以后做 | 引擎的 4×4 运算直接出 SIMD |
| 接口的函数表 | release 档挂 `!type` 元数据，全程序优化时 WholeProgramDevirt 把只有一个实现的接口调用改成直接调用 | 同 C++ 的 `-fwhole-program-vtables` |
| 泛型实例 | `linkonce_odr` + COMDAT | 第 0 节第 4 条 |
| `async` / `await` / `yield` | `llvm.coro.*` | 第 2 节 |

## 2. 无栈协程：LLVM 的协程 pass（用户定）

LLVM 23 有四种降级（`Transforms/Coroutines/CoroShape.h`）：

| 降级 | 谁在用 | 帧和续体 |
|---|---|---|
| switch（resume-switch） | C++20 | 帧放一块内存（`coro.alloc` / `coro.free`，分配器我们给），所有让出点共用 resume、destroy 两个函数；`coro.size` 是帧的大小 |
| retcon / retcon.once | Swift 的 yield-once 访问器 | 调用方给一块固定大小的缓冲，不够再分配；每个让出点返回一个续体函数 |
| async | Swift 的 async | 上下文的大小写在一个全局里，调用方运行时读出来分配；续体之间 `musttail`（`swifttailcc`） |

`co.Task`、`co.Stream`、`co.Gen` 都用 switch（自己定的；2026-12-12 用户要求量过 retcon 以后定留着 switch，数字在下面）。
- 和 retcon 比（2026-12-12，Windows、O2，`spikes/retcon/run.sh`：同一个生成器 / await 链各写一份 IR，帧的分配器是最快的线程内空闲链）：

  | 做什么 | switch | retcon（缓冲 32 / 64 字节） |
  |---|---|---|
  | 生成器当场消费（`for (count(n))`，最常见的写法），每个元素 | **1.3 ns**（帧消掉、整个状态机内联进循环） | 2.6 ns（每个元素一次间接调用，续体内联不进来） |
  | 生成器逃出调用方：建 + 跑完 + 放，`n = 0 / 4 / 16` | 10.9 / 25.0 / 61.9 ns，分配 1 次 | **5.5 / 19.4 / 55.1 ns**，不分配 |
  | 帧比缓冲大的生成器（176 字节） | 67 ns | 66 ns（照样分配） |
  | 10 万个同时活着的生成器轮着推进一步 | 7.6 ns | **5.0 ns**（帧就在生成器值里，少一次跳到堆上） |
  | 任务的 await 链，叶子每次让出给调度器，深度 0 / 1 / 4 / 16 / 64，每次恢复 | **3.2 ns，和深度无关**（对称转移，直接恢复叶子） | 2.2 / 4.8 / 13.7 / 69 / 211 ns（从最外层一层层调进去），每层都分配帧 |

- 不换的理由：任务和流要对称转移（恢复的代价和 await 链的深度无关、栈不变深），retcon 没有，只能一层层调进去；
  子任务的缓冲在父任务的帧里，父任务的帧就超过自己的缓冲，每层都得分配（switch 由 CoroSplit 按实际大小把子任务的帧放进父任务的帧）。
  生成器最常见的是当场消费，switch 快一倍；retcon 只在“逃出调用方”和“很多个同时活着”时快 3～6 ns，代价是生成器的值变大（48～80 字节）、
  **建好以后不能挪**（帧就在值里，帧里可能有指着自己的指针，拷走就坏，写法上看不出来），帧比缓冲大时照样分配。
  LLVM 的文档也说 retcon 内联以后消不掉分配（`Coroutines.md` 的 Returned-Continuation Lowering）。
- 写 retcon 的 IR 要注意（量的时候踩过）：调 ramp 要经 `llvm.coro.prepare.retcon(@f)`，不然拆分前 IPSCCP 看 ramp 没有 `ret`，把它返回的续体当成 poison 删掉。
- 以后如果按帧推进的脚本（很多个同时活着、每帧推一步）成了瓶颈，再考虑另加一种“帧放在值里、不能挪”的生成器类型（retcon），不改 `co.Gen`。
- 帧不逃出调用方时，CoroElide 把堆分配消掉；紧接着就 `await` 的子任务，CoroAnnotationElide 把它的帧放进调用方的帧（见下面的验证）。
- 原设计的"帧大小编译期知道"做不到：大小到优化管线里（CoroSplit）才定，`#size_of` 拿不到；分配器收到的大小是常量，几十万个任务的池按它分块。
- `await` 的调度用对称转移（`coro.await.suspend.handle`），一个接一个恢复时栈不会越来越深。
- 开发档 `-O0` 也要跑协程那几个 pass：`buildO0DefaultPipeline` 里本来就有（CoroEarly、CoroSplit、CoroCleanup）。

验证（2026-12-09，`spikes/coro.cpp`，两个平台都过）：IR 照 clang 编 C++20 协程时拆分前的样子手写。

| 做什么 | Windows | Linux |
|---|---|---|
| 生成器 `count(10)` 求和，O0 / O2 | 对；帧 32 字节，O0 分配 1 次，O2 分配 0 次、常量参数的那份整个折成 `ret i64 45` | 同左 |
| `await` 链 20 万层（递归，帧都在堆上），O0 / O2 每次 await | 对称转移不爆栈；121～154 / 116～129 ns | 76～88 / 81～110 ns |
| `pair`：`await leaf(1) + await leaf(2)`，O2，普通 / await 处标 `coro_elide_safe` | 每次分配 2 个帧、127～172 ns / **0 个帧、11～15 ns** | 2 个、38～42 ns / **0 个、13～15 ns** |
| 整个模块的管线（生成器 + 6 个协程），O0 / O2 | 6～8 / 35～51 ms | 5～6 / 52～55 ms |
| lldb（O0）：生成器里按 `.bsl` 的行断点、跨让出还活着的变量照原名看（`i`、`n`）、继续一次 `i` 变 1、调用栈 | 都对 | 都对 |

照做的几条（踩过的）：
1. **让出点的 switch 标分支权重**（恢复那路重，比如 1 : 1000 : 1）。不标的话三路各算 1/3，让出点后面的代码全被当成冷的，
   CoroAnnotationElide 有一道按频率的门槛（调用所在块要不低于入口的 55%，`coro-elide-branch-ratio`）就不放——clang 自己生成的 IR 也没标，所以 clang 的例子也没消掉。
2. 紧接着就 `await` 的调用标 `coro_elide_safe`（调用处的函数属性，同 clang 的 `[[clang::coro_await_elidable]]`）；CoroSplit 给被调的生成 `.noalloc` 版本，
   没用上的会被 GlobalDCE 删掉。递归的 `await`（帧里放不下自己）照旧在堆上。
3. LLVM 23 的 `coro.end` 不再有返回值（要问是不是在 ramp 里用 `coro.is_in_ramp`）；帧还回去以后 clang 加一句 `coro.dead`，照加。
4. 调试信息的规矩和普通函数一样（序言不带位置、局部变量的栏位挂 `dbg.declare`）；CoroSplit 把跨让出的变量挪进帧时把调试信息一起改好。
5. Windows 的堆分配比 Linux 慢（每次 await 差 40～60 ns），帧的分配器要用我们自己的（按大小分块的池），不直接走 `malloc`。
   第七批做了：`std.core.co.frame_alloc` / `frame_free` 走 `mem.Gpa` 的线程堆（syntax.md 第 19.1 节；Windows 上一个生成器从建到放 88 ns → 25 ns）。
- 热重载：挂起的帧指着旧代码的 resume 函数；旧代码不卸载（照旧），它们回旧代码跑完。
- 跨让出访问 `threadlocal` 靠 `llvm.threadlocal.address`（第 1 节）。

## 3. 工具链现成的能力：pass、库、运行时

运行时库：Windows 看 llvm-mingw 的 `lib/clang/23/lib/windows`，Linux 看 LLVM 官方包的 `lib/clang/23/lib/x86_64-unknown-linux-gnu`。

| 能力 | LLVM 提供的 | 运行时（Windows / Linux） | basalt 怎么用 | 建议 |
|---|---|---|---|---|
| 源码覆盖率 | 前端写覆盖映射（`ProfileData/Coverage/CoverageMappingWriter`）+ InstrProfiling | `profile` / `profile` | `basalt run / test --coverage`：按 `.bsl` 的行和分支（条件的真、假，映射里的分支区域）出报告、写 lcov（LSP 标没跑到的行，VS Code 看分支） | 做了（第八批；按分支的第十二批，syntax.md 第 18 节） |
| 地址消毒：越界、用后释放、泄漏 | AddressSanitizer（函数标 `sanitize_address`） | `asan`（动态库版）/ `asan` | `--sanitize=address`；`mem.Gpa` 消毒时全都找系统（改了做法：不手工标空闲的块） | 做了（第八批） |
| 数据竞争 | ThreadSanitizer | 没有 / `tsan` | `--sanitize=thread`（只在 Linux） | 做了（第八批） |
| 实时消毒：标了实时的函数里分配、加锁就报 | RealtimeSanitizer | 没有 / `rtsan` | 查游戏帧循环、音频回调的卡顿来源 | 以后 |
| 模糊测试 | SanitizerCoverage + libFuzzer | `fuzzer` / `fuzzer` | `fuzz "名字" \|data\| { … }` 测试块，`basalt fuzz` | 做了（第八批） |
| PGO | PGOInstrumentation、InstrProfiling、SampleProfile | `profile` / `profile` | `basalt build --release --pgo` 两步走 | 以后 |
| release 档按热度去掉检查 | `llvm.allow.runtime.check` + LowerAllowCheckPass | — | 要在 release 档留下标检查时，热的地方按 profile 去掉 | 以后 |
| 优化备注 | OptimizationRemarkEmitter（LLVMContext 的 DiagnosticHandler 收） | — | 每条带 `.bsl` 的位置（"这个循环没向量化，因为……"、"没内联，因为……"）：`basalt build --release --remarks` 打出来，LSP 存盘后在后台收、当 Hint 显示；只要内联（没做的，去掉“定义在别的模块”和 `@inline(.never)`）、循环向量化、SLP、循环展开 | 第九批做了 |
| 全程序优化 | ThinLTO（pre-link 管线 + 带摘要和模块哈希的 bitcode，链接时 lld 做） | — | release 档的普通构建（第九批做了）：每个模块跑 ThinLTO 的 pre-link 管线、出 bitcode（还是走目标文件缓存），lld 跨模块内联和优化、用 `--thinlto-cache-dir` 缓存；指令集标在每个函数上（`target-cpu`）。自己定的：交给 lld 而不是自己调 `lto::LTO`——和 C 目标文件一起的符号决议 lld 本来就做对了，同 clang 的 `-flto=thin`。插桩的（消毒器、覆盖率、模糊测试）、热重载、备注、“再过一遍 O2”的自查照旧一个模块一个目标文件。WholeProgramDevirt、FunctionSpecialization 以后看需要 | 做了（ThinLTO） |
| 向量化的数学函数 | 向量库映射（SLEEF、libmvec、SVML、AMDLIBM） | 要另外带库 | 循环里的 `sin`、`exp` 也能向量化；Windows 没有 libmvec，要就 fork SLEEF | 以后 |
| 往在跑的进程里链代码 | ORC：JITLink（COFF / ELF 的 x86-64）、远程执行（SimpleRemoteEPC）、符号重定向（RedirectionManager）、ReOptimizeLayer | `orc_rt` / `orc_rt` | 热补丁的另一条路：用 JITLink 把补丁链进在跑的程序，代替存档的补丁链接器 | 先验证（第 5 节） |
| 进程里符号化 | `DebugInfo/Symbolize`（DWARF、原生的 PDB 读取） | — | 常驻进程把程序崩溃时的地址翻成 `.bsl` 的位置（程序自己单独跑时照旧 libbacktrace） | 做 |
| 吞吐分析 | `MCA` 库 | — | LSP 里看一个循环每次迭代多少周期 | 以后 |
| 函数插桩跟踪 | XRay | 没有 / `xray` | Tracy 已经在计划里 | 不用 |

## 4. 不用的

- GC 的 `gc.statepoint` / `stackmap`：没有 GC。
- 异常（`invoke` / `landingpad`、Windows 的 funclet）：语言没有异常，panic 直接终止；测试里接住 panic 的做法照旧。
- `mustprogress`（C++ 的前进保证）：不加，basalt 里不做事的死循环是合法的。
- TBAA：第 0 节第 2 条。
- `swifterror`（Swift 把错误放在专用的寄存器）：`E!T` 用两个寄存器返回已经够。
- OpenMP 的 IRBuilder：并行走 `std.core.tasks`。
- UBSan：检查我们自己插（第 1 节）。
- CFI、SafeStack、ShadowCallStack：安全加固，不追求。
- VP（按长度预测的向量运算）：给 RISC-V、SVE 用的，x86 用不上。

## 5. 要先验证的（写语法时并着做）

1. ~~协程~~：做完了，结论在第 2 节。
2. JITLink 当热补丁链接器：一个函数的目标文件链进在跑的程序、解析到 exe 里的符号。先查到的（LLVM 23 的头文件）：
   - ORC 给调试器登记 JIT 代码只有 ELF（`ELFDebugObjectPlugin`）和 MachO（`DebuggerSupportPlugin`），没有 COFF：Windows 上链进去的补丁在调试器里没有源码和变量；
     存档的补丁链接器会为补丁出 PDB。
   - 在跑的程序里要有 ORC 的执行端（`SimpleRemoteEPCServer` 或者整个进程内的 ORC），它在 libLLVM 里（llvm-mingw 只带 DLL）：开发档的程序得链上 74 MB 的 DLL。
   - 所以 JITLink 至多是 Linux 上的一个选项；倒向两个平台都用存档的补丁链接器，要不要再实测 Linux 上的链接时间和 lldb 的 JIT 登记等用户定。
3. ~~覆盖率映射指向 `.bsl`；ASan 的动态运行时在 Windows 上跑 basalt 的程序~~：第八批做完，两个平台都通（syntax.md 第 18 节）。
   踩到的：Windows 的 ASan 动态库又用 llvm-mingw 的 libc++ / libunwind，都拷到 exe 旁边；ASan 不拦 `_aligned_malloc`；
   Triple 按位置解析、`x86_64-linux-gnu` 的 OS 成了 unknown，ASan 按通用的影子偏移插桩（要先 normalize）；
   覆盖映射里一行的次数取这行上各区域的最大值、位置一样的区域相加，跳出以后的区域要从跳出那条语句的末尾算（同 clang 的间隙区域）。
4. ~~C++ 互通~~：做过（生成转接层那版），之后用户把目标改成只经 C 接口 + 钩子，结论在第 6 节。
5. 钩子的端到端验证（做 std 的钩子那批时）：一个直接调的 C++ 库（VMA 或 Jolt）经它自己的钩子接 `basalt_std.h` / `.hpp`，数分配走没走我们的分配器、作业跑没跑在进程的任务池上。

## 6. 和 C、C++：只调 C、导出给 C；C++ 库经钩子（用户定）

- **互通的范围**：调 C（clang 进程内读头文件、按它算的调用约定和布局，[daemon.md](daemon.md) 第 2.2 节验证过）、导出给 C（生成 C 头文件，调用约定同样让 clang 算）。
  对不上的（`va_list`、`long double`、复杂的宏……）跳过、报出来，手写几行 C 包一下（[syntax.md](syntax.md) 第 17 节）。
- **C++**：只经 C 接口。只有 C++ 接口的库在包里手写 `extern "C"` 的转接文件；C++ 调 basalt 就 `#include` 生成的 C 头文件。
  2026-12-09 验证过"编译器自动生成 C++ 转接层、反向生成 C++ 头"（两个平台都通，release 档转接层内联掉），用户随后定不做：
  覆盖不全（按值传的非平凡对象、迭代器、运算符、模板元编程……）又要一直维护，而实际要的是"C++ 库和我们共用资源"，钩子就够。
  那个验证程序已删（新仓库的提交 c018369 里还有 `spikes/cpp_interop.cpp`），踩到的两条留着：
  clang 生成的模块在 `-O0` 也要跑 O0 的管线（libstdc++ 靠 AlwaysInliner，daemon.md 第 2.2 节第 7 条；进程内编直接调的 C++ 库照样要）；
  Windows 上 lldb 碰到被调试的程序抛 C++ 异常偶尔卡住（当时 5 次里 1 次）：第十二批查根因时复现不了——现在的工具链（llvm-mingw 20261202）的 lldb
  跑抛一千次 C++ 异常的程序 35 次（直接跑、在 throw 那行下断点再单步）、CLion 带的 LLDB 9 跑 10 次，都没卡住，CI 的日志里调试信息测试也没超时重跑过；
  当成旧版 lldb 的问题收了，调试信息测试的超时重跑留着兜底（自己定的）。
- **钩子**：basalt 把分配器、任务池、锁、日志、IO 导出成 C 函数和函数表（`basalt_std.h`），C++ 那边有只有头文件的适配器（`basalt_std.hpp`），
  直接调的库用自己留的钩子接上（[std.md](std.md) 第 9 节；核实过 Jolt、flecs、enkiTS、VMA、meshoptimizer、Recast、HarfBuzz、ozz、yyjson、PCRE2 的钩子）。

钩子在 IR 里怎么标（2026-12-09 实测：`spikes/hooks/*.ll` 过 LLVM 23 的 `opt -passes='default<O2>'` 再 FileCheck，`bash spikes/run.sh hooks`；
不优化的 IR 过不了这些检查，说明检查有效）：

| 钩子 | 怎么标 | 实测 |
|---|---|---|
| 分配、释放（`Allocator` 的 `alloc` / `free`；`resize` 是原地改、不标） | **放进 `Allocator` 函数表的函数本身**标 `allockind("alloc,uninitialized,aligned")` + `allocsize(1)` + 对齐参数 `allocalign` + `"alloc-family"="bs.Allocator"`；释放标 `allockind("free")`、指针参数 `allocptr`；不收窄 `memory(...)`。2026-12-11 实现时改了（自己定的）：原来打算标在经函数表的间接调用上，LLVM 23.1.7 的 InstCombine 碰到“间接调用的分配结果和 null 比”（`orelse` 都这样）会解引用空的被调函数（`isAllocSiteRemovable` 里的 `TLI.getLibFunc(*CB->getCalledFunction())`，上游 11-30 的 main 也还是这样），偶发崩；标在函数上时间接调用什么都不带，函数表是常量（内联 / ThinLTO 以后）换成直接调，属性从被调函数上读到 | 没用上的分配连同释放整个删掉：直接调、函数表是常量的都删（`mem.gpa()` 拿来的、ThinLTO 以后 main 里一条 `Gpa.alloc` / `free` 都不剩；不标的对照组两个调用都在）；块逃出去的留着，还多推出了 `dereferenceable_or_null(64)`。经参数传进来的、没内联的接口值调不删了（标在间接调用上能删，但会撞上面的崩） |
| 接口的函数表 | 读槽的 load 标 `!invariant.load`（表是常量、建好不改） | 循环里经接口值调：标了读槽提到循环外，不标每次都重读 |
| 锁、条件变量、等任务 | **什么都不标**（默认的内存效果）：不能标 `memory(...)`、`readonly`、`nosync` | 锁的调用标了 `memory(argmem: readwrite, inaccessiblemem: readwrite)` 以后，LLVM 把加锁前、加锁后两次读共享变量合成一次（`shl %a, 1`）——锁就白加了；默认的两次都读 |
| 日志、性能分析区段、panic | 出错、断言失败的路径上的调用标 `cold`，panic 标 `noreturn` | — |
| 所有钩子 | `nounwind`（C++ 那边的实现是 `noexcept`） | — |

- 分配器这条意味着：`Allocator` 照旧是接口值（胖指针），没用上的临时分配照样消掉，不用为了优化把分配器做成泛型参数。
- 锁这条是反过来的教训：给外部函数补内存效果属性时，带同步语义的一律不标。

## 7. 对照 LLVM 给前端作者的建议

LLVM 的 [Performance Tips for Frontend Authors](https://llvm.org/docs/Frontend/PerformanceTips.html)（2026-12-09 读的）逐条对照：

| 建议 | basalt 怎么做 |
|---|---|
| 照 clang 生成的 IR 写；用和库同一版本的 clang | 已经这样：协程、调用约定都是先看 clang 的输出；clang 和库都是 LLVM 23.1.7 |
| 模块要有 data layout 和 triple | 有（`new_module` 里设） |
| 链接属性尽量私有（`internal` / `private` / `linkonce_odr`） | 不 `pub` 的 `internal`，泛型实例和函数表 `linkonce_odr`；开发档为了热补丁留外部名字（只在开发档） |
| 别有前驱几十上百个的基本块（统一的返回块除外） | `try` 的各个出错出口跳到统一的返回块（允许的例外）；`defer` 每个出口各抄一份，不做一个大家共用的清理块 |
| alloca 放入口块开头、在任何调用之前 | 序言里建所有局部变量的槽（块里的也提上来），配 `lifetime.start` / `end` |
| 别造聚合类型的值（整个 load / store 结构体、`insertvalue` / `extractvalue`） | 切片、`?T`、`E!T` 的 LLVM 结构体类型只用来排布局和 GEP，值拆成单独的标量（切片就是两个 SSA 值）；例外照用：多个返回值放寄存器返回（`{ T, i16 }`）、`with.overflow` 的结果 |
| 别 load / store 不整字节的类型 | `bool` 在内存里是 `i8`；`u3` 这类任意位宽在内存里扩成整字节（同 clang 的 `_BitInt`）；`packed struct` 的字段在底下的整数上移位、掩码 |
| 编辑原始内存用字节类型（保留指针来源） | LLVM 23 有了（`ByteType`）；以后 `mem.copy`、可能装指针的无标签联合用它，clang 用起来以后跟进 |
| 能用 `zext` 就别用 `sext`；GEP 的下标自己扩到寄存器宽度 | 下标是 `usize`，本来就是寄存器宽；窄的无符号下标 `zext` |
| 对齐都写上；原子操作必须写 | 每个 load / store 带类型的对齐 |
| 别用特别宽的整数 | 任意位宽到 64 位为止（另有 `i128`） |
| 少用 `ptrtoint` / `inttoptr` | 只在用户写了指针和整数互转时生成 |
| 用分支权重标冷路径 | 出错路径、检查失败、`@cold`、`#unlikely`、协程让出点的 switch（第 2 节踩过） |
| 少直接发算术内建（含溢出内建），除非语言要求 | release 档溢出就是 `add nsw`（不发内建）；debug 档的溢出检查用 `with.overflow`（不优化的档）；`#checked_add`、`+\|` 是语言要求的语义（InstCombine 自己也会把比较 + 选择合成 `.sat`） |
| 少用 `llvm.assume` | 编译器自己不发 `assume`：能用属性 / 元数据说的（`nonnull`、`dereferenceable`、`range`、`align`）都用属性；`#assume` 只是给用户的口子，文档里写"少用" |
| 加 `nsw` / `nuw`；合法时加 fast-math | 溢出是非法行为 → `nsw` / `nuw`；fast-math 只在 `@float_mode(.fast)` 里 |
| 参数、返回值加 `noalias` / `align` / `dereferenceable` / `nonnull` | `*T` 参数都加；`noalias` 是语言里的修饰；大结构体传拷贝的地址加 `readonly noalias captures(none)` |
| 用 TBAA | **不用**（用户定，第 0 节第 2 条）：靠显式的 `noalias` 补 |
| GEP 加 `inbounds` | 字段、下标、指针运算都加（越出对象是非法行为） |
| 用 `poison` 不用 `undef`；参数加 `noundef` | 所有参数 `noundef`（把 `undefined` 的值传进函数是非法行为，同 C）；`undefined` 的局部变量在 release 档就是不写初值 |
| 标函数的内存效果，尤其外部函数 | C 库的声明拿 clang 标好的；basalt 自己的函数交给 LLVM 推；钩子按第 6 节（带同步的不标） |
| 用 `lifetime.*`、`invariant.*`、`!invariant.load` | 块里的局部变量标 lifetime；接口函数表的槽标 `!invariant.load`（第 6 节实测） |
| 别原样用 -O2 的管线，它是给 C / C++ 调的；检查多的语言加 LoopUnswitch / LICM，有范围检查的加 IRCE；优化完再过一遍 -O2 看还能不能变好 | 先用标准的 O2（release 档没有检查，和 C 差不多）；"再过一遍 O2"的自查做了（`basalt test-cases --o2-again`：run/ 的用例按 release 编，在拷贝上再跑 O2，有函数再省 10% 以上就失败（第二遍把它内联进了所有调用处、整个没了的不算：第一遍推出的参数属性让内联的代价变小，LLVM 的内联本来不保证一遍到位；第一遍以后没人用却还留着的照报；自己定的门槛：std 接成包以后用例里有了真代码，循环展开后剩下的一串 gep 这类 LLVM 管线先后的小便宜常见，比如 `std.core.hash.crc32` 再省 6%；漏了 pass 会省一大截）；`ci.ps1` 两个平台都跑；查原因时设 `BASALT_O2_DUMP=文件夹`，变小的函数两遍以后的 IR 写成 `名字.1.ll` / `名字.2.ll`；变小的原因不在生成器、在 LLVM 管线的先后时，先看能不能把写法改直白（比如 `mem.Gpa` 新建的区原来扫位图找空页，第二遍才折成第 1 页，改成直接拿第 1 页），改不了的用例写 `// #o2-again: skip 原因` 跳过，现在只有 `run/strings.bsl`：短的 `memcmp` 在 O2 末尾才展开，栈上的数组要第二遍才折掉，clang 一样）；以后要是加"优化 + 保留检查"的档（同 Zig 的 ReleaseSafe），再加 IRCE 和多一遍 LoopUnswitch / LICM |
| 别太深的循环嵌套；循环头别太早结束；与常量比较用一致的形式 | 生成循环时照做（`while` / `for` 的条件放在循环头，比较统一写 `icmp` + 常量在右） |
| 算好的异常 `invoke` | 不适用：语言没有异常，也不调会抛的 C++（在 C++ 那边接住） |

- 这些规矩归到 [compiler.md](compiler.md) 第 4 节的"生成 IR"那一条里，写生成器时照做。
