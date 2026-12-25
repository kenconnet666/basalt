# 常驻进程和进程内的 clang / LLVM（方向用户 2026-12-09 定）

## 0. 用户定的（2026-12-09）

- 生成 C 的这一版整个存档到 `C:\code\basalt-c`（标签 `c-final`；存档时两个平台的 CI 全过，工作区里 7 个没提交的改动原样带过去）。
- 做一个**常驻进程**：编译、测试、打包、lint 和格式化、LSP 这一串工具都由它管。
- **优化指标不卡死**，只做合适的处理；**可以大幅重构、可以 fork 改代码，但要合适**，不为指标丢掉重要的东西。
- 同一天先问过"fork clang / LLVM 组自己的流水线、常驻进程带着它们"，用户要先验证；验证结论在第 2 节，第 1 节的做法是按它自己定的。
- 看完验证接着定（原话"用 c++ 重头做，不需要 c 语言的中间产物，继续多做一些测试"）：**编译器用 C++ 从头写，直接出 LLVM IR**。
  这条路的验证在第 2.2 节；从头做的具体方案在第 5 节（自己拟的，等用户定）。

## 1. 做法（自己定的，依据是第 2 节的验证）

### 1.1 不 fork clang / LLVM，链现成的库

- Windows 链 llvm-mingw 自带的 `libLLVM-23.dll`（74 MB）和 `libclang-cpp.dll`（47 MB），它自己的 clang 就是链这两个的；Linux 静态链 LLVM 官方包里的库（第九批从 apt.llvm.org 的 `libLLVM` / `libclang-cpp` 换过来，官方包没有 `libLLVM.so`）。
  不从源码编 LLVM（[build.md](build.md) 第 6 节照旧）。
- llvm-mingw 不带开发用的头文件和导入库：头文件取同版本官方包里的（`llvm-config.h` 改三元组、关 DIA SDK），导入库用 `gendef` + `llvm-dlltool` 从 DLL 生成
  （`spikes/run.ps1`）。正式做时配置头照 llvm-mingw 的构建选项对齐（TableGen 生成的 `.inc` 和平台无关）。
- 理由：常驻、增量、热重载要的口子上游都有——头文件的预编译开头放内存（`PrecompiledPreamble`）、崩溃恢复（`CrashRecoveryContext`）、借 clang 算 C 的调用约定
  （`CodeGenABITypes.h`）、lld 当库反复调（`lldMain` 返回 `canRunAgain`）；挡路的都能在外面绕开（下一条）。fork 的代价是每次升版本都要重合补丁。
  真碰到绕不开的，再用"钉版本 + 一小串补丁"。
- 热重载、增量编译碰到的障碍和绕法（存档 `C:\code\basalt-llvm` 的 docs/compiler.md 第 268～330 行走过一遍）：
  - 只编改了的函数：给它们单出一个小模块（一个函数的模块编成目标文件约 1 ms，第 2.2 节）；完整构建按模块或按块编（一个函数一个模块的话，每个有约 0.7 ms 的固定开销，
    调试信息里的类型重复几千份，release 也内联不了）。
  - 入口留补丁位（函数属性 `patchable-function-entry`，同 clang 的 `-fpatchable-function-entry=18,16`）、开发档不内联、关 `--icf`（几个函数共用地址时改一个等于改几个）、`static` 函数在热重载构建里换成外部可见的名字。
  - lld 没有真正的增量链接（`/incremental` 只是兼容开关）：热重载不重链 exe，只出补丁。
  - Windows 上补丁访问 exe 的线程局部变量要跨模块的 SECREL，lld 做不了：用存档的补丁专用链接器，或者开发档用 `-femulated-tls`。
- **lld 在进程内跑**（用户 2026-12-13 定工具链必要时可以重编、fork 留钩子）：薄层的 `bs_lld_link`（`native/lld.cpp`）调 `lld::lldMain`，
  编译器已经载着 LLVM 时不再起 lld 进程（起进程、再载一遍 LLVM 约 0.19 s）。lld 有全局状态：同时只链一个（锁），致命错误、崩溃由 `CrashRecoveryContext` 接住
  （只在链接期间开着；没开时 lld 的致命错误直接 `_exit`，常驻进程跟着退出，2026-12-14 碰到的）、`canRunAgain` 是假时这个进程以后都起 lld 进程。
  写不进输出（最常见的是旧的 exe 还在跑：Windows 上不能覆盖、也挪不开，哪个 lld 都链不上）自己编的 lld 报普通的错误（fork 的补丁提交），进程内的 lld 接着用。lld 的库用工具链包里的（docs/toolchain.md 第 3 节：Windows 的包是 `--full-llvm` 的，带 lld 的静态库）。
  库里没编进 lld 时照旧起进程。热补丁以后可以换存档的补丁专用链接器（`patchlink_win32.c`、`patchlink_linux.c`、`pdb_win32.c`，链一个补丁约 10 ms）。

### 1.2 分层：平时改代码不重编工具链

| 层 | 是什么 | 多久变一次 |
|---|---|---|
| 工具链的库 | 上面那两个 DLL / `.so` | 升 llvm-mingw 版本时（碰 LLVM 的那几个文件跟着改几处） |
| 编译器里碰 LLVM / clang 的部分 | 生成 IR 和调试信息、读 C 头文件、进程内编 C、优化和出目标文件 | 偶尔；LLVM / clang 的头文件重，一个文件编 10～13 s，用预编译头 |
| 编译器的其余部分和常驻进程 | 前端、调度、缓存、测试、打包、lint、LSP | 经常；不引 LLVM IR / clang 的头文件，几秒编完 |

- 整个编译器都是 C++（用户 2026-12-09 定）。把 LLVM IR / clang 的头文件关在后端那几个文件里是自己定的：前端改得最勤，不该每次背十几秒的头文件；
  `llvm/ADT`、`llvm/Support` 里的容器和工具轻，哪里都能用（第 5 节）。
- `basalt` 换了以后，命令行连上常驻进程发现版本不一样就让它重起；磁盘上的缓存都留着，只有内存里的预编译开头要重建。

### 1.3 常驻进程管什么

