# Basalt 自主工具链路线

用户在 2026-12-15 要求写文档并按目标模式执行，自研中间表示命名为 **BIR**，实施时同步整理代码、把适合复用的方法和库归入 std。
下文的分期、具体接口形状和优先级是自己定的建议，理由和验证方法写在各节。变更语言语义、公共接口或跨模块架构前，先给方案与取舍，由用户决定。
**进度、暂时保留的实现和待办只记在 [plan.md](plan.md)**。这里说明怎样判断一项替换成立。

## 1. 三个可独立检验的结果

1. **运行时独立。** 用新安装目录和空缓存构建纯 Basalt 示例及标准库测试。列出所有被编译的源码和链接输入，普通程序不再现场编译 `basalt_rt.c` 或第三方 C 源码。分清随工具链分发的目标文件、系统库和由 Basalt 生成的代码。
2. **日常开发独立。** 在 Windows x64 和 Linux x64 上，编辑、检查、调试构建、测试和热重载不需要加载 LLVM、clang 或 LLDB。先允许一个显式的外部链接器。若仍调用 lld，要分别报告编译器进程的依赖和整个安装包的依赖。
3. **本机自举独立。** 从仅有已验证种子、标准库和必要系统文件的目录开始，经自研后端和链接器编出下一代编译器，再让它编自身和测试语料。隔离 LLVM、clang、lld、全局缓存和旧工具链，审查进程、动态库、启动对象、TLS、编译器内建及链接输入。不能靠缓存命中过关。

每个结果分别验证冷启动、常驻服务、Debug、Release、测试与复用缓存。对 C 源码、复杂 C 头、消毒器、ThinLTO、其他架构和 GPU 显式列出额外组件。Windows 的 C 环境沿用 llvm-mingw，跨目标按三元组选择实现。

## 2. 八个部分的边界

| 部分 | 现有入口 | 要拿回的能力 | 保留的边界 |
|---|---|---|---|
| 运行时 | [basalt_rt.c](../runtime/basalt_rt.c)、[头文件](../runtime/basalt_rt.h) | 哈希、数值、错误追踪、测试支持、崩溃报告、协程栈 | 必要的 OS ABI、指令级切栈和紧急路径 |
| 二进制与调试信息 | [std.diag.sym](../std/diag/sym/index.bsl)、[调试信息生成](../selfhost/codegen/debug.bsl) | COFF、ELF、Archive、CodeView、PDB、DWARF、展开表、Mach-O | 标准文件格式和外部调试器互通 |
| BIR 与增量编译 | [HIR](../selfhost/sema/hir.bsl)、[生成器](../selfhost/codegen/emit.bsl) | 语言语义到目标指令的公共表示，按函数验证与复用 | LLVM 后端保留，初期作为对照 |
| 机器码、JIT 和热重载 | [调用约定](../selfhost/codegen/cabi.bsl)、[热重载](../selfhost/driver/hot.bsl)、[LLVM 补丁](../native/hot.cpp) | 指令编码、寄存器、栈帧、函数指纹、测试装载和补丁 | 先做 x86_64，保留成熟后端的优化与目标覆盖 |
| 链接与装载 | [构建驱动](../selfhost/driver/build.bsl)、[lld 适配](../native/lld.cpp) | 符号解析、重定位、PE / ELF、静态库、导入导出、增量链接 | lld 对照与可选回退，系统动态加载器沿用 |
| C 互通 | [cimport](../selfhost/cinterop/cimport.bsl)、[cheader](../selfhost/cinterop/cheader.bsl)、[std.hooks](../std/hooks/index.bsl) | 声明、类型布局、绑定缓存、常用宏和头文件子集 | 任意 C / C++ 源码仍可交给 clang，C++ 经 C 接口和钩子 |
| 分析工具 | [覆盖率](../native/coverage.cpp)、[插桩](../native/passes.cpp)、[性能接口](../std/core/prof.bsl) | 自有计数器、采样、内存与任务事件、源码关联、LCOV | 兼容 Tracy、调试器和现有 PGO、消毒器 |
| 发行、自举和组件选择 | [工具链发现](../selfhost/codegen/toolchain.bsl)、[种子](../tools/seed.txt)、[构建](build.md) | 组件清单、按需发现、版本校验、干净环境验证 | 现有安装布局可迁移，缺组件时明确指出所需能力 |

### 关键依赖

- `native/` 的胶水规模不代表替换成本。Windows 的 `basalt.dll` 和编译器使用同一份 LLVM，Linux 的 `libbasalt.so` 内含 LLVM。若把两条路径都指向同一个大库，切换后端仍会引入它。
- `clang` 同时承担编 C、生成包装、探测链接参数等职责，`libclang` 另负责读头文件。每项要独立测量。仅手写 `extern` 或导出 C 标头不应隐式启动 C 前端。
- [C ABI](../selfhost/codegen/cabi.bsl) 的分类逻辑已经用 Basalt 实现。应分离分类结果和 LLVM 类型构造，复用同一份签名、布局和目标规则。用 C 调 Basalt 和 Basalt 调 C 双向检验。
- 常驻进程能摊薄动态库装载成本。按 [daemon.md](daemon.md) 的测量方法分别记墙钟时间、CPU、文件操作、载库、缓存命中和链接。一次冷编译的热点不能代表热构建、大项目和 Release。

