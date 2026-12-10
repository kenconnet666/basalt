# 直接出 LLVM IR：语言怎么贴着 LLVM 做（2026-12-09）

直接出 IR 以后，语法里当初为了 C 定的要重定；LLVM 已经做好的语言设施（协程、检查、插桩、全程序优化……）直接拿来用，不自己再做一遍。
这一篇记用户定的和逐项核实的结论（对照 LLVM 23.1.7 的头文件、两个工具链实际带的运行时库）；写法本身定稿后进 [syntax.md](syntax.md)，在那之前以这里为准。

## 0. 用户定的（2026-12-09）

- **无栈协程用 LLVM 的协程 pass**，不在前端自己做状态机（第 2 节）。取代 syntax.md 第 19.1 节"编译器生成帧结构体 + 恢复函数"。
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
| 语言没有异常 | 所有函数 `nounwind` | 不生成展开表；C++ 的异常不许穿过 basalt 的帧（syntax.md 第 17.5 节的转接层接住） |
| `@float_mode(.fast)` 块（加） | 这块里的浮点运算带 fast-math 标志（`nnan` `ninf` `nsz` `arcp` `contract` `afn` `reassoc` 能分开开） | 默认严格 IEEE |
| `@unroll(n)` / `@vectorize`（以后加） | `llvm.loop` 元数据 | 同 clang 的 `#pragma clang loop` |
| `#Vector(N, T)` 和它的内建（这些内建加） | LLVM 的向量类型；`#reduce_add` 这类 → `llvm.vector.reduce.*`；`#masked_load` / `#gather` → `llvm.masked.*` | AVX2 有对应的指令 |
| `#Matrix(R, C, T)`（加，用户定） | 按列主序的向量放；`*` → `llvm.matrix.multiply`，转置 → `transpose`，带步长的读写 → `column_major_load` / `store` | clang 的 `matrix_type` 扩展用的就是它（LowerMatrixIntrinsics 按目标的 SIMD 拆），引擎的 4×4 运算直接出 SIMD |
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

建议（自己定的）：`co.Task` 和 `co.Gen` 都先用 switch——clang 在用，最成熟；生成器以后看 retcon 合不合适。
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
- 热重载：挂起的帧指着旧代码的 resume 函数；旧代码不卸载（照旧），它们回旧代码跑完。
- 跨让出访问 `threadlocal` 靠 `llvm.threadlocal.address`（第 1 节）。

## 3. 工具链现成的能力：pass、库、运行时

运行时库：Windows 看 llvm-mingw 的 `lib/clang/23/lib/windows`，Linux 看 apt.llvm.org 的 `libclang-rt-23-dev`。

| 能力 | LLVM 提供的 | 运行时（Windows / Linux） | basalt 怎么用 | 建议 |
|---|---|---|---|---|
| 源码覆盖率 | 前端写覆盖映射（`ProfileData/Coverage/CoverageMappingWriter`）+ InstrProfiling | `profile` / `profile` | `basalt test --coverage`：按 `.bsl` 的行和分支出报告，LSP 里标没跑到的行 | 做（测试那批） |
| 地址消毒：越界、用后释放、泄漏 | AddressSanitizer（函数标 `sanitize_address`） | `asan`（动态库版）/ `asan` | `basalt test --sanitize=address`；std 的分配器调 `__asan_poison_memory_region` 标出空闲的块 | 做 |
| 数据竞争 | ThreadSanitizer | 没有 / `tsan` | `basalt test --sanitize=thread`（只在 Linux） | 做（线程那批） |
| 实时消毒：标了实时的函数里分配、加锁就报 | RealtimeSanitizer | 没有 / `rtsan` | 查游戏帧循环、音频回调的卡顿来源 | 以后 |
| 模糊测试 | SanitizerCoverage + libFuzzer | `fuzzer` / `fuzzer` | `fuzz "名字" \|data\| { … }` 测试块，`basalt fuzz` | 加 |
| PGO | PGOInstrumentation、InstrProfiling、SampleProfile | `profile` / `profile` | `basalt build --release --pgo` 两步走 | 以后 |
| release 档按热度去掉检查 | `llvm.allow.runtime.check` + LowerAllowCheckPass | — | 要在 release 档留下标检查时，热的地方按 profile 去掉 | 以后 |
| 优化备注 | OptimizationRemarkEmitter、`Remarks` 库 | — | 每条带 `.bsl` 的位置（"这个循环没向量化，因为……"、"没内联，因为……"），LSP 里显示 | 做（LSP 那批） |
| 全程序优化 | `LTO/LTO.h`（ThinLTO、缓存）、Internalize、WholeProgramDevirt、FunctionSpecialization | — | release 档：常驻进程手里本来就有全部模块的 IR，按包或整个程序一起优化 | 做 |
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
- OpenMP 的 IRBuilder：并行走 `std.tasks`。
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
3. 覆盖率映射指向 `.bsl`；ASan 的动态运行时在 Windows 上跑 basalt 的程序。
4. ~~C++ 互通~~（用户提的，排在 JITLink 前面先做）：做完了，结论在第 6 节。