- 一个进程（就是 LSP 那个）管：构建（进程内编、线程并行、按内容缓存、预编译开头放内存）、测试、热重载（看文件变化、编补丁、装进去）、打包、lint 和格式化、LSP、MCP。
- 命令行（`basalt build` / `test` / `run` …）连它；它没在跑，命令行就在自己的进程里一次性跑同一套代码（CI、干净构建走这条），结果要和常驻时一样。
- 时间、内存的数字是方向（用户定的不卡死）：挑合适的做，不为数字丢掉可读的产物、调试、稳定这些。
- 现在做到哪（第九批）：先有了 `basalt lsp`（现在在 `selfhost/ide/`）——编辑器里打开的文件放内存（`Sources` 的 overlay），改了在后台线程把它当入口整个程序重新查一遍
  （检查时顺手记 `CodeIndex`：表达式的类型、名字用到的地方 → 声明），发诊断；悬停、跳转、引用、改名、语义着色、大纲、格式化查最近一次的结果；
  补全把光标处的半个名字换成探针、在请求里当场再查一遍（要的是现在的文字，等不了后台）；存盘后在后台按 release 档优化一遍收优化备注。
  语义着色（第十二批补全）：用到的地方和声明都着色，声明另记一份（`CodeIndex::decls`，不进引用，免得找引用、改名多出一份），没用到的声明也着色，
  import 的路径（`std.core.io`）每一段都是指到那个模块文件的引用（找得到的跳过去、悬停显示模块的文档；`std` 这样只是名字的一段只着色），代码里的模块名也指到模块文件；
  索引补全（第十三批，用户 2026-12-11 在 CLion 里看到 std/core 跳转、着色不全后要系统地修；做法自己定的）：
  - **没人实例化的泛型**（类型构造器、泛型函数、泛型方法、类型函数）：泛型的体按实例查，一个实例都没有的从来没查过。索引或补全开着时（只有 LSP），
    `check()` 查完以后给根包里这样的各造一个**占位的实例**（`Checker::instantiate_unused`）：类型参数和推断变量是没有字段的结构体（显示成参数名 `K`），
    编译期的整数给 1、布尔 false、枚举第一个成员、字符串空串；有实例但有方法在哪个实例上都没定过签名的（泛型类型的方法用到才查）也造一个、把方法都定下来。
    照 rust-analyzer 拿占位类型查泛型体；basalt 的泛型不写约束，用到 `K` 的方法、运算必然报错，这些实例报的错都丢掉、只要索引。
  - **编译期不走的代码**（`if (builtin.os == .windows)` 的另一支、`comptime` 条件、编译期定了的 `and` / `or` 的右边、一遍都不转的 反射循环、出错的内建的实参）：
    LSP 里**试查**一遍（`shadow_check` / `shadow_expr`）：按运行时的分支查（改不了 comptime var）、报的错和造的 lambda、局部变量都去掉；
    试查时排进来的函数体（那支里造的实例的方法）之后查时也是试查（`World::shadow_fns`）。
  - 类型参数 `T`、编译期参数 `n` 指到参数（`typeParameter` 的着色，悬停显示绑的是什么）；内建的成员（切片的 `len` / `ptr`、`#fields` 的项、`builtin.os`、
    原子内建的 `.acquire`）着色、能悬停、没有去处（MCP / 命令行的 `def` 说“built in”并给说明）；`builtin.` 后面能补全，成员的悬停带一句说明、
    类型（`builtin.Os`）把成员列出来——名字和说明只在 `resolve.bsl` 的 `builtin_members` 一张表里，报错里列的名字也从它来；`error.x` 跳到第一个写着它的错误集；经接口值调的方法跳到接口里的声明；类型别名、模板的名字着色。
  - 光标在**声明上**时悬停、跳转、找引用、改名和在用处一样（借一个指到它的引用；没人用的声明按 `decls` 给种类、签名和文档，跳到它自己）。
  - **没写类型的结构体**（`.{ .d, .how }`）的字段没有声明：取它的地方（`x.d`）跳到同一个函数里写这个样子的字面量上那个名字，
    几处写了一样的取前面最近的一处（`c.on(.{ .d }, |x, _| => x.d)` 就是同一句里的 `.d`；自己定的，12-23：界面库里每个事件回调都这么写，
    以前点不过去）。只看同一个函数：别的函数体改了这里不重查，指过去的位置会对不上（泛型函数里取实参的字段照旧没有去处）。
    简写 `.d` 是两样东西，照 TypeScript 的简写属性：跳转到变量 `d`，找引用给变量的用处加上取这个字段的地方，着字段的颜色，
    改名拆开（改变量成 `.d = 新名`，改字段成 `.新名 = d`）。`import ui.icons.{lucide}` 这样经 `pub import` 转出来的模块同别处的模块名，跳到它的文件。
  - 悬停时**展开类型**（用户 2026-12-13 提的，同 TS 悬停里的展开）：类型名上给它的轮廓——声明头、字段 / 枚举的成员 / 联合的变体（照源码，带类型和默认值）、方法的签名（超过 40 行截断，说还有几个）；变量、参数、字段上先给 `x: T`、文档，下面另起一块是它的类型（剥掉指针和可选）的轮廓。索引的引用记着值的类型的声明（`Ref.of_type`），轮廓按语法树现取。类型构造器（`const Hmac(H: type) = struct { … }`）也出轮廓。类型函数的调用（`Combobox(City){ … }`、`x: Pair(bool)`）在函数名上先给签名，下面是**这一次**造出来的类型的字段和方法（`Ref.made`，检查器算完这次调用时记在名字的引用上；声明上只有签名）。
  - 悬停的着色、跳转**和编辑器里一样**（用户 2026-12-14 要的，同 TS 的悬停：签名里的名字能点，不是悬停自己一套）：
    悬停的 Markdown 末尾附上链接引用定义 `[名字]: 声明的位置 "语义着色的种类 修饰…"`（Markdown 里不显示，VS Code 照旧），
    种类、修饰同语义着色，名字来自悬停的文字照着的源码（函数的签名；类型的声明头、字段、方法的签名）里用到的、声明的名字，
    加上悬停的名字自己。文字里写着的类型名都要点得开（用户 2026-12-23 要的）：推出来的类型源码里没写，从类型本身一层层取（实参、外层、
    匿名结构体的字段）；登记里没有的、几处同名分不清的，照写着它的地方按作用域找（`selfhost/ide/names.bsl`：索引不登记依赖包函数体里的用处）。
    从类型本身取来的名字为准（自己定的，12-23）：这个文件里另有同名的类型（自己写了个 `List`，变量是别的模块的 `List(u32)`）时不指过去；
    同一个声明一处说是结构体、一处说是函数（类型函数造的类型）不算分不清。值的类型是类型函数造的，底下列这一次造出来的字段和方法。
    行内提示（推出来的类型、参数名）也按段带上位置，Ctrl+单击能跳。`basalt dump links 文件` 把每个名字悬停一遍，列出还点不开的；`[basalt.declaration]` 是悬停的名字自己的声明。
    JetBrains 的插件自己做悬停（`BasaltDocumentation.kt`，平台的 LSP 悬停关掉：它把开头的代码块按词法着色当签名、不生成链接）：
    代码块先按词法着色，名字再按编辑器语义着色的同一个映射（`BasaltSemanticTokens`）取颜色；有去处的名字（编辑器里 Ctrl+单击能跳的）
    做成链接，点了在弹窗里看它的文档（前进后退），笔形按钮跳到声明。点到没打开的文件（std 里的类型）时，服务借一个把它当模块查过的分析来答。
  - 守住的：实参里带着 `<error>` 的不造实例（错报过了，造出来里面的错一层层放大：试查碰到过类型名几百 MB、停不下来），实参写出来超过 16 KB 报 S028；
    分析时编译器崩了（断言、空指针）由 `CrashRecoveryContext` 接住，这次分析算崩了、入口文件给一条 `internal` 诊断，服务接着跑（第 2.1 节）。
  - 同一个位置的登记分三等（2026-12-24，`sema/code_index.bsl`）：正式的（真查到的）> 试查的（编译期剪掉的分支为了着色试查一遍时记的，
    `CodeIndex.trial`）> 暂定的（猜的：占位实例里推不出类型的局部、类型不知道的字段名、还没定下实例的泛型调用的名字，`tentative`）。
    后两等先放着，全部查完后位置上没有更靠得住的才补上（`settle_tentative`），每一等里同一处只留头一份。原来试查的和正式的不分：
    `for f in #fields(T) { if (…f.type…) { const Item = ItemOf(f.type); … } }` 头一个字段不走这支时 `Item` 试查成了变量、先登记上，
    后面真走到那一转的“是个类型”记不上，声明和用处颜色不一样。
  - 占位实例里类型算不出的编译期参数（`comptime which: RelName(Sch, P)`，`Sch` 是占位的）也给一个占位值（类型是错误的）：名字认得，
    签名和体里写到它的地方照样着色、跳到参数；泛型函数的调用一进来先把被调的名字暂定登记到声明上，实例定不下来（编译期的实参算不出）
    名字也点得动。绑定的名字（泛型里的 `T`、`comptime n`）找声明时往类型函数里写的类型里面找：`fn Adapter(…) type { return struct
    { … fn save(self, P: type, …) … } }` 里 `P` 跳到 `save` 的参数，类型里的 `const` 也算。ORM 的 `query/run`（12 个文件、2.2 万个名字）：
    没着色的 104 → 15，有悬停但跳不了的 2490 → 1510。
  - 占位实例里推不出来的地方照样着色（都是暂定登记，r355）：推不出的局部（`const Child = S.Entity;`）、类型里算不出的常量写在类型的位置上
    （`List(Child)`、`Fn(Entity) $R`）；类型不知道的字面量（`Wrap(S.Rows){ .inner = …, .cols }`）的字段名；前面出了错、后面不查的那一段
    （`a.len + index.len()` 左边是错的时的右边、调不成的调用的实参）LSP 时照样试查——`body.bsl` 的 `skip_expr`。
    r359 又补三处：类型构造器前面的实参出了错、后面的类型实参照样解析（`HashMap(FieldType(Row, key), Row)` 的后一个 `Row`）；
    底下的值推不出类型的切片的两头（`text[start..i]`，同下标）；编译期的 `switch` 当值时剪掉的分支照结果的类型试查（`.float => .float`
    的后一个 `.float`）。
  - 试查里头一次造出来的泛型实例的方法只标了“等用到了再查”（`body.bsl` 的 `drop_trial`）、不排队；没人真调它时，“没人调的方法也查
    一遍”（`code_index.bsl` 的 `force_members`）拿到的是缓存里的同一个函数，要在那里把它排上（`reach.want`，2026-12-24）。原来这种方法的体
    一直不查、里面的名字没有颜色：`Set(K).iter`、`SetIter(K).next`——别处编译期走不到的那支里遍历过一次集合，只在打开整个包时才缺，
    单独打开那个文件是全的。修完编译器后端 + 标准库那组 56755 个名字、ORM 的 `query/run` 21655 个名字着色都全了。
  - 一趟分析查的是文档的哪一版，和“文字交给会话、开始分析”在会话的同一把锁里定下来（`servers/lsp.bsl` 的 `begin_latest`，2026-12-24）。
    原来文字是进 `reanalyze` 时取的，交给会话和开始分开两次拿锁：打开时在别的线程查的那一趟手里是旧一版的文字，它交给会话的那一下夹在后台线程
    “交新的”和“开始”之间时，后台那一趟查的是旧文字、却按新版本号装上，之后的请求以为分析是新的、一直答旧的。转接层重启后回放
    `didOpen` + `didChange` 最容易碰上（文档大纲少了后来加的函数）：GitHub 的 linux-x64 上偶发，WSL 里把 `tools/check/relay.py` 连跑 20 遍出 3 遍。
  - 着色的兜底（2026-12-24，自己定的）：解析器把每个 `.名字`（枚举字面量、属性的实参）和字面量里 `.名字 =` 的名字的位置记在模块上
    （`ast.Module` 的 `members`、`init_names`），着色时排在索引登记的后面、同一处有登记的就让给它：类型算不出来的、编译期走不到的
    那支里的也有颜色（照写法就是枚举成员、字段；悬停和跳转没有）。参数上 `@like(Q.Target)` 里的类型平时到调用处给了 `.{ … }` 才解析，
    做索引时在签名里照实例的绑定解析一遍。ORM 的 `query/run` 两万多个名字着色全了。
  - 值直接代进用处的常量（没写类型的 `const n = 23`、只在编译期有的、里面放着类型的结构体常量）HIR 里没有“读全局”，用处单独登记，
    登记在名字上（`lib.major` 里的 `major`）：登记在整个 `lib.major` 上会和 `lib` 的着色撞在同一个开头，名字就没颜色了（2026-12-24）。
  - SQL 查询里不当代码查的地方（2026-12-24，用户截图问“为什么有的没有颜色”）：条件、排序的 lambda 直接翻成列，名字要翻译器
    自己登记。补上的：分组以后聚合的 lambda 的参数（`g.avg(|t, b, c, d| => b.star)` 里没用到的 t、c、d 以前不登记）、
    列上的内置方法（`contains`、`trim`、`replace`……指到 std 的那个函数）、SQL 里用不到的实参（分配器：照普通的表达式查一遍）、
    多列的分组键 `g.key.a`、`s.len`、日期的一部分、`fmt.alloc_print`、嵌套查询后面的 `.first()` / `.at(i)` / `.take(n)`、
    关系上的 `.group_join()`；链最外面的修饰和出口（`db.from(T).take(1)`、`.to_list()`）接回去的调用是直接查的、没经过统一的
    登记，也补上。JSON 数组取一项后面的字段（`t.items[0].name`）、接在日期加减后面的方法（r385）。ORM 的两个大测试文件 28082 个名字里没颜色的从 316 个到 0。
  - 转到实现（2026-12-24）：接口按结构满足、没有 impl 的写法，谁实现了它要全部查完才知道——收尾时（占位实例都查过以后）
    `code_index.index_impls` 把“接口的名字 ← 类型的名字”“接口里的方法 ← 类型里的方法”记进索引。接口取程序里解析过、至少要
    一个方法的（全是默认实现的谁都满足，不列）；类型取打开的这个包里声明的和它们的泛型实例；先只比方法的名字，对得上的才真查
    签名。查询 `queries.implementations` 光标在声明处、用处都行；给代理的 `references`（MCP 和命令行）在接口、接口的方法上
    另外列出 `implemented by:`。
  - 量法：`python tools/check/lsp_coverage.py std/core std/jsonrpc` 按编辑器的请求逐个名字问着色、悬停、跳转、文档（跳到的声明上面有注释的，悬停要带上）、找引用；
    `--dump 目录` 把每个名字得到的结果（着色的种类、有没有悬停、跳到哪）写下来，改动前后各导一次、拿 `diff -r` 比哪些名字变了。
  - 打开会不会出事另有 `python tools/check/lsp_open.py <仓库>`：每个文件照编辑器的做法打开、把一打开就问的问一遍，服务退了、超时、报了诊断的列出来
    （2026-12-23：界面库一个文件一打开就栈溢出，是给泛型造占位实例时才走到的路，命令行 check 查不出来；改了检查器以后拿界面库、ORM、驱动扫一遍，一两分钟）。
    std/core + std/jsonrpc（52 个文件、约 3.3 万个名字）：修之前着色 85.7%、声明上的悬停和跳转都没有；修完见 plan.md "工具"那一行。剩下的主要是
    占位类型上的方法（`it.next()`，`it: *$I`：不实例化不知道是哪个方法，同 Zig）；
  修饰是 `declaration` / `readonly` / `constant`（`constant` 是模块里的 const，同 rust-analyzer 的自定义修饰）：JetBrains 插件照 C++ / C# 的习惯，
  常量单独一个颜色，const 的局部变量和别的局部变量一个颜色。
  崩了重起：编辑器的 LSP 客户端自己重起崩掉的服务（vscode-languageclient 默认 3 分钟内重起 5 次，JetBrains 的平台 LSP 同样），状态都在编辑器那边，重起不丢东西。