## 3. 六个阶段

### 第一阶段　运行时和组件发现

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

### 第二阶段　二进制与调试信息

先用一个带分支、外部调用和局部变量的函数生成两种目标文件。按 `节 → 符号 → 重定位 → 展开记录 → 调试记录` 逐项验收。
Windows 先写 COFF 的 CodeView，交给 lld 合并成 PDB；Linux 写 ELF、DWARF 和 `.eh_frame`。独立 PDB 合并放到第五阶段。
逐项增加数组、联合、函数类型、词法块、内联帧、变量位置区间和协程帧。构建时的类型、源码行与机器码范围要能反向定位。
用自研读取器回读，并用 `llvm-readobj`、`llvm-dwarfdump --verify`、`llvm-pdbutil`、LLDB 和实际 IDE 交叉验证。能解析自己写的文件仅是第一道检查。

首个对象测试用 [同一份函数描述](../selfhost/object/x64.bsl) 传入正文指令、调用位置、符号和栈槽。每份对象一个函数。x64 目前接受 8、16、32、64 位有符号和无符号整数，参数按声明顺序保存。Windows 使用 RCX、RDX、R8、R9 和调用区后的栈槽，Linux 使用 RDI、RSI、RDX、RCX、R8、R9 和其余栈槽。输入参数以外的局部变量由上层指定位置。正文的指令样例放在[测试](../selfhost/object/test.bsl)，调试记录和展开表依据实际发出的入口、保存指令和尾声计算地址。

自己定的对象写出器单帧上限为 1 MiB，限制栈槽校验的内存用量，含局部变量、隐藏返回指针、按最大调用复用的传出区及对齐填充。Windows 的传出区含至少 32 字节的寄存器预留空间。实际可用栈由宿主线程决定。指令按实际距离选用短或长位移，Windows 超过 128 字节用 `UWOP_ALLOC_LARGE`，超过 240 字节按固定 RSP 展开，RBP 仍用于寻址局部变量。Linux 的 CFA 跟随实际序言和尾声变动。

