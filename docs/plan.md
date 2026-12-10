# basalt 进度表

**唯一记"做到哪了"的地方**（用户 2026-12-09 定的格式）：一行一件事，第一列大章节、第二列小章节、第三列进度、第四列备注。
目标不是死的：做的时候发现写法不合适、换了做法、要改目标、不做了、要加新的，都改这张表（备注里写清楚为什么、谁定的），和用户商量着来。
写法在 [syntax.md](syntax.md)，贴着 LLVM 的取舍在 [llvm.md](llvm.md)，常驻进程在 [daemon.md](daemon.md)，模块 / 包 / 测试 / 构建在 [build.md](build.md)，标准库在 [std.md](std.md)，工程约定在 [compiler.md](compiler.md)。

**2026-12-09 重新开始**（用户定）：编译器用 C++ 从头写、直接出 LLVM IR、常驻进程里带着 clang / LLVM；仓库重新 `git init`。
生成 C 的那版在 `C:\code\basalt-c`（标签 `c-final`，那时做到第四批的大半：前端、语义、生成 C、std 的 io / fmt / mem / collections，两个平台 CI 全过），
逻辑照着搬（compiler.md 第 6 节），所以每批会比第一次快。

进度：✅ 完成 · 🟡 在做 / 临时（缺什么写在备注） · ⬜ 还没做 · 🔄 改了做法 / 改了目标（备注写改成什么） · ❌ 不做了（备注写为什么）。
备注里的"第 N 批"是打算在哪一批做（每批都把 解析 → 检查 → 生成 IR → 编 → 跑 → 调试 整条走一遍，子集一批比一批宽）。

批次（顺序照用户 2026-12-09 审过的那份，按新路线调整内容，自己定的；做的时候可以按依赖自己调，调了在备注里写理由）：

| 批 | 内容 |
|---|---|
| 第一批 ✅ | 竖着打通：词法 + 语法 + 检查的子集 → IR + 调试信息 → 进程内出目标文件 → lld → 跑；用例和调试信息测试、两个平台的 CI（compiler.md 第 7 节）。2026-12-10 做完：做完的标准都过了，两个平台的 `ci.ps1` 全过 |
| 第二批 ✅ | 错误和可选、`scope` / `defer` / `errdefer`、枚举 / 联合 / `switch`（守卫、嵌套模式）、`package.jsonc` 和依赖、`basalt test`、警告。常驻进程挪到第九批（自己定的，见常驻进程那行）。2026-12-10 做完 |
| 第三批 ✅ | 泛型（`linkonce_odr`）、接口（关联类型）、运算符重载（含左边是标量、复合赋值、多下标、切片）、`@derive`（含 `.deinit`）、元组、位标志、`packed struct`。2026-12-10 做完（另外做了：属性、`@delegate`、`distinct`、解构和声明字面量这些语法糖、`#hash`）；容器和哈希挪到第四批和 std 一起（自己定的：它们是 std 里用 basalt 写的模块，要 std 先接成真的包、分配器接口和测试分配器；它们要的语言特性这批都做了） |
| 第四批 | `inline fn` 和尾随块、lambda、编译期和类型函数（含从值推类型）、插值字符串、查询写法（含查询当值、`into` 聚合、方法链）；std 接成真的包（io / fmt / mem / collections / hash / testing，容器和哈希从第三批挪来）、`@derive(.format)` |
| 第五批 | 读 C 头文件（clang 进程内）、导出给 C（生成 C 头文件）、钩子（`basalt_std.h` / `.hpp`）、fork 第一批库、靠 C 库的 std；做完开始 L7（挑引擎的一个小模块移植） |
| 第六批 | 线程、锁、原子、任务、`#Vector` / `#Matrix`、阻塞版 `Io` |
| 第七批 | 协程（LLVM 的协程 pass，生成器 / 任务 / 异步序列；有栈的照留）、事件版 `Io`、`for await`、结构化并发 |
| 第八批 | 热重载（按函数打补丁）、`basalt debug`、覆盖率和消毒器、模糊测试块 |
| 第九批 | 常驻进程（从第二批挪来）、LSP、编辑器插件、`basalt fmt` / `fix`、优化备注进 LSP |