- `basalt mcp`（`selfhost/ide/servers/mcp.bsl`）：给 AI 代理的 MCP，标准输入输出上一行一条 JSON-RPC（`claude mcp add basalt -- basalt mcp` 这类登记）。
  2026-12-22（用户：“以后你应该自己想办法更新而不是我去点”；做法自己定的）：客户端整个会话只起一次服务器，编译器重编以后连着的还是旧的、新语法全误报。
  现在小客户端夹在中间一条一条地转，`mcp` 和 `lsp` 都是（`driver/daemon/relay.bsl`）：每两秒看一次 `basalt-core` 的改动时间，换了就在手上没活、没开调试会话时
  起新的、重放 `initialize`。mcp 换好发 `notifications/tools/list_changed`；lsp 换以前用 `basalt/openDocuments` 要开着的文档（没存盘的也在），在新的里打开，
  再请编辑器刷新着色、诊断、行内提示。mcp 的崩了给没答完的回错误、下一个请求再起。
  lsp 的崩了也自己重起（2026-12-23，自己定的：CLion 看到服务退了只显示“已终止”、不会重起，要人去点）：没答完的请求回错误，两秒内起新的，
  开着的文档照小客户端记下的重放——上一次交出来的那份，加上之后的 didOpen / didChange / didClose 原样再发一遍（不在小客户端里解析、套改动；
  记到 512 条或 8 MB 就趁空闲再要一份、从头记）。重起的半分钟内又崩（一打开就崩的）就退出。`tools/check/relay.py` 核对这几样。
  命令行、MCP 的 build / run / test 处理一份 basalt 检出（工作树）里的文件时，std 和运行时用那一份的（`main.bsl` 的 `use_own_checkout`）；写明了 `BASALT_HOME` 的照写的。
  工具：check（一行一个诊断，带提示和机器改法）、types（一段行里每个名字的类型、没写类型的变量推出来的）、definition / references（**按名字和行**，代理不用数列）、
  symbols、rename（直接改文件，或者只列出）、actions（一段上的快速修复和重构，同编辑器的灯泡：加文档、抽成常量、诊断带的改法、允许这条警告；
  列出每处改动，给编号就套上写回）、complete（光标处的补全）、build / run / test（输出和退出码，120 秒超时）、explain、format、fix；
  2026-12-14（用户要参考成熟语言的代理工具，照 gopls 的 MCP 加的）：search（按名字找声明，一样的、开头对上的、含着的、模糊的依次排）、
  context（这个文件用到的、在同一个包别的模块里声明的名字，按文件分组、写明怎么看得见的——同文件夹的 pub 不用 import，光看这个文件看不出来）、
  api（一个模块对外的接口：pub import 转出的、签名、字段和 pub 的方法，带文档的第一句；收 std 的模块名或者路径，`commands/docgen.bsl` 的 module_outline），
  initialize 回一段 instructions（读代码、改代码各按什么顺序用哪些工具，同 gopls 的那份）。结果是紧凑的文字、`文件:行:列`，
  工作目录下面的路径写成相对的，超过 200 行 / 24 KB 只说还有多少、怎么收窄。分析和查询和 LSP 共用（`ide/queries.bsl`）；服务器留着最近用过的两份分析
  （`Tools.live`），下一次调用按磁盘上改了的文件增量更新，没改的不重查。
  2026-12-17（用户要的：完善 MCP、参考 nat，在这个项目里用它）：check / symbols 收 `files` 一次查几个文件，definition / references 收 `at`
  一次答同一个文件里的几个位置（只分析一次）；加了调试工具 debug_start / debug_step / debug_eval / debug_view / debug_breakpoints / debug_stop
  （`selfhost/ide/servers/mcp_debug.bsl`，参数和显示照 nat 的那一套）：套在 std.diag 的调试器命令行外面，basalt 自己的调试器、不要 LLDB；
  program 给 .bsl 时先编调试档；断点写 `main.bsl:12`、函数名，后面可以跟 ` if x >= 2`；每次停下给停的地方、调用栈、源码、局部变量和程序的新输出。
  调试器要求起进程和等事件是同一个线程，MCP 的调用是并发的：会话放在专用线程里，调用把命令投过去、等它做完（排队，一次一份）；
  程序的输出经管道由另一个线程读进缓冲（只留前 64 KiB）。项目级的登记在仓库根的 `.mcp.json`（`build\win-debug\basalt.exe mcp`：Windows 起程序时带正斜杠的相对路径不按工作目录找，写反斜杠；
  用这份仓库编出来的编译器和 std；重编时正在跑的 exe 先改名挪开，不挡构建）。
  2026-12-23（用户要的：读写搜索的工具，命令行也要）：read / edit / grep（`selfhost/ide/servers/mcp_files.bsl`，做法自己定的）。和通用的读写工具不一样的是认得声明：
  read 按名字读声明（`Form.render`、只写 `render`、测试的名字），带上面的文档注释，一次几个声明、几个文件，长文件不说读哪时只给大纲（每个声明的行范围）；
  edit 按文本换（old 只能有一处，`symbol` 把范围收到一个声明里），或者整个换掉 / 删掉一个声明、插在它前后，一次调用的几处要么都做要么都不做，
  写完自己 check 改过的文件，保留 CRLF 和 BOM；grep 按文本或正则找，每处写出在哪个声明里，`only` 只要代码里的、注释里的或者字符串里的。
  声明从语法树上找、不查类型（文件有错时照样能用）；symbols 的大纲也改成这一份，类型函数 return 的结构体的成员也列出来（api 同样）。
  search 的结果按字的先后凑巧对上的（`id` 对 `width`）只在没有更像的时才列，同一个包的排在标准库前面。
  **MCP 比命令行快得多**（2026-12-23 在界面库上量的，调试档的编译器，各跑三到五次取最快）：read 一个声明、symbols、edit 试运行是 1～4 ms 对 105～185 ms，
  grep 整个 kit（61 个文件）44 ms 对 235 ms，check 一个文件 58 ms 对 1.5 s，definition 80 ms 对 2.0 s。差在两处：命令行每次起一个进程
  （这台机器上空进程 90 ms，basalt-core 带着 basalt.dll 和 libLLVM 的 220 MB 是 205 ms，经启动器再加 90 ms），而且每次从头分析；
  MCP 的进程常驻、分析留着。所以代理优先用 MCP，命令行给脚本和没接 MCP 的地方用。
  命令行经常驻进程跑时也留着分析（`mcp.bsl` 的 process_live，整个进程一份，BASALT_HOME 换了就放掉）：第二条命令起不必从头查，剩下的就是起进程的时间。
  同一天装好以后在界面库上量的（启动器 + 常驻进程，第二次起、最快 / 中位）：read 一个声明 76 / 95 ms、grep 整个 kit 101 / 114 ms、edit 试运行 79 / 84 ms、
  check 一个文件 140 / 161 ms（不经常驻进程 1.5 s）、definition 138 / 151 ms（2.0 s）；头一次（分析还没有）check 1.9 s、definition 1.5 s。
  read / grep / edit / search / context / api 也交给常驻进程了（原来每次起一个带 220 MB 动态库的 basalt-core；`edit --json=-` 读标准输入的照旧自己跑）。
  用下来改的：grep 能给几个路径、`a\|b` 是几个里对上一个、字段和枚举成员的行算在它的类型上；read 一次能给几个文件；实参写错只打这一个命令的用法。