## 6. 和 C++ 互通：编译器生成转接层

用户 2026-12-09 提：C++ 的东西两边导出 C 接口，各自转成符合自己写法的强类型调用。做法（自己定的，验证见下）：C 接口照样当中间层，但由编译器生成，不手写。
取代 [syntax.md](syntax.md) 第 17.5 节"自动生成转接层现在不做、手写更可控"，改写 syntax.md 时改。

**basalt 调 C++**：`import cpp "physics.hpp" { 点名的类、函数、模板实例 }`，常驻进程里两趟 clang。
1. 读头文件（加上模板实例的点名，让 clang 实例化）→ 按点名的东西生成 `extern "C"` 的转接层（C++ 源码）：
   - 构造 `bs_X_init(self, …)`：在 basalt 给的内存上 placement new，C++ 对象按 clang 给的大小、对齐放在 basalt 的栈上、结构体里；析构 `bs_X_deinit`，对上 `scope` / `deinit`。
   - 方法：`this` 当第一个参数（const 方法是 `const void *`）；同名的重载按参数类型起后缀（`move__Vec3`、`move__f32_f32_f32`）。
   - 类型：标量、平凡的结构体按值过；`std::string` / `const std::string&` 参数 ← `[]const u8`（指针 + 长度）；返回的 `const std::string&` → `[]const u8` 视图；对象的引用 / 指针 → 指针。
   - 不是 `noexcept` 的：转接层里接住异常，返回错误码（0 是成功），结果写进最后一个参数，消息存着（`bs_cpp_last_error`）→ basalt 的 `E!T`；`noexcept` 的直接返回。
   - 虚函数接口由 basalt 实现：生成一个子类，每个纯虚函数转发到 basalt 给的函数指针 + 上下文；交给 C++ 的是经 C++ 转过的基类指针（多继承时地址要调整）。
   - 模板：basalt 写出具体类型（`Stack(i32)`、`clamp_to(f32)`），点名成 `using … = phys::Stack<int>`、`constexpr auto … = &phys::clamp_to<float>`。
   - 不支持的写法跳过、报出来，不硬转。
2. 编转接层（也在进程内，IR 和 basalt 的放在同一个 LLVMContext）→ 每个转接函数的 C 调用约定、C++ 对象的布局（第 2.2 节那套，`spikes/cimport.h`）。
- 不经转接层也能调：不抛异常的方法按 clang 算的 C++ 调用约定、修饰过的名字直接调（`arrangeCXXMethodType` + `GetAddrOfGlobal`）；C++ 的全局变量、公开字段按修饰名和 clang 的布局直接读写。
  llvm-mingw 在 Windows 上也用 Itanium C++ ABI，两个平台同一套。