| 大章节 | 小章节 | 进度 | 备注 |
|---|---|---|---|
| 语言设计 | 写法和等价的 C（syntax.md） | ✅ | 用户 2026-12-08、12-09 定稿；12-09 直接出 IR 以后按建议改完（溢出、参数、泛型实例、符号名、位宽和 `packed struct`、`scope` 交出去、LINQ、协程、热重载、类型函数、`switch` 守卫……，第 23 节第 16 条）；运算符和语法糖（第 23 节第 17 条）是自己提的，用户 2026-12-09 同意（"都按你加的"） |
| | 贴着 LLVM 的取舍（llvm.md） | ✅ | 用户 2026-12-09 定：协程用 LLVM 的 pass、加 `#Matrix`、建议加的写法都加、其余按建议；LLVM 现成的内建 / 属性 / pass / 运行时逐项核实 |
| | 模块、包、测试、构建（build.md） | ✅ | 用户 2026-12-09 定；里面"生成的 `.h` / `.c`"这类说法按新路线理解，做到哪改哪 |
| | 标准库和底层库（std.md） | ✅ | 用户 2026-12-09 定；第三方库照旧尽量 fork |
| | 编译器工程（compiler.md） | ✅ | C++ 的目录、约定、第一批；自己拟的，用户回复时只定了仓库重新 init，别的没提异议 |
| | 规格条款（spec/） | ⬜ | 语言稳定以后再写（用户 2026-12-09 定）；在那之前 syntax.md、用例语料、`basalt explain` 就是规格 |
| 验证 | 常驻进程里调 clang / LLVM 的库编 C（`spikes/inproc_clang`） | ✅ | 两个平台：进程内编、并行、预编译开头、内存不涨、出错和崩溃后接着用，daemon.md 第 2 节 |
| | 直接出 LLVM IR（`spikes/ir_route`） | ✅ | 两个平台：生成 IR 出目标文件、调试信息指向 `.bsl`、按 clang 算的 C 调用约定、C 和 basalt 一起 LTO、热补丁，daemon.md 第 2.2 节 |
| | 无栈协程走 LLVM 的协程 pass（`spikes/coro`） | ✅ | 两个平台：生成器、20 万层 await、帧放进调用方的帧（要标分支权重）、lldb，llvm.md 第 2 节 |
| | C++ 互通：编译器生成转接层 | 🔄 | 验证过（两个平台都通），用户 2026-12-09 改目标：只经 C 接口互通，C++ 库经钩子共用资源；验证程序删了（在提交 c018369 里），llvm.md 第 6 节 |
| | 钩子怎么贴 IR | ✅ | `opt` 实测：分配器调用标 `allockind` 这组后没用上的分配会被删（经接口值也行）、函数表的槽标 `!invariant.load` 能提出循环、锁不能标内存效果，llvm.md 第 6 节 |
| | 对照 LLVM 给前端作者的建议 | ✅ | llvm.md 第 7 节；规矩归到 compiler.md 第 4 节；"再过一遍 O2"的自查是 `basalt test-cases --o2-again`，CI 里跑 |
| | 钩子的端到端验证 | ⬜ | 第五批：一个 fork 的 C++ 库（Jolt 或 VMA）接 `basalt_std.h` / `.hpp`，数分配、看作业跑在进程的任务池上 |
| | JITLink 当热补丁链接器 | ⬜ | 先查到：ORC 的调试器登记没有 COFF、执行端在 libLLVM 里，倾向两个平台都用存档的补丁链接器；暂不实测 |
| | 覆盖率映射指向 `.bsl`、ASan 在 Windows 上 | ⬜ | llvm.md 第 5 节；第八批前做 |
| 工程 | 目录、CMake 和预设、`build.ps1` / `build.sh` / `ci.ps1` | ✅ | 第一批；预设 win-debug / win-release（llvm-mingw 的 clang++）、linux-debug / linux-release；`ci.ps1` 跑文档检查、两个平台的单元测试 + 用例 + 调试信息测试 |
| | 工具链：Windows 的 llvm-mingw | ✅ | `tools/toolchain.ps1` 下载、校验、解开（20261202，LLVM 23.1.7）；`-Sdk` 补开发用的头文件（同版本官方包）和导入库（gendef + llvm-dlltool） |
| | 工具链：Linux | 🟡 | 临时用 WSL 里 apt.llvm.org 的 LLVM 23（`/usr/lib/llvm-23`），以后换成下载官方发布 |
| 前端 | 词法、语法 | 🟡 | 词法做全了（存档搬成 C++，含插值字符串的模式、文档注释）；语法做了第一批的子集，后面批次的写法认得、跳过成 `Unsupported`（检查时报 S005 说哪一批）；`///` 挂不上报 P003、`//!` 不在开头报 P002 |
| | 名字和 import | ✅ | 规则在 build.md 第 1 节。第一批：`std.io`（临时的 print）、`import .x;`、互相 import、`pub` 才看得见（S017）；第二批做了：`..`、包名开头从包根找、`.{a, b}`、`as`、`.*`、路径最后一段是声明（`import .geo.Vec2;`、文件夹 `index.bsl` 里的）、`pub import` 转出（链式的 `app.shapes.Circle`）、包里的兄弟文件免写 import（撞名用到时报歧义）、`auto import`（只在 `index.bsl` 里，子文件夹也生效）、出不了包、大小写要对上、没用到的 import 警告 S102（用例 `run/package_app`、`sema/package_errors`、`sema/imports_unused`、`sema/modules`）。临时：包里读进来的文件（兄弟文件、各层 `index.bsl`）都检查，按用到的查跟常驻进程的增量检查；`std` 还是编译器认的 `std.io`，`std/` 里的包第四批接上 |
| | 类型检查：基本类型（含任意位宽）、结构体、方法、指针、切片、数组 | ✅ | 第一批（`sema/check/`，用例 `sema/basics.bsl`）；几个序列一起的 `for` 在循环前查一样长（debug 档，`run/for_len.bsl`） |
| | 整数运算的规则（syntax.md 第 2.2 节） | ✅ | 第一批；溢出是非法行为（debug 查、release `nsw`），`+%` 回绕；常量表达式按 128 位算完再落地（装不下编译期报 S007）；用例 `sema/ints.bsl`、`run/overflow.bsl`、`run/div_zero.bsl` |
| | 错误和可选、`scope`（含交出去）、`errdefer` | ✅ | 第二批：可选做了（`?T`、`null`、`orelse`、`.?`、`== null`、`if` / `while` 的捕获和 `\|*v\|`、`?.` 链；`return` / `break` / `continue` / `unreachable` 当表达式）；错误做了（错误集、`anyerror`、`E!T` / `!T`、`try`、`catch` 和 `\|e\|`、`if … else \|e\|`、`errdefer` 和 `errdefer \|e\|`、在错误上 `switch`、丢掉错误联合报错、`main` 返回错误时打错误名和错误返回追踪）；`scope` 做了（`scope(…)` 的实参、`return x` / `take x` 交出去、交给的函数出错时交回来、按路径查用了交出去的 / 循环里交外面的、汇合处补释放，用例 `run/scope.bsl`、`sema/scope.bsl`）；`#error_name` 跟内建第四批 |
| | 枚举、带标签的联合、`switch`（守卫、嵌套模式、元组） | 🟡 | 第二批：枚举（写值、按范围选标签类型、和整数 `as` 互转、debug 档查）、带标签的联合（`union(enum)` / `union(E)`、读变体 debug 档查标签、和 `.名字` 比）、`switch`（当语句和当值、区间、捕获和 `\|*x\|`、穷尽和重复的编译期检查）、枚举和联合的方法和调试信息做了；守卫（不满足就落到下一个分支、不算穷尽）、解构的捕获（按字段、改名、嵌套；switch / if / for 都能用）、字符串 switch 和字符串的 `==`、块的值（`break :blk x`）做了；元组上 switch 和按位置的解构跟元组第三批 |
| | 泛型、接口（关联类型、默认类型参数、默认实现能覆盖）、`@delegate` 转发、运算符重载 | ✅ | 第三批；覆盖和 `@delegate` 用户 2026-12-09 定。泛型做了：`$T` 从实参推（`*T` / `[]T` / `?T` / `[N]T` / `List($T)`，第一个推不出时后面的也能推，推不出报 S026）、`comptime` 参数和 `T: type` 参数、类型构造器（默认类型参数、方法、类型里的常量 / 变量 / 类型别名每个实例一份）、同样的实参一个实例、实例里的报错带"在哪实例化"的 note、模板不实例化不查（同 Zig）、参数默认值（调用处补）、类型别名 `const V = T;`、`#size_of` / `#align_of`（用例 `run/generics`、`sema/generics`）。改了做法（自己定的）：实例只在模板所在的模块里生成一份（别的模块用到时外部链接），不是每个用到的模块一份 `linkonce_odr`：整个程序一起编，跨模块的内联交给 release 档的 ThinLTO（还没做，见"驱动和构建"一行）。接口做了：按结构满足（不满足、默认实现签名对不上都报 S027 并说缺哪个方法）、`where T: I` 在调用处查（非泛型函数写 where 报错）、`&x as I` 造接口值（只能从指针造、指向 const 的只能用全是 `*const Self` 的接口、带关联类型或 Self 出现在别处的接口不能当运行时值）、经接口值调、`use` 带进别的接口、默认实现能覆盖（`where` 泛型里和经接口值调都走到覆盖的；`I.m(&x)` 显式调、`I.m_default(self)` 在覆盖里调默认的）、关联类型和常量（`const Item: type;`、约束里 `I.Item`）、数满足只有运算符的接口（用例 `run/interfaces`、`sema/interfaces`）。改了做法（自己定的）：默认实现不是"接口自己的一个经函数表调其它方法的函数"，而是按具体类型展开一份（里面对 self 的调用都是直接调用，结果一样、还能内联）；函数表的槽直接放方法本身，不生成转接函数（IR 里指针不分类型，C 那版的转接只为避开函数指针类型不符的未定义行为）。运算符重载做了：算术、位运算、移位、比较、一元 `-` / `~`、按实参的类型选哪一份（先一模一样、再不丢信息能转过去）、左边是标量时到右边的类型里找、只写返回 bool 的 `==` / `<` 时推出 `!=` `>` `<=` `>=`（两边换时先按从左到右存进隐藏变量）、`operator[]` 多个下标和返回指针当左值、`operator[..]`（缺的上界用 `len()`）、`operator+=` 原地改（没写就是 `a = a + b`、左边的位置只算一次）、枚举写了 `operator<` 能比大小、`x in xs` / `x in lo..hi`；报错：没写的运算符（`==` / `<` 提示 `@derive`）、收不了这个类型、写在类型外面、不能重载的写法、参数个数、`+=` 的签名（用例 `run/operators`、`sema/operators`）；顺手修了语法分析：结构体里多出来的 `)` 让分析原地打转（`syntax/recovery`）。`@delegate` 做了：按接口转发（带默认实现：字段的类型覆盖了转到它的、没覆盖转到按它展开的默认实现）、按名字转发、自己写了的不生成、经指针放着的字段也能转发（自己定的）、转发出来的是普通的方法（满足接口、能转成接口值；内联）、两个字段转发同一个名字报 S003（带另一个的位置）、字段的类型没有那个方法报 S012（用例 `run/delegate`、`sema/delegate`） |
| | `@derive`、元组、位标志、`packed struct`、声明字面量、解构赋值 | 🟡 | 第三批。做了：位置元组和没写类型的结构体字面量（结构一样就是同一个类型、`t.0`、`==` 逐个元素、`#hash`、`$T` 能推成元组）、解构（`const` / `var` 声明、按字段和按位置、套着写、赋给已有的变量 `.{ a, b } = .{ b, a }`）、同类型更新 `.{ ..x, .f = … }`、声明字面量（`.name` / `.name(…)` 找期望的类型里返回它的声明；枚举成员和同名声明并存报 S003）、`@derive(.eq, .hash, .order, .deinit)`（手写了的用手写的、泛型实例也能、字段处理不了报在字段上）、`#hash`（直接出 IR，和运行时的 `bs_hash_*` 同一套常数和种子）、`distinct`（数、bool、指针；字面量能落上去、混用报错、进出写 `as`）、多个返回值的匿名结构体（`fn f() struct { … }`，联合的变体载荷也能就地写；别处写报 S005）、参数默认值的检查（放最后、要是编译期常量，S024）、`test const` / `test fn`（只在测试构建里，build.md 第 3 节）、`Fn(…) R` 先认出写法（类型第四批）（用例 `run/tuples`、`sema/tuples`、`sema/sugar`、`sema/derive`、`run/distinct`、`syntax/decls`）。`@derive(.format)` 跟 std.fmt 第四批（`run/derive` 标第四批）。位标志做了（`@flags`：成员是第几位、按个数选标签、读写一位、经指针改、`\| & ^ ~`（`~` 只留定义了的位）、`.{ .a, .b }`、不能 `switch`、一位不能取地址，用例 `run/flags`、`sema/flags`）；`packed struct(u8)` 做了（字段从低位排、位数要对上、读写在检查时就展开成移位和掩码、生成时就是那个整数、整个能 `as` 成整数和 `==`、调试信息是位域）。属性做了：`@inline(.always/.never)`、`@cold` / `@hot`、`@export("名字")`、`@section`、`@target`、`@float_mode(.fast)`（整个函数的浮点运算带 fast 标志）、`@align`（全局和局部变量）、`@layout(.packed)`（LLVM 的 packed 结构体，字段读写按 1 字节对齐、字段不能取地址）、`@deprecated`（用到时警告 S105：函数、全局变量、类型、字段、枚举成员）、用错地方 / 不认识 / 参数不对报 S025（用例 `run/attrs`、`sema/attrs`，按现在的规格重写：`@bits` 去掉了报 S025）。没做的（自己定的）：`@align` 用在结构体和字段上要自己排布局（LLVM 的结构体类型表达不了对齐，要插显式的填充），跟和 C 对布局的第五批；`@float_mode` 只认 `.fast` / `.strict`（一组标志、写在块上的以后加）；`@unroll` / `@vectorize` 规格里本来就是以后加 |
| | lambda、尾随块、`#fn_box` | 🟡 | 第四批。做了：`Fn(A) R`（（函数, 上下文）一对，调用时上下文排在实参前面）、`*fn (A) R`（C 的函数指针）、光写 `fn (A) R` 报 S018；lambda `\|x\| 表达式` / `\|x\| { … }` / `\|\|` / 参数写类型 / 参数解构，单独的函数（`所在函数.l序号`）+ 这一帧里的上下文（捕获一律取地址，改外面的变量看得见；lambda 里的 lambda 从外一层的上下文拿）；交给 `*fn` 的没有上下文、用外层变量报错；具名函数交给 `Fn` 有转接函数、交给 `*fn` 是它的地址；字段里的 `Fn` 照样调；泛型的 `Fn(T) T` 参数等推出 `T` 再查 lambda；带捕获的 lambda 返回出去、存到这一帧外面报错（要 `#fn_box`）（用例 `run/lambdas`、`sema/lambdas`）。`inline fn` 和尾随块做了：尾随块和交给 `Fn` 参数的表达式 lambda 贴进调用处（inline fn 的体按它自己的作用域在调用处再查一遍：参数先算好存进局部变量；它的 `return` / `try` 写结果、跳出贴进来的代码，出错时跑它的 `errdefer`；块按调用处的作用域和循环查，块里的 `return` / `break` / `try` 是外层的；泛型的 inline fn 带着推出来的绑定贴；套着贴也行）；它自己的体里、贴到这里才出的错报在调用处（`can't be pasted here`）；不贴的调用就是内联的普通函数；空的 `{}` 跟在类型构造器后面是空的字面量（用例 `run/trailing`、`sema/trailing`、`syntax/trailing`、`run/captures`、`sema/captures`）。改了做法（自己定的）：交给 inline fn 的表达式 lambda 都贴（规格写一次调用贴第一个）；别的模块的 inline fn 先不贴（要在它的模块里查体、在调用处的模块里查块，两个 Checker 来回换，用到再做）。还没做：`#fn_box`（要 `mem.Allocator`，跟 std 接成包，用例 `sema/fn_box`）、`Fn(T) $R` 从 lambda 推结果类型、调试器里按原名看捕获的变量 |
| | 编译期、类型函数、从值推类型（schema）、字符串 DSL | 🟡 | 第四批。编译期求值做了（`compiler/sema/comptime.cpp`：检查时直接解释查好的 HIR）：`comptime 表达式`，调到的函数还没查体的先查；循环、`defer` / `errdefer`、`switch`、错误联合、可选、结构体、数组、方法、泛型函数、递归都行；整数照运行时的规矩（溢出、除以 0、`as` 装不下、越界都是错）；读运行时的变量、`var` 的全局、调 extern、经接口值或 `Fn` 调、超 500 万步、套 200 层报 S028（带 note 指出在哪、经过哪些调用）；结果做成常量的 HIR（字符串可以，别的切片和指针不行）；全局常量的初值和数组的长度不调函数的直接算（要调函数的得写 `comptime`，S019）；初值是常量的 `const` 局部变量编译期也能读；检查时的布局（`#size_of` 在编译期用，照生成时的 LLVM 布局算）（用例 `run/comptime`）。反射和展开做了：`inline for`（数组、元组、字符串、`#fields(T)`、`lo..hi`；常量的元素捕获成编译期的常量，用到的地方直接是它；长度知道的数组 / 元组的变量也行，捕获是取那个元素；`continue` / `break` 用到了才包只转一圈的循环；同一个错每遍都报的只留一条）、`#fields` / `#field`（能读能写，经指针自动解引用）/ `#has_field` / `#type_name` / `#offset_of` / `#embed_file`、类型当值（`f.type == i32`、`{f.type}` 打类型名）、条件编译期就知道的 `if` 只查走得到的那支（包成 `if (true)`，后面的语句不算走不到）、插值里的枚举打成员名（用例 `run/reflect`）；类型函数（返回 `type` 的函数，名字用 PascalCase）：调用在检查时跑完、同样的实参同一个类型（记在实例所在的模块里）、自己不生成；`#Struct` / `#Union` / `#Enum` 照列表造类型，名字是实例名；`#StructField` 的 `.default` 按同一项检查时就知道的 `.type` 查；`comptime var` / `comptime const` 只在类型函数里（用例 `run/typefn`）。`#compile_error(消息)` 查到就报（S029，放在编译期就知道条件的 `if` 里只在走得到时报）。解释器调用套得深时换新栈接着跑（LLVM 的 `runOnNewStack`，同 clang；Windows 主线程的栈只有 1 MB）（用例 `sema/comptime`）。字符串 DSL 做了：`comptime` 参数收字符串（每个不同的字符串一个实例，符号名里是序号 `s1`、`s2`，显示时太长的截短）、编译期算出来的带切片的结构体是常量（字符串以外的切片做成私有的常量数组 `hir::ConstSlice`，`inline for` 能走它）、`#compile_error_at(字符串参数, 偏移, 消息)` 报在调用处那个字面量的第几个字节、消息能是洞都是编译期就知道的插值字符串（当值的插值字符串也是：洞都知道时就是一个字符串常量）、报了 `#compile_error` 以后这个函数后面连带的错不再报（同 Zig）（用例 `run/dsl`、`sema/dsl`）。还没做：`comptime { … }` 块和类型函数以外的 `comptime var`、schema、`#embed_file` 的文件进增量缓存的键（缓存做了以后） |
| | 插值字符串 | 🟡 | 第四批。洞的格式做了：`[[填充]对齐][+][0][宽度][.精度][x X b o]`（`{n:>8}`、`{n:08}`、`{n:x}`、`{avg:.2}`、`{s:.3}`；进制只给整数、精度只给浮点和字符串，写错报 S002），检查时拆成常量传给运行时的 `bs_print_fmt_*`（**临时**：std.fmt 接成包以后换成它，见运行时一行）。还没做：插值字符串当值（`[]const u8`，要分配器）、经 std.fmt 的 `format` 接口打用户的类型（`@derive(.format)`），用例 `run/interp`、`sema/interp` |
| | 查询写法（LINQ）：展开成循环、查询当值（生成器）、`into` 聚合、方法链 | ⬜ | 第四批；翻成 SQL（编译期把表达式树交给库）放到 ORM 那批 |
| | 报错：编号、片段、改法、`--format=json` | 🟡 | 编号（照存档，S001～）、源码行和 `^`、报错里带改法做了；`--format=json`、`basalt explain` 跟常驻进程（第二批） |
| 生成 IR | 模块、符号名、basalt 之间的调用约定、`defer` / `scope` 的出口 | 🟡 | 符号名（`入口.路径.函数`）、调用约定（compiler.md 第 4 节）、`defer` 在每个出口、一个源文件一个 LLVM 模块（别的模块用到的才是外部链接）做了；`scope` 的出口按路径定、不带运行时的标志位做了；函数都带 `uwtable`（Windows 的 `.pdata`，栈回溯要它）、debug 档留帧指针 |
| | 调试信息（指向 `.bsl`）、debug 档的检查（溢出、下标、除以 0） | ✅ | 第一批；序言、栈槽不带位置；整数在 lldb 里显示成 C 的名字（`int`）：lldb 用 clang 的类型系统，基本类型按编码和位宽认；Windows 的 CodeView 本来就没有基本类型的名字和 typedef 记录（Rust 一样），以后靠 natvis / lldb 脚本 |
| | 泛型实例（`linkonce_odr`）、接口的函数表（`!type` 元数据） | 🟡 | 第三批。函数表做了：每对（类型，接口）一张，`linkonce_odr` + COMDAT、`unnamed_addr`，在哪个模块转换就在哪放一份，链接时留一份；读槽标 `!invariant.load`。泛型实例改成只在模板的模块里生成（见上面泛型一行）。`!type` 元数据 + WholeProgramDevirt 跟 release 档的 ThinLTO 一起做（自己定的）：WPD 要全程序的视图才有用；一个模块里看得见是哪张表的调用，GVN 已经能把读槽折叠成直接调用 |
| | `#Vector` / `#Matrix`、新加的内建（`#assume`、`#tail`……） | 🟡 | 内建第四批做了（`hir::Intrinsic`，生成在 emit_ir、编译期在 comptime.cpp）：`#checked_add/sub/mul`（`?T`）、`#ctz` / `#clz` / `#pop_count`（`u32`）、`#min` / `#max`（浮点是 `minimumnum` / `maximumnum`）、`#abs`、`#bit_reverse` / `#byte_swap` / `#rotl` / `#rotr`、`#expect`（两三个参数）/ `#likely` / `#unlikely`、`#int_from_ptr` / `#ptr_from_int`、`#trunc`、`#bit_cast`（大小要一样，检查时按布局查；经一个临时的内存写读，编译期只算标量之间的）、`#assume`（debug 档查）、`#trap` / `#breakpoint`、`#is_constant`、`#return_address` / `#frame_address`、`#panic`、`#tag_name`、`#src()`；`import builtin`（`arch`、`os`、`mode`、`is_test` 和类型 `Src` / `Os` / `Mode`，`Os` 只列了做了的两个平台）（用例 `run/builtins`、`sema/comptime`）；饱和的 `<<\|` 常量位数超过位宽不报错（就是饱和）。还没做：`return #tail f(x)`、`#prefetch`（第六批跟 SIMD 一起）；`#Vector` / `#Matrix` 第六批 |
| | 协程（switch 降级、让出点标分支权重、await 标 `coro_elide_safe`） | ⬜ | 第七批 |
| 运行时 | panic、栈回溯、哈希 | 🟡 | `runtime/` 从生成 C 那版带过来（C，进程内编、按内容缓存；libbacktrace、rapidhash），给生成 C 用的宏还没删减；**临时**：`bs_print_*` / `bs_print_fmt_*` 是 `io.print` 的临时实现（洞按类型直接打、格式拆成常量的 `BsSpec`），第四批换成 std.fmt；`#panic` 调 `bs_panic_bytes`（指针 + 长度，替掉了按值传切片结构体的 `bs_panic_str`） |
| 驱动和构建 | `basalt build` / `run`、线程并行出目标文件、lld 链接 | 🟡 | `build` / `run` / `dump tokens\|llvm` 做了，一个模块一个目标文件、线程并行（LLVM 的线程池）；模块的目标文件按内容缓存第二批（运行时已经按内容缓存）；**临时**：链接起 clang 驱动（子进程）调 lld，常驻进程那批换成进程内的 lld；release 档的 ThinLTO（build.md 第 4 节）跟按内容缓存一起放第九批（自己定的：LTO 的缓存和常驻进程手里的全部模块 IR 是一套东西） |
| | 按内容缓存、`package.jsonc`、依赖 | 🟡 | 第二批：`package.jsonc`（JSONC、`name`、`prefix`、`warnings`、`deps`、`overrides`，报错指到行列 B001）、往上找包、散文件的隐式包、模块的符号名（`包.路径`）、依赖（本地 `path`、下载的 `url` + `hash` 进全机器一份的仓库、内容哈希、镜像和令牌的环境变量）、只看得见依赖的 `index.bsl` 导出的、一个包一个版本 B004、环 B003、前缀撞了 B005、下载失败 B002、外部包的警告不报、`basalt add` 做了（`build/package.cpp`，用例 `run/package_deps`、`sema/package_deps`、`sema/package_warnings`，单元测试用 file:// 试下载和 `basalt add`）；根包的 `"optimize"`（按包改编译档，第 4.2 节）跟按包分编译档一起；按内容缓存跟常驻进程 |
| | `basalt test` / `bench`、警告和 `--deny-warnings` | ✅ | 第二批：`test` 块、表测试、`bench` 块、`#expect` / `#expect_error`、`basalt test 文件 [-- 名字片段]` / `basalt bench` 做了（用例 `run/testing`、`run/table_test`、`sema/table_test`）；`basalt test 目录`、测试构建读进根包的所有文件做了；`--debug 名字` 跟常驻进程；警告 S101～S104、S106、S107 和 `--deny-warnings` 做了（用例 `sema/warnings`、`sema/imports_unused`；run/ 的用例不许有警告），`package.jsonc` 的 `"warnings"` 做了，S105（`@deprecated`）第三批做了 |
| 常驻进程 | 进程内编 C、预编译开头、崩溃恢复 | 🔄 | 原定第二批，2026-12-10 挪到第九批和 LSP 一起（自己定的）：它主要服务 LSP、热重载、增量检查，现在命令行一次性跑已经够快，先把语言做全；崩溃隔离按建议做进程内 + 崩了重起（daemon.md 第 4 节）；运行时已经进程内编、按内容缓存 |
| | 常驻进程：构建、测试、热重载、打包、lint 和格式化、LSP | 🔄 | 同上，第九批；命令行连它，它不在就一次性跑同一套代码 |
| C / C++ 互通 | 读 C 头文件、`strip_prefix`、回调、头文件里的 `bs_*` 类型映射回 basalt、对不上的跳过并报出来 | ⬜ | 第五批；clang 进程内（`spikes/cimport.h` 那套）；用户 2026-12-09 定不保证什么都对得上 |
| | 导出给 C：`export` / `@export`、生成 C 头文件、导不出去的报错 | ⬜ | 第五批；syntax.md 第 17.6 节 |
| | 钩子：`basalt_std.h`（C）、`basalt_std.hpp`（C++ 适配器）、IR 里的标注 | ⬜ | 第五批；std.md 第 9 节、llvm.md 第 6 节；C++ 只经 C 接口和钩子（用户 2026-12-09 定） |
| | fork 的规矩和第一批 fork（libuv、enkiTS、minicoro、yyjson、PCRE2、Tracy；C++ 引擎在用的 VMA、HarfBuzz） | ⬜ | 用户 2026-12-09 定照旧尽量 fork、C++ 库也接钩子；跟着用它的 std 模块走 |
| 标准库 | `io`、`fmt`、`mem`、`collections`、`hash`、`testing` | ⬜ | `std/` 从存档带过来（.bsl），第一批起按新语法改、跟着编译器的进度接上 |
| | `text`、`json`、`regex`、`time`、`log`、`c` | ⬜ | 第五批（靠 utf8proc、yyjson、PCRE2） |
| | `thread`、`sync`、`atomic`、`tasks`、`simd`、`math`（矩阵）、阻塞版 `Io` | ⬜ | 第六批 |
| | `co`、事件版 `Io`（网络、计时器、文件监视、`select`、取消、超时） | ⬜ | 第七批 |
| 热重载 | 按函数打补丁、`on_reload` | ⬜ | 第八批；用户 2026-12-09 按建议定，取代 cr.h；补丁链接器用存档的（`patchlink_*`、`pdb_win32.c`，在 `C:\code\basalt-llvm`） |
| 工具 | LSP、VS Code 和 JetBrains 插件 | ⬜ | 第九批；从存档 `C:\code\basalt-llvm` 的 `daemon/lsp`、`editors/` 拷 |
| | `basalt fmt` / `explain` / `fix`、优化备注 | ⬜ | 第九批（`explain` 跟报错一起早做） |
| | 调试器集成（`basalt debug`、启动项） | ⬜ | 第八批 |
| | MCP（给 AI 代理） | ⬜ | 以后再定 |
| 测试 | 用例语料 | 🟡 | `tests/cases/` 从存档带过来（lex / syntax / sema / run），`basalt test-cases` 跑；前三批的都过（运行器的 `kBatch` 是 3），要后面批次写法的标了 `// #batch: N`（做到那一批把运行器的 `kBatch` 加一，按新规则改期望）；编译器自己的单元测试 `basalt test-self` |
| | 调试信息测试（lldb 按 `.bsl` 的行单步） | ✅ | 第一批；`tests/debug/debug.py` 两个平台全过（断点、按行单步、局部变量的原名、step-in 跳过检查、调用栈、panic 的栈），`ci.ps1` 里跑 |
| | 两个平台的 CI（`ci.ps1`） | ⬜ | 第一批 |
| | 模糊测试、覆盖率、消毒器 | ⬜ | 编译器的模糊测试第二批；编译器自己的 ASan（CMake 的 `BASALT_ASAN`）暂时默认关，要在两个平台上验证和 libLLVM 的动态库一起用；`fuzz` 测试块、覆盖率、ASan / TSan 第八批 |
| L7 对照 | C++ 引擎改用 llvm-mingw 编 | ⬜ | 第五批：先确认 WRL 的 `ComPtr` 能编 |
| | 用 basalt 重写引擎的模块 | ⬜ | 第五批做完开始：先挑一个小模块，用真实代码检验语言和 std（用户 2026-12-09 定） |
| 以后再讨论 | 界面库 | ⬜ | 用户定：先语言和标准库 |
| | ORM 和校验 | ⬜ | 查询翻成 SQL（llvm.md、syntax.md 第 14 节）、从值推类型的 schema |