- **同样的工具也是命令行**（用户 2026-12-14 要的：编辑、重构、类型、LSP 这些给代理直接调）：`basalt def | refs FILE:LINE[:COL] NAME`、`basalt types FILE:LINE[-LINE]`、
  `basalt symbols FILE`、`basalt rename FILE:LINE[:COL] NAME NEW [--dry-run]`、`basalt actions FILE:LINE[:COL][-LINE[:COL]] [--apply=N]`、`basalt complete FILE:LINE:COL`、
  `basalt search FILE QUERY`、`basalt context FILE [--all]`、`basalt api MODULE`、
  `basalt read FILE[:LINE[-LINE]] [SYMBOL…]`、`basalt grep PATTERN [PATH] [--regex] [--ignore-case] [--only=code|comments|strings] [--glob=…] [--context=N] [--files]`、
  `basalt edit FILE --old=… --new=… [--symbol=NAME] [--all]`（多处改动、带换行的文字用 `basalt edit --json=文件`，`-` 是标准输入，内容同 MCP 的实参）；
  和 MCP 是同一套实现（类型化的实参进、一行一行的文字出，输出一样；命令行不限行数），出错的退出码是 1，交给常驻进程跑。位置的写法自己定的：
  同编译器报错的 `文件:行:列`，一段是 `-行[:列]` 接在后面（文件名里的 `:`、`-` 从后往前认）。LSP 的代码操作也改成先出字节偏移的改动（`queries.changes`），
  编辑器那边再换成协议的写法，三处共用。