**C++ 调 basalt**：basalt 导出 C 接口，同时生成一个 C++ 头文件——带 `init` / `deinit` 的类型包成类（构造 / 析构，不许拷贝）、切片 → `std::span`、`E!T` → `std::expected<T, Error>`、错误集 → `enum class`。
basalt 导出函数的调用约定也按这份头文件让 clang 算（和转接层同一趟）。

**release 档**：C++ 编成 IR 和 basalt 的链成一个模块一起优化，转接层内联掉，没有运行时开销。

验证（2026-12-09，`spikes/cpp_interop.cpp`）：

| 做什么 | Windows | Linux |
|---|---|---|
| run（O0）：basalt 调 C++ 的构造、析构、方法、两个重载、`std::string` 进出、异常转错误、basalt 实现虚函数接口、两个模板实例、C++ 全局变量和字段、直接调的方法；C++ 经生成的头文件调 basalt（`std::span`、`std::expected`、析构跑 basalt 的 `deinit`） | 25 项全对（libc++） | 25 项全对（libstdc++，`Body` 56 字节，Windows 上 48） |
| 第一趟（读头文件、生成转接层）/ 第二趟（编转接层、拿调用约定和布局） | 各 0.8～1.1 s | 各 2.1～2.2 s（libstdc++ 的头文件更重） |
| lto（O2）：basalt → 转接层 → 模板 / 另一个 C++ 文件里的方法、直接调的 C++ 方法、C++ → 包装 → basalt | 都内联掉；`geo::dist({0,0,0},{3,4,0})` 折成 `ret float 5.0` | 同左 |
| debug（lldb）：调用栈 basalt → 转接层 → C++、C++ → 生成的包装 → basalt，各带各的源码行 | 都对；5 次里 1 次 lldb 卡住（见下） | 都对 |

- 两趟的时间几乎都在解析 C++ 标准库的头文件（`<string>`、`<vector>`、`<memory>`、`<expected>`、`<span>`）：常驻进程里用内存里的预编译开头（[daemon.md](daemon.md) 第 2 节），只在点名的东西变了时重新生成。

照做的几条（踩过的）：
1. 读头文件时为了对照调用约定，`GetAddrOfGlobal` 会把 basalt 导出的函数也声明一遍：basalt 这边在那个声明上补定义，不新建（新建的会被改名成 `xxx.2`）。
2. 第二趟按 `-O2` 读时（release 档），转接层才能内联；`-O0` 时 clang 给函数加 `optnone` / `noinline`（同第 2.2 节的 lto）。
3. clang 生成的模块在 `-O0` 也要跑 O0 的管线（AlwaysInliner）：libstdc++ 的 `allocator<char>::allocate` 是 `always_inline` + `extern template`，不跑就链接不上（Linux 上踩到的）。
4. **已知问题**：Windows 上 lldb 调试时，被调试的程序抛 C++ 异常（转接层里接住的那种）偶尔会把 lldb 卡住（5 次里 1 次，重跑就过；lldb 没有不在异常上停的设置）。
   调试信息测试要带超时、卡住就重跑；做 `basalt debug` 时再查根因（lldb 的 Windows 进程插件处理 `0x20474343` 这类异常）。

还没做的（要用时再做）：
- 按值传、按值返回的非平凡 C++ 对象：要放进 basalt 给的内存（参数传地址、返回走 sret 一样的写法）；按值返回的 `std::string` 要拷进 basalt 的分配器。
- 迭代器（生成 basalt 的迭代适配，`for (vec.iter()) |x|`）、运算符重载（映射到 basalt 的运算符重载）、静态方法、枚举类。

自动转不了的：很深的模板元编程（只能实例化 basalt 写出来的具体类型）、宏形式的 API、移动语义（basalt 没有：显式 `take` 或传指针）、
多继承的虚基类（只经转接层，不映射布局）、C++ 异常穿过 basalt 的帧（不许，转接层接住）。