栈分配达到 4096 字节时内联逐页探测，不额外引入 C 辅助函数。参考 [Windows x64 序言](https://learn.microsoft.com/en-us/cpp/build/prolog-and-epilog?view=msvc-170) 和 LLVM 的 `compiler-rt/lib/builtins/x86_64/chkstk.S`，Windows 先用 R11 读到目标栈顶，再一次调整 RSP。超过 524280 字节时，展开记录直接写 32 位字节数。Linux 在循环前设置 RBP，逐页调整并访问 RSP，循环中的 CFA 固定为 RBP + 16。尾部不足一页时也触及最终栈顶。两种平台均保留参数寄存器。ABI 搬运不重叠的对象达到 64 字节时，用 R10 作索引循环复制完整的八字节块，再按原宽度复制尾部，避免大参数耗尽单个函数的代码长度。写入器拒绝槽位重叠、未对齐、越出块边界、无效的父块编号及交叉的同级块。[共享词法块遍历](../std/diag/sym/frame.bsl) 按先序生成进入和离开事件，CodeView 和 DWARF 共用，PDB 读取器按块深度处理 `S_END`。块编号 0 表示整个函数，参数在局部变量之前，按块号分组，同一帧槽的存活区间按时间排列。

用 `basalt test selfhost -- 目标文件写出` 运行结构和边界测试。指定环境变量 `BASALT_OBJECT_TEST_DIR` 为已有的空目录可保留两种格式的样例。两平台完整构建测试还会分别链接五份对象，用 [同一 C 调用者](../tests/debug/object.c) 检验分支、回绕、外部调用次数、混合宽度的栈参数和作用域，并与 LLVM 的输出对照。参考 [COFF 规范](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format)、[Windows x64 展开记录](https://learn.microsoft.com/en-us/cpp/build/exception-handling-x64)、[ELF 重定位](https://refspecs.linuxfoundation.org/elf/gabi4+/ch4.reloc.html) 与 [DWARF 5](https://dwarfstd.org/dwarf5std.html)。

聚合局部变量的类型依赖按先后顺序声明，存储布局由 [schema.bsl](../selfhost/object/schema.bsl) 计算，CodeView 和 DWARF 共用。结构体按成员要求对齐并补齐尾部；数组要求固定正长度；联合成员共享起点。带标签联合表示为标签和载荷两个字段，载荷用 `LF_UNION` 或 `DW_TAG_union_type` 描述。调试器会显示载荷的不同存储视图，使用者需按标签判断当前变体。按地址调用的样例检查 C 和调试器看到的字段是否一致。PDB 类型索引优先使用唯一名，普通名有多个同种完整定义时保留原前向记录。

[按值互调](../selfhost/object/abi.bsl) 限自然对齐、只含整数和定长数组等整数类成员的结构。按 [Windows x64 调用约定](https://learn.microsoft.com/en-us/cpp/build/x64-calling-convention?view=msvc-170)，1、2、4、8 字节用一个整数位置，其他大小使用调用者提供的副本和隐藏返回指针。按 [System V AMD64 ABI](https://gitlab.com/x86-psABIs/x86-64-ABI)，不超过 16 字节的结构分成一到两个八字节块，寄存器不足时整个参数转栈，剩余寄存器留给后续参数。超过 16 字节的参数走栈，返回值用隐藏指针。两端都按实际字节数搬运尾块。

[内部测试入口](../selfhost/object/lower.bsl) 直接读取语义检查过的 [十二个导出函数](../tests/debug/aggregate.bsl)，以形参或已有局部量为参数调用非变参外部函数或同一程序中已完成语义检查的强制内联函数，保存调用结果并返回局部量。遇到别的语句、浮点、打包布局或直接传数组时拒绝生成。用 [同一份 C 程序](../tests/debug/aggregate.c) 分别链接自研和 LLVM 对象，对照输入、返回值、跨调用后保留的原值和调试栈。此入口用于检验对象格式与 ABI，不接入日常构建。正式代码生成经过 BIR。

读取内联栈时，`Debugger.stack` 保留实际的寄存器快照，`source_stack` 按最内层在前展开源码帧。CLI、DAP 用源码帧编号选中变量和源码行，仍按实体帧判断是否需要回退返回地址以及能否读取当前寄存器。内联层用 DWARF 的 DIE 偏移或 PDB 模块符号流中的调用点偏移区分。PDB 由 IPI 提供函数名，C13 的内联行表提供初始位置，[CodeView 标注解码](../std/diag/sym/codeview.bsl) 同时用于地址查行和行断点。分离代码段的基址变更还未实现，遇到未知标注时停止解释。LLVM 路径中，只要初始化表达式包含直接、间接或接口调用，接收变量就限定在初始化结束后的词法范围内，防止在被调用者中停下时看到尚未写入的栈槽。

写出内联信息时，同一函数的多个调用点共用定义，按先序分配独立的作用域和帧槽。内联形参从调用方复制，不占实体函数的传参寄存器。DWARF 5 用 `DW_TAG_inlined_subroutine` 指向抽象函数，行表保留最内层位置，调用位置写入 `DW_AT_call_file` 和 `DW_AT_call_line`。CodeView 为每个定义生成函数签名和 `LF_FUNC_ID`，在 `DEBUG_S_INLINEELINES` 给出起始行。每个 `S_INLINESITE` 用相对实体函数入口的标注描述本层行号和直接调用位置，链接器再合入 PDB。参考 LLVM 的 `DwarfCompileUnit.cpp`、`CodeViewDebug.cpp` 和 `MCCodeView.cpp`。每个对象按首次使用顺序收集源文件，0 号是导出函数所在文件。DWARF 的行表使用当前函数的文件，调用点使用父作用域的文件。CodeView 的内联行表通过校验和子节关联各自的文件名。自己定的范围是连续内联区间，最多嵌套 64 层，未完成检查的函数和不支持的语句拒绝写出。

同一个源文件行在同一映像里可能有多个机器码位置。按行下断点时先找到不早于目标的最近可执行行，再对每个实体函数和每个内联调用点分别布点。同一实例被检查、清理或恢复代码拆成多段时，只取这一行的首地址。它们共享一个编号、命中计数、忽略次数和条件。继续执行时只越过当前地址，删除时清除整组。多个映像都匹配时沿用主程序优先的查找顺序。

### 协程变量与调试器

[拆帧](../selfhost/codegen/coro.bsl) 决定哪些变量跨过挂起点。生成变量时先保存源码位置、所属块和声明，等帧偏移确定后再绑定位置。仍在栈上的变量保持原位置。调试档在恢复函数入口保存一个帧指针，帧内变量共用这个指针，地址为 `*(基址寄存器 + 槽偏移) + 字段偏移`。优化档直接以恢复函数的参数为基址，不额外分配调试栈槽。对称转移的声明放在尾调用之前，不插入 `musttail` 和返回之间。清理函数的调用带第 0 行调试位置，Windows 的当前协程 TLS 存储由宿主运行时定义。

DWARF 接受帧相对或寄存器相对位置后的一次 `DW_OP_deref` 和可选的 `DW_OP_plus_uconst`。CodeView 读取 `S_DEFRANGE_REGISTER_REL` 和 `S_DEFRANGE_REGISTER_REL_INDIR`，按有效范围排除空洞。偏移计算禁止回绕，无法取得寄存器或读到帧指针时跳过该变量。在调用者停下时，还可以从仍然有效的协程句柄检查保存的变量。

[协程样例](../tests/debug/coroutine.bsl) 停在第 34 行时，`p a.frame` 显示最后一次让出的源码位置，`p a.frame.current` 和 `p b.frame.current` 分别读取两个实例的局部量。DAP 在 `handle` 旁提供同名的只读虚拟字段 `frame`，真实字段优先。初始化状态只显示参数，完成后不再提供变量。状态号记录最近一次写入的位置，不能用来判断其他线程此刻是否正在执行这个协程。视图要求调试档符号和仍存活的句柄，不追踪已释放或被复用的内存，也不全局枚举任务。

帧头和恢复协议保持不变。为每个调试档恢复函数写入带版本和状态号的标记，DWARF 使用 `DW_TAG_label`。LLVM 的 CodeView 后端不保留该标签的名字，LLVM 的 Windows 路径用状态字段的调试别名及其有效地址范围，常规变量列表隐藏这些记录。自研 CodeView 路径直接写出命名的 `S_LABEL32`。只有标记属于该句柄的恢复函数时才创建视图，离栈后只读帧内字段，不沿用栈槽或寄存器。

### 自研生成器对象的验证边界

[自研恢复函数](../selfhost/object/generator.bsl) 从 HIR 读取直线的 `co.Gen(u64)` 函数，支持局部量、整数常量、回绕加减、异或、赋值和多次 `yield`。分派依据 `CoroHeader` 的状态号，恢复函数按两个平台各自的 ABI 接收帧指针和模式。源变量位置写成帧指针间接寻址，起点由初始化指令决定。帧大小、字段边界、状态顺序和行号对应关系在写出前检查。未支持的任务、控制流、清理语句和表达式必须拒绝生成。

自己定的测试方式是由 [Basalt 宿主](../tests/debug/sequence_host.bsl) 按协议准备对齐的存储和种子，链接器把生成的单个对象做成动态库，标准库的 `co.Gen.next()` 和 `deinit()` 使用帧头的两个函数地址。正常结束清空恢复入口，销毁时清空两个入口，存储由宿主收回。这让恢复、销毁、节重定位和调试信息可以独立验证。正式构建仍由 LLVM 路径分配与回收帧。所有自研 COFF 过程使用 `LF_FUNC_ID` 与 `S_GPROC32_ID`，确保单独链接时也有 LLDB 需要的 PDB 标识流。

### 第三阶段　BIR 和增量编译

用户定的路线是 `源码 → AST → HIR → BIR → LLVM IR 或目标机器表示`。先保留 `HIR → LLVM IR` 做双路径对照，再逐步接管。BIR 按函数组织，使用有类型的 SSA、基本块和块参数，文本只供诊断。

[HIR](../selfhost/sema/hir.bsl) 是高层中间表示，名字已解析，运算和表达式已完成类型检查，还能直接看到局部变量、`if` 和 `while`。[BIR](../selfhost/bir/ir.bsl) 把每次计算的结果记成单独的值。比如两个分支各自修改 `sum`，它们跳到同一个块时分别传入自己的结果，后续代码使用该块的参数。循环第一次传初值，回边传更新后的值。机器层负责寄存器和指令编码。

自己定的首个入口是 `basalt build tests/bir/integers.bsl --bir --emit-llvm`。各模块独立生成，主线程按模块顺序汇总诊断。按函数打印 `bir fn` 及验证后的指令，或 `llvm fn` 和未覆盖原因。生成前先转换完整函数，[验证器](../selfhost/bir/verify.bsl) 拒绝不合法的图时构建失败。块参数在 [LLVM 路径](../selfhost/codegen/bir.bsl) 生成 PHI，传入块取自溢出检查分裂之后的真实跳转点。对照模式每次重新构造并校验 BIR，不用诊断文本做缓存键。

自己定的首个复用边界是模块。保留现有未优化位码内容键，加入 BIR 版本和目标 CPU，连同目标、构建档、编译器标记隔离缓存。BIR 中的 `#size_of` 和 `#align_of` 保留查询的类型，生成 LLVM 时读取目标的数据布局。这样类型变化会反映到用到它的模块。带 `--emit-llvm` 时仍重新优化并写出 IR。下一步的函数级复用需要在生成 LLVM 之前处理依赖，不能用模块命中率推断。

直接调用保留已解析的具体函数实例，间接调用先取函数指针再按源码顺序计算各实参。检查目标的签名、参数个数、逐项类型、结果类型与支配关系。C 的参数分类、窄整数扩展和导出转接共用 [C ABI 实现](../selfhost/codegen/cabi.bsl)。短路表达式只在需要时进入右侧的块，合流点接收实际结果。循环回边仍指向条件的起始块。

- **接口与回调**。接口值携带对象指针和方法表，`Fn` 携带函数指针和环境指针。BIR 保留接收者及方法槽，构造和调用时检查首参、其余参数、结果和可写性。接收者或回调先于实参求值。生成时按原 Basalt 调用约定排列结构体返回地址、隐藏上下文和显式实参。表槽按目标指针对齐。只有不捕获外部变量的 lambda 和具名函数转接可以传空上下文，不能给它们的上下文参数标记非空或可解引用。签名由检查器确定，生成模块时只读，不允许把插值展开用的空槽当作运行时方法调用。
- **语义契约**。保留位宽、符号、溢出处理、对齐、指针与别名、原子顺序、调用约定、向量、TLS、内建、协程和源码位置。目标不支持时在生成前诊断，不能静默改变行为。
- **四种整数加法**。`+` 在 Debug 检查溢出，报错定位到源码，在 Release 依符号保留 `nsw` 或 `nuw`。`+%` 回绕，`+|` 饱和，`#checked_add` 返回 `?T`，溢出得到空值，由调用者显式处理。
- **整数和存储**。减法和乘法与加法同样区分普通、回绕、饱和及显式检查。移位量和整数幂的指数保留各自的无符号类型，按位宽取模或判断饱和后才能缩窄。全局地址保留符号和字段路径，线程局部符号在使用处重新取得地址。字符串字面量携带字节长度，比较先检查长度，再比较包含内嵌零的全部字节。
- **浮点**。标量常量存目标格式的原始位模式，负零和 f80 / f128 扩展精度不经过十进制文本。比较中只有不等在操作数为 NaN 时为真。浮点转整数使用向零截断、越界饱和、NaN 得零的语义。位转换单独检查等宽和填充。每条指令保留源码处的浮点模式，进入循环按属性覆盖，离开时恢复，避免生成顺序影响优化标记。两条路径共用浮点比较和转换的 LLVM 实现。
- **多路控制流**。枚举在 BIR 中保留自身类型，底层标签决定整数的位宽与符号。整数转枚举在缩窄前按源类型过滤能表示的成员。分派保留分支提示和成组的常量、错误名、闭区间。穷尽匹配仍有非法值出口，Debug 在原语句处报错。只有能继续执行的分支向合流点传参。LLVM 生成阶段把不超过 64 项的闭区间展开，大区间留作上下界比较。
- **内存与组合值**。地址先于赋值右侧计算，只供读写使用，不能当普通值传递。通过基址推导只读和 volatile 属性，沿字段路径保留紧排布局。切片保留指针与长度，可选指针使用空指针，其他单标量的可选值另带存在标志。错误联合保留错误编号，`anyerror!void` 仅传编号。块参数和调用保持各分量配对。显式 `.?` 在 Debug 查空，`.!` 在两档都检查。提前返回的边不传合流参数，错误位置仍由原有追踪逻辑记录。
- **复合载荷**。切片、结构体、普通联合等值可以嵌套在可选值和旧错误联合中。BIR 保留完整载荷类型和状态，按目标布局决定放入寄存器还是内存。按值读取保留快照，按引用分支沿原存储定位，继承只读、volatile 和实际对齐。构造后立即返回的聚合值复用调用方的返回槽，避免每个失败出口都在函数入口分配一份载荷。切片的显式零结尾保证和一般只读转换分别验证。
- **原子操作**。内存序复用 `std.core.atomic.Order`，读改写种类和强弱交换是指令属性，只有地址和参与运算的值进入 SSA。生成时共用原子访问的对齐、volatile、目标同步范围和自旋提示。布尔值占一字节，NAND 的右值为真时原子异或 1，为假时原子交换为 1，两条路径都返回旧值并保持 0 或 1 的内存表示。
- **局部存储**。在遍历已检查的函数体时标出取址、写入局部字段、固定数组下标和切片所需的根对象。即使只在分支或清理体中取址，也从声明开始共用一个栈槽。局部对象的初值先求值，槽位在声明处生效，形参复用函数序言的存储。显式对齐和 Debug 未初始化填充也使用该槽。其余普通变量用 SSA 值和块参数。数组的每层下标按顺序计算，继承只读、volatile 和低对齐限制。切片指向原存储，按值读取聚合对象时立即取得副本。
- **调用处展开**。BIR 的作用域树分别记录局部声明和展开函数的调用点。LLVM 发射按控制流顺序切换到相应的词法作用域、定义文件及整条 `inlinedAt` 链。插值洞回到提供表达式的调用者，初始化写入仍属于声明前的范围。展开函数的 `return` 只结束该次展开。
- **常量切片**。BIR 引用已求值的数组初值，保持原对象身份。验证长度、元素类型和常量性，使用与全局变量相同的目标布局和对齐。空切片可初始化可写列表，非空可写切片仍需独立的可写存储。结构体或数组的 `void` 成员保留构造位置，只能接收 `unit`，初值中的函数调用仍按顺序执行。
- **指针转换与偏移**。普通指针转换不能去掉只读或 volatile。显式 `#const_cast` 只能去掉只读，保留元素类型、单指针或多元素指针、零结尾和 volatile。指针与整数互转使用目标的 `usize`。多元素指针的加减法和复合赋值共用一条按目标元素布局计算的偏移指令。保存的回调从闭包取出上下文，`#fn_free` 执行释放后产生 `void`。
- **验证器**。先查类型和块参数、终结指令、定义支配使用、合法的内存与原子属性。打印结果保持稳定，可按函数对比。内部编号、宿主指针和临时路径不进入持久化键。
- **过渡**。先让 BIR 降到既有 LLVM 路线。比较原路径与新路径的结构化输出和运行结果，再启用第二后端。避免逐个照搬 llvm-c 的 API。
- **增量**。缓存键覆盖编译器与 BIR 版本、目标与 CPU、构建选项、函数体、依赖接口、被内联实现、泛型实参、编译期读取和外部输入。用无改动、改私有函数体、改公共布局、改导入文件四组场景检验失效范围和全量重编的一致性。

### 第四阶段　快速后端、JIT 和热重载

1. 先做 x86_64 指令编码、分支修补、读写栈槽和调用。Windows x64 与 SysV 分别验收聚合值、浮点、可变参数、回调、栈对齐和展开。
2. 不要求第一版达到最高优化等级。先用清晰的栈槽方案确定正确性，再比较线性扫描和局部寄存器分配。保留值在寄存器和内存之间移动的源码位置。
3. 补全 TLS、原子、SIMD、协程、内联汇编和调试记录。目标文件与 JIT 共享机器码、符号和重定位描述。可执行内存的写入、发布、撤销与释放有明确的生命周期。
4. 测试执行与编译服务隔离。热重载校验函数签名、数据布局、活跃帧与跨版本引用，先能在不兼容时保留旧版本，再考虑优化补丁范围。
5. 与 LLVM 跑同一套语料，比较结果、诊断、退出、浮点边界、ABI 和调试位置。对拍生成器避开未定义行为；发现差异先缩减为永久回归用例。再用新后端构建编译器自身。

### 第五阶段　自研链接和独立自举

先把小型装载器和离线链接共享的符号解析、重定位运算做成可测试的库。再做 PE、ELF 的启动、导入、归档成员提取、TLS、COMDAT、弱符号、节回收、动态库、展开表和 PDB。
用同一批目标文件分别交给自研链接器和 lld，比较符号、节权限、入口、调试和执行行为。单独验收失败诊断与增量链接。
在干净环境验证种子到第二级的全过程。列出仍需的系统 SDK、启动文件和编译器内建，避免把开发机现成的文件计入自研能力。

### 第六阶段　优化和新架构

从常量传播、无用指令消除、控制流简化、栈槽提升开始。随后按真实热点决定内联、循环、向量化、指令选择优化与 PGO。
每个变换都能单独关闭、输出备注、验证 BIR 和重跑差分测试。ARM64、RISC-V、WASM、SPIR-V 分开立项，目标选择、字节序、指针宽度、寄存器和指令特性不渗入通用语义。
Release 高级优化、复杂交叉目标和消毒器继续保留 LLVM 通路。

## 4. 贯穿各阶段的工作

- **C 互通**。先缓存 libclang 的绑定结果，键包含传递头文件、宏、系统头、参数、ABI、目标及工具版本。再支持常用声明子集，遇到不确定的布局回退或诊断。完整 C++ 前端不列入本轮目标。
- **工具**。把采样、计数器、分配和调度事件与源码映射解耦。先保证 Tracy、LCOV、PGO 能共同验证同一段程序，再考虑替换采集端。比较自研分配器和 mimalloc 时区分用户程序与编译器进程。
- **性能**。同一机器、目标、构建选项和样例分别跑冷、热、单函数变更、公共接口变更；记录中位数、尾部耗时、峰值内存、文件与进程数、安装和输出体积。优化无收益时留下数据，允许撤回。
- **代码整理**。同一算法的接口、类型、内部辅助和测试放在一起。多处确实共享，或者本来就是独立稳定的库，才下沉到 std。先查现有包及依赖方向，整理和功能分开提交。保留第三方署名、许可、版本和对照来源。

| 适合复用的内容 | 首选归属 | 留在使用方的部分 |
|---|---|---|
| 字节序、宽乘、哈希、格式化、集合 | `std.core` 的现有模块 | 编译器常量折叠与具体诊断 |
| 系统句柄、路径、文件、进程、时钟、并发 | `std.sys`、`std.io`、`std.thread` | 命令行选项、构建缓存策略 |
| 符号、栈展开、调试记录、转储 | `std.diag`，通用二进制读写在多方实际使用时再定公开边界 | 语言类型到调试类型的映射、IDE 会话 |
| 目标文件、指令编码、重定位 | 先在对应实现内做完整；出现链接器、JIT、反汇编等真实使用者时整合 | BIR、语言 ABI 降低、优化决策、工具链发现 |

每次提交前检查是否出现第二份相同方法、是否增加不必要的标准库依赖、是否改变公共 API、是否让未使用它的程序多付成本。新增公共包、重排依赖或改调用约定需先评审。

### 系统接口的选择

沿用 [std.md 第 0 节](std.md) 的系统 API 选层原则。自己定的首个比较样例是 Windows 文件操作。现有 [fs_os.windows.bsl](../std/io/fs_os.windows.bsl) 用 `CreateFileW` 和 `FindFirstFileW`，Zig 的 `lib/std/Io/Threaded.zig` 在相应路径直接调 `ntdll.NtCreateFile`、`NtQueryDirectoryFile`。这是可比较的实现，不能据此预设 Basalt 更换接口后一定更快。

先拿构建缓存和模块扫描的真实路径，测打开相对路径、枚举大目录、文件不存在和并发创建。核对 Unicode、长路径、重解析点、大小写、共享删除、权限与失败时的句柄释放；区分一次调用变快和整个构建变快。能利用目录句柄或批量返回等能力时，优先在平台层使用它们。直接调用导出接口与硬编码系统调用号是两种做法，后者有版本维护成本。Linux 的 libc、vDSO 和系统调用也按相同标准选择。

## 5. 阶段交付

在 [总计划](plan.md) 对应行记明变更、测试平台、基准条件、剩余限制及决定来源。跨平台工作按 [编译器约定](compiler.md) 在独立工作树做。
本地先跑针对性检查，阶段结束用 `ci.ps1 -Worktree` 验证提交；有未提交改动时用 `-Snapshot`，提交前比较树。同步分支时先合入主线，本地能力范围内验证后再合回，真机 CI 结果另记，排队不阻塞其他工作。
后端参考源码和可复现的对照实验见 [编译器实现参考](backend-references.md)。

## 6. 宿主运行时的链接清单

以 `selfhost/main.bsl` 为输入，分别用 [发布种子](../tools/seed.txt)（`seed-2026-12-14c`）和本仓库生成的编译器编译同一份源码、同一份 std。只读链接前的目标文件。这样能区分编译器直接生成的定义、从 std 带入的定义和仍要由 C 补齐的符号。旧种子列描述它编出第一级时的需求，不代表种子程序本身的导入表。

每格左侧是 Windows x64，右侧是 Linux x86_64 glibc。D 表示目标文件中有定义，U 表示只有未解析的外部引用，— 表示这次自举没有出现。表中模块名省略 `std.` 前缀。Windows 上也可能发出 POSIX 兼容入口的空实现。调试器、测试、模糊测试、无标准库和其他目标要另测；单有链接名不能证明调用约定、布局和运行行为。

| 用途 | 链接名 | 发布种子 | 当前编译器 | 调用方、目标和异常上下文 |
|---|---|---|---|---|
| 系统块 | `bs_sys_alloc`、`bs_sys_free` | D/D | D/D | `core.mem.system`，通用堆、测试分配和 C ABI。分配失败返回空指针，高对齐释放要配对 |
| 测试块 | `bs_test_alloc_state`、`bs_test_alloc`、`bs_test_resize`、`bs_test_free` | D/D | D/D | `core.testing` → `diag.runtime.test_alloc`，按测试记账，核对释放与处理异常回收 |
| 栈分配 | `bs_stack_alloc`、`bs_stack_free` | D/D | D/D | `core.co`、`sys.startup` → `sys.pages`，分配前检查大小并准备保护页 |
| 上下文切换 | `bs_ctx_make`、`bs_ctx_switch` | U/U | U/U | `core.co` → C 和汇编，布局按 ABI，切换过程不分配 |
| 栈恢复 | `bs_co_after_panic` | D/D | D/D | C → `core.co`，没有协程时由 C 的弱定义兜底，测试接住 panic 后清理协程状态 |
| panic 消息 | `bs_panic_bytes`、`bs_panic_unwrap`、`bs_panic_index`、`bs_panic_slice`、`bs_panic_same_len` | D/D | D/D | 生成的检查 → `diag.runtime`，固定容量缓冲，不依赖堆 |
| 终止 | `bs_panic` | U/U | U/U | 诊断或生成的代码 → C，允许测试恢复，普通程序不返回 |
| 宿主入口 | `bs_rt_init`、`bs_rt_args` | D/D | D/D | 生成的 main → `sys.startup`，保存参数并初始化哈希种子。Windows 的参数另读宽字符命令行 |
| 平台启动 | `bs_platform_init` | U/U | U/U | `sys.startup` 准备 Windows 标准流，C 安装崩溃处理、按构建开关设置缓冲和启动热重载 |
| 线程 | `bs_thread_init`、`bs_thread_exit` | D/D | D/D | 主线程、`thread` 和 C 钩子 → `sys.startup`，线程注册与备用栈释放 |
| 环境 | `bs_environ` | D/D | D/D | `sys.startup`，枚举和启动子进程前重新取当前环境表，Windows 经宽字符接口 |
| 诊断 | `bs_print_async_stack`、`bs_trace_reset`、`bs_err_trace`、`bs_report_error` | D/D | D/D | 生成的错误路径及 C → `diag.runtime`，区分线程、异步帧和重新进入的输出回调 |
| 抓栈 | `bs_capture_stack` | D/D | D/D | `diag.runtime.frames` 直接调用 Windows 的 `RtlCaptureStackBackTrace` 或平台展开器，ARMv7 用 EHABI，采集不初始化符号库 |
| 失败报告 | `bs_panic_header`、`bs_crash_header`、`bs_print_frames` | D/D | D/D | C → `diag.runtime`，先写头部，再展开内联或合并崩溃栈中的连续重复帧 |
| 单帧查询 | `bs_symbolize` | D/D | D/D | `diag.runtime.frames` 提供兼容入口，异步帧及泄漏位置共用 |
| 符号化 | `bs_symbolize_frames` | U/U | U/U | `diag.runtime.frames` → C，每次最多填入指定容量的 `BsFrameInfo`，解锁后输出 |
| 反向查询 | `bs_sym_lookup_frames`、`bs_sym_lookup`、`bs_sym_unwind` | D/D | D/D | `diag.sym.rt`，同一地址的内联层只查询一次，旧的单层入口仍返回总层数。C 运行时按编译开关调用，崩溃时不可递归展开 |
| 测试入口 | `bs_test_main` | —/— | —/— | 测试构建的入口 → `diag.runner`，运行器调度和输出顺序 |
| 测试调度 | `bs_test_call` | —/— | —/— | `diag.runner`，进入和关闭独立的分配状态，合并 panic 与泄漏标志 |
| 测试边界 | `bs_test_invoke` | —/— | —/— | `diag.runner` → C，捕获 panic |
| 输出捕获 | `bs_capture_begin`、`bs_capture_end`、`bs_capture_free`、`bs_set_output_sink` | D/D | D/D | `diag.runner`、`io` → `diag.runtime.streams`，线程局部捕获优先于进程接收器，释放返回的缓冲 |
| 标准输出 | `bs_write_stdout`、`bs_flush_stdout`、`bs_write_stderr`、`bs_flush_stderr` | D/D | D/D | `io`、诊断 → `diag.runtime.streams`，错误输出先刷新标准输出 |
| 输出状态 | `bs_output_redirected` | D/D | D/D | `diag.runtime.streams` 判断刷新是否直达系统 stdio，保留 C 查询入口 |
| 标准输入 | `bs_read_stdin` | D/D | D/D | `io`，Windows 通过 `_read` 按二进制读，POSIX 复用 `read_retry` 处理信号中断 |
| 目标能力 | `bs_cpu_has_arm` | —/— | —/— | ARM 特性内建 → C，x86_64 自举不能覆盖 ARM 目标的分派 |
| 模糊测试 | `bs_fuzz_init`、`bs_fuzz_one` | —/— | —/— | C 初始化进程并把 panic 交给 libFuzzer，`diag.fuzz` 逐份输入重置错误状态、检查泄漏 |
| 调试会话 | `bs_debugger_present`、`bs_stop_in_debugger` | D/D | D/D | `diag.runner`、`diag.expect` 和 C panic → `sys.debugging` 与 `diag.runtime`，调试时串行执行测试，断言或 panic 触发停点 |
| 断言 | `bs_expect`、`bs_expect_i64`、`bs_expect_u64`、`bs_expect_f64`、`bs_expect_bool`、`bs_expect_str`、`bs_expect_ptr`、`bs_expect_error_cmp`、`bs_expect_error` | —/— | D/D | 生成的断言 → `diag.expect`，当前编译器额外定义，输出和错误号共用同一 ABI |
| POSIX 文件 | `bs_stat_path`、`bs_touch_path`、`bs_dir_open`、`bs_dir_next`、`bs_dir_close`、`bs_mmap`、`bs_pread`、`bs_pwrite` | D/D | D/D | `sys.posix`、`sys.pages`，文件元数据、目录流、映射和偏移读写，保留 errno |
| 睡眠 | `bs_sleep_ns` | D/D | D/D | `thread`、`io` → `sys.posix`，按剩余时长重试 |
| 时钟 | `bs_monotonic_ns`、`bs_unix_time` | —/D | —/D | `core.time` 的 POSIX 实现，单调时钟与墙上时间分离 |
| 本地时差 | `bs_local_offset` | —/— | —/— | `core.time` 的 POSIX 实现，time64 和夏令时由 `run/time64` 单验 |
| 字节哈希 | `bs_hash_bytes` | D/D | D/D | 哈希内建 → `core.hash.rapid`，读取当前进程的种子 |
| 哈希种子 | `bs_hash_seed`、`bs_test_init` | D/D | D/D | `core.hash.rapid` 和整数内建读取 `sys.startup` 的全局量，测试与模糊测试共用固定种子 |
| 错误名 | `bs_debug_error_names` | D/D | D/D | 代码生成器给调试器的全局数据，平台的符号节类别可以不同 |

对照方法见 [检查脚本](../tools/check_runtime_abi.py)。在仓库根目录将 `BASALT_HOME` 指到当前目录、`BASALT_STD` 指到 `std/core`，两次分别运行 `<编译器> build selfhost/main.bsl --objects=<空目录>`，不加发布或测试选项。再按宿主把两份目录传给脚本。只有名称覆盖检查时不传参数。

```text
python tools/check_runtime_abi.py --target windows --seed build/runtime-abi/win-seed --current build/runtime-abi/win-local
python3 tools/check_runtime_abi.py --target linux --seed build/runtime-abi/linux-seed --current build/runtime-abi/linux-local
```

当前编译器会为普通辅助函数里的断言引入 `diag.expect`，例如 `selfhost/commands/rewrite.bsl` 的 `run_fix`。由语法标记触发，发生在删除未调用的函数之前。测试块仍按测试构建过滤。不同阶段的定义差异由上表逐项保留，替换运行时入口要同时复核两列。