- **命令行连常驻进程**（用户 2026-12-13 定，取代 12-10 的“推迟”）：`basalt` 是约 0.3 MB 的小客户端（`selfhost/driver/daemon/client.bsl`），
  编译器本体叫 `basalt-core`；一次性的命令（build / run / test / check / bench / fmt / fix / doc / explain / env / clean，给代理的 def / refs / types / symbols / rename / actions / complete）交给常驻的 `basalt-core daemon`，
  没在跑就自己起一个（后台进程，`process.spawn_detached`），闲 10 分钟自己退；`BASALT_DAEMON=0` 或 CI 环境（`CI` 有值）不用它、直接起 `basalt-core`，
  交互的、要终端的、跑很久的（lsp、mcp、debug、fuzz、`run --hot`、test-cases）也直接起。
  - 为什么拆成小客户端：Windows 上建进程时对 exe 的检查和文件大小成正比（同一个程序 0.3 MB 起来 56 ms、尾部垫到 5.3 MB 要 177 ms，
    约 22 ms/MB；Defender 和智能应用控制都关着，应该是火绒的启动扫描，信任区不管这一步；2026-12-13 量的）——5.6 MB 的编译器光起进程就要 ~0.18 s。
  - 协议（`selfhost/driver/daemon/protocol.bsl`）：本地套接字（AF_UNIX，`io.LocalStream`）上一帧帧传，客户端发当前目录、全部环境变量、参数，
    常驻进程回输出和退出码；套接字按 `basalt-core` 的路径、大小、修改时间和协议版本起名（编译器重编了就是另一个常驻进程），
    放在只有自己进得去的目录（Windows 是主目录的 `.basalt\daemon`、`$XDG_RUNTIME_DIR/basalt`、`~/.cache/basalt/daemon`）。
    Windows 上不放 AppData：这台机器上 Local、Roaming、Temp 里的套接字都能监听、一连就报 WSAEINVAL，每条命令白等约 6 秒（2026-12-22 量的，换到主目录 0.4 秒；原因没查清）。
    起了也连不上的十分钟里不再等，直接在客户端这边跑；常驻进程起来时清掉同一个文件夹里没人听的套接字文件。
  - 常驻进程（`selfhost/driver/daemon/server.bsl`）一次处理一个请求：换到客户端的当前目录和环境变量，输出经运行时的钩子（`io.redirect_output`）转给客户端，
    跑和命令行里一样的 `run_command`；run / test / bench 编好的程序请客户端跑（`protocol.run_program`，终端、标准输入、Ctrl+C 都在客户端那边）。
    LLVM 载一次留着。常驻进程半路没了，客户端在本地起 `basalt-core` 把这条命令跑一遍（程序已经跑过的不再跑）。
    一次请求里再起的 basalt（测试程序、工作区的成员、`run` 跑的程序里又调 basalt）在本地直接跑：常驻进程处理请求时把自己的
    `BASALT_DAEMON` 设成 0，子进程和请客户端跑的程序都带着它（不然内层去连正等着外层做完的常驻进程，就卡住了；selfhost 的 MCP 测试撞上过）。
  - 常驻进程里的缓存：文件系统的结果（读文件、stat、列目录，`io.FileCache`）和解析的结果（`load.ParseCache`：文字没变就用上次的语法树，
    语法树解析完不再改、检查器另外生成 HIR）都按文件记下，换下来的旧内容等一次请求做完才放。读包时监视每个包的目录（`io.Watcher`，连子目录）：
    目录下没有变化通知就不再碰文件系统，有变化（含溢出）就把这个目录的代数加一、条目重新 stat（粒度是整个目录，自己定的）。
    通知是异步来的：存盘到常驻进程收到请求之间隔着起客户端的进程（几十毫秒），够了；没做 watchman 那样往目录里写 cookie 文件等通知的同步。
    整个程序没变时不再一个个 stat 上次的目标文件（要重链时才查）。外部包（依赖、用户程序里的 std）的警告最后都丢掉，
    检查时不再为它们遍历语法树算没用的 import、文档注释、`@allow`（命令行里直接跑也省）。
    量过（2026-12-13，Windows，打印一行的小程序）：没改再 build 直接跑 `basalt-core` 0.35 → 0.32 s、经常驻进程 0.12 s，
    没改再 run 0.39 → 0.16 s，改一行再 run 0.74 → 0.47 s；常驻时没改的 build 里客户端来回 70 ms（起 cmd 也要 63 ms）、读包 72 → 3 ms、检查 48 → 35 ms。
    Windows 上 stat 一个文件 0.3～0.4 ms、读一个 0.6～0.7 ms（杀毒软件的文件过滤；正常是十几微秒），读包的时间大半花在这上面；
    Linux 上读包也要 54 ms（大头是解析，语法树缓存省掉）。还没做：整个程序没变时跳过检查（检查之后的导出头文件、包里的 C 都要用检查的结果，要一起记下）。
    2026-12-14 再量（这台 36 核的机器，打印一行的 hello 和 38 行读 JSON 的小程序差不多）：Windows 改一行再编 0.35 → 0.24 s、
    常驻进程起着、输出目录是新的 build 0.80 → 0.47 s；Linux 改一行再编约 0.08 s、新输出目录约 0.31 s。拆开看（`--time-trace`、VTune 的 threading 分析）的三处：
    ① 各模块并行出目标文件时 Windows 卡在 `PassRegistry` 的读锁上（搭代码生成的管线每加一个 pass 查一次）：LLVM 的 `SmartRWMutex` 是 `std::shared_mutex`，
    llvm-mingw 的 libc++ 里读也要独占内部的互斥锁，36 个线程阻塞 1.2 万次。自己编的 libLLVM 打补丁改用 SRWLOCK（fork 的补丁提交）：阻塞没了，整体只省约 50 ms；
    Linux（libstdc++ 的 `pthread_rwlock`）、macOS（LLVM 自己用 `pthread_rwlock`）本来就不争。② 新的输出目录第一次链接要起一次 `clang -###` 算 lld 的命令
    （Windows 0.19 s、Linux 0.3 s；以前键里有 exe 的路径，`test-cases` 每个用例都要算一次）：算的时候 exe 用替身，命令缓存在用户的缓存目录、所有项目共用。
    ③ Windows 的 lld 慢在文件操作：先试建一次输出探测能不能写（33 ms）、按内存映射写 exe 和 PDB 再改名（约 65 ms）。自己编的 lld 打补丁去掉探测
    （同上游 ELF 端的 llvm/llvm-project#222831）、Windows 上在内存里组好一次写出（`0002`、`0003`），链接 0.23～0.4 → 0.12 s
    （只量写文件：44 KB 的 exe 默认的写法 16.6 ms、直接写 1.2 ms，贵的是临时文件 + 改名那套）。目标文件被别的程序以“允许删除、不允许写”开着
    （调试器读 PDB、杀毒软件扫描）时直接写打不开，退回临时文件 + 改名（和默认的写法一样能替换掉）。
    还剩的：Windows 上各模块出目标文件每个三十来毫秒，代码生成本身只占一两毫秒（VTune：整个构建 1.3 s CPU，工作线程各几十毫秒），其余是并行写进缓存时
    在内核里排队——这台机器建一个 40 KB 的文件 1.5 ms、写临时文件再改名 3.4 ms，99 个 36 个线程同时写也要 0.26 s（8 个线程 0.18 s；装着火绒的文件过滤驱动）。
    `--jobs=8` 比 36 个线程快约 50 ms；写缓存的办法（少建文件、不改名）和默认的线程数还没定。产物：hello 的 exe Windows 41 KB（调试信息在旁边的 pdb）、Linux 约 510 KB（调试信息在里面，strip 后 116 KB），都只依赖系统的库。
  - 种子只放编译器本体（`tools/toolchain/seed.ps1` / `seed.sh` 把 `basalt-core` 拷成种子的 `basalt`）：种子只拿来编第一级。
- 还没做：读 C 头文件的预编译开头（用到 `windows.h` 这样的大头文件的包才要；翻译的结果缓存做了，放全局的缓存目录）、MCP 的调用之间复用分析。

### 1.4 增量检查（用户 2026-12-21 定做）

编辑器里改一个文件，多数时候只动了函数体：在上一次查完的 World 上只重查变了的那几个函数（`selfhost/front/sema/update.bsl`），别的照旧整个重查。

- **什么时候走得通**：新旧两份文字去掉函数体以后记号一个不差（签名、类型、import、全局变量都没变；空白、空行、注释可以变），也没用到编译器要另读模块的写法（第一次用 `#hash`、`d64`……）。
  函数的体被别处借走过的退回整个重查：编译期跑过（结果可能进了类型）、贴进调用处（收插值、带回调的）、类型函数、`@target` 的多版本；别处的错指进这个体里的也是。
- **怎么换**：新文字解析一遍，声明的节点留在原来的地址、内容换成新的（泛型的实例按声明的地址认，HIR、符号都指着它们）。所以编辑器里开着的文件语法树单独一份，不和别的分析共用。
  索引、诊断、符号、类型上的位置按改动前后的长度差平移，变了的体里的去掉、重查时重新登记。函数里的局部类型换个名字（实例按名字认，不然会拿到上一版的）。
- **补全**在同一份分析上探：光标处的名字换成探针、重查光标所在的函数，再换回来（原来每补全一次整个程序查一到两遍）。
  光标不在普通的函数体里时（签名、字段的类型、顶层的常量、泛型和类型函数的体）这条路走不了，要另起一份分析：它只查探针所在的
  那个文件（声明、类型的成员、函数体、顶层的 comptime 块、没人实例化的泛型的占位实例），别的文件只解析用到的那些；
  探到了就停，没探到（光标在起名字的地方）也到此为止、不再查别的文件（自己定的：只有别的文件带出来的实例才走到的编译期
  分支里补不出语义的名字，换来的是不再每次白查整个包）。界面库的 `kit/table/table.bsl`（1400 行，包整个查一遍约 2 秒）
  按 `lsp_bench.py` 取的 60 个位置：补全 p95 1.71 秒 → 0.30 秒、最慢 1.88 → 0.32 秒（2026-12-24，r397）。
  字面量里的字段名也补：`T{ .字段 = … }`、`.{ .字段 }` 给结构体还没写的字段，联合给带载荷的变体，`@flags` 的枚举给成员。
  函数外面的（全局常量的初值）还要整个查，探到就停。补一个 `;` 再试只在语法真的坏了时做。`import` 的路径只列目录、看语法树，不查（`selfhost/ide/import_paths.bsl`）。
- **兜底**：停手 1.5 s 后在后台整个查一遍换上。增量不管的只有它：别的函数里跟着这个函数的错误种类走的（S021）、看全程序的 S117、只有旧的体才用到的泛型实例。
- **读写**：请求查一份分析时拿它的读锁，就地改拿写锁（`Analysis.lock`）。
- **对拍**：`basalt dump edits 文件 [几个函数]` 在每个函数体里加一句、写错一个名字、删一行再改回来，每一步拿增量的和从头查的逐条比（诊断、引用连同悬停的话、声明、提示）。
  动检查器里会记状态的地方以后跑它。

### 1.5 语言服务的内存（2026-12-21，用户截图：四个窗口的语言服务一共占 11 GB，实际申请 20 多 GB）

| 原因 | 改法 | 一份分析（`selfhost/front` 为根） |
|---|---|---|
| arena 每次翻倍要新块，最后一块平均空一半（Windows 上申请了就算占用） | 一块到 4 MB 为止（`std.core.mem.Arena`） | 三处合起来 734 → 328 MB |
| 索引的列表放在 arena 里，扩容时旧的一份放不掉 | 放在能真正释放的堆上 | |
| 打开一个文件要等整个包查完才有着色（ORM 仓库 8～10 秒；一次开 5 个文件都等到 10.4 秒），读消息也停着 | 在别的线程先只查这一个文件（包里别的文件像依赖包那样用到才查）装上，整个包的查完再换掉；找引用、改名等整个包的 | 5 个文件 1.1～3.6 秒都有着色，内容一样；内存峰值 2.36 → 2.74 GB |
| 依赖包的 test 块也查 | 只查打开的这个包的 | 整个包 9.4 → 8.5 秒 |
| std 和下载的包的函数体里每个名字、每个泛型实例都登记 | 体里的不登记（没人问：打开那个文件时它的包是根）；声明和签名照记 | |
| 磁盘上一有变化，开着的每个文件各重查一份整个包、各留一份 | 同一个包只查一份，换掉所有开着的文件的旧的 | 开几个文件都是一份 |
| 切走的窗口、文件一直占着 | 5 分钟没人查的放掉，再看时重查（一两秒）；磁盘变化不把它们拉起来 | 闲着时不占 |

**又量了一次**（2026-12-22，自己发现的：`basalt-query/tests/java_query_test.bsl`，2700 行、泛型实例极多；`tools/check/lsp_bench.py --file`）：

| | 之前 | 之后 | 怎么改的 |
|---|---|---|---|
| 常驻内存 | 18.6 GB | 约 4 GB | 编译期求值的草稿算完就还；实例的键先在临时区拼、查不到才留；登记去重；补全不再另查整个程序 |
| 引用的条数 | 221 万 | 14 万 | 泛型的每个实例都查一遍体，同一处只留第一次登记的 |
| 悬停 / 跳转 / 引用 | 62 / 29 / 75 ms | 5 / 2 / 4 ms | 同上（都是从头扫一遍引用） |
| 补全 p95 / 最慢 | 6.7 / 13.5 s | 0.14 / 0.7 s | 见 1.4 节的补全 |
| 函数外加一行再悬停 | 7.9 s | 0.23 s | 见 1.4 节“什么时候走得通” |
| 从头查一遍 | 7.2 s / 3.4 GB | 5.6 s / 1.3 GB | 上面几条，加上 S117 的错误来源每个函数只走一遍 |

不同的包各有一份（查 `driver` 的那份里 `front` 是依赖包，只查用到的函数）：几个包合成一份的话改一处声明要整个重查，没有做。
- **优化备注只给不太大的程序收**（2026-12-23）：收一次要把整个程序按 release 编一遍，函数超过 6000 个的不收
  （ORM 的一个测试文件要一分半钟、多占 2 GB；`lsp.bsl` 的 `remark_max_functions`）。
- **没有尽头的分析**（2026-12-22 出过：两个语言服务涨到 160 GB）：给没人用的泛型造占位实例时，方法又返回同一个类型函数更大的实例
  （`Bound(Q)` 里 `fn paged(self) Bound(Paged(Q))`），一个套一个停不下来。现在只展开占位实例自己；另外给这几轮一个预算
  （2 万个函数体，加上真正查过的两倍），用完就不再猜——少几处着色和悬停，不会拖垮机器（`checker.bsl` 的 `guesses_left`）。

## 2. 验证（2026-12-09，`spikes/inproc_clang.cpp`）

验证程序（`spikes/`）2026-12-17 整理仓库时删了，提交 8c1df662 里还有；结论和数字都记在这里。

Windows：这台机器（Xeon E5-2686 v4，36 个逻辑核），llvm-mingw 20261202（LLVM 23.1.7）；Linux：WSL 的 Debian 13，apt.llvm.org 的 LLVM 23.1.8。都是 `-O0 -g`。

| 做什么 | Windows | Linux |
|---|---|---|
| hello.c（十几行），进程内 | 42～44 ms | 17～20 ms |
| big.c（3605 行，照生成的 C 的样子造的），每次起 clang 进程 | 400～458 ms | — |
| big.c，进程内 | 248～291 ms | 336～440 ms |
| 头文件重的两行（Windows `windows.h`，Linux 14 个系统头文件），每次起进程 / 进程内 | 813～855 / 672～755 ms | — / 50～83 ms |
| 同上，用内存里的预编译开头 | **72～83 ms**（建一次 0.95～1.1 s） | **6～7 ms**（建一次约 80 ms） |
| big.c 并行，8 / 32 个线程，每个摊下来 | 36～37 / 16～20 ms | 47 / 19～21 ms |
| 预编译开头，8 个线程共用一份，每个摊下来 | 11.5～11.8 ms | 1.1～1.2 ms |
| 热重载整条路：存盘 → 进程内编 → 链成 DLL / `.so` → 装进在跑的进程 → 调到新代码 | 433～456 ms（编 77～100、链 344～383、装 1～4） | 50～83 ms（编 7～12、链 42～74、装 0.2） |
| 长跑 300 次混着编，内存 | 稳在约 40 MB | 稳在约 23 MB |

- 产物链接、运行都对，带 CodeView / DWARF，lld 出的 PDB 里有这个模块；并行编的产物逐字节一样（哈希比过）。
- 热重载那行的链接还是起 clang driver + lld 两个进程；换成补丁专用链接器（约 10 ms），Windows 整条路估计约 0.1 s（推算，没实测）。
- 一个函数一个小文件、带预编译开头时，编补丁本身在 Windows 约 80 ms、Linux 约 10 ms：预编译开头是常驻进程最值的一项。
- Windows 的热重载慢在两处，都不是编译本身慢：
  - 头文件：`windows.h` + `stdio.h` 预处理完 91,900 行 / 4.0 MB，Linux 那 14 个头文件 6,515 行 / 177 KB（行数约 14 倍、字节约 23 倍）；
    用预编译开头时 72～83 对 6～7 ms，大致成正比。同一个 big.c Windows 反倒快。
  - 链接：慢在起进程。PowerShell 里量的（PowerShell 起进程本身约 50 ms）：Windows `cmd /c exit` 约 50、`clang --version` 约 115、`ld.lld --version` 约 185、
    driver 链 DLL 约 390、直接调 lld 链约 255 ms；Linux `true` 约 4、`clang --version` 约 30、`ld.lld --version` 约 20、driver 链约 55、直接链约 25 ms。
    llvm-mingw 的 `clang.exe` 是个启动器，再起 `clang-23.exe`；它和 `ld.lld.exe` 都要装 74 MB 的 `libLLVM-23.dll`（clang 还要 47 MB 的 `libclang-cpp.dll`），
    这样一个进程 Windows 起一次 100 多 ms（装 DLL、重定位、静态构造；推测，没做性能分析），Linux 20～30 ms。链接本身 Windows 约 70 ms
    （mingw 的 DLL 要带 `dllcrt2.o`、crtbegin / end 和 mingwex、msvcrt、kernel32 这些导入库），Linux 约 20 ms。Defender 的实时保护是关的，不是它。
  - 常驻进程里两样都去掉了：进程内编，补丁用补丁专用链接器（约 10 ms）。Windows 剩下编（不引 `windows.h` 的 basalt 代码几 ms）+ 约 10 ms 链接 + 约 3 ms 装。
- hello.c 这样的小文件 Windows 进程内也要 40 ms 上下（Linux 不到 20 ms），固定开销大，没细查（可能是文件系统和分配器），做的时候用性能分析工具看一遍。

照做的几条（踩过的）：
1. driver 给 cc1 的参数里有 `-disable-free`（`FrontendOpts` 和 `CodeGenOpts` 各一个开关）：一次性进程靠退出回收内存，故意不释放。常驻时**两个都关**，
   不然每编一次漏 0.2～3.5 MB（实测，对照组 `--keep-disable-free`）。关掉以后 Linux 每次 0～2 KB；Windows 每次 −21～+28 KB 来回浮，
   长跑 300 次稳在约 40 MB，像是堆的碎片不是泄漏（没细查）。
2. `createInvocation` 自己加 `-fsyntax-only` 取 cc1 参数，不要再写 `-c` / `-o`；做什么由 `EmitObjAction` 定，目标文件经 `setOutputStream` 写进内存。
3. 预编译开头：`PrecompiledPreamble::Build(…, StoreInMemory = true, …)`，每次先 `CanReuse` 再 `AddImplicitPreamble`；主文件的内存块由编译器实例接管，每次给一份拷贝。
4. 桥按 `-fno-rtti` 编（LLVM 没开 RTTI）；要 `clang-c` 的头文件（`ASTUnit.h` 引了它）。

### 2.1 崩溃恢复只能尽力

- `CrashRecoveryContext::RunSafely` 接得住编译器里的崩溃（`#pragma clang __debug crash`）和 `report_fatal_error`（`__debug llvm_fatal_error`），之后接着编都对。
- 但崩掉的那次不析构，它的内存漏掉（Windows 每次约 1.7 MB，Linux 约 7 MB）；而且同时有别的线程在编时，偶尔把别的线程的编译也报成崩溃：
  每轮 32 线程 × 40 次、其中 64 次故意崩，Windows 三轮分别连带 0、1、1 个，Linux 一轮 5 个。不崩的高并发全对（Windows 6 轮 7680 次，Linux 2 轮 2560 次）。
- 对策（自己定的，做的时候细化）：编译器崩是 clang 的 bug，我们生成的 C 很规整，实际少见；崩了就把那次和同时在编的任务重跑，常驻进程记成"崩过"，空闲时自己重起（缓存在磁盘上）。
  要更稳再把编译挪进子进程（Bazel 的 persistent worker 那样），代价是每个子进程一份预编译开头。
- 生成代码时 LLVM 的致命错误（选不出指令）：不接，常驻进程跟着退出。客户端发现连接断了就另起一个 `basalt-core` 重跑这条命令（`driver/daemon/client.bsl` 的 `local`），
  用户看到的是 LLVM 自己的那句；别的客户端也各自这样重跑（自己定的，2026-12-22 查过：从 LLVM 里跳出来会留下坏的全局状态，不值得）。

### 2.2 直接出 LLVM IR（2026-12-09，`spikes/ir_route.cpp`）

用户定了直接出 IR 以后补的验证：常驻进程里用 IRBuilder / DIBuilder 生成 IR、进程内出目标文件，按 clang 算的 C 调用约定调 C，C 和 basalt 的 IR 合成一个模块一起优化。
机器、版本同上；五组两个平台都过（`spikes/run.ps1 ir_route`、`bash spikes/run.sh ir_route`）。

| 做什么 | Windows | Linux |
|---|---|---|
| 和 big.c 一样的 400 个函数直接生成 IR 出目标文件，`-O0` / `-O0 -g` | 95～101 / 136～156 ms | 120～135 / 159～191 ms |
| 其中生成 IR + 校验 | 约 8 / 16 ms | 约 6 / 12 ms |
| 对照：clang 进程内编 big.c，`-O0` / `-O0 -g` | 184～187 / 253～299 ms | 255～315 / 341～392 ms |
| `-O2 -g`（优化 + 后端）；对照 clang 编 big.c | 1.70～1.94 s；1.90～2.03 s | 2.25～2.41 s；2.57～2.73 s |
| 一个函数一个模块，400 个各编一次；对照一个模块装 400 个 | 398～434 ms；约 140 ms | 405～411 ms；约 165 ms |
| 一个函数的模块（热补丁那么大）出目标文件 | 1.0～1.2 ms | 0.9～1.2 ms |
| 并行 8 / 32 个线程，每个任务摊下来（单线程 143～153 / 约 176 ms） | 22～24 / 11.5～13 ms | 24～25 / 9.7～10.8 ms |
| 长跑 300 次，内存 | 稳在 42～45 MB | 稳在 33～35 MB |
| 进程内读 `interop.h`（函数、调用约定、布局、宏） | 22 ms | 12 ms |
| C 编成 IR 和 basalt 的模块链成一个，再 O2 | 0.8 + 16.5 ms | 0.3 + 17.4 ms |
| 热补丁整条路：一个函数的模块 → 目标文件 → 链成 DLL / `.so` → 装进在跑的进程 | 341～411 ms（编 1.6～4.2、链 336～406、装 1～4） | 52～72 ms（编 0.9～2.4、链 49～70、装 0.2） |

- 直接出 IR 比生成 C 再进程内编快约 1.9～2.3 倍（Windows 带不带 `-g` 都约 1.9 倍，Linux 约 2.1～2.3 倍；以前记的"2.7 倍"是 Windows 上不带 `-g` 的对照其实带着调试信息，见下面第 6 条），时间几乎都在后端（指令选择、出目标文件），生成 IR 和校验只占约十分之一；目标文件也小一些（Windows 322 KB 对 404 KB）。
- 一个函数一个模块，每个有约 0.7 ms 固定开销（合起来是一个模块的 2.5～3 倍）：完整构建按模块编，只有热补丁一个函数一个模块（约 1 ms）。
- 32 个线程并行产物逐字节一样；坏 IR（返回类型对不上）被 `verifyModule` 挡住、报一条错，之后接着编都对。
- 调试信息：DIBuilder 直接指向 `main.bsl`，两个平台的 lldb 断点落在 `.bsl` 的行、按行单步、看结构体和局部变量、step-in 跳过序言、调用栈都对
  （Windows 是 CodeView + lld 出的 PDB，Linux 是 DWARF 5）。
- 调 C（29 项检查两个平台都过）：clang 进程内读头文件（`ASTFrontendAction` 里 `MultiplexConsumer` 串起 [自己的、`CodeGenerator`、自己的]），
  按 `CodeGen::arrangeFreeFunctionType` 给的 `ABIArgInfo` 排参数——Direct（按 coerce 类型传，结构体可拆成几个参数）、Extend（zext / sext）、
  Indirect（SysV 是 byval，Win64 是传调用方拷贝的地址；返回走 sret）。20 个函数排出来的类型和 ABI 属性和 clang 自己生成的声明一模一样。
  结构体按值传进传出、变参、函数指针回调（basalt 定义按 C 调用约定的函数给 C 调，含结构体参数和 sret 返回）、`static inline`（`GetAddrOfGlobal` 让 clang 生成定义）、
  宏（取记号）、extern 全局变量都对。两个平台的传法差得很多（`Vec3` SysV 是 `{<2 x float>, float}` 拆成两个参数，Win64 传地址），全交给 clang 算。
- 结构体布局一律拿 clang 的：9 个里 8 个和"按字段顺序拼普通 LLVM 结构体"一样，带 `_Alignas(16)` 字段的那个不一样（LLVM 的结构体类型表达不了字段的对齐，clang 插了显式的填充）。
- LTO：C 源码进程内编成 IR（`EmitLLVMOnlyAction(&ctx)`，同一个 `LLVMContext`）、`Linker::linkModules` 和 basalt 的模块合成一个再 O2：
  basalt 调的 C 函数 `vec3_dot` 内联后折成常量 `ret float 32.0`；basalt → C 的 `apply_int` → 经函数指针回 basalt 的回调，整个内联成一条 `shl`。
- 热补丁那行的链接还是起 clang driver + lld 进程（Windows 慢在起进程，见第 2 节），换成补丁专用链接器以后 Windows 整条路估计十几 ms（推算）。

照做的几条（踩过的）：
1. 序言（alloca、参数存进栈槽）不带调试位置，同 clang：LLVM 把 `prologue_end` 放在第一条带位置的指令上；参数存栈也标成函数那一行的话，
   Linux 的 lldb step-in 停在参数存进去之前，读出来全是 0（CodeView 没有这个标记，Windows 上碰巧对）。
2. 一个任务一个 `LLVMContext`（类型、常量都挂在它上面，不能跨线程共用）；`TargetMachine` 每个线程一个（建一个 0.2～0.3 ms）。
3. 读头文件时，算调用约定、让 clang 生成 static inline 要在 `CodeGenerator` 收尾（`HandleTranslationUnit`）之前，放在它前面的消费者里；
   `ReleaseModule` 要在它收尾之后、`CompilerInstance` 销毁消费者之前，放在它后面的消费者里。
4. 读头文件也要按 `-O2`（`-O0` 时 clang 给 static inline 加 optnone / noinline，LTO 就内联不进来）。
5. 要 `clang/AST/GlobalDecl.h`（`ASTContext.h` 里只有前置声明）；llvm-mingw 的两个 DLL 把这些接口（CodeGen 的 ABI、DIBuilder、PassBuilder、Linker）都导出了。
6. Windows 上单独的 `-gcodeview` 也会打开调试信息（`-debug-info-kind=constructor`），只在带 `-g` 时加。
7. clang 生成的模块在 `-O0` 也要跑 `buildO0DefaultPipeline`（同 clang 自己）：libstdc++ 的 `allocator<char>::allocate` 这类是 `always_inline` + `extern template`，
   clang 不生成定义、靠 AlwaysInliner 内联掉，不跑就链接不上（libc++ 不靠这个，Windows 上碰不到；[llvm.md](llvm.md) 第 6 节踩到的）。

## 3. 连带要改的

- [build.md](build.md) 第 4.1 节"构建不经常驻进程"、第 6 节"不在进程里跑 clang"：已改成本篇的做法。
- 生成 C 那条路线的调研和取舍（`c-route.md`，存档里有）里"不常驻、不在进程里跑 clang、不为速度另做优化"的结论被本篇取代；重新 init 时那篇没带过来。
- 读 C 头文件：直接用 clang 的 C++ AST 和 CodeGen 的 ABI 接口（第 2.2 节验证过），不用 C 接口的 `libclang.dll`。
- 直接出 IR 以后：[syntax.md](syntax.md) 的右边改成"等价的 C"；[compiler.md](compiler.md) 重写成 C++ 的工程约定；[plan.md](plan.md) 按新的起点重排了批次。

## 4. 要用户定的

中间层（直接出 IR）和从头做（C++）用户 2026-12-09 定了（第 0 节）；热重载按函数打补丁是用户"大概按建议"里的一条（[llvm.md](llvm.md) 第 0 节第 7 条；
补丁链接器用存档的还是 LLVM 的 JITLink 待验证，同篇第 5 节）。还剩：

1. **崩溃隔离**：先在进程里编 + 崩了重起（建议），还是一开始就把编译放进子进程。
   直接出 IR 以后，进 clang 的只剩读 C 头文件和编运行时 / fork 的 C 库，崩的机会更少；我们自己生成的 IR 先过校验器（第 2.2 节），生成器的 bug 变成一条报错，不进后端。
   2026-12-10：用户让按计划一直做下去、没单独回答这条，按建议做进程内 + 崩了重起（自己定的）；常驻进程挪到和 LSP 一起做（plan.md）。

## 5. 从头做（用户 2026-12-09 定）

- 编译器用 C++ 从头写、直接出 LLVM IR；语法和特性先重新讨论、贴合 IR 的优化（结论在 [llvm.md](llvm.md)、[syntax.md](syntax.md)）；仓库重新 `git init`，删掉 C23 那版的实现。
- 目录、C++ 的约定、第一批在 [compiler.md](compiler.md)。
- 存档 `C:\code\basalt-c`：标签 `c-final` 是生成 C 那版的最后一版；`after-c-final` 分支（标签 `pre-reinit`）是重新 init 之前这个仓库的全部历史（常驻进程和直接出 IR 的验证、文档）。
