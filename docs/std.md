# 标准库和底层库（用户 2026-12-09 定稿）

写法见 [syntax.md](syntax.md)，模块、包、测试、构建见 [build.md](build.md)。这一篇讲标准库怎么组织：哪些是语言给的原语、哪些是我们写的上层、
哪些自己写、哪些直接调成熟的 C 库（用户 2026-12-10 定，build.md 第 5.1 节）、等价的 C 长什么样，以及每一块的边界情况怎么处理。第 8 节列出要语言配合的东西，写法和生成的 C 在 syntax.md。
这里写的都要做（用户 2026-12-09 审计划时定），先后按 [plan.md](plan.md) 的批次：容器和哈希 → `fmt` → `text`、`json`、`regex`…… → 线程、锁、任务、通用分配器、阻塞版 `Io` → 协程、事件版 `Io`。

## 0. 原则

- **系统 API 选层（用户 2026-12-15 定）**。实现系统功能时主动比较不同层次的 API。更底层的系统接口能提供更合适的语义、减少中间转换或分配、降低调用开销、保留更准确的错误信息，且兼容性和维护成本可接受时，优先用更底层的实现。
  选择放在对应平台的实现文件中，上层仍面对统一的 std 接口。先对照系统头文件和成熟实现，验证路径、权限、共享方式、取消与错误映射等语义；性能收益要用相同负载测量并记录。没有明确优势时保留较简单稳定的实现。 示例见[自主工具链路线](toolchain.md)的 Windows 文件 API 对照。

- **三层**：语言只给少量原语（`threadlocal`、`#Atomic`、`#Vector`、`interface`……，第 8 节）→ **std 是我们写的上层**（显式的分配器和 `Io`、错误值、显式释放、
  按 basalt 的习惯起名）→ **底下是系统调用**；中小的、重要的底层（任务池、协程、事件循环、通用分配器、JSON、正则、Unicode）自己用 basalt 写（参考成熟的库），
  大的（Tracy、官方包里的 SQLite、FreeType……）直接调 C，经它们自己留的钩子接上我们的分配器、锁、日志（第 9 节；用我们的 clang 编、按内容缓存，调试能单步进去）。
- **std 是一个命名空间**（用户 2026-12-11 定）：核心包 `std.core`（`import std.core.io`）只放语言和系统离不开的，和工具链同一个版本号；大块的（HTTP、TLS、数据库、图片、字体、音频、协议）做成 `std.` 开头的别的包（`std.http`、`std.tls`……），依赖 `std.core`、各有各的版本号，照普通的依赖按需引用（build.md 第 2 节）。别的 `std.` 包也用语言特性（查询、`#fn_box`……），对编译器的要求经 `std.core` 说：`deps` 里写要 `std.core` 的最低版本，它的版本号就是工具链的，等于说要哪个版本以上的编译器（同 Rust 的 `rust-version`、Go 的 `go 1.21`；自己定的写法）。只有编译器认得的东西（`await` 的协议、协程的帧、`builtin`、panic、钩子、运行时）在 `std.core` 里、必须和编译器一起改，所以只锁它；包都用手上的工具链从源码编、不发二进制，编译器改协程的降级不碰别的包，只有语言不兼容的改动才要它们发新的大版本、提高最低的 `std.core`。同步 / 异步不分包：`Io` 是接口值，一份代码阻塞版、事件版都能跑。
- **选直接调的 C 库的标准**：C 接口（C++ 实现的有 C 接口也行，比如 Tracy、VMA）；许可宽松（MIT / BSD / zlib / 公有领域 / Apache-2.0）；Windows 和 Linux 都支持；
  还在维护；能用我们的 clang 从源码编。
- **上层的规矩**：
  - 要分配内存的显式收 `Allocator`，要等 IO 的显式收 `Io`（Zig 0.17 的 `std.Io` 同样的做法），没有全局的隐式状态；
  - 要释放的有 `deinit`，调用方使用配对回调或显式释放；出错返回错误值；
  - 底层 C 的类型不直接露出来（包一层结构体），要的时候 `.raw` 能拿到，好接别的 C 库；
  - 普通函数由优化器决定是否内联，底层指令包装可单独标注 `@inline(.always)`。

### 0.1 所有模块共同的边界规则

- **分配失败直接停**（用户 2026-12-17 定，取代“分配失败返回 `error.out_of_memory`”）：`mem.alloc` / `create` / `dupe` / `realloc`、`fmt.alloc_print`、容器的 `push` / `put` 这些内存不够就 panic（`mem.out_of_memory`，打出调用栈）——桌面程序从这里恢复不了，也不该层层往上交；真要接住的（嵌入式、固定大小的缓冲、按预算的分配器）用 `try_` 开头的那几个（`mem.try_alloc`、`list.try_push`、`map.try_put`……），它们返回 `error.out_of_memory`。
- **别的错误都显式**：被取消、超时返回 `error.canceled`、`error.timeout`；系统错误映射成有名字的错误，原始错误码留在诊断里。
- **全 0 就是能用的初始状态**：锁、原子、`Once`、空容器都能写 `= .{}`，不用 `init`；全局变量、热重载的状态块里直接放。要分配资源的才有 `init` / `deinit`。
- **线程安全写在类型的文档里**：每个类型标"线程安全"或"只给一个线程用"；只给一个线程用的里，`Arena` 在 debug 档记着有人正在切内存，另一个线程同时来要就 panic（整块交给别的线程用是可以的，所以不认线程；2026-12-27）；看得出来的编译时就警告（S121，safety.md 第 2.2 节）。
- **结构体的布局不随编译档变**（自己定的）：生成的头文件给 C / C++ 直接 include，开发档和 release 档、按包改了 `optimize` 的，同一个类型都得一样大；debug 档才有的检查不往结构体里加字段（要记的东西放在旁边的表里，或者所有档都留着那个字段）。
- **debug 档多查、release 档编没**：越界、用了已释放的、锁用错（第 2.2.6 节）、协程里拿着线程锁等待……都在 debug 档查，查到就 panic 并打出 `.bsl` 的位置。
- **panic 的处理**：程序里 panic 打出消息、线程名、调用栈（`.bsl` 的行）后结束进程，没有"中毒"一类的恢复机制；测试里测试线程上的 panic 只算这个测试失败（build.md 第 3 节），
  别的线程上的 panic 照样打出来并结束（`longjmp` 跨不了线程）。几个线程一起出事时一次只让一个写报告（2026-12-27：原来几份调用栈一行行混在一起），
  先到的写完进程就退（`std/diag/runtime/turn.bsl`）。
  Windows 的堆损坏（写过了头、放了两次；退出码 0xC0000374）系统默认不声不响就结束进程，运行时经向量化异常处理截下来照崩溃报（用例 `run/heap_corruption`）。
- **调用栈的源码位置**由 `std.diag.sym` 读取。Linux 的 ELF 主程序和动态库先查 DWARF。独立调试文件按 `.gnu_debuglink` 在映像目录、其 `.debug` 子目录和 `/usr/lib/debug` 对应目录查找并核对 CRC，也能按 GNU build-id 查找并核对标识。只有函数符号时显示函数名，无法确定行号就留空。共享库按当前加载表查询，卸载后旧地址不再命中自研缓存。
- **栈溢出、访问违例**：运行时装一个崩溃处理（Windows 的向量化异常处理、Linux 的 `sigaltstack` + 信号），打出是哪个线程 / 协程、调用栈，然后结束。
  跳到了不是代码的地方（坏的函数指针；发布档里坏的枚举值进了 switch 的跳转表）系统沿栈找处理函数时会走歪、一声不吭地结束，也在向量化的那一步报，
  栈从第一个退得到线程开头的返回地址起打（2026-12-28 自己定的；用例 `run/release_bad_jump`）。
- **放掉的、没给过值的内存**：debug 档 `heap.gpa()` 放回的块、`Arena.reset` 收回的填 `0xDD`，`undefined` 填 `0xAA`；panic 的数、崩溃的地址（x86-64 上不成样子的地址
  CPU 不给，看寄存器）是这两个记号时接着说一句“已经放掉了” / “还没给过值”（2026-12-28 自己定的；用例 `run/freed_marks`）。

### 0.2 动词约定（用户 2026-12-09 定）

| 动词 | 意思 | 例子 |
|---|---|---|
| `init` / `deinit` | 值在调用方手里（栈上、字段里），要分配时用传进来的分配器；用完调用 `x.deinit(…)` | `List(T).init(a)`、`list.deinit()`（`List` 记住分配器；`RawList`、`HashMap` 不记，方法收 `a`：`raw.deinit(a)`） |
| `create` / `destroy` | 在分配器里造一个、返回指针；`destroy` 连内存一起放 | `Node.create(a)`、`node.destroy(a)` |
| `dupe` | 拷一份到分配器里 | `mem.dupe(a, u8, s)`，或者 `xs.dupe(a)` |
| `new` | 分配一个、里面就是给的值（`create` 只分配、不填） | `mem.new(a, Node{ .key = 1 })` |
| `clone` | 连里面拥有的东西一起深拷 | `list.clone(a)` |
| `get` / `get_ptr`、`last` / `last_ptr`、`first` / `first_ptr` | 取值（一份拷贝）/ 取指针（要改它时用），没有是 `null` | `map.get(k)`、`xs.last_ptr()` |
| `put` / `remove` | 放进去（已有就覆盖）/ 拿掉，`remove` 返回被拿掉的值（`?T`）；键是表自己的一份时用 `remove_entry`（`Set` 是 `take`）拿回存的键放掉 | `map.put(a, k, v)` |
| 集合的 `put` | 给“是不是新放进去的”（自己定的，2026-12-31 翻过来的：同 Rust 的 `insert`、Java / C# / Swift 的 `add`） | `if (!seen.put(a, x)) continue; // 见过了` |
| `contains`、`len`、`is_empty` | 查有没有、个数、是不是空的 | — |
| `to_x` | 转换，得到新的值（可能要分配） | `n.to_string(a)` |
| `as_x` | 不拷贝的视图 | `list.as_slice()` |
| `from_x` | 从别的东西构造 | `Color.from_hex(0xff8800)` |
| `try_x` | 失败时返回错误或 `null`，不 panic | `try_lock()`、`text.try_parse` |
| `iter` | 给一个能 `while (it.next()) \|x\|` 的迭代器 | `map.iter()` |

### 0.3 包的层次（用户 2026-12-14 定拆包，按我的推荐）

`std.core` 拆成几个包，**只能往下依赖**（包之间的依赖照 build.md 第 2 节，同一层里的模块照旧互相 import）；`import std.xxx` 不写 `deps` 也直接认工具链里 std 的那个包
（std 的包之间、selfhost 照旧写路径依赖：种子认得）。目的：没有系统的目标（GPU、嵌入式）只用 `std.core`；层次由包的依赖保证，不靠约定。参照 Rust 的 core / alloc / std
（我们的容器都显式收分配器，不要 alloc 那一层）。

| 包 | 内容 | 依赖 |
|---|---|---|
| `std.core` | 内建类型的方法（切片、字符串）、`mem`（`Allocator` 接口、arena、对象池、固定缓冲）、`collections`、`text`、`fmt`（格式化到 `Writer`、json、schema）、`hash`、`math`（数、SIMD、定点、十进制、大数、复数、时间的类型）、`atomic`、有栈协程和生成器的 `co`、`io`（只剩 `Writer` / `Reader` / `Error` 接口和读写内存的流）、`testing`（测试分配器由运行时给）、`prof`（不开 `--profile` 时编译期去掉）、`c`（C 的基本类型、C 字符串互转） | 无 |
| `std.sys` | `posix` / Windows 的绑定、运行时载动态库（`Library`） | core |
| `std.heap` | 系统的通用分配器（`heap.gpa()`，以前的 `mem.gpa()`） | core、sys |
| `std.thread` | 线程（`thread.spawn`……）、`sync`（锁）、`tasks`（任务池）、`lockfree`、`lockhooks` | core、sys、heap |
| `std.io` | 标准输出 / 错误 / 输入（接的是不是终端 `is_terminal`、能不能写颜色 `use_colors`；Windows 控制台里打的字按 `ReadConsoleW` 读、给的总是 UTF-8，不管输入代码页是 936 还是别的，2026-12-31）、这台机器的内存、处理器占用、盘、跑着的程序（`io.system`，2026-12-31）、给了文件名就读它、不然读标准输入的 `open_input`、照点做的循环用的 `Io.sleep_until`（2026-12-31）、`print`、`Io`、文件、网络、进程、事件版、模拟、任务组、文件监视、`.gitignore`（`Ignore`、`walk_unignored`）、路径、随机数、时区数据库；转出 `std.core.io` 的接口（用户代码只 `import std.io`，`io.println` / `io.path.join` / `io.Writer` 照旧） | core、sys、heap、thread |
| `std.diag` | `log`、宿主错误追踪、异步调用栈、panic 和断言输出、测试的运行器、基准、模糊测试、测试的标签 | core、sys、heap、thread、io |
| `std.hooks` | 给直接调的 C / C++ 库的钩子（第 9 节） | 上面的 |
| `std.crt` | 宿主目标上不链 C 库（toolchain.md 第 3 节的 ④）时代替它的：进程入口、TLS、`memcpy` 这些、`__cpu_model`；Linux 的 `linux/` 是系统调用写的一个小 C 库（导出 std 用到的 C 函数，语义和结构照 glibc）；`libm/` 是数学函数（`sin`、`exp`、`pow`……，照 musl / fdlibm，`#sin` 这些调它们）。只在这样的构建里由编译器读进来（同 `std.cortex_m` 之于裸机），用户代码不 import | core、diag（栈回溯用 `std.diag.sym` 的 `.eh_frame`） |
| `std.gpu` | GPU 的计算核用的（存储缓冲、线程号、屏障，syntax.md 第 19.2 节）；以后加宿主那边（载 Vulkan、建管线、下发） | core（宿主那边 sys） |
| `std.cortex_m`、`std.wasm` | 裸机的目标上代替 C 运行时的（syntax.md 第 19.3 节）：入口、panic 和错误的报告、LLVM 要调的 `memcpy` 这些（`rt.bsl`、`builtins.bsl` 由编译器总读进来，按 `platform.Target.bare_runtime`）；写程序用的输出、退出——Cortex-M 经 semihosting，裸的 wasm（`wasm64-none`）经宿主给的导入（`tools/ci/wasm_run.mjs`） | core |

- 名字的对照：`std.core.thread` → `std.thread`，`std.core.sync` / `tasks` → `std.thread.sync` / `tasks`，`std.core.log` → `std.diag.log`，`std.core.posix` → `std.sys.posix`，
  `std.core.c.Library` → `std.sys.Library`，`mem.gpa()` → `heap.gpa()`，`std.core.hooks` → `std.hooks`；`std.core` 以外的代码 `import std.core.io` 都换成 `import std.io`。
- 编译器认的模块跟着挪（自己定的）：测试的运行器、模糊测试在 `std.diag`，钩子在 `std.hooks`，协程的 `std.core.co`（以前在 `concurrent/` 下）；
  `std.core.io` 的 `Writer`、`std.core.fmt` 的 `Spec`、`std.core.mem` 的 `Allocator` 不动（种子编 selfhost 要它们）。
- `core` 里少数接口需要运行时支持。宿主时钟通过 `core.time` 调平台接口，进程哈希种子由 `sys.startup` 提供。裸机目标使用自己的运行时，不隐式装入宿主启动模块。

## 1. 模块地图

| 模块 | 内容 | 底层 | 许可 |
|---|---|---|---|
| `std.core.mem` | `Allocator` 接口、arena（`arena.list(T)` / `arena.map(K, V)` 造绑在它上面的容器：增删不传分配器、不用 deinit，第十五批）、对象池、固定缓冲、调试分配器、通用分配器、`Shared(T)`（几处一起拿着、最后一个放手的放掉，计数是原子的；2026-12-28） | 自己写（通用分配器参考 mimalloc） | — |
| [`std.core.mem.leb128`](../std/core/mem/leb128.bsl) | 64 位整数的 LEB128 编解码。`encode_unsigned` / `encode_signed` 写入十字节的 `Buffer` 并返回实际长度。`decode_unsigned` / `decode_signed` 读取切片并推进游标，允许正确的填充，溢出或截断返回 `null`，游标保留已消费的长度。 | 自己写，范围检查参考 LLVM 的 `Support/LEB128.h` | — |
| `std.thread` | 线程、线程名、优先级、亲和性、`park` / `unpark`、`sleep`、CPU 个数（第 2.1 节） | `CreateThread` / `pthread_create` | — |
| `std.thread.sync` | 互斥锁、读写锁、等待和协调、带锁的数据、无锁结构（第 2.2 节） | `WaitOnAddress` / futex | — |
| `std.core.atomic` | `Atomic(T)`、内存序、`fence`、`CachePadded(T)`（第 2.3 节） | C11 `<stdatomic.h>` | — |
| `std.thread.tasks` | 任务池、结构化的任务组、`parallel_for`、稳定的并行排序 `parallel_sort_by`（2026-12-31）、优先级、钉在某个线程上的任务（第 3.1 节） | 自己写的工作窃取（参考 enkiTS、Zig、Rayon） | — |
| `std.core.co` | 有栈协程、生成器（`co.generator`）、按帧推进的脚本（第 3.2 节；用户 2026-12-17 定只留有栈协程） | 自己写（切栈在运行时，参考 minicoro） | — |
| `std.core.io` | `Io` 接口：文件、网络、进程、计时器、文件监视、终端、信号；任务组、取消、超时、`select`、协程用的同步；`Reader` / `Writer`（第 3.3 节） | 事件版：自己写的 IOCP / io_uring / epoll 后端 + 协程（参考 libuv、Zig 的 `std.Io`）；阻塞版：系统调用 | — |
| `std.core.simd` | 按向量宽度切循环、常用的向量数学、运行时按 CPU 分派（第 4 节） | clang 的向量扩展和内建 | — |
| `std.core.decimal` | 内建十进制 `d64` … `d512` 的运算、转换、写法（检查器把运算符换成调它；第 4 节） | 自己写（规矩照 C# 的 decimal） | — |
| `std.core.collections` | `List`、`HashMap`（Swiss table）、`Set`、照键排好的 `SortedMap` / `SortedSet`（B 树）、保序的 `ArrayHashMap`、`Deque`、`PriorityQueue`、拿枚举成员当下标的 `EnumArray(E, T)`（一格一个成员，不分配；`.init(.{ .white = 1, … })` 一个个写着名字、`.filled(x)` 都一样，`for k, v in t`，2027-01-01）、`BitSet`、枚举成员的集合 `EnumSet(E)`（一个整数那么大，能直接复制、比相等）、`SmallList`、`SlotMap`、按字段分开放的 `SoA(T)`（第十五批：每个字段一列，`ps.items("x")` 拿一列，同 Zig 的 `MultiArrayList`）；切片、数组的方法在 `std.core.slice`（`xs.sort()` 原地不稳定排序；`sort` / `is_sorted` / `binary_search` / `min` / `max` 按自然的先后：数按大小，字符串按字节的字典序） | 自己写（泛型留在 basalt） | — |
| `std.core.sort` | 稳定的归并排序 `sort_by(a, items, less)`（seq 的 `order_by` 用它）、键只算一次的 `sort_by_key(a, items, key)`；原地的在切片上（`quicksort.bsl`，2026-12-31 照 Rust 的 ipnsort 重写：无分支划分、相等的一趟归完、排好的一趟认出来；一百万个随机 `u64` 83 → 30 毫秒，只有八种键的结构体 258 → 17）：`xs.sort()`、`xs.sort_by(less)`、`xs.sort_by_key(\|x\| => .{ x.year, x.name })`、从大到小的 `sort_by_key_desc`（2026-12-30） | 自己写 | — |
| `std.core.seq` | 内存里的数据处理（2026-12-21 去掉查询写法以后唯一的写法）：`seq.items(xs).filter(…).map(…).collect(a)`；不分配的一节、要分配的一节（order_by / then_by、group_by、unique、join / left_join，分配器写在调用处）、出口（to_list / to_set / to_map / partition / join_text / avg / min_by / single ……；syntax.md 第 14.1 节；跑完的方法走内部迭代、能向量化） | 自己写（参考 Java Stream、Kotlin Sequence、Rust 的 `Iterator`、C# 的方法语法） | — |
| `std.core.fsm` | 有限状态机（含层次的）：`fsm.Machine(State, Event, &.{ .{ .closed, .open, .opened }, … }, &.{ .{ 子, 父 } })`，转移表编译期查好、`fire` 查一次表（第 5 节；第十六批，用户 2026-12-13 定放进 std.core） | 自己写（参考 Boost.SML、QP 的状态层次） | — |
| `std.core.ecs` | 实体组件系统：`ecs.World(.{ Position, Velocity })`，每种组件一个稀疏集合、实体是下标加代数，`for .{ p, v } in (w.query(.{ *Position, Velocity }))` 编译期展开（第 5 节；第十六批，用户 2026-12-13 定放进 std.core） | 自己写（参考 EnTT 的稀疏集合、Bevy 的查询写法） | — |
| `std.core.text` | UTF-8 迭代、大小写、规范化、显示宽度、按人看的先后比（`a.compare_natural(b)`：图2 在图10 前面，2026-12-30）、图形表情（`text.pictographic`）、文字的四字母代码（`text.script_code`：`Latn`，字体和语言标签用）、按字素 / 词切、换行的位置、一般类别和文字；`text.combining_class`（规范合并类）、`text.compose(a, b)` / `text.decompose_once(cp)`（合成、拆一步，整形一步一步试要它；拆到底是 `normalize`）、`text.mirrored(cp)`（从右往左排时的镜像字）；`std.core.base64`、`std.core.hex`（`encode(buf, bytes)`、`decode(buf, text)`；只打印的写 `{bytes:x}`）；`text.glob("src/**/*.bsl", path)`（文件名的通配：`*`、`**/`、`?`、`[…]`、`\` 转义）；`text.Edits`（一批改动按原文的位置记下、一次应用、位置换算，照 magic-string，第十五批）；`text.diff`（按行 / 按记号的差异：histogram（默认，同 git）和 Myers，`unified` 写成 `diff -u` 的段——测试运行器的快照不一样时打它；2026-12-14 从引擎挪来；补丁 `Patch`、三方合并 `Merge` 2026-12-29，第 5 节）；切片的 `s.contains_word(w)`（完整的词，前后不连着名字里的字）；`text.LineIndex` / `line_starts`（行表：偏移和行、列互换，行列从 1 数、列按码点；不带 deinit 的看的东西，`std.lsp.Text` 也用它；2026-12-13 从编译器里抽出来的）；`text.ascii`（单个字节的分类和大小写：`is_digit` / `is_hex` / `is_alpha` / `is_alnum` / `is_ident` / `is_space` / `to_upper` / `to_lower` / `hex_value`，和 `eql_ignore_case`；照 Zig 的 `std.ascii`，2026-12-13 把编译器和 std 里十几处自己写的收拢来）；按字节的字符串操作在 `std.core.str`（写方法 `s.trim()`；2026-12-21 加了 `compare` / `dupe` / `pad_start` / `pad_end`）；拥有的字符串 `text.String`（带分配器、能长：`from` / `append` / `print($"…")` / `push_char` / `str()` / `to_owned()` / `deinit`，对照 Rust 的 String；2026-12-21，用户同意的建议）、一列列对齐的表 `text.Table`（命令行工具打结果：宽度照终端的列数，数靠右；2026-12-31） | 自己写（Unicode 的表从 UCD 生成，参考 utf8proc） | — |
| `std.core.text.charset` | 别的编码和 UTF-8 互转（2026-12-31 自己定的）：`charset.decode(a, bytes, .gbk)`、`encode`（没有的字是 `not_in_charset`，或者写成给的）、`Charset.from_name("gb2312")`、`guess(bytes)`（BOM、合法的 UTF-8、网页开头写着的、再按常用字猜中日韩俄）、`to_utf8`、大文件用 `charset.Reader` 包在一个 Reader 外面。照 WHATWG 的编码标准，40 种；XML 的头一行、HTTP 回应的 `read_text`、`std.mail` 都用它。用到的程序多 190 KB 的表 | 自己写；表由 `tools/gen/charset.py` 从标准生成，全部双字节组合和随机字节和 Chromium、Node 的 `TextDecoder` 对过 | — |
| `std.core.fmt` | 插值字符串的实现、格式说明、数字打印和解析；`scan("{year: u16}-{month: u8}", s)` 照着样子读一行（2026-12-28 自己定的，C 的 `sscanf`：样子编译期拆开，不写名字的给元组、写了的给结构体，对不上是 `null`） | 自己写（浮点的最短写法照 Ryu；定点小数与浮点解析共用精确整数运算） | — |
| `std.core.hash` | rapidhash（默认）、CRC32（一次 8 个字节查 8 张表，表在编译期算好）、Adler-32（zlib 流的校验）、XXH64（zstd 帧的校验；一次算完或者接着算）、BLAKE3（普通、带密钥、派生密钥，输出任意长；8 个分块一起压） | 自己写（`rapid.bsl` 实现 V3，`#hash` 与显式种子共用，可在编译期计算） | — |
| `std.core.regex` | 正则（按 UTF-8 的码点、`\p{…}`、`(?i)`（一对一的大小写折叠）、`(?m)`、`(?s)`、命名的分组；懒 DFA + Pike VM，线性时间，不做反向引用和环视；`find` 给的匹配直接取第几组 `m[1]`，分得清“没参与”的写 `m.get(1)`；`compile_static` 编译期编好、写法错是编译错误；人写的编不过时 `problem(写法)` 说第几个字节、是什么，`escape(a, 字)` 照原样找；2026-12-28） | 自己写的自动机（参考 RE2、Rust 的 regex） | — |
| `std.core.json` | 解析、生成；靠编译期反射直接对上结构体；动态的 `json.Value` 顺着路径取（`v.at("items.0.sku")`）、`number()` 不分整数小数（2026-12-31，`toml.Value` 一样）；`json.At(T)` 是值和它写在第几行第几列（2027-01-01：查配置的程序要说得出哪一行，JSON、YAML、TOML 读的时候都给） | 自己写（参考 yyjson、simdjson） | — |
| `std.core.toml` | 读配置文件（TOML 1.1）：填进结构体的规矩同 json，写错的、多出来的键说在哪一行；`parse_table` 给一棵树；`to_text` 写出去（2026-12-31 自己定的，写配置的程序都要它） | 自己写；官方用例集 720 个全过（`tools/check/toml_suite.py`） | — |
| `std.core.yaml` | YAML 1.2（2027-01-01 自己定的）：CI、docker-compose、OpenAPI 这些文件。填进结构体的规矩同 json，写错的、多出来的键、写两遍的键说在哪一行；文字的字段照写的字给（`version: 1.10` 是 `"1.10"`）；`yes` / `no` 是文字（1.2 的规矩）；锚点、别名、`<<` 合并、几份一个文件（`parse_all`）都认，别名展开得离谱的是 `error.too_big`；不知道有哪些键的读成 `json.Value`；`to_text` 写出去。拿列表当键的不支持 | 自己写；官方用例集 373 个能比的全对（`tools/check/yaml_suite.py`；两个空键算重复的键，是有意的），和 ruamel 读 1500 份真文件比过 | — |
| `std.core.xml` | XML 1.0：读成一棵树（`child("channel/title")`、`all("item")`、`text_of`、`attr`、`namespace()`），写错的说在哪一行；一大份的一块块读 `var it = xml.Each.init(a, source, "item"); while (try it.next()) \|x\| …`（2026-12-31：给完一块放一块，几百 MB 的只占一块的内存）；`xml.Out` 边算边写，`to_text` 把树写回去。外面的文件一概不读（没有 XXE）、实体展开有上限；不查 DTD 自己的语法（2026-12-31 自己定的：RSS、SVG、Office 文档都是它） | 自己写；W3C 的用例集里正文的两千个对得上（`tools/check/xml_suite.py`） | — |
| `std.core.csv` | 照表头读成结构体（上面有几行说明的，自己往下找列名都在的那一行，2026-12-31）、写出去（`csv.write(w, rows)`、一整串 `csv.to_text(a, rows)`）；金额列写 `d64` / `d128`；不知道有哪些列的一行行走；几个 GB 的、管道里来的从流里一条条读（`Rows(T)`、`Reader.from_reader`，2026-12-31；两百万行 0.47 秒，整份读 0.87 秒） | 自己写（RFC 4180） | — |
| `std.core.time` | 单调时钟的 `Instant` / `Duration`（`a + b`、`a - b`，`hours()` / `minutes()` / `secs()` / `ms()`，从文字读 `Duration.parse("1h30m")`、`"1.5s"`，命令行的选项直接写这个类型）、日历时间 `DateTime`（两个相减是 `Duration`、加减一个 `Duration` 是往后往前挪；时长没有负的，要正负号用 `seconds_until`）；时长排成钟表的样子 `$"{d:H:mm:ss}"`、`$"{d:mm:ss.SSS}"`（2027-01-01：写了的最大那个单位不绕回去，一个半小时的 `mm:ss` 是 `90:00`）、时区 | 系统 | — |
| `std.io`（`fs`、`process`、`path`） | 文件系统、子进程（经 `Io`）；本进程的命令行参数、环境变量、当前目录、可执行文件的全路径、退出（`io.process.args` / `env_var` / `cwd` / `exe_path` / `temp_dir` / `exit`，第 3.3 节；`temp_dir` 同 Go 的 `os.TempDir`：Windows 的 GetTempPathW，别的看 TMPDIR、没有是 /tmp，安卓 /data/local/tmp）；路径在不在 / 是不是目录 / 是不是文件 `io.exists` / `is_dir` / `is_file`（经 `Io` 的 stat，stat 不出来的都当不在）；递归列出文件 `io.walk(io, a, root, skip)`（相对 root 的路径、按字节排好，`skip` 给 true 的不要、文件夹整个不进去；`free_walk` 放），连大小、修改时间一起要的用 `io.walk_files`（Windows 列目录时就有，不用一个个去 stat：19280 个文件 4.8 秒 → 1 秒；`free_files` 放）；按通配找文件用 `io.glob(io, a, "posts/**/*.md")`（给的路径带着写死的那段、能直接打开；点开头的要写明；2026-12-30）；系统的密码学安全的随机数 `io.random_bytes`（Windows 的 RtlGenRandom，别的系统经 `std.sys.posix.random`）；路径的拆拼 `io.path`（`join` / `parent` / `file_name` / `stem` / `extension` / `normalize` / `absolute` / `sibling` / `inside` / `display`，只按文字处理，Windows 上 `/` 和 `\\` 都认、拼出来用 `/`；2026-12-13 从编译器里抽出来的）；能当文件名的 `io.path.safe_name`（Windows 不许的字符换成 `_`、去掉末尾的点和空格）；外面来的名字（网页里图的地址、压缩包里的路径、上传的文件名）拼到文件夹底下用 `io.path.join_inside(a, dir, name) ?[]u8`，跑得出去的（`..`、绝对的、盘符、`//别的机器/x`、Windows 的设备名）是 null，只查用 `stays_inside`（2026-12-31，解压、包管理器各写过一份，并成这个）；程序自己的目录 `io.path.app_dir(a, .data / .cache / .runtime, "名字")`（自己定的：Windows 在 `%LOCALAPPDATA%` 下，别的系统照 XDG，macOS 也是；2026-12-14 并了编译器里工具链、缓存、包仓库、常驻进程各写的一份） | 系统 | — |
| `std.diag.log` | 分级、按模块、编译期过滤、带字段的结构化日志 | 自己写 | — |
| `std.core.types` | 从一个类型造另一个：`Partial` / `Required` / `Pick` / `Omit` / `Merge` / `KeyOf` / `FieldType` / `ArgsOf`（syntax.md 第 16.2 节） | 自己写 | — |
| `std.core.prof` | 性能分析：区段、帧、锁、内存、线程名；不开时编译成空 | 直接调 Tracy（`TracyC.h`） | BSD-3 |
| `std.core.testing` | 测试分配器（查漏；放错时说是哪一块：放了两次、指到一块的中间、那块在哪要的在哪放的，2026-12-31；`#expect` 的打印、快照在 `std.diag.runner`，给测试用的临时文件夹是 `io.TempDir`：每次一个新的、`deinit` 删掉） | 自己写 | — |
| `std.core.c` | C 的基本类型（`c_int`……）、C 字符串互转、`c.slice(指针, 个数)` 当切片、`c.free`（放 C 库用 malloc 要来、归你的内存） | — | — |
| `std.sys` | POSIX 的绑定（`sys.posix`）、运行时载进来的动态库（`sys.Library`：`open` / `symbol(*fn (…) R, "名字")` / `deinit`，用例 `run/dynlib`）、让出 CPU（`sys.yield_cpu`）、比日志低的包报警告（`sys.warn`） | 系统（`LoadLibraryW` / `dlopen`） | — |

## 2. 线程、锁、原子

### 2.1 线程 `std.thread`

```zig
var t = try thread.spawn(a, .{ .name = "loader", .stack_size = 1 << 20 }, load_all, .{ &queue, paths }); // 函数没有参数时最后这个不写
t.deinit(); // 等线程做完。要返回值则改用 t.join()，不等则改用 t.detach()。

thread.sleep(.from_ms(5));           // .from_ms(5)：Duration.from_ms(5)（syntax.md 第 5.4 节的"声明字面量"）
const n = thread.cpu_count();
```

```c
std_thread_Thread t = /* … */ std_thread_spawn_app_load_all(a, (std_thread_Options){ .name = BS_STR("loader"), .stack_size = 1 << 20 },
                                                            (app_load_all_Args){ &queue, paths });
/* 里面：参数拷进分配的一块 → CreateThread / pthread_create → 新线程里 SetThreadDescription / pthread_setname_np，
   再调 app_load_all(args->queue, args->paths)，返回值存进线程的那一块，join 时取出 */
std_thread_Thread_deinit(&t);        /* 等待线程退出 */
```

- `spawn` 收"函数 + 参数元组"，参数按值拷给新线程；选项：名字、栈大小、优先级、亲和性、是否开"清掉非规格化浮点"（第 4 节）。
- `thread.park()` / `t.unpark()`：最底层的让线程睡、叫醒（各种锁的慢路径就建在它和 `WaitOnAddress` / futex 上）。
- 线程名统一设：调试器、Tracy、崩溃报告里都显示名字。

边界情况：

| 情况 | 怎么办 |
|---|---|
| 起线程失败（资源不够） | 返回 `error.system_resources` |
| `join` 两次、`join` 已经 `detach` 的 | `Thread` 只能 `join` 或 `detach` 一次：用过以后再用，debug 档 panic；忘了两样都没做，`deinit`时会 `join` |
| 线程函数返回了错误、没人 `join` 取 | `detach` 的线程返回错误时打一行日志；`deinit` 自动 `join` 时错误交给所在的函数不了（`deinit` 是 `void`），debug 档打警告——要处理就显式 `t.join() catch \|err\| return err` |
| 主线程返回时还有 `detach` 的线程在跑 | 进程结束，系统直接停掉它们，文档写明 |
| 线程退出时还拿着锁 | debug 档 panic，打出是哪把锁、在哪拿的 |
| 线程名太长 | Linux 只留前 15 个字节（`pthread` 的限制），Windows 完整；`thread.name()` 返回实际设上的 |
| 亲和性、CPU 多于 64 个 | Windows 按处理器组设（`SetThreadGroupAffinity`），API 收的是 CPU 集合不是 64 位掩码 |
| 提高优先级没权限 | Linux 上调高 / 实时优先级要权限，返回 `error.permission_denied` |
| 线程局部变量要清理 | 没有析构；要清理的用 `thread.on_exit(f)` 登记，线程正常结束时倒序调 |
| 热重载 | 后台线程照样跑旧版本的代码（旧版本的 DLL 不卸载，build.md 第 4.4 节），直到它经新取的函数指针进到新代码；`threadlocal` 变量会重置 |

### 2.2 锁 `std.thread.sync`

锁按用途分四族，默认值 `.{ }` 表示未上锁。用 `mutex.with_lock(|| => { … });` 限定临界区，正常返回和提前返回都由库解锁；回调的返回值带出来（`const n = m.with_lock(|| => list.len);`，2026-12-28）。需要手动控制时，`lock()` 返回的守卫用 `guard.deinit()` 释放。
慢路径都建在 `WaitOnAddress`（Windows，能等 1 / 2 / 4 / 8 字节）和 futex（Linux，只认 4 字节）上，不用 `SRWLOCK` 和 `pthread_mutex`：
它们不保证偏向、不能放 1 字节、也接不上我们的调试检查和 Tracy。

#### 2.2.1 互斥锁

| 类型 | 大小 | 什么时候用 | 做法 |
|---|---|---|---|
| `Mutex` | 4 字节 | 默认选它 | 先原子操作抢，抢不到自旋一小会儿（带退避），再睡（Zig 的 `Mutex`、Rust 的 parking_lot 一路的做法） |
| `ByteLock` | 1 字节 | 每个对象一把锁、对象很多（场景图节点、资源句柄） | 同 WebKit 的 `WTF::Lock`：抢不到自旋一会儿，再标上“有人睡”、睡在一张全局的“停车表”上（按地址散列到 64 个桶，每桶一个序号和等待者的个数；两个平台同一套，自己定的）；没有 debug 档的持有者检查（放不下） |
| `BitLock` | 0 字节 | 借现成整数 / 指针里的一位当锁（比如句柄的最高位） | `sync.BitLock(u64, 63).lock(&word)`：原子地置位 / 清位，等待同上（没有“有人睡”的位，放锁时看桶里的等待者）；要求那一位平时不用，别的位照常能原子地改 |
| `SpinLock` | 4 字节 | 临界区只有几条指令、持有者不会被换下去 | 先读再抢（TTAS）+ `pause` + 指数退避，转够次数让出 CPU；不睡 |
| `TicketLock` | 8 字节 | 要公平：先来先得，谁也不会一直抢不到 | 取号 / 叫号两个计数（第十三批做了；`try_lock` 只在没人拿、没人排队时拿到） |
| `QueueLock` | 8 字节 + 每个等待者一个节点 | 很多核一起抢同一把锁（高争用） | MCS 锁：每个等待者在自己的节点上转、转够了睡在节点上，不抢同一条缓存行；节点由调用方给（`var n: sync.QueueLock.Node = .{}; var g = q.lock(&n);`，拿锁到放锁都在原地）——改了做法（自己定的）：原来打算放在守卫里，守卫按值返回就会挪动节点、后来的人可能已经写进了旧地址 |
| `RecursiveMutex` | 16 字节 | 同一个线程要重复拿（接老代码、回调里再进来） | `Mutex` + 持有者 + 次数（第十三批做了；拿几次放几次，不是持有者去放 panic） |

#### 2.2.2 读写锁

| 类型 | 什么时候用 | 偏向 |
|---|---|---|
| `RwLock` | 读多写少，默认选它 | **写优先**：有写者在等时新来的读者先等，写者不会被源源不断的读者饿死（和 `ReaderRwLock` 是同一份实现 `RwLockOf(写优先吗)`） |
| `ReaderRwLock` | 读要尽快、写很少且能等 | 读优先：只要还有读者，写者就等 |
| `FairRwLock` | 读写都不能饿死、要可预期的延迟 | 先来先得（取号排队，连续的读者一起进；叫号时叫醒全部在等的） |
| `UpgradableRwLock` | 先读着看、需要时再改（查缓存、没有再填） | 读锁可以升级成写锁；同一时间只能有一个"可升级的读者"（否则两个都想升级就死锁）；写者和升级时先挡住新来的读者、再等里面的走完 |
| `ShardedRwLock` | 读非常多、从很多线程读（全局配置、注册表） | 16 片：每个线程第一次用时轮着分到一片（自己定的：不按当前的 CPU，线程挪核也不换），读者只锁自己那片（不抢缓存行），写者按顺序锁全部 |
| `SeqLock(T)` | 小数据、读极多写极少，读者完全不挡写者 | 版本号：读者读完发现被改过就重读；写者之间要互斥（内部带一把 `SpinLock`）；`T` 必须能按位拷、对齐不超过 8（值按字用原子操作拷，读写同时碰不算数据竞争） |
| `Snapshot(T)` | 读不加锁的大块数据（资源表、关卡数据），写的时候整份换 | RCU / QSBR：读者线程先 `sync.register_reader()`（退出前 `unregister_reader()`），`load()` 拿到一个只读指针；写者 `publish` 新版本，旧版本记下换掉时的全局纪元，等所有登记过的线程都过了之后的“静止点”（`sync.quiescent()`，引擎每帧调）再释放（`publish` 顺手放、也能自己 `collect()`）；没登记的线程 `load` 在 debug 档 panic |

```zig
var cache: sync.RwLocked(HashMap(u64, Mesh)) = .{};            // 带数据的读写锁（第 2.2.4 节）

fn find(id: u64) ?Mesh {
    var found: ?Mesh = null;
    cache.with_read(|table| => { found = table.get(id); });
    return found;
}

fn remember(a: mem.Allocator, id: u64, mesh: Mesh) !void {
    var guard = cache.write();
    const result = guard.value.put(a, id, mesh);
    guard.deinit();
    return result;
}

var cam: sync.SeqLock(Camera) = .{};      // 渲染线程每帧读、主线程偶尔写
const c = cam.load();                     // 读到一半被改就自动重读
cam.store(new_cam);

var levels: sync.Snapshot(LevelTable) = .{};
sync.register_reader();                   // 读者线程先登记（退出前 sync.unregister_reader()）
const lv = levels.load().?;               // *const LevelTable，到这个线程下一次 sync.quiescent() 之前都有效
try levels.publish(a, new_table);         // 换新版本；旧的过了静止点再放
```

```c
/* Mutex 的 lock 快路径 */
uint32_t e1 = 0;
if (!atomic_compare_exchange_weak_explicit(&m->state, &e1, 1, memory_order_acquire, memory_order_relaxed))
    std_sync_Mutex_lock_slow(m);          /* 自旋几次，再 WaitOnAddress / futex 睡 */

/* SeqLock 的 load：版本号是偶数、读完没变才算数 */
for (;;) {
    uint32_t v1 = atomic_load_explicit(&cam.seq, memory_order_acquire);
    if (v1 & 1) { std_atomic_spin_hint(); continue; }
    app_Camera c = cam.value;
    atomic_thread_fence(memory_order_acquire);
    if (atomic_load_explicit(&cam.seq, memory_order_relaxed) == v1) break;
}
```

#### 2.2.3 等待和协调

| 类型 | 做什么 |
|---|---|
| `Condition` | 配 `Mutex` 等一个条件：`cond.wait_until(&g, \|\| queue.len > 0)` 带条件的写法自己处理"假醒"；也有 `wait_timeout` |
| `Event` | 手动复位 / 自动复位的信号（`set` / `reset` / `wait`） |
| `Semaphore` | 计数信号量：最多 N 个同时进 |
| `Barrier` | 可重复用的屏障：N 个线程都到了再一起走，每一轮返回轮次号 |
| `Latch` | 一次性的倒数：数到 0 放行，之后一直放行 |
| `WaitGroup` | 等一组事做完（`add` / `done` / `wait`，同 Go） |
| `Channel(T)`（在 `std.thread`：`thread.Channel`） | 线程之间交东西的有界队列（同 Go 的 chan）：`send` 满了等，`recv` 空了等、关了而且取完了是 `null`，`close` 以后放不进去是 `error.closed`；不等的 `try_send` / `try_recv`，限时的 `recv_timeout`。不许睡的地方用下面无锁的 |
| `Once`、`Lazy(T)` | 只做一次的初始化、第一次用时才算的值；初始化里 panic 了，别的在等的线程也 panic（不留半初始化的值） |

#### 2.2.4 带数据的锁

把数据和锁放在一起时，`sync.Locked(T).with_lock` 给回调一个 `*T`，`sync.RwLocked(T).with_read` 给 `*const T`，`with_write` 给 `*T`。这些指针只在回调执行期间有效。第二个类型参数指定锁的实现，例如 `sync.Locked(Stats, sync.SpinLock)`。文件和内存的成对操作见 [语法第 10.1 节](syntax.md#101-用普通回调配对资源操作)。

#### 2.2.5 无锁结构

在 `std/thread/lockfree.bsl`、经 `sync` 转出（第十三批做了，用例 `run/lockfree`）；侵入式的两个（`MpscQueue`、`AtomicStack`）节点由调用方给，在里面时不能挪、不能放，`MpscQueue` 有占位节点要在原地 `init()`。

| 类型 | 做什么 |
|---|---|
| `MpmcQueue(T)` | 有界、多生产多消费（Vyukov 的环形队列）；满了 `push` 返回 `false`，空了 `pop` 返回 `null` |
| `SpscRing(T)` | 有界、单生产单消费；音频回调这类实时线程用（不睡、不分配、不拿锁） |
| `MpscQueue(T)` | 无界、多生产单消费（侵入式链表，节点由调用方给） |
| `AtomicStack(T)` | 无锁栈（Treiber），指针带版本号防 ABA（用 16 字节的 CAS，x86-64-v2 起就有） |

#### 2.2.6 统一的边界规则

| 情况 | 怎么办 |
|---|---|
| 同一个线程重复拿非递归的锁（自己把自己锁死） | debug 档记下持有者，第二次 `lock` 时 panic（`try_lock` / `lock_timeout` 照常给 null）；release 档就是死锁（第十三批做了：`Mutex`、`SpinLock`、`RwLock` 的写锁；持有者字段 release 档是 `void`、不占地方） |
| 不是持有者去放锁 | debug 档 panic |
| 锁所在的内存释放了时还锁着 | debug 档 panic（带锁的数据、带锁的对象的 `deinit` 里查） |
| 两把锁的先后不一致（可能死锁） | `--sanitize=thread` 时 std.thread.sync 的锁和 io 的协程锁（`io.Mutex` / `io.RwLock`，阻塞版的 Io 下就是线程锁）带 ThreadSanitizer 的锁注解（同 libc++ 的 `std::mutex`；`std.thread.lockhooks`，用例 `run/tsan_io_locks`），一处先 A 后 B、另一处先 B 后 A 就报 lock-order-inversion，打出两处的 `.bsl` 位置（用例 `run/tsan_locks`，Linux）。改了做法（2026-12-11 自己定的）：原来打算 debug 档自己按线程记拿锁的先后（同 lockdep），TSan 本来就做这个、还顺带查数据竞争，不另写一套；Windows 上没有 TSan，先不查 |
| 协程里拿着线程锁去等 IO / 让出 | debug 档第一次就 panic、说用 `io.Mutex` / `io.RwLock`（会卡住整个事件循环，可是只有几个协程撞在一起时才卡，第 3.3 节；用例 `run/lock_in_coroutine`，2026-12-28） |
| 拿锁时 panic | 程序里 panic 就结束进程，所以没有 Rust 那种"中毒"的锁 |
| 优先级反转（实时线程等普通线程放锁） | 不提供优先级继承的锁（Windows 没有）；实时线程（音频）只用 `SpscRing` 这类无锁结构，文档写明 |
| `SpinLock` 的持有者被换下去 | 转够次数就让出 CPU，不会一直空转；但临界区长的别用它（debug 档持有超过 1 ms 打警告） |
| 等待超时 | 按单调时钟算，改系统时间不影响；`lock_timeout(.max)` 就是一直等 |
| `Condition` 假醒 | `wait_until` 带条件的写法内部循环；裸 `wait` 返回后要自己再查条件，文档写明 |
| `Snapshot` 的读者一直不报静止点 | 旧版本放不掉、内存一直涨；debug 档旧版本攒到 8 个时打一次警告（自己定的：线程没有名字可报，只说有登记的线程没报；`pending_count()` 看攒了几个） |
| 假共享 | 高频的锁、计数用 `CachePadded(T)` 包一层（独占一条缓存行） |
| 热重载 | 锁在状态块里照样保留；后台线程拿着的锁换代码时不受影响（旧版本不卸载） |
| 性能分析 | 开了 `--profile` 时每把锁都报给 Tracy（`TracyCLock*`）：等锁花了多久、谁占着；不开时编没 |

#### 2.2.7 怎么选

| 要的 | 用 |
|---|---|
| 一般的互斥 | `Mutex`（或 `Locked(T)`） |
| 对象很多、每个一把锁 | `ByteLock`；连 1 字节都不想加：`BitLock` |
| 临界区极短 | `SpinLock` |
| 很多核抢同一把 | `QueueLock` |
| 要公平 | `TicketLock`、`FairRwLock` |
| 读多写少 | `RwLock`（写优先）；读得极多、从很多线程读：`ShardedRwLock` |
| 先读、需要时再写 | `UpgradableRwLock` |
| 小数据、读者完全不挡 | `SeqLock(T)` |
| 大块数据、读完全不加锁 | `Snapshot(T)` |
| 实时线程之间传数据 | `SpscRing(T)` |

### 2.3 原子 `std.core.atomic`

```zig
var hits: atomic.Atomic(u64) = .{};
_ = hits.fetch_add(1, .relaxed);
if (ready.load(.acquire)) { … }
var slots: [64]atomic.CachePadded(atomic.Atomic(u32)) = …;   // 每个占一整条缓存行，免得假共享
```

```c
atomic_fetch_add_explicit(&app_hits.v, 1, memory_order_relaxed);
if (atomic_load_explicit(&app_ready.v, memory_order_acquire)) { … }
typedef struct { alignas(64) std_atomic_Atomic_u32 value; } std_atomic_CachePadded_std_atomic_Atomic_u32;
```

- 内存序写全名：`.relaxed` `.acquire` `.release` `.acq_rel` `.seq_cst`；`atomic.fence(…)`、`atomic.spin_hint()`（`_mm_pause`）。
- 边界：`Atomic(T)` 只收 1 / 2 / 4 / 8 / 16 字节、能按位拷的类型（编译期查），16 字节的用 `cmpxchg16b`；
  `cmpxchg` 有强弱两种（弱的可能无故失败，放循环里用）；`load` 不能用 `.release`、`store` 不能用 `.acquire`（编译期报错，C 里这是未定义行为）。

## 3. 任务、协程、IO

### 3.1 任务池 `std.thread.tasks`（自己写的工作窃取，参考 enkiTS）

```zig
fn start(a: mem.Allocator) !void {
    const pool = try tasks.Pool.init(a, .{}); // 核数减一个线程，主线程也干活；给的就是指针。起不了线程的平台（WebAssembly）一个都没有，由等的那一方挨个做完
    defer pool.deinit();
    return render(pool);
}

fn render(pool: *tasks.Pool) !void {
    // 结构化的任务组：块结束时全部做完；一个出错就取消其余的、返回第一个错误
    try tasks.group(pool, |g| => {
        const mesh = try g.spawn(load_mesh, .{ a, "level.mesh" }); // 函数 + 参数元组，参数拷进组里
        const tex = try g.spawn(load_texture, .{ a, "level.png" });
        lv.mesh = try mesh.wait();
        lv.tex = try tex.wait();
    });
    // 按范围切开并行算：切块放进各线程的队列，空了的线程去偷
    tasks.parallel_for(pool, pixels.len, .{ .min_range = 1024 }, |r| => {
        for i in [r.start..r.end) { pixels[i] = shade(i); }
    });
}
```

```c
/* parallel_for：lambda 生成 static 函数 + 栈上的上下文（parallel_for 等全部做完才返回，所以放栈上没问题） */
static void app_render_l1(void *ctx_, std_tasks_Range r) { /* for (i = r.start; i < r.end; i++) … */ }
std_tasks_parallel_for(pool, pixels.len, (std_tasks_ForOptions){ .min_range = 1024 }, (bs_fn_std_tasks_Range_void){ app_render_l1, &l1 });
/* 里面：按 min_range 切块、推进当前线程的双端队列、等待时自己也跑 */
```

- `spawn` 收"函数 + 参数元组"、参数按值拷：循环变量当参数交过去（lambda 里直接用它是警告 S119，Go 早年踩过的坑）；循环外面的变量直接抓，循环里起、循环外面等也对（syntax.md 第 13.2 节）。
- 任务里 `wait` 别的任务时，这个线程先去干别的任务（同 enkiTS 的 `WaitForTask`），不会因为等待把池子占死。
- `group` 接收 `Fn(*Group) !void`。回调中的 `catch |err| return err` 将错误交还给 `group`，后者取消未开始的任务并等已开始的任务完成，再把错误交给调用方。`parallel_for` 也用普通 lambda。
- `parallel_each(pool, xs, |x| => …)`（2027-01-01）：就地改每个元素、没有结果要收的，会失败的用 `try tasks.try_parallel_each(…)`；一共几个线程干活是 `pool.thread_count()`
- `parallel_map(pool, a, xs, |x| => …)`（2026-12-29）：每个元素并行算一遍，结果按原来的次序放进从 `a` 分配的切片；`a` 只在调用的线程用，`f` 里要内存用线程安全的（用了外面那块 `Arena` 是警告 S121）。会失败的结果是 `[]!T`，一个个看；
  有一个失败就算整个失败的用 `try tasks.try_parallel_map(…)`：给次序最前的那个错误，和线程的快慢无关，排在它后面还没开始的不再跑。
- `parallel_reduce(pool, n, opts, init, |r, acc| => { … }, |acc, part| => { … })`（第十五批，取代查询写法的 `.par()`，syntax.md 第 14.1 节）：切块同 `parallel_for`，每块一份从 `init` 起的部分结果（`init` 要是单位元：求和的 0、空的 `List`），做完按块的先后合并进结果（确定、保序）；部分结果放在从池子的分配器要的数组里，要不到时就地整段跑。块里照常写查询。
- 钉在主线程上（第十三批做了）：`g.spawn_with(.{ .on = .main }, f, args)`——改了做法（自己定的）：原来写的 `pool.run_on(.main, …)` 返回的 Future 没有组管，改成组里的一个选项，照样归组；主线程是建池子的线程，它在等（`wait`、组结束、`parallel_for`）时、或者自己调 `pool.run_main()` 时跑这些，池子的线程不碰；池子的线程里等一个钉在主线程上的任务、主线程又不等也不调 `run_main` 就是死锁（文档写明）。
- 优先级 `.high` / `.normal` / `.low`：`g.spawn_with(.{ .priority = .high }, f, args)`（第十三批做了；自己定的：`.high`、`.low` 各一个全局的先进先出队列，`.normal` 照旧走每个线程的双端队列，找活时先高、再普通、最后低，只排先后不抢正在跑的）；取消是协作的：长任务里时不时看 `g.canceled()`。

边界情况：

| 情况 | 怎么办 |
|---|---|
| 组里套组 | 可以；里面的组继承外面的取消：外面取消了，里面的也取消（第十三批做了：任务里起的组以那个任务所在的组为父，`is_canceled` 看祖先） |
| 组已经取消了还 `spawn` | 任务不跑，它的结果没有定义（不要 `wait`；起之前看 `g.is_canceled()`） |
| `Future` 没人 `wait` | 组照样等它做完；它返回了错误时 `group` 交出那个错误，几个都失败时是起得最早的那个（2026-12-29 改的，自己定的：原来笼统地给 `error.task_failed`，那时错误集装不下任意一个任务的错误；现在错误集去掉了） |
| `wait` 两次 | 返回同一个结果（同 Zig） |
| 组结束后还用它的 `Future` | `Future` 的内存归组，组结束就没了：debug 档组结束时把它标成死的、在池子的隔离区里留一阵（最近 64 个），再 `wait` / `is_done` 就 panic（第十三批做了；自己定的：不靠代数号——放掉的内存可能被别人改写或者原样留着，标成死的再留一阵才查得准） |
| 任务里 panic | 程序里结束进程（打出任务的函数名、线程）；测试里也结束（不在测试线程上，`longjmp` 跨不了线程），打出是哪个测试 |
| 任务里阻塞地等 IO | 会占着池子的线程：等 IO 用 `Io`；debug 档一个任务跑了很久不让出时打警告（第十三批做了：`Options.slow_task_ms`，默认 1 秒、0 是不查，一个池子只警告一次；用例 `run/tasks_slow`） |
| 池子 `deinit` 时还有任务 | 正在跑的等它们做完，排队的取消；debug 档打警告 |
| 要可重复的顺序（测试、查问题） | `Pool.init(.{ .threads = 0 })`：所有任务按 `spawn` 的顺序在调用的线程上跑 |
| 数据竞争 | 不查（不追求安全）；`--tsan` 打开 clang 的 ThreadSanitizer（只在 Linux） |

### 3.2 协程 `std.core.co`（自己写；有栈的切栈在运行时，参考 minicoro）

```zig
// 按帧推进的脚本：每帧 resume 一次；让出写在多深的普通函数里都行
fn patrol(e: *Enemy) co.Error!void {
    while (true) {
        e.walk_to(.{ .x = 0 });  try co.wait_frames(60);   // 让出 60 次；被取消时返回 error.canceled
        e.walk_to(.{ .x = 10 }); try co.wait_frames(60);
    }
}
var c = try co.spawn(.{}, patrol, .{ &enemy });   // 函数 + 参数元组（同 thread.spawn），先不跑
c.resume();                                          // 跑到下一次让出或者做完；c.is_done()、c.result()
c.deinit(); // 还挂着就取消它，让出点返回 error.canceled，等它退出后释放栈。

// 生成器：体是 fn (y: *co.Yielder(T), …) !void，try y.put(x) 交出一个值；for 结束、提前 break 时放掉
fn count_to(y: *co.Yielder(u32), n: u32) !void { for i in [0..n) { try y.put(i as u32); } }
for x in co.generator(u32, .{}, count_to, .{10 as u32}) { … }
```

- 第七批做了（自己定的细节）：当前协程按线程记，让出的函数不用收 `*Coroutine`（`co.yield_now()` / `co.wait_frames(n)`，事件版 `Io` 在普通函数里等 IO 时就是这样让的）；
  协程里可以再 resume 别的协程（它让出时回到 resume 它的地方）；`co.Coroutine(R)` 的 R 是函数的返回值。
- 栈大小可配（`.stack_size`），手动 `co.spawn` 默认 56 KiB，`io.Evented` 和 `io.SimIo` 的子协程默认 1 MiB（`co.roomy_stack`；32 位上 256 KiB）——里面跑的是平常的代码，处理一个连接的函数放两个 64 KB 的缓冲是常事，用到的页才真占内存，连接多也不多花（2027-01-02 自己定的，以前 256 KiB：写文件同步的服务器时撞到，两个缓冲加上打开一个文件就溢出、整个进程没了）。栈按页向系统申请（`VirtualAlloc` / `mmap`，`std.sys.pages`），
  函数、参数和结果放在栈的最上面，下面是保护页。POSIX 整段映射再保护最低页（物理页用到才给）。Windows 按需提交（同系统的线程栈、`CreateFiberEx`，参考 corosensei，自己定的）：
  保留整段，只提交最上面交接块和第一帧那几页，紧挨着下面是 `PAGE_GUARD` 的软保护区（两页加协程自己的保证量 16 KiB），用到时内核往下挪、改 TEB 的 `StackLimit`；
  切换时 TEB 的栈范围和 `GuaranteedStackBytes` 跟着协程走（线程的保证量是 64 KiB，协程每个都要提交它，所以给小的）。最下面一页只保留不提交。
  栈大小加交接块、向上取整或预留保护页时溢出，或者映射、提交失败，都返回 `out_of_memory`。调试器里每个协程是一段独立的栈。
- 自己定的做法是只在未启用消毒器的 Release 中缓存栈。已登记的线程按实际页数复用同尺寸栈，避免反复映射、设置保护页和解除映射。只复用已经释放的栈，重新初始化上下文，挂起的协程仍独占原栈。未启动就取消或交出、释放句柄后不能取结果。
- 每线程按大小分 4 格缓存（事件版的 1 MiB 和 `co.spawn` 默认的 56 KiB 各自复用，不再互相挤掉），单块可用区不超过 2 MiB，合计最多 12 MiB 且不超过 256 块（算真占着的：Windows 看提交到哪，别的系统看不出来，一块大的当 64 KiB）；
  Windows 上记着每块提交到哪（协程做完时从它最后切走的帧里取 `StackLimit`），再拿出来时 TEB 照它。最后一块在用栈归还时清空缓存，最多保留刚归还的一块不超过 128 KiB 的小栈。线程退出时清空。POSIX 信号备用栈独立分配、注册和释放。缩小 `.stack_size` 可以减少并发占用，须先测最深调用、递归和 C 回调的栈需求。
- [协程基准](../tools/bench/coroutines/bench.py)用 `python tools/bench/coroutines/bench.py <编译器> --csv <输出文件>` 运行，`--baseline-std <旧版标准库目录>` 可加入对照。计时不含构建和进程启动。内存按任务挂起、完成、事件循环关闭三个阶段相对主协程就绪时的读数统计，Windows 另报私有提交量，Linux 另报虚拟地址空间。
- 切栈是 basalt 的裸函数（`@naked`，`std/core/co/context.*.bsl` 的 `context_switch`：x86_64 的 Win64 和 SysV 各一份；别的架构暂时还调运行时 C 里的 `bs_ctx_*`，一个一个搬）：被调用方保存的寄存器压在当前栈上、只换 `rsp`，MXCSR 和 x87 控制字也存，
  Windows 上连 xmm6～15、TEB 里的栈范围（StackBase / StackLimit / DeallocationStack）、FiberData 和 GuaranteedStackBytes 一起换（C++ 异常、SEH 展开、内核长栈看它们）；
  入口的跳板带展开信息（Linux `.cfi_undefined rip`、Windows 的 SEH、返回地址是 0），协程里 panic 的回溯到协程的入口停住。
  Windows x64 的跳板还带 SEH 处理（同系统的 `BaseFiberStart`）：协程里的异常沿它的栈找不到处理时交给顶层过滤器（崩溃处理）——线程入口那层不在协程的链上，
  以前协程里栈溢出、访问违例一声不响地退出（用例 `run/co_stack_overflow`）。别的都是 basalt。
  带 ASan 编（`--sanitize=address`）时切栈前后告诉它换了栈（`__sanitizer_start_switch_fiber` / `__sanitizer_finish_switch_fiber`，第十二批）：
  否则 ASan 拿线程的栈范围看协程的栈，越界报错、栈上的 use-after-return 都对不上；协程跑完最后一次切出去时不存假栈（它不会再回来）。用例 `run/asan_co`。
- 生成器（用户 2026-12-17 定只留有栈协程，生成器跟着改成有栈的）：`co.generator(T, opts, f, args)` 起一个协程跑 `f(y, args…)`，体里的 `Yielder` 放在它自己的栈上，
  `next()` 恢复它、从 `Yielder` 取值；`deinit` 取消挂着的（停着的 `put` 返回 `error.canceled`）再释放栈；体返回的别的错误 `err()` 拿到。查询当值就是它（syntax.md 第 14.1 节）。
  每个是一段栈：要零开销的序列写带 `next()` 的迭代器结构体（`std.core.seq`）。

边界情况：

| 情况 | 怎么办 |
|---|---|
| 销毁一个挂着的协程 | 有栈协程的 `c.deinit()` 先取消再释放。让出点收到 `error.canceled` 后应显式收尾并退出。未启动时直接释放。生成器同样（`deinit` 让停着的 `put` 返回 `error.canceled`，体经 `defer` 收尾）。 |
| 让出的函数 | 都返回 `!void`，所以要 `catch \|err\| return err`：取消靠它一路退出来 |
| 协程栈溢出 | 栈下面是保护页（两个档都有），溢出就崩，打出来的栈把绕着调自己的一圈收成一行（`… the same 3 frames 13 more times`）、中间的只数个数、最外面从哪进来的照样有（2026-12-31）；崩溃处理报 stack overflow 和调用栈（Linux 在备用栈上；Windows 用协程自己的保证量，跳板的 SEH 处理交给顶层过滤器；用例 `run/co_stack_overflow`）；还没做：报是哪个协程；按用途配大小 |
| 在别的线程 `resume` | 协程绑在创建它的线程上（线程局部变量、"当前协程"都是按线程的）；debug 档换线程 resume 会 panic（创建时记下那个线程的一个线程局部变量的地址，resume 时比，不用问系统的线程编号）；`.migratable = true` 不做（线程局部变量的地址会跨让出点缓存，换线程就读错；多核用多个循环或任务池） |
| 拿着线程锁让出 | debug 档 panic |
| 测试里协程 panic | 和主栈上的 panic 一样：这个测试算失败、后面的照跑（运行时用自己的 `bs_jmp_save / restore` 跳回测试框架：恢复全部被调用方保存的寄存器、不做 SEH 展开、Windows 上连 TEB 的栈范围一起换回主栈的；该协程的栈漏掉，`std.core.co` 的“当前协程”清掉；用例 `run/co_panic`） |
| 生成器做完了还 `next` | 返回 `null`；有栈协程做完了还 `resume` panic（先看 `is_done()`） |
| 协程里调 C 库 | 可以（C 代码就跑在协程的栈上）；C 库要是自己拿锁、存线程局部状态，跨让出时照 C 库的规矩 |

### 3.3 IO `std.core.io`

`Io` 是一个接口（syntax.md 第 12.1 节的 `interface`，和 `Allocator` 同一种"上下文 + 函数表"）。同一段代码能跑在两种实现上：

| 实现 | 做法 | 什么时候用 |
|---|---|---|
| `io.Evented` | 自己写的事件循环（Windows IOCP、Linux io_uring）+ 有栈协程：每个 `spawn` 一个协程，等 IO 时让出给事件循环 | 服务器、大量连接、编辑器的后台 IO |
| `io.Blocking` | `spawn` 用池子里的线程，读写直接阻塞 | 命令行工具、测试（结果确定） |
| `io.SimIo` | 确定性模拟：一个线程上跑协程，时间是虚拟的（都在等时直接跳到最早的计时器；`DateTime.now_utc()` 也跟着走，从 `.start_at` 那一刻起，2026-12-30），就绪的先后可以按种子打乱，文件和网络在内存里，几台机器能断线、停电，能注入故障 | 测看时间的、依赖先后的、出错路径的逻辑，几台机器的协议（快、每次一样，能进 CI） |

`io.SimIo`（第十五批，`std/io/event/sim.bsl`，用例 `run/sim_io`；做法自己定的，思路同 FoundationDB 的模拟、TigerBeetle 的 VOPR、Tokio 的 turmoil）：
`init(a, .{ .seed, .stack_size, .start_ns, .latency, .jitter, .loss })`、`run(f, args)`、`io()`、`now()`、`inject(.{ .op = .write, .path = "log", .after = 2, .times = 1, .err = error.no_space })`。
`sleep` 挂虚拟的计时器，所有的都在等时时钟跳到最早到期的那个（睡一小时也是一下）；`run` 里 `time.Instant.now()` 读虚拟的时钟（`time.virtual_clock`），
所以看时间的代码不用改就能在模拟里跑。`.seed` 是 0 时就绪的先来先跑，不是 0 时按种子随机挑（换几个种子跑，找依赖先后的错；同一个种子每次一样）。
注入的故障按加的先后匹配文件的 open / read / write（`.any` 是哪种都算，`path` 是路径里的一段），前 `after` 次照常、之后 `times` 次（0 是一直）返回给的错误。
**文件在内存里**（用户 2026-12-12 定，直接改公共接口）：`open` / 读写 / `stat` / `delete` / `touch` / `rename` / `make_dir` / `read_dir` / 文件锁都经 `Io` 落到模拟的一棵树上、不碰磁盘；
`put_file(path, data)` 先放好要读的（缺的上层目录一起建）、`file_data(path)` 看写了什么；路径里 `/` 和 `\` 一样、`.` 和 `..` 规范化，相对路径从根算；`read_dir` 按名字排；
删掉还开着的文件照样能读写，关最后一个句柄时才放（同 Linux）；文件锁的 exclusive / shared 同真的，`lock` 等的时候在节点上让出（别的单元放掉时叫醒）。
注入的故障能挑 `.open` / `.read` / `.write` / `.stat` / `.delete` / `.rename` / `.make_dir` / `.read_dir` / `.lock` / `.sync`，套接字的 `.connect` / `.accept` / `.recv` / `.send`
（`path` 看对面的地址和机器名，如 `"10.0.0.1:80 db"`），`.any` 是哪种都算。
**断电**：`sim.power_loss()` 以后 `File.sync` 过的都在、句柄全作废；没落盘的写，种子是 0 时全没了，给了种子就照真的盘——每个 512 字节的扇区、文件的长度各自随机写上了或者没写上（2026-12-29，写数据库的试了才知道全退回太客气：少一次 `sync`、先后写反了、不看校验都测不出来），再打开就是重启后的样子（用例 `run/power_loss`）。
新建、改名、删除也不是马上就算数（2026-12-31，写键值库的压缩时撞出来的：少一次落文件夹，测试里看不出来）：到那以后的 `File.sync`、`fs.sync_dir` 才算，不然只有按先后的前面几步在（种子是 0 时都不在；五秒以前的当系统自己提交过了）。
`run_blocking` 交来的就地跑，子进程照阻塞版（管道是真的句柄、照阻塞版读写）。
计划写的是 `testing.SimIo`，放进 io 是因为它是 `Io` 的一种实现、和别的两种在一起（`testing` 只 import mem）。**还没做**：文件监视。

**网络和几台机器**（2026-12-29，自己定的，`std/io/event/simnet.bsl`，用例 `run/sim_net`、`run/sim_raft`；思路同 Tokio 的 turmoil）：TCP、UDP、本地套接字都在内存里，
一段话在路上走 `.latency`（默认 1 毫秒）加 0～`.jitter` 的随机，数据报按 `.loss` 丢、会晚发先到；`http` 的客户端和服务端不用改就能跑在上面。
`sim.host("db")` 是一台机器（`*io.SimHost`）：地址从 10.0.0.1 起、有自己的磁盘和 localhost，名字能当主机名（`io.lookup`、`http://db/`）；**拿谁的 `io()` 就是在谁上跑**，
不用另外标记协程属于谁。`h.address(80)`、`h.put_file` / `h.file_data`（在整棵树里是 `/hosts/db/…`）。能折腾的：

| 写法 | 发生什么 |
|---|---|
| `sim.cut(x, y)`、`sim.heal(x, y)`；`h.unplug()`、`h.plug()` | 线断了、接上。连接的话接上以后才到（最多晚一秒，照重发的样子），十五分钟到不了算断了；连的一直试，二十秒算了；数据报丢掉 |
| `h.crash()` | 停电：它在等的、以后要做的都是 `error.canceled`，文件退回上次 `sync` 时的样子；连着它的**不知道**，没有限时的读会一直等，发了的等它重新开机才知道 `connection_reset` |
| `h.kill()` | 进程没了、机器还在：写了的都在，系统替它关连接，对面马上读到结束 |
| `h.restart()` | 重新开起来，返回新的 `*SimHost`（名字、地址、磁盘照旧）；旧的那个一直停着，没收完尾的协程碰不到新的 |

照真的样子做、专门让人撞上的：种子不是 0 时收发会切开（一次收不全）；64 KiB 没被收走就发不动；没读完就关，对面是 `connection_reset`；只听 localhost 的别的机器连不上；
都在等、又没有计时器时是死锁，panic 说谁在等谁（`db accepts on 0.0.0.0:80; web reads from 10.0.0.1:80 (db)`）。
不经 `Io` 的那几样（`port()`、`remote()`、`finish_writing()`、`lookup`）经 `net.Simulated` 问模拟的网络。

    var sim = io.SimIo.init(a, .{ .seed, .jitter = .from_ms(15), .loss = 0.05 });
    defer sim.deinit();
    const db = sim.host("db");
    try g.spawn(serve, .{db.io()});

接口跟着改了（2026-12-12）：`stat` / `delete` / `touch` / `rename` / `make_dir` / `read_dir` 从接口上直接调系统的普通函数改成**接口的方法**（默认实现照旧：阻塞版就地做、
事件版交给常驻线程，`io.SimIo` 换掉），加了 `lock_file(f, kind, wait)` / `unlock_file(f)`；`File.try_lock` / `unlock` 跟着收 `io`（`f.try_lock(io, .shared)`、`f.unlock(io)`）。
POSIX 的 `stat` 跟随符号链接，`modified_ns` 在 `i64` 纳秒边界饱和。自己定的，直接从 Basalt 调系统 `fstatat`，保留系统库对旧内核的兼容，不另加一套 `statx` 回退。Linux 按目标架构和 C 库选 time64 布局；MIPS n64 glibc 的 `fstatat64` 与 `fstatat` 即使文件偏移同宽，大小字段也在不同位置。
`real_path(a, path)`（2026-12-23，自己定的）：路径实际指到哪——符号链接、Windows 的联接走到头，`.` 和 `..` 去掉，分隔符是 `/`；路径不在是 `not_found`。
判断两个路径是不是同一个文件夹用（`io.path.absolute` 只按文字规整）：编译器拿它认经链接进来的同一个包。POSIX 经 C 库的 `realpath`，
Windows 开句柄问 `GetFinalPathNameByHandleW`（大小写照磁盘上的），`io.SimIo` 里没有链接、给规整过的；WASI 没有（给错误）。
POSIX 的 `read_dir` 只在读完整个目录后交付列表。中途出错时释放已经复制的名字并返回相应的 `FsError`，不跟随目录项中的符号链接。
`FsError` 加了 `not_empty`（删不空的目录：以前 Windows 给 `access_denied`、Linux 给 `is_dir`，现在两边一样）。

`File` 上按位置的和落盘的（2026-12-27 加的，自己定的）：`read_all(io, a)`、`read_at(io, buf, off)`（可能少读）、`read_exact_at`（读满，不够是 `end_of_stream`） / `write_at(io, data, off)`（不动顺序读写的位置；Windows 的系统接口会挪它，做完放回去，同 Go）、
`len(io)`、`set_len(io, n)`、`sync(io)`（Linux 的 fsync、macOS 的 F_FULLFSYNC、Windows 的 FlushFileBuffers，经 `run_blocking`）。接口上对应 `file_len` / `set_file_len` / `sync_file`，自己写的 Io 能换掉。
一段段地读：`var in = f.reader(io, &buf)`（`take_line`、`take_until` 给的是缓冲里的那一段、下一次读之前有效；要留着的 `read_line`、`read_until` 放进自己给的地方；还有 `read_byte`、`read_exact`；`buffered()` 是缓冲里还有几个没给出去，和 `f.writer` 成对，2026-12-29）；别的来源用 `io.BufferedReader.init(io.stdin(), &buf)`，两个是同一份 `io.Buffered(Inner)`。
`read_file` / `read_all` 先问长度、一次要够、直接读进去（以前 64 KB 一段段地接、最后再缩一次）；没有长度的（管道、`/proc`）照旧一段段接（2026-12-29）。

整个文件映射进来只读：`io.MappedFile.open(fs, path)` / `f.map(io)`，`.bytes` 是一段 `[]const u8`，`deinit` 放掉（2026-12-29 加的，自己定的；`std/io/fs/index.bsl`，用例 `run/map_file`）。
POSIX 的 `mmap`（`PROT_READ`、`MAP_PRIVATE`）、Windows 的 `CreateFileMappingW` + `MapViewOfFile`；映射好了 `File` 就能关。没有映射的（`io.SimIo`、网页里）读进来、写法一样，`mapped` 说是哪一种。
只做只读的：可写的映射什么时候落盘、落了哪几页都说不准（数据库那边的教训），要写用 `write_at` + `sync`。大文件、只看其中几处的用它；小文件 `read_file` 更快（少几次系统调用）；
碰到没读进来的页会等盘，占住的是整个线程，事件循环里要大片读的用 `read_file`。

第七批做了的（`std/io/fs/index.bsl`、`evented.bsl`、`group.bsl`，用例 `run/evented`）。事件版的后端按目标挑实现（2026-12-14 拆的）：
核心（调度、计时器、futex 的等待表、常驻线程、别的线程叫醒）在 `evented.bsl`，系统给的异步 IO 在 `evented_os.windows.bsl`（IOCP）/
`evented_os.posix.bsl`（Linux 的 io_uring；别的 POSIX 系统和起不来时等就绪，`readiness.posix.bsl`），经一组 `ev_` 开头的包内函数接上
（开始一个操作返回 `Start`：交给系统了 / 马上有结果 / 就地做 / 交给常驻线程；做完的经 `ev_next` 交回）：

- 接口加了并发的两个原语（自己定的，照 Zig 0.17 的 `std.Io`）：`spawn(start, ctx)` 起一个并发单元（阻塞版一个线程、事件版一个协程）、`futex_wait` / `futex_wake`（阻塞版睡线程、事件版让出协程）；
  `io.Group`（`spawn(f, args)` / `wait()`）搭在它们上面，同一段代码两边都跑；起的函数会出错（`!void`）时用 `try g.join()` 等：头一个错误交出来、
  带着来路，它一出错别的就都取消（2026-12-30 自己定的，同 Go 的 errgroup）；以后的 `io.Mutex` / `Semaphore` / `Queue` 也搭在 futex 上。
- `io.Evented`：`init(a, .{ .stack_size })`、`run(f, args)`（f 在一个协程里跑到返回）、`io()`；一个线程上的就绪队列 + 计时器堆 + futex 的等待表，
  协程等的时候 `co.park()`（不看取消：IO 在飞时不能提前回来）。`sleep` 是计时器（Windows 上快到点了用高精度的定时器挂到完成端口上等，误差半毫秒上下；完成端口自己的限时按系统节拍走，睡 1 毫秒真要 15 毫秒）；文件读写 Windows 用 IOCP（overlapped 打开、顺序读写的位置记在循环里）、
  Linux 用 io_uring（直接系统调用、不靠 liburing；要 5.11 以后的 `IORING_ENTER_EXT_ARG`）。
  io_uring 起不来（老内核、禁了 io_uring 的容器——Docker 默认就禁、qemu-user）和没有它的系统（macOS、安卓的应用里）走**就绪后端**
  （`std/io/event/readiness.posix.bsl`，2026-12-28 自己定的）：套接字、管道、终端、inotify、子进程先不等地试一次，要等的登记到 epoll / kqueue、
  可读可写了再做，等着的不占线程，取消、限时、关掉句柄马上有结果；普通文件的读写、`stat` 这些和 `run_blocking` 交给常驻线程。以前这些全交给常驻线程
  阻塞地等：最多四个一起等，等着的撤不掉（macOS 上 `http.serve` 停不下来，五个连接就全卡住）。`BASALT_NO_URING=1` 让 Linux 上也走这条，测的时候用。
  自动的，不加公共的开关（用户 2026-12-13 要“没有 io_uring 自动降级能用”“兼容处理不挂住”）。
- **一行起**（`std/io/event/serve.bsl`，2026-12-29 自己定的）：`io.run(|fs| => …)` 起一个事件循环、跑完收掉、返回它的返回值；`io.serve(.{ .port = 7000 }, |conn| => …)` 开一个 TCP 服务，每个连进来的在自己的协程里跑一份，
  `conn` 是 `*io.Connection`（`read` / `write` / `reader()` / `writer()`、`conn.io`），返回以后慢慢关。客户那头是 `var conn = try io.connect(fs, "example.com", 80); defer conn.close();`（查名字、几个地址挨个试、能给一共最多等多久；`conn` 和服务那头的一样）。
  连本机一个没人听的端口时，系统给自己这头挑的端口可能正好就是它，自己连上了自己（Linux 上连临时端口约六万分之一）：`connect` 认得出来，当没人听（自己定的，2026-12-31，同 Go）——不然等服务起来的循环会占住那个端口，服务再也起不来。
  已经在一个循环里时就用那个：旁边还要干别的、要停的，在 `Group` 里跑它，取消那个组。`http.serve` 搭在它上面。
- **网站要的那几样**（2026-12-30，写带登录的留言板时缺的，自己定的；`std/http/forms.bsl`）：`req.read_form(struct { name: []const u8, age: ?u8, mail: bool, photo: ?http.Upload })`
  照名字把表单填进结构体，平常的和带文件的（multipart）都认，缺了哪个、读不成的 `serve` 回 400 说是哪一个；`req.read_query(T)` 同样读查询。
  `req.cookie("session")` / `req.set_cookie(.{ .name, .value, .max_age })`（默认脚本读不到、别的网站替你提交时不带）/ `req.clear_cookie`；`req.redirect("/")`（303）；
  `req.add_header(名字, 值)` 给后面不管哪个 `respond_…` 都加上。`.tls = &id`（`tls.Identity.load(fs, a, "fullchain.pem", "privkey.pem")`）就是 https；一千字节以上的文字对面认 gzip 就压了发（`.limits = .{ .compress = false }` 关）。
  上传的文件整个放在内存里（`limit` 管大小）；大的用 `req.read_parts()` 一段段地读，`try p.save(req.fs, 路径)` 边收边写盘。
- **体面地停**（2026-12-30，写聊天室时缺的，自己定的；`http.serve` 的测试）：上线的服务写 `.stop = .asked`——按了 Ctrl+C、被 `kill`、关了窗口时不再接新的，
  空等着的连接马上断，正在处理的最多再给 `.grace`（默认 10 秒）说完，然后 `serve` 正常返回（同 Go 的 `Shutdown`）；自己什么时候停用 `.stop = .{ .event = &e }`。
  WebSocket、一直推消息的自己不会完：`.on_stop = || => …` 开始停时叫一次，在那里叫它们收尾；处理函数里看 `req.stopping()`。没写 `.stop` 的照旧：系统直接结束进程，或者取消那个组当场断开。
- 网络的 TCP（`std/io/net/index.bsl`，用例 `run/net`）：`io.Address`（IPv4 / IPv6 + 端口、`parse`）、`TcpListener.listen / accept / port / close`、
  `TcpStream.connect / read / write / write_all / close`；接口加了 `tcp_listen` / `tcp_accept` / `tcp_connect` / `sock_recv` / `sock_send` / `close_socket`。
  别处（`io.blocking()`）建好的套接字、监听也能在循环里用：第一次用时接到完成端口上，接在别的循环上的交给常驻线程（2026-12-30：以前 Windows 上就地阻塞着做，一个 `accept` 就把整个循环停住）。
  事件版 Windows 用 AcceptEx / ConnectEx（经 `WSAIoctl` 拿函数地址）/ WSARecv / WSASend 接 IOCP，Linux 用 io_uring 的 ACCEPT / CONNECT / RECV / SEND。
- 取消和超时（用例 `run/cancel`）：`Io.spawn` 返回句柄（事件版是协程、阻塞版是空），`Io.cancel(unit)`；事件版取消时在睡的作废计时器、马上叫醒，
  在等系统的撤掉操作（Windows `CancelIoEx`、Linux `IORING_OP_ASYNC_CANCEL`），等的操作返回 `error.canceled`（`FsError` / `NetError` 加了它，`sleep` 返回 `Canceled!void`），
  已经做完的照常返回；取消以后再等的操作直接返回 `error.canceled`；等锁、`Group.wait` 不算，等 `Queue` 的算（`get` 给 null、`put` 给 `error.canceled`，2026-12-29）。
  起一组就写 `defer g.deinit()`（取消、等它们都退出；只 `cancel` 不等的话它们用着的局部变量先没了，编译器会提醒）。`Group.cancel()`、`io.with_timeout(io, a, d, f, args)`（超时取消、返回 `error.timed_out`，
  先做完的马上返回）。单独一次连、收、发限时用 `TcpStream.connect_within` / `read_within(io, buf, d)` / `write_within`（用例 `run/read_within`）；当字节流用的（`io.stream`）给 `.deadline`（到哪一刻为止）、`.stall`（一次读写最多等多久），到了 `failure` 是 `timed_out`：到了报 `error.timed_out`、什么都没收走、连接照常能用；阻塞版用 poll，
  事件版到点撤掉那次收，两版一样能停。阻塞版的线程打不断：取消只是记下（自己定的，以后可以用 `CancelSynchronousIo` / 信号打断）。
- **正等着的时候这头被关掉**（2027-01-02，自己定的，用例 `run/closed_while_waiting`）：一个协程在 `accept` / `read` / `write` / `recv_from`、读管道，别处把它 `close` 了，
  等的那个马上带着 `error.closed` 回来（同队列、通道关了的说法，同 Go 的 `net.ErrClosed`）——“别处把监听关掉来停服务”这样写就行；收、发正好撞在关的那一瞬，也可能说成断了、读完了（各系统不一样），`accept` 和收数据报的只说 `closed`。`error.canceled` 只说自己这个协程被取消。
  Windows 的完成端口、epoll / kqueue 本来就叫得醒；io_uring 的操作自己攥着那个文件，关句柄不会完成它（以前永远不醒），所以环这边按句柄记着挂了哪些操作，关以前撤掉、当场交给内核
  （攒着没交的是照句柄号认的，关掉以后号可能马上给了新开的）；Windows 上接在完成端口上的句柄整个进程一张表（`std/io/win32.windows.bsl` 的 `Place`），同一个号换了主人照“第几个生的”认。阻塞的线程：真有线程等在上面的套接字先 `shutdown` 再关（没有人等的不：它动的是套接字本身，一头交给了子进程的，孩子那头会一起断，
  用例 `run/socket_to_child`），Windows 的管道先 `CancelIoEx`
  再关（不然 `CloseHandle` 要等到读完）；**Linux、macOS 上阻塞地读管道、等文件监视的线程叫不醒**，要能停的用事件循环、或者限时。
- **`io.run` 在哪都能跑**（2027-01-02，自己定的，用例 `run/run_anywhere`）：WebAssembly 换不了栈、没有协程，那里就在当前线程上照阻塞的做，`f` 拿到的是 `io.blocking()`；`Group.spawn`、`thread.spawn` 给 `error.unsupported`（以前是链接器说 `undefined symbol: epoll_ctl`）。
- **在一种 Io 里建、换另一种用**（2027-01-02，用例 `run/io_crossed`）：文件、管道、套接字在事件循环里打开、交给 `io.blocking()` 或者另一个线程上的循环读写、关掉，都行，三种后端一样。
  Windows 上循环打开的文件没有自己的位置（overlapped），读到哪、往哪个完成端口报都在那张表里：不是自己的走“等自己的事件”那条路，通知不往人家的端口投。循环的 `Io` 本身不能拿到别的循环里用（当场 panic，说用 `io.current()`）。
- 子进程（`std/io/process/index.bsl`，用例 `run/process`）：`io.process.spawn(io, .{ .argv, .cwd, .stdin / .stdout / .stderr = .inherit / .pipe / .ignore / .{ .file = f } })` 得到 `Child`（管道的父进程这头是 `File`），
  `.env = &.{ .{ .name = "NAME", .value = "值" } }` 在父进程的环境上改这几个再给它（`null` 是去掉；父进程自己的不动，2026-12-25），
  `c.wait(io)` 返回退出码（所在的协程被取消时把它连它起的结束掉再回来，同 `run`；要它接着跑的用 `spawn_detached`）、`c.kill(io)` 连孙进程一起结束（Windows 的作业对象、Linux 的进程组）；`io.process.run(io, a, cmd)` 两个管道一起读、收齐输出和退出码；`run(io, a, cmd, .{ .input = text })` 从标准输入交给它一段（边写边读，多长都不会互相卡住，2026-12-29），`run(io, a, cmd, .{ .timeout = d })` 限时（等的是“两个管道都读完、它也退了”，不占常驻线程，2026-12-30；到时间 kill 整棵进程树、它起的后台进程还拿着管道的也算没完，`Output.timed_out`）；所在的协程被取消了也一样结束它们、给 `error.canceled`（用例 `run/process_limits`）。
  标准流能直接接到开着的文件上（shell 的 `>`、`<`；2027-01-02，用例 `run/process_to_file`）：`.stdout = .{ .file = log }`，从这边读到、写到的地方接着；`.stderr = .stdout` 是跟着标准输出走
  （`2>&1`，两样照写的先后混在一处，`run` 也认）；`.stdin = .{ .file = one.stdout.! }` 把两个程序串起来，不经过 shell；`io.std_file(.stderr)` 是本进程自己的标准流。`run` 里写明去哪的照写的，
  没写的才收进 `Output`。Windows 上事件循环打开的文件是 overlapped 的，孩子照普通的写会失败：另开一个普通的句柄给它（`ReOpenFile`），起完就关。
  Windows 只让子进程继承给它的三个句柄（`PROC_THREAD_ATTRIBUTE_HANDLE_LIST`）、参数按 MSVC 的规矩拼；Linux 用 `posix_spawnp`。
  同一个 `Child` 几个协程、几个线程可以一起用（传指针）：一个在 `wait`，别的 `stop` / `kill` / `ask_to_stop` / `try_wait`；等几次都是同一个退出码，
  句柄等在等的都走了才关，收掉以后的停、结束什么也不碰（进程号可能给了别的程序）。记在 `Child.fate` 里（一把锁、几个在等、退出码），POSIX 先 `waitid(WNOWAIT)` 等到它结束、
  再拿着锁收掉（2027-01-02，用例 `run/process_shared`；以前谁先等到谁关句柄，另一个拿着废句柄去等，Windows 上整个程序崩掉）。
- **被要求停下**（2026-12-25，自己定的，`run/stop`）：Ctrl+C、关终端窗口、`kill`、注销关机，系统平时直接结束进程。要先收尾的叫一次
  `const stop = process.catch_stop();`，从这时起不结束，给的事件（`std.thread.sync.Event`）变成 set，收尾、退出由程序自己做（循环里看
  `stop.is_set()`，没别的事就 `stop.wait()`）；接过来以后再来一次就马上结束，收尾卡住了停得下来（同 docker、cargo 这些命令行的习惯）。
  协程里等它用 `process.until_stop(fs)`（别的协程照跑），要停时整组取消的用 `Group.join_until_stop`。
  只有一个事件、不分是哪种信号：要的都是“收尾、退出”。Windows 是控制台的处理函数（关窗口时系统只等 5 秒），POSIX 是 SIGINT / SIGTERM / SIGHUP
  （`nohup` 起的照旧不理 SIGHUP）；`struct sigaction` 的布局按系统、架构、C 库的那张表在崩溃处理里（`std.diag.runtime.crash`），经运行时的 `bs_signal_set` / `bs_signal_put` 共用（`std/sys/signals.bsl`）。
- **一整行交给系统的命令行** `process.shell("git log | head -5")`（2026-12-30 自己定的，`run/process_shell`）：给的是一个 `Command`，`run`、`spawn` 都收，
  别的选项照旧添（`.{ ..process.shell(line), .cwd = dir }`）。Windows 走 `cmd /d /s /c`，这一行原样交过去、不按 MSVC 的规矩转义（那样会多出反斜杠）；别的系统是 `sh -c`。
  一直跑着的服务（几个协程、`http.serve`）最外面用 `try g.join_until_stop()`（2026-12-30，写照时间表跑命令的小守护时加的）：都做完，或者按了 Ctrl+C 就取消它们、等它们退出；
  有一个出错的照 `join` 交出来——自己写 `while (!stop.is_set()) sleep` 的，里面的服务出错停了也看不见。信号处理函数里叫不醒事件循环，每 100 毫秒看一眼（自己定的）。
- **前台跑一个程序** `process.run_foreground(io, cmd)`（同一天，`run/foreground`）：标准流、终端整个给它，Ctrl+C 归它管，这边不跟着死、
  等得到它收完尾，给退出码（同 C 的 `system`、shell 起程序）。`basalt run` 这些命令用的就是它。为它改的：Linux、macOS 上标准输入输出都是
  这边的终端的子进程留在同一个进程组——以前每个都自己一组，在终端里一读输入就被停住（SIGTTIN），Ctrl+C 也到不了；
  Windows 上这个进程自己不理 Ctrl+C 时（Git Bash 的后台任务起的），伪终端里起的恢复成默认的。
  **伪终端**（2026-12-25，自己定的，用例 `run/terminal`）：`.terminal = .{ .cols, .rows }` 把它起在一个伪终端里——它以为对面是真的终端（有颜色、能全屏、一个个按键地读），
  `Child.stdin` 写进去的是按键、`Child.stdout` 读出来的是它画的（带转义序列，错误输出也在里面），`c.resize(size)` 换大小；它结束以后读到 0，两个系统一样
  （Windows 的 ConPTY 不会自己断，挂了个等子进程的回调去关；Linux 的主端给 EIO，当读到结尾）。Windows 是 `CreatePseudoConsole`，Linux 直接开 `/dev/ptmx`（不链 C 库的程序也能用），
  macOS 经 `posix_openpt`；子进程自己一个会话、拿它当控制终端。`TERM` 不替调的人设。解释转义序列不在标准库里（界面库的 `ui.term`）。
  它是那里面的会话的头、终端是它的控制终端：Ctrl+C、作业控制、`/dev/tty` 都照常；按键来的信号（INT、QUIT、HUP 这些）恢复成默认——从忽略着它们的环境里
  （nohup、后台任务）起来的程序，里面的终端按 Ctrl+C 一样有用。macOS 上自己 fork（同 forkpty）：那里的 `posix_spawn` 先打开文件、后另起会话，
  拿不到控制终端；子进程那头没人打开过时设不了大小，所以先替它开着；另让它打开一下 `/dev/tty`，退出时系统才等没读走的输出被读完（都照 xnu 的源码核实的）。
  事件版等结束：Windows 线程池的等待把完成包投进完成端口、Linux 的 pidfd 交给 io_uring；管道在事件版里走 IOCP / io_uring。自己定的：等结束不响应取消（要停先 kill），
  Linux 上被信号结束的退出码是 128 + 信号号（同 shell），环境变量跟着父进程。
  `io.stdin()` 直接读取文件描述符。`io.stdout()` 和 `io.stderr()` 与 C 共用 stdio 缓冲（Windows 不链 C 库，自己攒），写标准错误前先刷新标准输出。
  **标准输出什么时候出去**（2027-01-02，自己定的，用例 `run/stdout_held`）：接在终端上是马上、按行；接到文件、管道上攒着写（一行一次系统调用的话，Windows 上一百万行 19.8 秒，攒着 0.3 秒），
  但是程序一歇下来就看得见：POSIX 上睡觉、读标准输入、事件循环没事做的时候先写出去，Windows 上攒下的最多留十来毫秒（有个线程替它写）。起子进程、写标准错误、退出、panic 以前都先写出去，先后不乱。
  一直在算、不歇的 POSIX 程序要人看着进度的，自己 `io.stdout().flush()`。`io.redirect_output` 原子地发布进程回调和上下文，线程内的测试捕获优先于进程回调。回调可以更换自身，调用者应保证旧上下文存活到已进入的回调结束。热重载应答写入文件，不经过输出回调。
  `io.process.env_var(a, "NAME")` 读环境变量并返回副本，空值给空切片，名称无效或变量不存在给 `null`。`set_env(name, null)` 删除变量，空名称、含等号的名称和内嵌零字节返回 `invalid_argument`。`environ(a)` 给独立快照。改动环境和读环境不要并发执行。
  终端（`std.io.terminal`，2026-12-28 自己定的）：`terminal.size()`；`terminal.read_password(a, "口令：")` 读一行不显示（2026-12-30），`terminal.ask(a, "名字 [林]：", "林")` 问一句、`terminal.confirm("真的删掉？")` 问是不是（2026-12-31）；进度条 `terminal.Progress.init("reading", .{ .total, .bytes })`（2026-12-31：写在标准错误的最后一行，不是终端时一个字不写，哪个线程都能 `add`，`note` 在它上面打一行）；`$"{terminal.paint("failed", .{ .fg = .red, .bold = true })}"` 是带颜色的字（不是终端、`NO_COLOR` 时就是原来的字，宽度照常）；
  整屏的程序 `var t = try terminal.open(.{}); defer t.deinit();`——`t.page` 是格子（`print(列, 行, 样子, $"…")`、`put`、`fill`），`t.show()` 只写变了的，`t.next(等多久)` 给一个键 / 一段粘贴 / 鼠标 / 换了大小，
  键按名字认 `k.is("ctrl+c")`（名字写错是编译错误）。panic、崩溃时先还原终端再打报告。Windows 用虚拟终端输入，别处用 termios，解析同一份。用例 `run/terminal_screen`（在伪终端里起自己）。
  把终端整个转给另一个程序的（录屏、远程的 shell）用 `t.read(&buf)` / `t.write(bytes)`：原样的字节，不解成键（2027-01-02，用例 `run/terminal_raw`）。
  夹在管道中间也能开（`ls | pick | xargs rm` 里的 pick、less 这样的）：`terminal.open(.{ .tty = true })`——标准输入、标准输出接着管道的那一头改走这个进程自己的终端（`/dev/tty`、`CONIN$`、`CONOUT$`）。
  自己定的：要明写，不自动改道——`prog > 文件` 时打不开、印普通文字是对的，占人家的屏幕不对（2027-01-02，用例 `run/terminal_in_pipe`）。
  **能改的一行**（2027-01-02，自己定的，`std/io/terminal/line.bsl`，用例 `run/terminal_line`）：一问一答的程序用 `var in = terminal.LineReader.init(a);` `while (try in.ask("> ")) |line| { … }`——左右改、按词走和删、上下翻以前打过的、Ctrl+R 倒着找
  （先打几个字的只翻那样开头的；`load` / `save` 存成文件）、`in.complete` 给 Tab 补全；空行上 Ctrl+D、连着两次 Ctrl+C 是到头（null），一次 Ctrl+C 是这行不要了。标准输入不是终端的不打提示、照读，同一段代码两种都对。
  整屏程序里的输入框用 `terminal.Field`：`f.handle(e)` 说字变了没有，`f.draw(&t.page, 列, 行, 占几列)` 连光标一起画，窄的时候跟着光标走。`basalt debug` 的命令行就是它（Tab 补命令、函数名、变量和字段）。
  命令行读成一个结构体（`std.io.process.cli`，2026-12-28 自己定的）：`const args = cli.parse(Args);`——字段就是选项（`out_dir` 是 `--out-dir`），类型管怎么读，
  有默认值、是 `?T` 的可以不写，没有默认值的按位置给（能不写的标 `@cli.Place`：`[file]`），最后一个是切片的收下剩的；命令没写错、事没办成的用 `cli.die($"…")`（退出码 1，不提 --help；`cli.fail` 是命令写得不对的，退出码 2；2026-12-29），子命令是 `union(enum)`；`--help` 照字段的文档注释打出来，写错了说哪里不对、像哪个，退出码 2。
  单字母写 `@cli.Short('p')`（写了它、又没有默认值的是一定要给的选项：`-u lin`，没给说 `--user <text> is required`，2026-12-31），不要单字母的写 `@cli.Named to: []const u8`（`--to x`，2027-01-01；一定要给的里头有的标了 `@cli.Place`、有的什么也没标，编译期就问清楚是哪样），名字就一个字母的字段本来就是（`n: u32 = 200` 是 `-n 200`）；替别人跑程序的工具最后写 `@cli.Rest args: []const []const u8 = &.{}`，轮到它以后的词带不带 `-` 都原样归它；自己的类型给 `pub fn parse(text: []const u8) !Self`；测试里用 `cli.read(Args, a, words, &trouble)`。
  几个子命令共用的选项写成一个结构体，当字段放进去就并在一起（2026-12-31，自己定的：不用写属性；组里每个都要能不写，自己有 `parse` 的结构体是值、不是组）：`serve: struct { folders: Folders, port: u16 = 8000 }` 是 `serve --from x --port 80`。
  命令行参数：`var args = try io.process.args(a);`，用完调用 `args.deinit(a);`，`args.list[0]` 是程序（UTF-8；Windows 把 `GetCommandLineW` 按 MSVC 运行时的规矩自己分，
  `split_command_line` 是它的分法、和 spawn 拼的反过来——自己定的：不用 `CommandLineToArgvW`，它在 shell32 里，链接了每个程序启动都要载；Linux 是运行时记下的 argv）；
  空的路径（`path.parent("a.txt")` 给的就是空的；2026-12-30 自己定的）：`read_dir`、`walk`、`glob`、监视、`make_path` 当成当前目录，`delete`、`delete_tree` 报 `invalid_path`，`exists` 是没有
  （用例 `run/empty_path`；Windows 上原来 `read_dir("")` 列的是整个盘的根目录）。
  当前目录 `io.process.cwd(a)`（分隔符是系统的）。
  结束本进程：`io.process.exit(code)`（C 的 `exit`，直接结束进程，同 Zig；还没跑的 `defer` 不跑；要跑完再退的让 `main` 返回 `u8`；用例 `run/process_exit`）。
- 协程用的锁和队列（`std/io/event/locks.bsl`，用例 `run/io_locks`）：`io.Mutex`、`io.Semaphore`、`io.Event`、有界、能关的 `io.Queue(T)`，等的时候经 `Io.futex_wait`
  （阻塞版睡线程、事件版让出协程），等的方法收 `io`（`m.lock(io)` 给守卫）；自己定的：等锁不响应取消，会一直等下去的
  （队列、事件、条件变量、信号量、屏障，带不带时限）都响应、返回 `error.canceled`（2026-12-29 先改的队列，12-31 全改了：预览服务里等“有新版本”的协程取消不醒，组一 `deinit` 就关不掉）；
  收尾时非等到底不可的用 `wait_uncancelable`；Mutex 不自旋。`RwLock`、`Condition`、`Barrier` 也有。
  带时限的（2026-12-30，写一个照时间表跑命令的小守护时缺的；用例 `run/io_wait_timeout`）：`event.wait_timeout(fs, d) !bool`、`queue.get_timeout(fs, d) !?T`（到时间 `error.timed_out`、关了 null）、
  `condition.wait_timeout(&g, d) bool`；前两个响应取消。经 `Io.futex_wait_within`，事件版、模拟的各挂一个计时器，先叫醒的作废它。
- `io.run_blocking(io, f, args)`：在另一个线程上跑阻塞的调用、拿返回值，事件版让出协程等它（`Io.call_blocking`；做完时从那个线程叫醒循环：
  Windows 投完成包、Linux 写一个挂在 io_uring 里的 eventfd）；自己定的：一次起一个线程（DNS、阻塞的 C 库本来就是毫秒级），要大量时再接线程池。
  DNS 搭在它上面：`io.lookup(io, a, host, port, within)`（getaddrinfo，按系统排好的顺序；用例 `run/net`）。`within` 是最多等多久（2026-12-29 加的）：getaddrinfo 打不断，DNS 不通时一等二十几秒，
  以前 `http.fetch` 给了 1 秒的超时也卡这么久；给了时限的在单独的线程上查，到点了这边先走、那个线程自己收尾。`io.connect`、HTTP 客户端的超时都把查名字算在里面。
  `Address` 直接打就是 `1.2.3.4:80`、`[::1]:80`（`Address.parse` 认的样子，IPv6 照 RFC 5952 省 0；2026-12-28）。
  打不开的文件、起不来的程序、连不上的地址、查不到的名字，标准库在出错时记下是哪个（`bs_error_about`；自己的代码写 `return diag.fail(error.x, $"line {n}: …")`，或者 `errdefer diag.error_about(…)`；自己接住了要说一声的写 `$"can't load it: {diag.why(e)}"`，光写 `{e}` 只有错误名，2027-01-01；接住一个、添上第几行再交出去的 `f() catch |e| return diag.fail(e, $"line {n}: {diag.why(e).words()}")`，外面看到的是添过的这句，
  `errdefer` 里顺手记的才让着里层，2027-01-02）：`main` 带着错误退出打
  `error.not_found: posts/b.md`，`.!` 落空时在来路前面打一行（2026-12-28 自己定的：光说 not_found，谁都得回去加打印）。
  错误处理完了（`catch`、`else |e|` 那一支走到底）来路和附着的话就清掉（2026-12-30 自己定的）：不清的话，后面交出去的要是个存着的错误
  （结构体里放着的、事件循环在别的线程上做完带回来的），就接在早处理掉的那个后面，报的是另一个文件。换一个错误交出去的
  （`catch return error.x`）沿用原来的来路。
  **错误跨线程带着来路**（`thread.Trail`，2026-12-29 自己定的）：线程、任务、协程的结果是错误时，在那边经过哪几处、碰的是哪个文件一起带回来，
  `Thread.join`、`Future.wait`、任务组、`try_parallel_map` 接着往后记，打出来是连着的一条。没出错时不花什么（多存一个空的切片）。
- UDP：`io.UdpSocket.bind / send_to / recv_from`（`Datagram` 带发来的地址，缓冲小了只收前面那截）；事件版 Windows 是 WSASendTo / WSARecvFrom、
  Linux 是 io_uring 的 SENDMSG / RECVMSG；Windows 上关掉了“发给没开的端口以后下一次收报错”（`SIO_UDP_CONNRESET`，和 Linux 一样不报）。
- 文件监视（`std/io/fs/watch.bsl`，用例 `run/watch`）：`io.Watcher.init(io, a, dir, .{ .recursive })`、`w.next(io)` 给 `Change`（created / modified / deleted / renamed_from / renamed_to / overflow，
  路径相对监视的目录、`/` 分隔）；`init` 返回以后的变化一个不漏，不用等到第一次 `next`；Windows 是 ReadDirectoryChangesW（事件版接完成端口），Linux 是 inotify（递归时给每个子目录加监视、新建的目录补上，
  事件版用 io_uring 读）；一批里连着的同一个文件的同一种变化只报一次；系统的缓冲满了报 `.overflow`（要重新扫）。
  macOS 是 FSEvents（2026-12-28；运行时打开 CoreServices，不用链接时带框架；系统在自己的线程上报，经一根管道交给等的那边）：一份管整棵子树，
  不像 kqueue 要给每个文件开一个句柄；一小段时间里对同一个文件做的几件事它合在一起报，这里照文件还在不在分成 created / modified / deleted / renamed。
  要“这些文件变了”的用 `for c in try w.next_batch(fs) { … }`（2026-12-30，写守护时存一次盘重读了两遍）：等到有变化、再安静 100 毫秒（能给别的），一个文件一条，照这段时间前后比——
  只有 created、modified、deleted 三种：新建又写是 created，写临时文件再改名盖过去是 modified（改名来的都算它：Linux 上看不出原来有没有），新建又删的不报；一直有变化的（正在编译的文件夹）最多攒 20 个安静的时长就给。读变化能限时了（`WatchReq.within`，三种系统、两种后端都有）。
- 文件系统的缓存（`std/io/fs/file_cache.bsl`，2026-12-13 给常驻的编译器加的）：`io.FileCache` 的 `read` / `stat` / `is_file` / `is_dir` / `read_dir`
  结果记下来（读文件按大小和修改时间认，不存在也记），`watch(dir)` 以后 dir 下面没有变化通知就不再碰文件系统（每个目录一个线程等 `io.Watcher`，
  记下变了哪些路径，只有它们和它们所在的文件夹重新问）；几个线程能一起用；给出去的内容归缓存，变了以后换下来的旧内容留到 `sweep`。通知是异步的（存盘以后马上读可能还是旧的）。
  `watch` 在目录里建一个临时文件再删掉、等监视报上来才用这个目录（同 watchman 的 cookie；等不到、写不了就照常 stat）。
- Future 和 select（`std/io/event/group.bsl`，用例 `run/futures`）：`io.future(io, a, f, args)` 并发地跑、`fut.wait()` 拿返回值（含错误）并放掉它、`fut.cancel()`；
  `io.select(io, a, &[_]io.Selectable{ … })` 给先做完的那个的下标。叫醒 select 的计数放在堆上、带引用计数（做完的一方从 Future 上 xchg 到它就持有一份），
  做完的一方不会往已经返回的 select 的栈上写；同一个 Future 同时只能在一个 select 里。
- 本地的流套接字（用例 `run/net`）：`io.LocalListener.listen(io, path)` / `accept`、`io.LocalStream.connect(io, path)`，读写同 TCP；两个平台都是 AF_UNIX
  （自己定的：Windows 10 1803 起有，不用命名管道，两边一套接口、事件版跟 TCP 走同样的收发）；Windows 上 accept 用 AcceptEx、connect 交给常驻线程（ConnectEx 不支持 AF_UNIX），
  `close` 时删掉套接字文件。
- 事件版的元数据操作（stat / 删除 / 改名 / 建目录 / 读目录）和 `run_blocking` 交给几个常驻线程（第一次用时起、忙不过来时再加，照核数最多 4 到 32 个，`Options.blocking_threads` 能定；2026-12-29 以前写死 4 个）；
  Windows 上起进程也交给它们（2026-12-29）：起一个要几毫秒到几十毫秒，以前占着循环的线程，32 个协程起 200 个 `cmd` 要 4.6 秒，现在 0.96 秒，和线程版一样；
  别的线程的 `futex_wake` 请循环的线程去叫（Windows 投完成包、Linux 写 eventfd），会这样叫的要在 `Evented.init` 里设 `.wake_from_threads`
  （不然“所有协程都在等”当成死锁）。
- 阻塞版的取消不做了（2026-12-10 自己定的）：阻塞版给命令行工具和测试用（结果确定），要打断正在等的线程得在每个系统调用上配 CancelSynchronousIo / 信号，
  代价大、还打不断调进 C 库的；要取消、超时的代码用事件版（`with_timeout` 在阻塞版上照样等函数做完、报 timed_out）。
- **等的入口只有一个**：要等的操作是一个值 `io.Op`（要做什么 `Req`、结果 `Res`、实现私用的一块），`Io` 只有 `submit(op)` 一个等的入口（在调用的地方等完：
  事件版在循环的协程里让出、别处阻塞地做）；`io.read`、`sleep` 这些是接口上的普通方法，经它等。事件版每种操作拆成 start（交给系统、挂计时器、记进 futex 的等待表、
  交给常驻线程）和 finish（在循环的线程上把系统的结果翻成 `op.res`），就绪队列里放的是要叫醒的协程。
  用户 2026-12-10 定的“IO 操作也能 await、任务等的时候只占帧”（`_op` 的写法、`await_all` / `await_any` / `await_timeout`、无栈的任务单元）2026-12-17 随无栈协程去掉：
  同时等几个用 `io.Group` / `io.future` 逐个 `wait`，先到的用 `io.select`，限时用 `io.with_timeout`，每个并发单元在事件版里是一个有栈协程。
  顺手修的：取消一个刚做完、还没轮到跑的协程，以前会把它第二次放进就绪队列（叫醒以后才清它在等的记录），现在做完时就清。
- UDP 的广播和组播（2027-01-01）：`s.allow_broadcast()` 以后往 `Address.broadcast(port)` 发；`s.join(组, 网卡)` 加入组播组，`UdpSocket.bind_shared` 几个程序
  共用一个端口（mDNS 的 5353），`s.multicast(.{ .hops, .echo, .on })` 定怎么发。
- **体面地停子进程**（2027-01-01，自己定的；`run/child_stop`）：`child.stop(io, grace)` 请它停下、等它收尾，到时间还没完就连它起的一起结束，给退出码。\n  POSIX 发 SIGTERM；Windows 发 Ctrl+Break，起的时候要写 `.own_group = true`（自己一个进程组，不然会打到自己头上；也因此终端里的 Ctrl+C 到不了它），\n  有窗口的叫它关窗口，窗口程序起的子进程进它藏着的控制台里喊。窗口程序（自己没有控制台）起的命令行工具不再弹黑窗口。没把 own_group 当默认：按 Ctrl+C 时不接的父进程一退，子进程就没人管了。\n- 还没做：双栈监听。
- 2026-12-29 加的：`TcpStream.remote()` / `local()`（两头的地址；`http.Request.remote()` 是请求从哪来的）、`UdpSocket.recv_from_within`（限时收一个数据报）。

能做的：

- **POSIX 文件偏移**由 `std.sys.posix` 统一使用 `i64`，文件、堆映射、io_uring、调试器和符号读取共用绑定。32 位 glibc 同时选 `open64`、`pread64`、`pwrite64`、`lseek64`、`mmap64`，避免只放宽读写参数却在打开时限制大文件。musl 和 64 位系统走默认符号。`mmap` 失败值仍是全 1。
- **文件**：打开、读写（含按偏移）、`stat`、改名、删除、遍历目录、建目录、文件锁、原子替换、**监视文件变化**（`ReadDirectoryChangesW` / inotify / FSEvents：热重载、资源热加载用）；
- **网络**：`TcpListener` / `TcpStream`、`UdpSocket`、DNS 解析、本地管道（Windows 命名管道、Unix 域套接字）；
- **进程**：起子进程（带管道）、等待、结束整棵进程树；
- **时间**：`sleep`、计时器、截止时间；**终端**：标准输入输出、原始模式；**信号**：Ctrl-C；
- **并发**：任务组、`Future.wait` / `cancel`、超时、`select`；协程之间用的 `Queue(T)`（有界、能关）、`Mutex`、`RwLock`、`Semaphore`（限制同时几个，比如最多 8 个下载）、
  `Condition`、`Event`、`Barrier`——和 `std.thread.sync` 同名同用法，只是等待时让出协程而不是让线程睡；
- **调阻塞的 C 库**：`io.run_blocking(f, args)` 交给 `std.thread.tasks` 的线程池跑完再回来（协程里调 SQLite 这类阻塞的库不卡事件循环）。

```zig
fn serve_once(fs: io.Io, listener: io.TcpListener) !void {
    const conn = try listener.accept(fs);
    defer conn.close(fs);
    var buf: [4096]u8 = undefined;
    const n = try conn.read(fs, &buf);
    try conn.write_all(fs, buf[0..n]);
}
// g.spawn(serve_once, .{ fs, listener })：事件版里一个有栈协程，等 IO 时让出；阻塞版一个线程
```

监听器由外层管理，连接只归这一次。被取消时正在等的读写返回 `error.canceled`，`defer` 照常关连接。

- **取消**是协作的：组被取消、超时到了，正在等的 IO 操作返回 `error.canceled` / `error.timeout`，`catch |err| return err` 一路交上去，每层负责自己的资源。
- **重试**（2026-12-31 自己定的）：`try io.retry(fs, .{ .attempts = 5 }, || => fetch(fs, a, url))`：出错了隔一会儿再来，隔的时间每次翻倍（`first` 起、
  最多 `most`）、带随机，一共 `attempts` 次或者超过 `within` 就交出最后那次的错误；`only` / `except` 按错误分，`canceled`、`out_of_memory` 从来不重试。
  两次之间要做点什么（换一台、记日志）的自己写循环，用 `io.Retry` 的 `wait(fs, e, 至少等多久)`——对面说了多久再来的交 `r.retry_after()`。库自己不悄悄重试：
  这件事能不能做两遍只有调用方知道。
- **超时**：`io.with_timeout(fs, a, duration, f, args)`：给 `f` 的结果（`f` 可以返回值、返回错误，2026-12-29 放开的）；超过时取消 `f`（它等的操作返回 `error.canceled`）、等它退出，返回 `error.timed_out`（刚好做成了的照给，里面也许有要放的）；先做完时取消计时器马上返回。阻塞版打不断线程，等函数做完、超过了照样报 `timed_out`。
- **`Reader` / `Writer`** 是接口，带缓冲的版本包在外面；`w.print($"…")` 就是插值的展开（syntax.md 第 15 节），`w.write_byte('\n')` 只写一个字节。`Writer.flush()`
  把缓冲着的一路推到底（默认什么都不做；`BufferedWriter` 写给里面的再让里面的 flush；标准输出经 C 的 stdio，接到管道、文件时
  整块缓冲，flush 调 `fflush`）：交互的协议每条消息写完要 flush（`jsonrpc.framing.write` 自己做了），不然对面一直等。

边界情况：

| 方面 | 情况 | 怎么办 |
|---|---|---|
| 读写 | 读到的比要的少、写出去的比给的少 | `read` / `write` 照实返回字节数；要读满、写完用 `read_exact` / `write_all`；读到结尾返回 0 |
| | 被信号打断（`EINTR`） | 内部重试，不往上交 |
| | 大文件 | 偏移、大小都是 `u64` |
| 路径 | 编码 | API 里一律 UTF-8；Windows 上转 UTF-16，长路径自动加 `\\?\` 前缀；Windows 上不成对的 UTF-16 文件名按 WTF-8 往返（同 Rust 的 `OsString`），不丢 |
| | 大小写、符号链接 | 不替你规范大小写；符号链接默认跟随，`.no_follow` 不跟 |
| | 绝对路径里的 `.` / `..`、混着写的 `/` 和 `\` | Windows 上加了 `\\?\` 以后系统不再规范化：std 自己把分隔符换成 `\`、去掉 `.` 段、`..` 退掉前一段（退不过盘符；同 Rust 的 `GetFullPathNameW`、Zig 的 `wToPrefixedFileW`，第十三批修的，用例 `run/files`）；Linux 交给内核 |
| 文件 | 往里写带插值的文字 | `f.print(io, $"…")` 一句出去一次（缓冲在栈上）；一段段地写用 `var out = f.writer(io, &buf);`、`out.print`、最后 `out.flush()`，交给收 `io.Writer` 的写 `&out as io.Writer`（2026-12-26 自己定的） |
| 文件 | 写到一半被别人读到（编辑器、热重载） | `io.write_atomic(fs, a, path, data, durable)`：同目录写临时文件，再改名替换（Windows `MoveFileExW`；目标正被别人开着时它换不上，再照 POSIX 的语义换一次（`FileRenameInfoEx`，2026-12-28）：开着旧的接着读旧的）；`durable` 时换名以前先落盘（`File.sync`），断电后要么是旧的、要么是整个新的；换完再落文件夹，返回以后一定是新的 |
| | 新建、改名、删除以后断电，名字退回去了 | `File.sync` 只管内容；名字要 `fs.sync_dir(文件夹)`（2026-12-31：POSIX 打开文件夹 `fsync`，文件系统不认的当没事；Windows 冲那个文件夹的句柄，没有写权限的算了，NTFS 的日志按先后记着） |
| | 文件锁 | `f.lock(io, .exclusive / .shared)`、`f.try_lock(io, .…)`（拿不到给 false）、`f.unlock(io)`，锁整个文件（经 `Io` 的 `lock_file` / `unlock_file`）（第十三批做了，用例 `run/file_lock`）；事件版等的时候不占线程、能取消（2026-12-30：Windows 上走完成端口，别的系统隔 1～16 毫秒试一次；用例 `run/file_lock_evented`）；Windows 是 `LockFileEx`（锁是强制的、按句柄），Linux 是 `flock`（建议性的、按打开的那一份：同一个进程里两次 `open` 也互斥）；等的时候经 `run_blocking`，事件版不占事件循环 |
| 文件监视 | 编辑器存盘是"写临时文件再改名"，监视单个文件会丢 | 监视的是目录、按名字过滤；同一个文件短时间的多次变化合成一次（`next_batch`，默认 100 ms） |
| | 子目录 | 递归监视：Linux 的 inotify 不递归，自己逐个目录加；事件太多溢出时给一个"全部重扫"的事件 |
| 网络 | 小包延迟 | `TCP_NODELAY` 默认打开 |
| | 对方已关闭还写（Linux 的 `SIGPIPE`） | 不让信号杀进程（`MSG_NOSIGNAL`），返回 `error.connection_reset` |
| | 往管道里写，读的那头已经关了（子进程退了） | `error.broken_pipe`（2026-12-31 自己定的，同 Go：以前 POSIX 上整个程序被 SIGPIPE 悄悄杀掉）；自己的标准输出断了（`程序 \| head`）安静地结束，退出码 141，各系统一样 |
| | 写得比对方收得快 | `write` 在发送缓冲满时等待（协程让出），不无限攒在内存里 |
| | 半关闭、IPv6 | `shutdown(.write)`；监听默认同时收 IPv4 和 IPv6 |
| | DNS 卡住 | 带超时和取消；`getaddrinfo` 本身取消不了，在线程池里跑，结果到了丢掉 |
| 进程 | Windows 的命令行转义 | 按 `CommandLineToArgvW` 的规则转义；起 `.bat` / `.cmd` 时参数里有危险字符就报错（2024 年的 BatBadBut 那一类） |
| | 子进程的输出塞满管道、两边互相等 | `p.output()` 同时读标准输出和标准错误 |
| | 结束整棵进程树 | Windows 用 Job Object、Linux 用进程组 |
| | 僵尸进程、句柄继承 | `wait` 回收；句柄默认不继承，要传的显式列出 |
| 时间 | `sleep(.from_ms(1))` 在 Windows 上睡 15 ms | 用高精度的可等待计时器（`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`） |
| | 改了系统时间 | 超时、计时器都按单调时钟，不受影响 |
| 取消 | 操作正在进行 | 尽量撤掉（`CancelIoEx` / `uv_cancel`）；撤不掉、已经做完的，照常返回结果（不硬说"被取消"） |
| `select` | 几个同时就绪 | 轮换起点挑，不会总挑第一个；没被选中的操作撤掉；`Queue` 关了时 `get` 给 `null` |
| Ctrl-C | 默认行为 | 第一次取消最外层的组（优雅退出），第二次直接结束；`io.on_interrupt()` 能自己接 |
| 事件循环 | 有回调跑太久、把循环卡住 | debug 档一次回调超过 50 ms 打警告和调用栈 |

### 3.4 怎么选

| 要做的 | 用 |
|---|---|
| 把计算分到多个核上 | `std.thread.tasks`（任务组、`parallel_for`） |
| 等 IO（文件、网络、进程、计时器） | `std.core.io` 的 `Io`（任务组、`select`、超时） |
| 按帧推进的脚本、生成器、状态机 | `std.core.co` |
| 一直在后台跑的专门线程（音频、渲染提交） | `std.thread` |
| 线程之间共享数据 | `std.thread.sync`（第 2.2.7 节）、`std.core.atomic` |
| 协程之间共享数据、限制并发数 | `Io` 的 `Queue`、`Mutex`、`Semaphore` |

业务错误可用 `std.core.Failure(Code, Details)` 附上数据。例如传入 `!Registration` 时，`code` 保留错误标记，`details` 是 `Details`，不分配内存。`name()` 返回枚举成员名。服务协议应自行提供稳定的错误标识，示例见 [语法手册第 10.0 节](syntax.md#100-还没删掉的旧写法)。

## 4. SIMD

语言给 `#Vector(N, T)` 和内建（`#load`、`#shuffle`、`#reduce_add`、`#min`……），写法和生成的 C 见 [syntax.md](syntax.md) 第 6.2 节。`std.core.simd` 在那上面提供：

```zig
// 按向量宽度分批，尾部逐个处理。回调按每批实际的参数类型特化。
simd.each(8, xs, ys, |x, y| => {
    y.* = x.* * a + y.*;
});
```

- 默认目标 x86-64-v3（AVX2、FMA、BMI2，即 Broadwell，用户定的基线）；简单的循环交给 clang `-O2` 自动向量化。
- 平台专用的指令把 `immintrin.h` 当 C 模块 import：`x86._mm256_fmadd_ps(…)`，生成的 C 原样调。
- 以后要用 AVX-512：`@target("avx512f")` 标在函数上（→ `__attribute__((target("avx512f")))`），`simd.dispatch` 按 `cpuid` 的结果选实现。

边界情况：

| 情况 | 怎么办 |
|---|---|
| 长度不是向量宽度的倍数 | `simd.each` 自动处理尾部；手写的循环自己写尾部（例子见 syntax.md） |
| 对齐 | `#load` / `#store` 默认不要求对齐；要求对齐的版本 debug 档查 |
| NaN 和带符号的零 | 浮点 `#min` / `#max` 取不是 NaN 的那个、`-0.0` 算比 `+0.0` 小；要传 NaN 的用 `simd.minimum`，文档写明 |
| 非规格化浮点拖慢 | `simd.set_flush_denormals(true)` 设 MXCSR 的 FTZ / DAZ；它是按线程的：std 的线程起来时按 `thread.spawn` 的 `.flush_denormals` 设（默认关，不看创建它的线程——Linux 的 pthread 本来会继承、Windows 不会） |
| 整数向量除以 0 | C 里是未定义行为：debug 档查，release 档文档写明 |
| 整数向量溢出 | 回绕（同标量的规矩）；要饱和的用 `#add_sat` / `#sub_sat`（`__builtin_elementwise_add_sat`） |
| 机器没有 AVX2 | 默认构建要求 x86-64-v3；程序启动时查一次 `cpuid`，不支持就打一句话退出，不让它跑到一半崩 |

`std.core.math`（第十三批做了第一版，`std/core/math/index.bsl`；`math/` 这个文件夹还放着 simd、decimal、time 和大数，用户 2026-12-12 定）：`Vec3` / `Vec4` / `Mat3` / `Mat4`（f32）、`dot` / `cross` / `length` / `normalize`、`radians` / `clamp` / `lerp` / `smoothstep` / `wrap`（浮点的取余，落在 `[0, by)`；`%` 只给整数）、整数的 `gcd` / `lcm`、常数 `pi` / `tau`、
`determinant4` / `determinant3` / `inverse4` / `inverse3`（奇异的给 null）和任意大小的 `invert(N, &a)` / `determinant(N, &a)`（部分选主元的高斯-若尔当，用 f64 算）、
`translation` / `scaling` / `rotation`（轴角）、`perspective` / `orthographic` / `look_at`。约定（自己定的）：列主序、右手坐标系、投影的深度映射到 [0, 1]
（Vulkan / D3D12 / Metal / WebGPU，同 GLM 的 `RH_ZO`）、角度是弧度。三角函数是语言的 `#sin` / `#cos` / `#tan`（syntax.md 第 11 节），双曲函数 `sinh` / `cosh` / `tanh`、反过来的三个、`expm1`、`log1p`、`hypot` 是 `math` 里的（各种浮点一份代码）；`dot`、`length`、`normalize` 几个分量的向量都收。四元数 `Quat`（`Vec4` 的 x、y、z、w，同 GLSL / glTF）：`quat_axis_angle`、`quat_mul`、`quat_conjugate`、`quat_normalize`、`quat_rotate`、`quat_to_mat4`、`quat_slerp`（走短弧）、`quat_between`（一个方向转到另一个方向，转得最少的那一下）、`quat_from_axes`（三根轴各转到了哪）。
f64 的版本：全部写在 `Math(T)` 里展开两次（自己定的：同一份代码），模块里的名字是 f32 那份的函数别名（`pub const dot = Math(f32).dot;`，syntax.md 第 4 节），f64 的在 `math.F64` 里（`math.F64.Vec3`、`math.F64.inverse4`……）。

`std.core.simd` 第十三批做了第一版（`std/core/math/simd.bsl`）：`simd.has("avx512f")`（语言的 `#cpu_supports`）、`set_flush_denormals` / `flush_denormals`（`#read_mxcsr` / `#write_mxcsr`，按线程）、`lanes(T)`（默认目标 256 位一个向量放几个）、传 NaN 的 `minimum` / `maximum`。`simd.each(N, xs, ys) |x, y|` / `each_mut(N, ys) |y|` 第十三批做了（按 N 个一批，尾部一个一个；块贴两遍：一遍 `*#Vector(N, T)`、尾部一遍 `*#Vector(1, T)`——自己定的：尾部也给向量（宽度 1，同 Mojo 的 vectorize），块里照样能用 `#reduce_add` 这些按向量的内建，标量自动广播；语言为它加了每次贴时定类型的块参数，syntax.md 第 13.1 节；用例 `run/simd_std`）。`thread.spawn` 的选项里直接开 FTZ 也做了（`.flush_denormals = true`；自己定的：新线程总是按这个选项设、默认关——Linux 的 pthread 会继承创建它的线程的 MXCSR、Windows 不继承，统一成显式的）。注意：编译器按默认的浮点环境优化，常量和 `x * 1.0` 这类编译时就折掉了、不经 MXCSR（要真算的用 `#black_box`）。

大数（数的类型 ⑤ 的一部分，2026-12-12，`std/core/math/big/big_int.bsl`、`big_rat.bsl`，从 `std.core.math` 转出：`math.IntBig`、`math.RatBig`）：`IntBig`、`RatBig` 是绑在一块 arena 上的库类型（用户 2026-12-12 定的方向：运算符的结果和临时值都在 arena 里，
`reset` 一起放）。值不改（`a + b` 是新的一个，可以拷、共用）；运算符和 `i64` 混着写，两边都有（`a * 3 - 5`、`2 * a`），`!=`、`>` 这些由 `==` / `<` 推出（syntax.md 第 6 节）。
做法（自己定的）：大小是低位在前的 u64 段加符号（`nat.bsl`）；长的都不是平方级（2027-01-02）：乘是 Karatsuba、自己乘自己省一半，除是 Burnikel、Ziegler 的对半分（短的是 Knuth 的算法 D），
写成十进制、读十进制也对半分，最大公约数照 Lehmer——3 的一百万次方写出来 16.5 秒 → 0.2 秒，九万五千位二进制的公约数 1.5 秒、744 MB → 32 毫秒、4 MB，四样都比 Python 快；`pow_mod(n, m)`、`sqrt()`（向下取整），
`/` / `%` 向 0 截断（同有符号整数）、`div_floor` 向下取整、`>>` 对负数向下取整；按位的 `& | ^` 先不做（负数要按无限长的补码，用到时加）。
`RatBig` 总是约到最简、分母是正的；`parse` 收小数、十六进制浮点、整数、分数（指数绝对值超过 100000 的不收）；`to_float_bits(格式)` 舍入一次到任何一种二进制浮点
（f16 … f128，就近、一样近取偶，次正规数、溢出成无穷），编译器拿它让没定类型的小数常量精确落地（数的类型 ②）。
写法：`{n}` / `{n:x}` 同整数（写了 `format` 的类型自己解释格式，检查器不查进制和精度）；`{r}` 是整数、有限小数或 `分子/分母`，`{r:.N}` 是 N 位小数，`{r:.Ne}` 是科学计数（f64 装不下的也对）。
验证：随机的大数和 Python 的整数（1500 组 × 16 种运算）、随机的有理数舍入到六种格式和 Python 的分数（1200 组）对过（一次性的，没进 CI；CI 跑文件里的边上的测试）。
`DecimalBig`（`big_decimal.bsl`）：带符号的系数 × 10^-scale，同 Java 的 BigDecimal——写的小数位数留着（`2.50`），加减乘精确，除法有限小数时精确、
不然舍入到有效数字（`div_digits(b, n)`；运算符 `/` 用 34 和两边位数之和里大的那个，自己定的），`round(s)`、`round_digits(n)`、`strip()`。
`FloatBig`（`big_float.bsl`）：尾数 × 2^exp，每个值带着精度（位数），参考 Go 的 big.Float——每步精确地算（或多算两位加粘住的位）再舍入一次，
结果的精度取两边大的，没有无穷和 NaN，`sqrt` 用整数的牛顿法；写出来是最短的、按这个精度读回来一样的十进制（位数二分）。
两个都和 Python 的分数对过（400 组：FloatBig 的舍入、四则、开方、比较、写出来读回来，DecimalBig 的除法舍入、加乘）。

复数 `math.Complex(T)`（数的类型 ④，`std/core/math/complex.bsl`）：两个字段的结构体、带运算符（和 `T` 两边混写：`2 * z`），`conj` / `abs`（hypot 的写法，不溢出）/

傅里叶变换 `std.core.fft`（`std/core/math/fft.bsl`，2027-01-01 自己定的：认音高、画频谱、长的卷积都要它，原来要自己写）：`fft.forward(a, xs)` / `fft.inverse(a, ys)`（逆的除过 n，同 numpy）、实数的 `fft.forward_real` / `inverse_real`（n 个采样 ↔ n/2 + 1 个复数）、`fft.convolve`、加窗 `fft.Window.hann.apply(xs)`；同一种长度算很多次的用 `fft.Plan(T).init(a, n)`，实数的一段段切着看用 `fft.RealPlan(T)`（`forward(xs, out)` / `inverse(ys, out)` 不分配）和一张窗表 `Window.table(T, a, n)`。长度随便：2 的幂走 Stockham 四分（里层循环按目标的向量宽度写），别的长度走 Bluestein。Broadwell 上 f32 一千零二十四点 5 微秒、六万五千点 0.66 毫秒（scipy 20 微秒、1.4 毫秒）。
`arg` / `norm` / `exp` / `sqrt`（主值）/ `from_polar`；除法用 Smith 的算法；乘法照公式（自己定的：不做 C99 附录 G 对无穷、NaN 的修正）；写出来是 `3+4i`。
二进制定点 `#Fixed` 是语言内建的（syntax.md 第 2 节），`std/core/math/fixed.bsl` 只管写出来（最短的、读回来一样的十进制）。

半精度转换共用 [Soft](../std/core/math/soft/soft_float.bsl) 的 `trunc` 和 `extend`。操作数和结果用整数位模式表示。由 `f64` 舍入到 `f16` 或 `bf16` 时直接舍入一次，避免中间的 `f32` 把略高于中点的数变成中点。编译器生成的 `f64` / `f80` / `f128` → `bf16` 各平台都不调 `__truncdfbf2` 这类库函数：
先向奇数舍入到 `f32`（不精确时往 0 靠一格再把最低位置 1），再就近舍入到 `bf16`，和一次舍入的结果一样。运行时的 `soft_f128_abi.bsl` 也补了 `f80` ↔ `f128` 的 `__extendxftf2` / `__trunctfxf2`。`bf16` 和 `f32` 的指数范围相同，次正规数扩展时只移动尾数，缩窄时按最近偶数舍入。编译器的常量求值也走这套实现。

浮点的软件实现（`std/core/math/soft/soft_float.bsl` 的 `Soft(F)`：f16 / f32 / f64 / f128 一套，2026-12-13 先做 f128、12-14 泛化）：加减乘除、比较、
格式之间、和整数互转、整数次幂，照 compiler-rt 的 `fp_*_impl` 按位算（除法用逐位的长除法），向最近的偶数舍入，进出都是位模式；
f32 / f64 在宿主上和硬件逐位对拍，f128 在 x86_64 的 Linux 上和 C 运行时自带的对拍。整数那份是 `soft_int.bsl`（除法、clz / ctz / popcount、
M0 上 64 位的乘和移位，只用目标本来就有的更窄的运算）。ARM 的 RTABI 那些（`__aeabi_*`：除法、64 位的乘和移位、软浮点、转换）由 `soft_aeabi.arm.bsl` 用它们导出，Cortex-M 的裸机（syntax.md 第 19.3 节）和 32 位 ARM 的 Linux 不链 C 库时都由编译器读进来。`soft_f128_abi.bsl` 用它导出 LLVM 调的
`__addtf3` 这些：只在 C 运行时不带的目标（aarch64 的 macOS、Windows）上、源码里有 f128 时由装模块读进来（同十进制读 decimal.bsl），
别的目标上用自带的。f128 的数学函数（`#sqrt` 这类）：不链 C 库时由 `std/crt/libm/quad.bsl` 给（Linux、x86_64 的 Windows：`Target.crt_quad_math`），
链 C 库时只在有四精度 libm 的 Linux、安卓上有（`Target.has_quad_math`）。

`std.core.decimal`（数的类型 ③，`std/core/math/decimal.bsl`）：内建十进制 `d64` / `d128` / `d256` / `d512` 的实现（syntax.md 第 2 节）。样子和运算的规矩写在文件头（自己定的：
系数 + 7 位小数位数 + 符号，规矩照 C# 的 decimal——加减取大的小数位数、乘法精确、除法精确时取最短不然占满有效数字，装不下从末尾去掉最少的几位、只舍入一次）。
全是泛型：`*_bits(U, …)` 按位模式算（`U` 是同样宽的 `uN`），`add(a, b)` 这些按类型的把值 `#bit_cast` 过去再拿回来；`f64` → 十进制取 `f64` 读回来一样的最短写法
（`0.1` 是 `0.1`，同 Java 的 `BigDecimal.valueOf`，自己定的）。中间值用 `#Int(.unsigned, 2 / 3 倍宽)` 和装得下 `10^127` 的整数。
验证：随机的和 Python 按同样的规矩用分数算的对过（四种宽度 1300 组 × 11 种运算和两种写法；一次性的），文件里是边上的测试。

## 5. 其他模块和它们的边界

- **`std.core.mem`**：`Allocator` 接口；`Arena`（一次性全放，可以 `reset` 留着内存再用）、`Pool(T)`（同样大小的对象）、`FixedBuffer`（栈上的缓冲）、`Gpa`（通用，线程安全；自己写，照 mimalloc v3 的设计：一次向系统保留 256 MB 的区、切成 64 KB 的格子；线程本地的堆、按大小分档、跨线程的释放挂在页上延后收回；8 KB 以下的一页一格、到 64 KB 的一页八格、到 2 MB 的自己占几个连着的格子（2027-01-02；以前 8 KB 以上的找系统，十几个线程一起要时慢一百倍），放回的大块先留在本线程手里；全空的页还给区，留着提交的最多和正用着的一样多（4 到 256 MB），用量降下来就把物理内存还给系统；线程退出时还有块在外面的页放弃、别的线程缺页时收养，块放完了就还；debug 档查放回的不是块的开头、大小不在一档、放两次、放回后又写；`heap.gpa_stats()` 看保留的地址、分出去 / 留着 / 没主的页；`std/heap/index.bsl`）、
  查泄漏、查重复释放和“用错分配器释放”的那个不单列一个类型：测试里是 `testing.allocator()`，平常的程序是 `basalt run --leaks`（2027-01-02；build.md 第 4.1 节）。
  - `Allocator` 是接口，三个槽：`alloc(size, align) ?[*]u8`、`resize(p, old, new, align) bool`、`free(p, size, align)`（按字节、释放时给回大小）；平常用按类型的 `mem.alloc(a, T, n)` / `free(a, s)` / `create(a, T)` / `destroy(a, p)` / `dupe(a, T, s)` / `realloc(a, s, n)`；
    `Arena` / `FixedBuffer` 的 `allocator()` 给出接口值（借着它自己）。`Arena` 和 `FixedBuffer` 的单个 `free` / `resize` 只对最后一块起作用。
  - `testing.allocator()` 首次使用时取当前测试的状态，按 64 个一组分配稳定地址，交给子线程的接口仍指回原测试。结束时释放所有块和记录表，仅保留已关闭的状态地址到进程退出，旧接口再分配会失败。应在测试结束前等待其他使用者退出，已释放的块不能再用。模糊测试在每份输入后清空公共记录表。
  - `mem.c_allocator()` 的普通块经 `malloc` / `free`，高对齐块在 Windows 用 `_aligned_malloc` / `_aligned_free`，POSIX 用 `posix_memalign` / `free`。原始入口保留零大小请求，拒绝非二次幂对齐和超出 `isize` 的请求，不对大小做可能回绕的取整。测试分配器记录原始对齐，正常释放和异常清理走相同的系统接口。
  - `heap.gpa()` 在 2 MB 以内且对齐不超过 16 时自己管（32 位和 WebAssembly 上到 8 KB），其他请求交给系统。原地调整大小不能跨分配方式，也不能跨页内的大小档；`mem.realloc` 在这些情况下申请新块并复制。开消毒器时全部走系统。
  - 从字段里拿走资源：`mem.replace(&self.queue, .{})` 换成新值、返回原来的（同 Rust 的 `mem::replace`；直接按值复制字段是 S112，
    `const x = self.queue; self.queue = .{};` 这样写会报）。
  - 按元素拷：`mem.copy_forwards(dest, src)` / `copy_backwards`（泛型、能重叠：同一个数组里往前挪用前者、往后挪用后者，同 Zig 的 copyForwards / copyBackwards；第十一批移植 sum_tree 时加的）；哪头在前跑起来才知道的用 `mem.move(dest, src)`（C 的 memmove：不重叠时就是一次整段的拷贝，2026-12-29）。
    二进制里按偏移读写整数是 `mem.int_at(T, bytes, off, .little)` / `mem.set_int_at(T, bytes, off, v, .little)`。
    文件头、协议里的一整块写成结构体：`const h = mem.read(Header, data[at..], .little)`、`mem.write(Header, out, h, .little)`，流上是
    `r.read_value(Header, .little)`、`w.write_value(h, .little)`（`Reader` / `Writer` 自带的）——字段一个挨一个、不留空（占 `mem.wire_size(Header)` 个字节），不用写 `@layout(.packed)`，
    大小端都行（2026-12-30 自己定的：写 zip 工具时一个字段一个字段地读写，三个程序都这么写过）。给切片的查够不够长。`BytesReader` / `BytesWriter` 上是 `r.value(Header, .little)`、`w.value(Header, h, .little)`；
    一段字节读成一列数（WAV 的采样、网格的索引）是 `mem.read_slice(i16, a, bytes, .little)`（2027-01-01：写认音高的工具时撞上）。
  - 两串不重叠时用 `mem.copy_disjoint(dest, src)`（2026-12-24；`dest` 是 `noalias`，调用方保证不重叠、不查）：编译器能当成一次整段的
    拷贝，不用照着方向一个个挪。`List` 往后接一段用的就是它（尾部的空位和来源不重叠）。
  - 边界：分配 0 字节不调分配器，给一个按对齐的、不能解引用的非空指针（不是 `null`）；对齐最多到页大小，更大的用 `mem.alloc_pages`；`Arena` 不加锁，同时只给一个线程用（debug 档查）；
    `resize` 原地扩不了就返回 `false`，由调用方决定要不要拷（`mem.realloc` 就是先试 `resize`、不行再分配拷贝）。
- **`std.core.collections`**：全是 basalt 写的泛型（C 库的泛型容器要么是宏要么是 `void *`，都不如自己展开）；`HashMap` 用 Swiss table + rapidhash：控制字节 8 个一组放进 `u64`、一次比完一组（SWAR，第六批有了 SIMD 换成 16 个一组），按组探查，最多装到 7/8；
  `m.get_or_put(a, k, v)`（2026-12-26）：有就给值的地址、没有先放进 v，只找一遍——计数 `m.get_or_put(a, w, 0).* += 1`，一个键一串 `m.get_or_put(a, k, .{}).push(a, x)`。
  `xs.retain(|x| => …)`（2026-12-26，同 Rust）：列表里只留说要的，先后不变，一遍走完（`m.retain(|k, v| => …)` 一样）。元素、值有 `deinit` 的给的是指针，不要的在里面放掉（2026-12-29，同 `get` 不给拷）。
  `a.abs_diff(b)`（2027-01-01）：差多少，不分谁大；有符号的给同宽的无符号数，不会溢出。
  浮点的 `x.wrap(by)` 落在 `[0, by)`；`x.wrap_signed(by)` 落在一半的两边：两个角度差多少、往哪边转近（2026-12-29）。
  `Deque` 能用下标：`q[i]` 是从前往后第 i 个，能赋值（2026-12-29）。
  `Set(K)` 是值为空结构体的 `HashMap`；两个集合之间（`SortedSet` 也有，2027-01-01）：`contains_all`（它的子集）、`contains_any`（有共同的）、
  `put_all`（并）、`remove_all`（差）、`keep_all`（交）——后三样改自己，要原来的先 `clone`；`ArrayHashMap` 是按放进去顺序的 `List` 加一张键 → 下标的 `HashMap`（`remove` 保序 O(n)、`swap_remove` O(1)）。
  `SortedMap(K, V)` / `SortedSet(K)`（2026-12-30 自己定的：C++、Rust、Java、C# 都有，写存储引擎、时间线、排行榜、区间都要）是 B 树，一个节点最多 11 项，
  键的先后照 `sort.order_of`（整数、字符串、元组……）。除了表平常的那些，还有 `first` / `last`、`pop_first` / `pop_last`、最近的一项
  （`at_or_before`、`at_or_after`、`before`、`after`）、一段（`range(from, to)`，键在 [from, to) 里，一头写 `null` 不限；`.backward()` 从大到小），
  名次（`nth(i)` 是从小到大第几项，`rank(k)` 是比 k 小的有几项，2027-01-01：排行榜、翻页、中位数；有孩子的节点记着底下一共几项，都是一层层往下，百万项里一次 0.4 微秒）。
  一百万个乱序的 `u64`：放 0.23 秒、找 0.21、走一遍 0.008、删 0.29（C++ 的 `std::map` 0.7、0.6、0.1、0.8；`HashMap` 0.07、0.04、0.006、0.06）。
  - 边界：一边遍历一边增删，debug 档靠修改计数查到就 panic；`HashMap` 的键是浮点时 NaN 不等于自己，编译期警告；哈希的进程种子由 `std.sys.startup` 生成。Windows 混合计数器、系统时间、进程与线程编号和地址，Linux 使用 `getrandom`，macOS 使用 `getentropy`，Android 使用 `arc4random_buf`。测试和模糊测试固定种子。这里的进程种子只供哈希使用；需要密码学随机数用 `io.random_bytes`。
- **`std.core.sort`**：`sort_by(a, items, less)`：稳定（相等的保持先后），自底向上的归并排序，16 个以内的段插入排序；要一块和它一样大的缓冲（从分配器要，所以能出错）；`less` 是 `Fn(*const T, *const T) bool`。`sort_by_key(a, items, |x| => 键)`：键每个只算一次、排的是键和下标、最后整个搬一回（2026-12-26 自己定的，同 Rust 的 `sort_by_cached_key`：引擎按远近排几万条光，`sort_by` 每比一次重算两边的距离，占一帧处理器的四分之一）。
- **`std.core.fsm`**（`collections/fsm.bsl`；第十六批，用户 2026-12-12 定做、2026-12-13 定放进 std.core，样子自己定的）：状态、事件是两个枚举，转移表是类型构造器的编译期实参，在类型里的 `comptime` 块里查（同一个状态同一个事件两条、两个父状态、父状态成环是编译错误，报在造实例的地方），查好是一张 `[状态][事件]` 的表：`fire(e)` 和 `fire_with(e, &h)` 返回 `!Transition`（不能发生的事件是 `error.invalid_transition`），`next_of(s, e)` 返回 `S | null`。`fire(e)` 查一次表（不合法是 `error.invalid_transition`、状态不变），`can(e)`、`next_of(s, e)`，`next(s, e)` 两个都是编译期的、不合法是编译错误。层次状态机：子状态没写的事件交给父状态（算表时就继承好，运行时不往上找），转到复合状态时落到它第一个写的子状态，当前状态总是叶子，`is_in(s)` 问在不在某个复合状态里；`fire_with(e, &h)` 按 UML 的顺序调 `h.exit(s)` / `h.enter(s)`（往上退到和目标共同的祖先、换状态、往下进到目标；自己转到自己是退出再进入；没写哪个方法就不调，`#has_method`）。

- **`std.crypto.Md5`**（2026-12-20，RFC 1321 向量）：只给 PostgreSQL 的 md5 认证这类协议用；签名、证书、存密码都不要用它。
- **`std.crypto` 的 RSA 加密**（2026-12-20）：`rsa.encrypt_oaep(Sha1, &out, msg, &pk)` / `RsaPrivateKey.decrypt_oaep(Sha1, &out, ct)`（RFC 8017 的 RSAES-OAEP，空标签，MGF1 用同一个哈希；和 OpenSSL 互通：OpenSSL 解得开我们加的密）；`RsaPublicKey.from_spki_der` / `from_pem`（BEGIN PUBLIC KEY 和 BEGIN RSA PUBLIC KEY 两种）。MySQL 的 caching_sha2_password 在没有 TLS 时的完整认证用它。
- **`std.core.bytes`**（`bytes.bsl`；2026-12-20，用户定放这里）：`Uuid`（v4 / v7 吃调用方给的随机字节——std.core 不碰系统，`std.crypto.uuid_v4()` / `uuid_v7(unix_ms)` 用系统随机数帮填；`parse` 认带横线和不带的、`text` / 插值写带横线小写）。十六进制是 `std.core.hex`（`text/hex.bsl`；2026-12-29 前这里另有一份，合掉了）；字节序读写在 `std.core.mem`（`mem.read` / `mem.write` 带 `.big` / `.little`）。
- **`io.BytesReader`**（`io/bytes.bsl`；2026-12-29 补全，自己定的）：和 `BytesWriter` 对称的二进制读法——`int(T, .big)` / `value(T, .big)`（整个结构体）/ `byte` / `take(n)` / `array(n)` / `uleb` / `sleb` / `cstr` / `until(c)` / `skip` / `pad` / `peek` / `rest` / `left` / `at_end`。
  不够读是 `error.end_of_stream`，那一样不读走。以前只有 `read`，读二进制的得自己写游标。库里几份私有的留着：TLS、MySQL、PostgreSQL 的带着协议自己的读法和错误名，
  DWARF、eh_frame 的坏了记一笔、接着读零（跑在崩溃处理里）。
- **`std.core.random`**（`math/random.bsl`；2026-12-23，自己定的：std 里原来只有系统的随机字节，没有能给种子、能重放的）：`Random.init(seed)`，
  `next()` / `int(T)` / `below(n)` / `range(T, lo, hi)`（半开，同 `[lo..hi)`）/ `float()` / `float32()` / `chance(p)` / `normal()` / `bytes(buf)` /
  `shuffle(xs)` / `pick(xs)` / `split()`（分一串不重叠的给别的线程）。算法 xoshiro256++、种子经 splitmix64 铺开（同 Zig 的 DefaultPrng、Rust 的 SmallRng；
  和作者的参考实现对过数），有范围的整数用 Lemire 的乘法取法（没有取模的偏）。同一个种子在哪都是同一串；不碰系统，要每次不一样用
  `io.random_seed()` 当种子；不是密码学安全的（密钥用 `io.random_bytes`，令牌用 `crypto.random_token`）。2027-01-01 加了 `weighted(份量)`（掉落表，给第几个）、`sample(a, xs, n)`（不重复地抽几个）、
  `exponential(rate)`、`poisson(mean)`。
- **`std.core.time.TimeOfDay`**（2026-12-31 自己定的）：一天里的几点几分，不管哪一天、哪个时区（开门的时间、每天几点提醒、数据库的 `TIME` 列；
  别处叫 LocalTime、TimeOnly）。`TimeOfDay.of(9, 30)`、`parse("09:30")`（秒、小数秒可写可不写）、`t.time_of_day()`、`t.on(day)` 拼回 `DateTime`；
  加减过了午夜绕回来，`a.until(b)` 是到下一个 b 还有多久；格式、JSON 同 `Date`。单独一个类型而不是拿 `Duration` 凑：25 点、负的都写不出来，
  `{t:HH:mm}` 也才有意义。
- **`std.core.time.Date`**（2026-12-20）：只有日期（年月日），插值里直接写格式 `{d:yyyy/MM/dd}`、`{t:HH:mm}`（2026-12-30，写错是编译错误；要中文的月份、星期用 `to_text`），`start_of(.week)`、`days_in_month()`，相减是几天；`parse` 只认 `YYYY-MM-DD`、`from_days` / `to_days` / `weekday` / `add_days`；按格式写成文字是 `to_text(a, "yyyy年MM月dd日")`、照格式读是 `from_text(s, "yyyy年MM月dd日")`（2026-12-30：对不上、日子不存在、星期不对是 `error.syntax`）（`DateTime` 同样，可以有 HH mm ss；别的 ASCII 字母要放在单引号里、不然是 `error.bad_date_format`；`DatePattern` 把格式拆成段，翻成 SQL 的日期函数时共用，那边只认补零的这六样）。给人看的写法（2026-12-28，字母同 Java、.NET）：`M`、`d`、`H`、`m`、`s` 不补零，`yy`，`hh` / `h` 加 `a` 是 12 小时的，`Z` 是时区 `+0800`、`XXX` 是 `+08:00`（2026-12-31，读的时候 `Z`、`GMT`、`+08` 都认）；`MMM` / `MMMM`、`EEE` / `EEEE` 是月份、星期的名字——默认英文，`t.to_text(a, "M月d日 EEEE", &time.chinese)` 是“3月4日 星期三”，别的语言自己给一份 `DateNames`；`DateTime.parse` 的时区偏移认 `±HH:MM` 和 `±HH`（PostgreSQL 的 `+00`），`±HHMM` 仍是语法错误（RFC 3339）。数据库层（basalt-sql-drive 的 `sql.parse_text`）对带 `parse` 方法的类型（`Date` / `DateTime` / `Uuid`）自动按文本解析。
- **`std.core.ecs`**（`collections/ecs.bsl`；第十六批，用户 2026-12-12 定做、2026-12-13 定放进 std.core，样子自己定的）：`ecs.World(.{ Position, Velocity, Health })`——组件的种类是类型构造器的编译期实参（一个类型的元组，写了两遍是编译错误），每种组件一个稀疏集合（密的组件数组 + 实体下标到位置的表，同 EnTT）；实体是下标加代数（`despawn` 以后下标重用、代数加一，旧的句柄 `alive()` 是 `false`）；`spawn(a, .{ 组件… })`、`add` / `remove` / `get` / `has` / `count`；查询是编译期展开的循环：`for .{ p, v } in (w.query(.{ *Position, Velocity })) { p.x += v.dx; }`——一行是和查询一样样子的元组（`*C` 给指针、`C` 给拷贝、`ecs.Entity` 给句柄），开始时挑查的几种里最少的那列走、别的按表查有没有，`query_without(q, .{ Frozen })` 排除；用了不是这个 World 的组件是编译错误。遍历时别增删正在查的那几种组件（删一个会把最后一个挪过来）；只给一个线程用。
- **`std.core.text`**：`[]const u8` 就是 UTF-8；外面来的字节不一定是：坏在哪 `text.first_invalid(s)`（`null` 是都合法）、换成一份合法的 `text.to_valid(a, s)`（坏的字节各是一个 U+FFFD，2027-01-01；写 JSON、TOML、YAML 时也这样，写出来的总是合法的）；`text.chars(s)`（码点）、`text.graphemes(s)`（字素，照 UAX #29）、`text.words(s)`（词边界，UAX #29；`is_word` 筛出词）、
  `text.line_breaks(s)`（能换行的地方和必须换行的，UAX #14 的默认规则，不分配：往前的上下文记在状态里、往后最多看两个单位；`line_breaks_with(s, .{ .cj_loose = true, .keep_hangul = true })` 按语言定制：小假名前面能断（CSS 的 line-break: loose）、韩文只在空格断（word-break: keep-all））、`text.width(s)`（终端显示宽度）、大小写（完整的映射、词尾的 Σ；
  土耳其语 / 阿塞拜疆语的 `to_lower_turkic` / `to_upper_turkic`，立陶宛语的没做）、规范化（`.nfc` / `.nfd` / `.nfkc` / `.nfkd`；兼容分解的表只留和规范分解不一样的 3849 条）。
  - 边界：不合法的 UTF-8：遍历时给 U+FFFD 并标出位置，要严格的用 `text.validate` 拿错误；开头的 BOM 读文件时去掉；大小写转换不看系统的区域设置（结果和机器无关）。
- **`std.core.text.html`**（2026-12-29，自己定的）：放进网页的字。`$"<b>{html.text(name)}</b>"` 边写边转义（`& < > " '`），不另外分配；`html.escape(a, s)` 给一份。
  模板用多行字符串写：有洞的行 `$\\`、没有洞的 `\\`（花括号不用写两遍，syntax.md 第 15 节）。写进 `<script>` 的用 `json.stringify`，网址用 `url.encode`。
  反过来 `html.unescape(a, "&lt;b&gt;&copy;2026")`（2026-12-31；照浏览器的规矩，老的那一百来个没有分号也认；实体的表原来在 std.markdown，挪到这里共用）。读整篇网页是 `std.html`（第 6 节）。
- **`std.core.fmt`**：插值字符串的实现；整数自己写、浮点的最短写法自己写（照 Ryu 的算法：最短、往返不丢，按 JavaScript 的规矩排：第一位在 10^-7 和 10^21 之间写小数，别的写 `1e-7`、`1.5e+21`），
  定点的 `{v:.N}` 按精确的二进制值就近舍入，一样近取偶数，`2.675` 按 `.2` 是 `2.67`。精度上限 300，符号单独写，保留负零；
  `f16` / `bf16` / `f80` / `f128` 走泛型的 `write_float`（`fmt/float_wide.bsl`）：最短的写法是 Ryu 的通用版（128 位，Zig 的移植），改了一处 generic_128.c 的错
  （判断“去掉的数字全是 0”用了 q − 1，恰好在一半上的值舍错了，比如 `bf16` 的 962560 写成 962000；全部的 `f16` / `bf16` 和几千个随机的 `f80` / `f128` 和精确算的对过）；
  定点格式化先把尾数乘以 5 的精度次幂，再合并二进制指数做一次移位和舍入。`f16` / `bf16` / `f32` 精确扩展到 `f64`，常规位宽和宽浮点分别按最大输出长度留栈空间。
  `fmt.parse_int(T, s, base)` 和 `fmt.parse_float(T, s)`（T 是任一种浮点或它的 distinct）、`fmt.parse_decimal(d128, "12.50")`（十进制，2026-12-31；`fmt.parse_value`、csv、表单、命令行里的 `d64` / `d128` 也走它）返回数字与 `!fmt.ParseError` 的联合，调用方可用 `catch` 处理失败。解析整数用 `fmt.parse_int(T, s, base)`（base 为 0 时按前缀 `0x` / `0o` / `0b`；任意位宽）。浮点 f32 / f64 按 Eisel-Lemire 写（fast_float 的算法，`fmt/parse.bsl`），
  f16 / bf16 / f80 / f128 走慢路径（`fmt/float_decimal.bsl`：Simple Decimal Conversion，十进制大数移位后舍入，照 Zig 的移植、按格式参数化），每种都直接舍入一次；
  `inf` / `infinity` / `nan` 不分大小写（同 Rust；PostgreSQL 写出来是 `Infinity` / `NaN`）。
  超过 19 位有效数字且截断区间两端落在不同候选时，用同一套 32 位格子的整数运算精确展开相邻值的中点，与原文逐位比较。栈空间有固定上界，输入再长也不用复制。写成字符串：`buf_print(&buf, $"…")`（调用方的缓冲）、`alloc_print(a, $"…")`（新分配的）。
  - 边界：输出不看区域设置（小数点永远是 `.`）；NaN / 无穷打印成 `nan` / `inf`；整数解析溢出返回 `error.overflow`，浮点溢出为带符号的无穷，下溢按就近取偶舍入到次正规数或带符号的零。
  打印时现写、不要内存的几样（`fmt/shown.bsl`，2026-12-28）：`{fmt.bytes(n)}` 是 `3.2 MiB`（1024 进一），`{fmt.grouped(n)}` 是 `1,234,567`，`{fmt.repeated("#", n)}` 写 n 遍；宽度、对齐照常。
  自己写“里面装着别的值”的类型（上了色的、带单位的）：`format` 收到的 `spec` 用 `fmt.write(w, self.value, spec)` 转给里面的那个，`{x:>8.2}` 照样管用（2026-12-29）；`terminal.paint` 就是这样写的，字、数、别的印得出来的都能上色。
- **回收站**（`io.fs.trash_path(a, path)`，2026-12-24 自己定的；界面库的 IDE 删文件要的）：移进系统的回收站、之后能找回来。Windows 走 shell32 的
  `SHFileOperationW`（用到时才载 shell32，经 `sys.Library`：链进来的话每个程序启动都要载它）；Linux 照 freedesktop 的回收站规范
  （`$XDG_DATA_HOME/Trash/files`，`info` 里先记从哪来、几时删的，同名的加序号）；macOS 挪进 `~/.Trash`。path 要绝对路径；
  做不到的（没有家目录、不在同一个盘、没有回收站）是 `error.unsupported`，调用方决定要不要永久删。真进 Windows 回收站的测试标了 `.slow`。
- **`std.core.json`**：自己写的分词器，按编译期反射直接解析成结构体（`json.parse(User, a, text, .{})`，不经 DOM；要动态的另有 `json.Value`）；生成同理。
  `List`、`RawList` 就是数组（2026-12-27）：配置的结构体里能直接放它们，读进来的元素从给的分配器要内存；以前写成 `{"items": …}`、`List` 说读不了 `Allocator`。
  `json.schema(T, a)`（2026-12-28 自己定的）：T 在 JSON 里长什么样的 JSON Schema——给模型、给编辑器看；说明就是文档注释，默认值、必须的、枚举的名字、递归的 `$ref` 都有；自己管读写的类型写 `pub const json_schema`。
  只在运行时用的字段（锁、计数、打开着的连接）标 `@json.Skip`（2027-01-01 自己定的，同 serde 的 skip、Go 的 `json:"-"`；写转发代理时撞出来的）：
  不读、不写，结构说明里也没有，读进来是默认值（`?T` 没写的是 null，别的没有默认值是编译错误），`json.free`、`json.copy` 不管它。
  键不是一个名字的（`created-at`、`@type`）字段名直接用反引号写，不另给改名的属性。
  联合：有名字的 `union(enum)` 带着是哪一种（2026-12-28 自己改的，同 serde、Zig 的默认）——`{"left": {"who": "a"}}`，没有载荷的变体就是 `"typing"`；没有名字的 `A | B` 不带——写只写载荷，读按先后挨个试、第一个读得成的（同 serde 的 untagged）。以前有名字的也不带：两种变体内容一样时写出来就分不清，读回来悄悄成了前一种。照别人的协议、有名字也不带的（LSP、MCP）在 `Options.unions` 写 `.untagged`；类型写了 `pub fn json_tag() []const u8` 时标签放在对象里面（同 serde 的 internally tagged）：`{"type": "变体名", 载荷的字段…}`，读的时候先找标签（在对象里哪个位置都行）、再按那个变体读，载荷要是结构体或者没有（用例 `run/json_unions`）。认不得的名字归标了 `@json.Other` 的成员、变体（2027-01-01，同 serde 的 `other`）：别人的接口以后多一种事件，照样读得成；载荷写 `json.Value` 的原样留着、原样写回去。先收成 `json.Value`、后来才知道是什么类型的用 `json.from_value(T, a, v)`，反过来是 `json.to_value(a, x)`。读字符串有 SIMD 的快速路径（一次看一个向量寄存器的字节：AVX2 32 个、SSE / NEON 16 个，13 MB 都是字符串的数组 43 ms → 13 ms）。
  `jsonc = true` 时认 `//` 和 `/* */` 注释、数组和对象最后多一个逗号（package.jsonc、VS Code 的设置这种；C++ 引擎的 `core/data/jsonc` 移植过来要的就是这一块——
  按类型读、出错的路径和行列 `parse_diag` 本来就有；用例 `run/json_jsonc`）。
  `json.Value` 的数组、对象是只读的切片（`[]const Value`、`[]const Member`；2026-12-24 自己定的，原来是可改的）：常量写出来的值
  （`json.Value{ .object = &.{ … } }`）放只读数据，能当全局、能带出函数——可改的 `&.{ … }` 在栈上，带出去就悬空（界面库的对照页踩过）。没有代码就地改它们。
  要改就给出新的一棵，没动的共用（2027-01-01 自己定的：写 JSON 补丁的工具时撞上，以前只能看不能改）：`v.with(a, "k", x)` / `without`，
  顺着路径 `v.with_at(a, "size.w", x)` / `without_at`；`==` 比内容（数照大小、对象不管先后），`$"{v}"` 直接印，`text()` 同 `number()`。
- **`json.edit(a, source, "deps.x", v)` / `json.erase`**（`fmt/json_edit.bsl`；2027-01-01 自己定的）：改人写的 JSON / JSONC，只动那一处的文字——注释、
  排版、次序、末尾的逗号、CRLF 都照旧，加的一项照文件自己的缩进。键自己带点的用 `json.change_at(a, source, &.{ "deps", "ui.kit" }, 文字)`，给出
  “哪一段换成什么”。随便排版的几万份和 `with_at` / `without_at` 对过；`basalt add`、没写依赖的快速修复都用它（原来手写的两百行删了）。
  带缩进的：`json.indent(w, text, n)` 把一段 JSON 排成每层 n 个空格（只挪字符串外面的空白、空的 `[]` `{}` 不拆开，做法同 Go 的 json.Indent；
  自己写了 `json_write` 的类型也照样排；一串数排在一行：坐标、颜色一眼看得全），`json.pretty(a, v, n)` 写出来再排、给一段新分配的文字（给人看的配置、复制出来的值）；紧凑的一段是 `json.to_text(a, v)`。
  元组是数组（`.{ 1, "a" }` ⇄ `[1, "a"]`，个数、各自的类型都要对；2026-12-30 改的，以前写成 `{"0": 1, …}`，同 serde、Zig）；
  向量是数组（`F3` ⇄ `[1, 2, 3]`，个数不对报错），位标志（`packed struct` 里全是 `bool`）是成员名的数组（`["ctrl", "shift"]`，名字不认得报错）。
  `.omit_default = true` 跳过和字段默认值一样的（2026-12-26 自己定的：场景文件里一个零件二十来个字段、多半是默认的，全写出来没法看）；
  读的时候缺的字段本来就用默认值，写了再读回来一样。测试在 `std/core/fmt/json.bsl`。
  - 边界：缺字段：有默认值用默认值，`?T` 给 `null`，否则报错并指出路径（`users[3].name`）；多出来的字段默认忽略，`.unknown = .error` 报错；
    重复的键取最后一个；超过 2^53 的整数按 `i64` / `u64` 精确读，装不下报错；十进制（`d64`）写成数或者文字（`"12.50"`）都收（2026-12-28 自己定的：钱在 JSON 里常写成文字）；嵌套深度默认最多 512 层（防栈溢出）；NaN / 无穷不是合法 JSON，生成时报错。
- **`std.core.time`**：`Instant` / `Duration`（单调时钟，`QueryPerformanceCounter` / `clock_gettime(CLOCK_MONOTONIC)`）、`DateTime`（UTC 或者带偏移：`now_utc` / `now_local`、`in_offset`、`to_unix`；本地时区的偏移按系统设置、含夏令时）、RFC 3339 的格式化和 `DateTime.parse`。`DateTime` 带不满一秒的部分（`nanos`，默认 0；2026-12-31 自己定的：以前只到秒，`now + .from_ms(300)` 等于没加、还不吭声，数据库的微秒读进来再写回会丢）：`now_utc` 到微秒（数据库的时间列也只到微秒，写进去再读出来还相等），加减、比大小、换时区都带着，`from_unix_ms` / `from_unix_us` / `to_unix_ms` / `to_unix_us` 来回不丢，`start_of(.second)` 截掉；写成文字时有小数才写（三、六、九位里够用的最短那种），格式里是 `SSS` / `SSSSSS` / `SSSSSSSSS`；`to_unix`、`seconds_until` 照旧只看整秒。都能直接比先后、当键（自己定的）：`DateTime` 比的是时刻、不看偏移怎么写（数据库里比也这样），`Date` / `Duration` / `Instant` 照字段。按名字的时区第十三批做了：`io.time_zone(a, "America/New_York")` 给 `Zone`（`offset_at(t)`、`at(t)` 给带偏移的墙上时间、`resolve(墙上时间)` 把夏令时开始跳过的（`.skipped`，按跳过以前的偏移往后挪）、结束时重复的（`.ambiguous`，早的和晚的）报出来）；`time.posix_tz("EST5EDT,M3.2.0,M11.1.0")` 解析 POSIX 的 TZ 规则。数据（自己定的：两个平台同一个样子——转换的时刻和每段的偏移）：Linux 读 tzdata（`TZDIR` 或 `/usr/share/zoneinfo` 的 TZif 第 2 版起的 64 位那段，最后一次转换以后照尾部的 POSIX 规则）；Windows 没有 tzdata 文件、注册表里是 Windows 自己的名字，改成运行时载进系统带的 ICU（`icu.dll`，Windows 10 1903 起；`std.sys.Library`），问出 1900～2200 年的转换，之后按最后一段。用例 `run/timezones`。
  - POSIX 时钟保留系统 C 库的 vDSO 快速路径，本地偏移直接读 `localtime_r` 的 `tm_gmtoff`。32 位 Linux 用 time64，`std.core.c.Timespec` 的纳秒字段按 C long 宽度布局。`std.thread` 和阻塞 IO 共用 `std.sys.posix.sleep_ns`，遇到 `EINTR` 接着睡剩余时间。
  - 直接打印：`$"{t.elapsed()}"` 是 `14.6ms`、`1.25s`、`2m05s`（2026-12-26 自己定的，同 Go）。
  - 几点几分（2026-12-30）：`t.at(9, 30)` 是同一天、偏移照旧；`d.at_local(9, 30)` 是那天本地的几点（夏令时照那一刻算）；`d.at(9, 30)` 不写偏移是 UTC——
    拿 `now_local().date().at(…)` 算“今天几点”会错掉时区，用前两个。
  - 边界：量时间只用 `Instant`（墙上时间会跳）；本地时间换算用系统的时区数据，夏令时切换那一小时里不存在 / 重复的时间显式报出来；`Duration` 相加溢出时饱和到最大值。
- **`std.diag.log`**：`log.info($"载入 {path}")`；`log.scoped("net")` 带模块名、`log.with(.{ .path = p })` 带字段（文字时 key=value、值按 JSON 写）；`log.format = .json` 一行一个 JSON 对象；`log.output` 换输出；一行攒好在锁里写出去（几个线程不交错）；release 档里 `debug` 编译期去掉（连洞都不算），别的看运行时的 `log.level`。`log.set_scope_level("net", .debug)` 按模块单独设级别。`--profile` 时每一行也作为消息发给 Tracy（第十三批做了）。
  - 边界：多线程同时打日志按行输出、不交错；日志的输出目标写不进去（磁盘满）时丢掉并计数，不让日志把程序拖死。
- **`std.core.prof`**（第八批做了）：`var z = prof.zone(#src(), "update");` 和 `z.deinit();`、`prof.frame()`、`prof.plot("fps", v)`、`prof.message(…)`、`prof.thread_name(…)`、
  `prof.alloc` / `prof.free`；`basalt build / run / test --profile` 才编进去（`builtin.profile` 为真，Tracy 的客户端开 `TRACY_ENABLE` 编进来），
  不开时只走 `builtin.profile` 为假的那支、编译期就去掉，也不链 Tracy。改了写法（自己定的）：区段要写 `#src()`（同 Zig 的 Tracy 接法），
  位置用 Tracy 的 `___tracy_alloc_srcloc_name` 运行时登记。std 自己报的：线程名（`thread.spawn` 的 `.name`）、`heap.Gpa` 的分配和释放、日志的每一行、
  锁（第十三批做了）：std.thread.sync 的锁和 io 的协程锁都经 `std.thread.lockhooks` 的四个钩子（加锁前后、放锁前后；它们也给 TSan 的注解），
  `--profile` 时报给 Tracy 的 lockable（等、拿到、试、放，读写锁登记成共享的、读锁走共享的那几个；名字是锁的类型 `#type_name`）。
  改了做法（自己定的）：锁按地址认、第一次用到时登记，地址的表固定 4096 个槽、不加锁（开放寻址，比较交换占位），不往锁里加字段——
  锁的大小和 C 头文件里的布局开不开 `--profile` 都一样，`BitLock` 这种把锁放在别人的字里的也报得了；代价是表满了的不报、放掉的锁的地址上的新锁算同一把（同 TSan）。
  有栈协程切进切出报 Tracy 的纤程（`prof.fiber_enter` / `fiber_leave`，客户端开 `TRACY_FIBERS`）：协程里的区段跨过让出也不和 resume 它的那边混在一起。
  还没做：锁报给 Tracy（`TracyCLock*`）、协程和任务的区段、`std.diag.log` 接 Tracy 的消息。用例 `run/profile`（不开）、`run/profile_on`（`// #profile`）。

### 5.1 差异、补丁、合并 `std.core.text.diff`（2026-12-29 补齐，自己定的）

`diff/` 四个文件：`index.bsl`（histogram、Myers、按行的 `lines` / `edits` / `unified`）、`slide.bsl`（把一段挪到好看的位置）、`patch.bsl`、`merge.bsl`。

- **一段落在哪**：加一段、删一段常常能上下滑，照 git 的规矩挑（对面同一处有改动的先对齐，不然按缩进和空行打分）：加一个函数就是那个函数，不是从上一个 `}` 算起。
  拿仓库最近 60 个提交的 930 处改动比过，段和 `git diff --histogram` 一行不差。`tokens`（没有文字的记号）不滑。
- **补丁** `diff.Patch.parse(a, text, &bad)`：几个文件的都行，`p.apply(a, f, before, .{ .reverse, .fuzz })` 打上去或者撤掉；行号不对就在附近找、上下文不对就少看一两行（同 GNU patch），
  每段打在哪、打没打上在 `places` 里。`unified` 写的 `git apply` 认（末尾没有换行的写 `\ No newline at end of file`，一行都没有的那边行号照 GNU），
  git 写的我们打得上：同一批改动两个方向都验过。只管文字，改名、权限、二进制的补丁不管。
- **三方合并** `diff.Merge.init(a, base, ours, theirs)`：`conflicts()`、`text(a, 标记上的名字)`；`pieces` 是每一段从哪边来，想自己定就改它的 `kind`。规矩同 `git merge-file`
  （挨着的算一处、冲突里一样的行拿出来、隔得近的并成一处）；拿仓库最近的提交一个个从现在的文件里撤掉，954 处和它逐字节全一样。
  合并用的差异停在最靠下的位置（`Resting.low`，给人看的是 `.nice`）：一边删了一项、一边紧跟着加了一项，按好看的位置正好挨着、会报冲突，都往下滑几行就错开了。
- 2026-12-29 修的错：去公共的尾巴时只看旧文字那边是不是行首（旧的 `foo`、新的 `barfoo` 被当成加了一行 `bar`），真实的改动里 2% 左右的行号因此不对。现在有随机的文字拼回去对。

## 6. std.core 以外的官方包（`std.` 开头，按需引用）

下表的包名都加 `std.` 前缀（`std.http`、`std.jsonrpc`……，用户 2026-12-11 定），各有版本号、依赖 `std.core`。
用户 2026-12-11 定 `http`、`tls` 这类合适的用 basalt 自己写（取代原来的 llhttp、mbedTLS）；哪些合适是自己定的：协议和格式、大小适中、有成熟的纯语言实现可以参考的自己写
（`http`、`tls` 和它要的 `crypto`、`compress` 的 deflate），太大的或者贴着平台的照旧调 C（`sqlite`、`font`、`audio`、`window`，`gpu` 是绑定）。`jsonrpc` / `lsp` / `mcp` 是用户同一天提的、放进第十三批（自举）：协议会变、不是语言和系统离不开的，所以不进 `std.core`（自己定的归属）。
这些包放在仓库的 `std/` 下（`std/core/` 旁边，一个子目录一个包），是一个工作区（多个子项目一起改、一起测；用户同一天定放在第十三批）。规矩：只能往下依赖
（`std.core` → 只依赖它的 `std.jsonrpc` / `std.http` / `std.tls` → `std.lsp` / `std.mcp` → `std.mcp_http`），重依赖拆成单独的小包；协议包不认识 TCP / UDP，只收 std 的字节流接口，传输由用的人交进来
（MCP：stdio 在 `mcp` 里，Streamable HTTP 在 `mcp_http` 里）。

| 包 | 内容 | 底层 | 许可 |
|---|---|---|---|
| `http` | `http.serve(.{ .port = 8080 }, \|req\| => …)` 开一个服务（2026-12-26 自己定的：一个连接一个协程；WebSocket 收一条等多久都行、发出去的对面一直不收到 `stall` 就断，要马上请出去的 `ws.abort()`（别的协程正等着的立刻回来；底下是 `TcpStream.abort`），2027-01-01；接连接出错——打开的文件到了上限、人没接进来就走了——不退，歇一会儿接着接，到上限时经 `on_error` 说一次，2027-01-01；默认只听本机（`localhost`：127.0.0.1 和 ::1 都听，不然 Windows 上按名字连的先等两秒，2026-12-28）；处理函数在协程里跑，共享的东西用 `io.Mutex` / `io.RwLock`（`lock.write(req.fs)`），出错的回 500；请求上有 `path()`、`query(a, 名字)`、`read_json(T, a, 上限)`、`respond_text` / `respond_html` / `respond_json`；静态文件 `respond_dir("public")` / `respond_file(路径)`（类型、ETag、Range，跑不出那个文件夹）、SSE `respond_events()`（2026-12-28 自己定的），客户端这头 `var es = res.events(a); while (try es.next()) \|e\| …`（`EventReader`，2026-12-30：大模型流着来的回答就是它；断了不自己重连）；路径带参数的 `matches(.get, "/todos/:id")`，参数和 `query` 一样解好 `%XX`；**测自己的服务** `http.with_server(a, handle, \|s\| => …)`（2026-12-29 自己定的，同 Go 的 httptest：真的监听、真的走一遍，`s.get(路径)`、`s.ask(.post, 路径, 正文)` 给状态码和正文、`s.fetch`、`s.websocket`，跑完就停）；要自己管连接的用 `Server`，要能停的用 `serve_on`）；客户端的正文能边读边发：`body_from`（一个 `io.Reader`）加可选的 `body_length`，不写长度分块发；流没有第二遍，所以每次新开连接、307 / 308 原样交回（2026-12-30 自己定的）；HTTP/1.1 客户端和服务器、WebSocket（跑在 `Io` 上；只收字节流，HTTPS 是把 `tls` 的流交进来）。第十三批做了（`std/http/`，依赖 `std.compress`）：`head`（请求行、状态行、头字段的解析不分配、切片指在缓冲里；行尾认 CRLF 和单独的 LF；折行、名字后面带空白、值里的 CR / NUL、请求里 Transfer-Encoding 和 Content-Length 都有、几个 Content-Length 不一样都报错——两边分帧不一致就是走私；`http_date`）、`body`（`Input` 带缓冲的读，头钉在缓冲前面到下一个请求才放开；`BodyReader` 按长度 / 分块 / 读到关为止，自己是 `io.Reader`；`BodyWriter` 按长度或者分块写，`finish`）、`server`（一个连接上的：`while (srv.next() catch \|err\| return err) \|req\| …`，接受连接和并发归调用方；自动回 400 / 431 / 505、Date、分帧的头、要关时的 Connection: close，HEAD 只回头，Expect: 100-continue 在第一次读正文时回 100，没读完的正文替它读掉（64 KiB 以上就关连接），没回的回 500；分帧的头由它写，调用方给了是 `bad_header`）、`client`（`Client.fetch(url, .{ .method, .headers, .body })` 给出 `*Response`、正文边读边给，gzip / deflate / zstd 自动解开（发 `Accept-Encoding: gzip, deflate, zstd`；Facebook 的首页回的是 zstd，取过），跟着重定向走（303、301 / 302 的 POST 改成 GET），`get` 一次读完；https 的经 `std.tls`（系统的根证书，`FetchOptions.roots` 换成自己的；握手失败的细节在 `FetchOptions.tls_diagnostics`；服务器一边把 `tls.Conn.accept` 的读写交给 `http.Server` 就是 HTTPS），取过 Google、GitHub、Cloudflare 这些真的网站；给了 `http.Pool`（`Client{ .pool = &pool }`）就复用连接：对面说了 keep-alive、正文读完了（剩得不多的替它读掉）就放回池里，按（http / https、主机、端口）配，池里的连接对面已经关了（写不出去、一个字节都没回）就换新连的再发一次；不给池照旧一个请求一个连接（Connection: close）。真的网站上第二遍快 4～6 倍（省了 TCP 和 TLS 的握手）。套接字经 `std.core.io` 新加的 `io.stream(s, fs)` 包成 `io.Reader` / `io.Writer`。测试：头的解析和注入、服务器的连发 / 分块 / HEAD / 流着回 / 坏请求 / 1.0 / 100-continue（输出逐字节比）、本机 TCP 上客户端连自己的服务器；手动对照过 Python 的 `http.server`（1.0、读到关为止）、curl（100 KB 的 POST 带 100-continue）、Python 的 `http.client`（keep-alive、分块上传、1.0 的 HEAD）。WebSocket（RFC 6455，`websocket`）也做了：`Client.websocket("ws://…" / "wss://…", …)`、服务器一边 `req.websocket(子协议)`（查握手、回 101，之后连接归它）；收发文字 / 二进制的消息（分片拼起来、ping 自动回 pong、关闭握手、文字查 UTF-8、`max_message` 上限），客户端的帧加掩码；几个协程能一起发（一帧帧排着写），`send_text(s, true)` 后面还有就先攒着、一起写出去（2026-12-28，广播时 1.2 万条/秒 → 20 万条/秒）；测试：手写的帧（分片中间夹 ping、掩码、16 / 64 位长度、坏帧）、RFC 6455 的 accept 例子、本机 TCP 上两边自己连；手动对照过 Python 的 websockets（两个方向）和公共的 wss://echo.websocket.org。**限时**（2026-12-28）：`fetch(url, .{ .timeout = … })` 是从开始连到正文读完一共最多多久，到了报 `timed_out`；不给就一直等（同 Go、curl），对外的都该给，查域名那一步照系统的。服务端默认连上了不说话、头送不完的 75 秒断开，读正文、写响应停住 60 秒断开（`.limits = .{ .idle, .stall }`，null 是不限；升级成 WebSocket 以后都不管）。回完就关而对面还在发的（传大文件时回了 413），先说这头写完、再读掉一会儿才关，不然对面只看到“连接被重置”。头字段全列出来是 `req.head.headers()`。**一段话只发一次**（2026-12-29）：写给对面的先攒着，一个响应（请求）说完一起发——以前头和正文各发一次，每次是一个包、一次系统调用（Windows 上六十微秒），改完本机每秒 6300 → 11800 次（Node 同一台机器、同一个压测 9100）；流着回的（`respond_stream`）小块也攒着，要对面马上看到就 `flush`。**重定向**（2026-12-30）：换了主机、端口、协议就不再带 `Authorization`、`Cookie`（以前照样带过去，谁回一个重定向就能拿到登录凭据；同 curl、Go，http 升 https 不算换），改成 GET 以后不带 `Content-Type`；`resp.url` 是最后落在的网址。**发东西**（2026-12-31，自己定的，同 Python requests 的 `json=`、`data=`、`files=`）：`c.send_json(url, .{ .text = "hi" })`、`c.send_form(url, .{ .title = "猫", .photo = http.DiskFile{ .path = "cat.png" } })`——默认 POST，头也写好；有文件（`DiskFile` 边读边发，`Upload` 是内存里的）的发 multipart/form-data，没有的发平常的表单，null 的字段不发、一串发几遍；拿 Flask 对过。**记 cookie**（2026-12-31，自己定的）：`var jar = http.Jar.init(a); c.jar = &jar;`——登录一次后面自己带上，重定向的每一跳也收也带，规矩照 RFC 6265（域名、路径、Secure、过期），`jar.to_text` / `load` 是 curl 那种 cookies.txt；没有公共后缀表（只挡 `Domain=com` 这样没有点的）。`http.join_url(a, resp.url, "../b?x=1")` 把页面里的相对链接拼成完整的（RFC 3986 第 5 节，它的例子都是测试），重定向也用它。**拼网址**（2027-01-01，自己定的：写 OpenAPI 生成器时要的）：`try url.build(a, base, .{ "pets", id, "photos" }, .{ .limit = 10, .tag = tags })`（std.core.text.url）——每一段、每个值都编码，null 不写，空的段是错误（空的 id 会让“删一个”变成“删全部”）；只要查询的用 `url.query`。**没办成当错误**：`try res.expect_ok()`，带着状态、网址（不带 ? 后面的密钥）、对面说的头一句。`c.json_options = .{ .case = .camel, .omit_null = true }` 管这个客户端收发的 JSON 怎么写 | 自己写（用户 2026-12-11 定；参考 llhttp 的解析、Zig 的 `std.http`、hyper） | 我们的 |
| `mail` | 读信、写信、发信（2026-12-31 自己定的：后台服务都要发验证码、报表，标准库一直没有）。`mail.send(fs, a, .{ .host, .user, .password }, .{ .from, .to, .subject, .text, .html, .attachments })` 发一封，`mail.Client` 连着发很多封；465 直接 TLS、别的端口先 STARTTLS，对面没有 TLS 就不把密码发出去（`no_tls`），被拒的是 `refused`、附着的话是服务器说的那句，收信人里有一个被拒整封不发。`mail.parse(a, bytes)` 读一封：标题、名字、正文、文件名都转成 UTF-8（`std.core.text.charset`），写得不合规矩的能认多少认多少；`mail.mbox` 一封封地切。写出来的全是 ASCII，中文名字两种写法都写（`filename*` 和 `=?…?=`）。没做：IMAP / POP3、DKIM 签名、S/MIME | 自己写；读的和 Python 的 `email` 对过它自己的 48 封、按 11 种编码造的 400 封，发的对着 `aiosmtpd` 试过 | — |
| `html` | 读网页（2026-12-31 自己定的：抓网页、查链接、从只有网页正文的邮件里取字，标准库一直只能写不能读）。`const doc = html.parse(a, bytes)` 按 WHATWG 的标准搭树，和浏览器一样，没有“读不成”（不是 UTF-8 的先认编码）；`doc.find("article h1")`、`for x in doc.all("a[href^='http']")`、`x.closest("tr")`、`x.matches(…)`——CSS 选择器，写在源码里的写错了是编译错误（S035），外面来的用 `html.Selector.parse(s)`；`x.attr("href")`、`x.inner_text(a)`（照看到的：空白收拾过、段落分行、表格用制表符）、`text_content(a)`、`children()`；`page.find("table").!.table(a)` 是一行行一格格的字（跨行跨列的摊开，2026-12-31）；`remove_all("script")`、`set_attr`、`append`、`outer_html(a)` 改了写回去（`.{ .xml = true }` 写成 XHTML：电子书、Atom 里要的）；`html.fragment(a, s, "tr")` 读一截。选择器认 Selectors 4 里和浏览器状态无关的（`:nth-child(2n of .x)`、`:has(> img)`、`:not`、`:is`……），多一个 `:contains('字')`；没有 `:hover`、`::before`，写了说为什么 | 自己写（分词、搭树的初稿从 Go 的 x/net/html 转来，BSD；选择器参考 cascadia）。html5lib 的一万条、W3C 的选择器用例全过（`tools/check/html_suite.py`；说好不一样的列在里面），HTML 标准全文（16 MB、74 万个节点）和 lexbor 搭出来的一样；0.17 秒读完，lexbor 0.35 秒、lxml 1.05 秒。防撑爆：套到 512 层不再往里套、没关的 `<b>` 补出来的有上限 | BSD-3 |
| `xlsx` | Excel 的 .xlsx（2026-12-31 自己定的：读别人发来的表、导出给同事看，是日常小工具里最常见、标准库一直没有的）。读：`xlsx.parse(Order, a, bytes)` 列照名字对（中文的列名写在反引号里：`` `客户`: []const u8 ``），上面有大标题的自己找列名在哪一行，写错的说在哪一格（`D7 (price): '¥3' isn't a d128`）；不知道有哪些列的 `xlsx.open(a, bytes)`、`sheet.rows(a)`、一行行的 `sheet.reader(a)`，格子是 `xlsx.Cell`（文字、数、是不是、日期、多久、公式的错）。加了打开密码的给 `.password`（2027-01-02，`locked.bsl`：2007 的 standard、2010 起的 agile 两种，只读；没给是 `error.needs_password`，不对是 `error.wrong_password`）。写：`xlsx.to_bytes(a, "订单", orders)` 一张表，`xlsx.Writer` 几张表、合计、公式、合并、样子，边写边出；字段上 `@xlsx.Column(.{ .format = "¥#,##0.00", .width = 12 })`。15 位以上的整数写成文字（Excel 的数是 f64，身份证号后几位会变成 0），金额一列照最多的小数位数显示。哪些数算日期照 ECMA-376；和 calamine 对着读过 1250 份真文件，剩下 6 份不一样的是它不认、我们认得的。公式的原文用 `sheet.formulas(a)`（2027-01-02；往下拖出来的一串各自挪好，和 openpyxl 对过），写的时候 `xlsx.Formula{ .text, .value }` 带上算好的值，不会算的程序也读得到。不做 .xls、.xlsb、写加密的、图表、替你算公式 | 自己写（zip、xml 用现成的） | — |
| `image` | 像素图和 PNG（2027-01-01 自己定的：命令行小工具画张图、出缩略图、比截图常要它；别的格式、显卡上画在界面库里）。`image.Image`：`init` / `at` / `set` / `fill` / `rect` / `draw`（照透明度叠）/ `crop` / `scaled`（缩小时平均，不出锯齿）/ `turned` / `mirror`，像素是 `[4]u8` 的 RGBA。`image.png.decode(a, bytes, .{})` 各种颜色类型、位深、隔行的都读（自称特别大的不读），`image.png.encode(a, &img, .{})` 自己挑最小的存法，`image.png.size(bytes)` 只看宽高。照 PNG 规范自己写的，和 Pillow 对着读过 PngSuite 一整套；1080p 读 33 毫秒（Pillow 56） | 自己写（压缩用 `std.compress`） | — |
| `crypto` | 密码学：猜不出来的一串字（会话号、重设密码的链接）`crypto.random_token(a)`（2026-12-31）；存口令 `crypto.hash_password(a, 口令)` / `verify_password(a, 存着的, 口令)`（Argon2id，RFC 9106，2026-12-30 自己定的：PHC 的写法、盐在里面，默认照 OWASP 的费用；`Argon2.derive` 从口令派生钥匙；用完 `mem.wipe`）、哈希（SHA-2 / SHA-3 / BLAKE2）、HMAC / HKDF、AEAD（AES-GCM、ChaCha20-Poly1305）、X25519 / P-256、Ed25519 / ECDSA / RSA 验签、系统的随机数。第十三批做了（`std/crypto/`）：SHA-224 / 256 / 384 / 512（一个泛型的核 `Sha2(W, V)`，两块一起排消息）、`Hmac(H)` / `Hkdf(H)`（对哪个哈希都行）、`timing_safe_eql`、`Sha1`（只给 WebSocket 握手这种不靠它防伪造的地方）、`random_bytes`（就是 `std.core.io.random_bytes`：Windows 的 RtlGenRandom、Linux / 安卓的 getrandom、macOS 的 getentropy）、ChaCha20-Poly1305（Poly1305 照 donna 的 44 位拆法）、AES-128 / 256-GCM（AES-NI 和无进位乘：编译器为它加了 `#aes_*` / `#clmul` 内建，syntax.md 第 11 节；没有这两组指令的——32 位 x86、RISC-V、WebAssembly、关掉了 AES-NI 的虚拟机——用位切片的软件实现 `aes_soft.bsl`，照 BearSSL 的做法、不查表，2027-01-02；`crypto.aes_fast()` 问得出走的是哪条，TLS 照它决定先报 AES-GCM 还是 ChaCha20）、CBC 和 CTR（`Aes256Cbc.encrypt(ct, pt, iv, key)` 自己补齐，`decrypt` 给去掉补的那一段；`var s = Aes256Ctr.init(key, counter); s.xor(out, in);` 一段段喂；只为读写别处定好的格式，改过的密文它们不知道，要另配 MAC，2027-01-02）、单独的 ChaCha20 流（`ChaCha20.init(key, counter, nonce)`，同样 `xor`；按机器的向量宽度并排算，AVX2 上 1.8 GB/s）、X25519（结果全 0 报错，TLS 要查）、Ed25519（签名、验签；域按 51 位拆、点用扩展坐标，签名时的标量乘常数时间）；`mont`：奇数模的 Montgomery 运算（CIOS，常数时间，最多 4096 位：Ed25519 的标量、P-256 / P-384、RSA 用）；P-256 / P-384（ECDH、SEC 1 的点含压缩的、ECDSA 验签和严格的 DER 签名；射影坐标 + Renes–Costello–Batina 2016 的完备公式，标量乘常数时间）、RSA 验签（PKCS#1 v1.5、PSS（盐长等于哈希长，同 TLS 1.3），SHA-256 / 384 / 512，1024～4096 位，PKCS#1 的公钥 DER）。测试：各家的官方例子（FIPS 180 / 197、RFC 4231 / 5869 / 8439 / 7748 / 8032）；`tools/check/crypto.py`（不进 CI，预检里跑）随机的 3400 个用例（含改过的签名、压缩的点、比阶长的哈希、1024～4096 位的 RSA）和 OpenSSL 逐个一样。SHA-3 / SHAKE（`crypto.sha3.Hash256` 这些，Keccak-f[1600]）、BLAKE2b / BLAKE2s（带密钥、输出长度可选）也做了，对照工具里加了它们（和 hashlib 逐个一样）。ECDSA 签名（P-256 / P-384，RFC 6979 的确定性 k，和 cryptography 的确定性签名逐字节一样；`Signature.to_der`）也做了。RSA 的签名（PKCS#1 v1.5、PSS；私钥读 PKCS#1 / PKCS#8 的 DER；CRT、4 位一窗的常数时间幂，签完用公钥验一遍防 Bellcore 攻击；v1.5 的和 OpenSSL 逐字节一样）也做了。钥匙文件 `crypto.PrivateKey.from_pem` / `PublicKey.from_pem`（EC、Ed25519、RSA，TLS 的服务器用的也是它）；登录令牌 `crypto.jwt`（2026-12-31 自己定的：`sign` / `verify(T, a, token, 钥匙)`，用哪种算法看给的钥匙、不听令牌自己说的，和 PyJWT 互相签验过）；手机验证器的 6 位数 `crypto.totp`（RFC 6238，`check` 给出是第几格、存着防同一个数用两回） | 自己写（`tls` 要它，自己定的拆成单独的包：别的地方也用；参考 Zig 的 `std.crypto`、BoringSSL / ring，常数时间、向量化） | 我们的 |
| `tls` | TLS 1.3 和 1.2 的客户端和服务器、X.509 证书链、系统的根证书。第十三批做了 TLS 1.3 的客户端和服务器（`std/tls/`，依赖 `std.crypto`）：`conn`（`Conn.connect` 是客户端、`Conn.accept` 是服务器，握完以后两边一样；服务器：私钥是 ECDSA P-256 / P-384、Ed25519 或者 RSA（`ServerKey.from_pem` 读 PKCS#8、SEC 1、PKCS#1 的 PEM；RSA 用 rsa_pss_rsae_sha256），客户端没给认的密钥时回 HelloRetryRequest，ALPN 按服务器的偏好挑；客户端：三个套件、X25519 / P-256 的密钥都在 ClientHello 里、P-384 走 HelloRetryRequest，ECDSA / RSA-PSS / Ed25519 的 CertificateVerify，兼容中间设备的 ChangeCipherSpec，KeyUpdate 照做、NewSessionTicket 丢掉，服务器要客户端证书时回空的；握手失败的细节经 `Options.diagnostics`；`Conn.version()` 给出谈成的版本）。TLS 1.2（RFC 5246）两边都做了，只做 ECDHE + AEAD 的六个套件（ECDHE_ECDSA / ECDHE_RSA × AES-128-GCM、AES-256-GCM、ChaCha20-Poly1305，同 Mozilla 的 intermediate 配置；自己定的：没有前向保密的 RSA 密钥交换、CBC、DHE 都不做，只有它们的老服务器连不上）：客户端的 ClientHello 同时给 1.3 和 1.2（`Options.tls12 = false` 只要 1.3），对面回 1.2 就走 1.2 的握手（ServerKeyExchange 的签名认 PKCS#1 v1.5、PSS、ECDSA、Ed25519，扩展主密钥 RFC 7627——对面不给时照 RFC 5246 算，安全的重协商 RFC 5746——不重协商、HelloRequest 不理），随机数里有降级的标记（RFC 8446 第 4.1.3 节）报 `illegal_parameter`；服务器在客户端不说 1.3（或者没有共同的 1.3 套件）时走 1.2，套件按私钥的种类挑、RSA 的客户端不认 PSS 时签 PKCS#1 v1.5，客户端的 supported_groups 不认证书的曲线时不谈（RFC 8422 第 5.1 节，OpenSSL 会报 wrong curve），说 1.3 却谈成 1.2 时随机数里放降级的标记（`ServerOptions.tls12` / `tls13` 能关一边；关了 1.3 不放标记，测试用）。记录层：1.2 的 AES-GCM 带 8 字节的显式 nonce（发的用序号）、附加数据是序号、类型、版本、长度连起来，ChangeCipherSpec 以后才开读 / 写的加密。另外：`x509``x509`（严格的 DER、RSA PKCS#1 v1.5 / PSS、ECDSA、Ed25519 的签名，链里的中间证书顺序不限、查 CA 和 keyCertSign 和路径长、有效期，主机名只看 subjectAltName（通配只配最左一段），不认的关键扩展报错）、`roots`（Windows 的 ROOT 存储经 crypt32，Linux 各发行版的 CA 包，PEM 经新加的 `std.core.base64`）。测试：X.509 用 testdata 里的三张证书，记录保护和 HKDF-Expand-Label 对 cryptography，1.2 的 PRF 对 Python 的 hmac，ServerHello 的降级标记；`tools/check/tls.py`（不进 CI）本机的 OpenSSL 服务器 1.3 的 13 种情况（四种叶子的公钥、中间证书、只给 P-256 / 只给 P-384 逼出 HelloRetryRequest、IP、要客户端证书；主机名不对、过期、不信任的根要报错）和只到 1.2 的 13 种（六个套件、P-384 / Ed25519 / RSA 的叶子、组、不给扩展主密钥、要客户端证书、中间证书；只有 CBC 的要报错），OpenSSL 的客户端连我们的服务器 1.3 的 6 种、1.2 的 9 种（四种私钥、指定套件、组；客户端不认证书的曲线要谈不成），真的网站（含只说 1.2 的 tls-v1-2.badssl.com:1012）都过；本机我们的客户端连我们的服务器（四种私钥 × 1.3 / 1.2）进了 CI。没做的：会话恢复（1.3 的 PSK、0-RTT，1.2 的会话 ID 和票据）、客户端证书、1.2 的重协商；Windows 只读本机存储里现有的根（系统按需下载的还没在的会报找不到签发人，OpenSSL 一样） | 自己写（用户 2026-12-11 定；状态机参考 rustls，参考 Zig 的 `std.crypto.tls`） | 我们的 |
| `sqlite` | 数据库（`db.exec("…{x}…", .{ … })` 编译期拆 SQL，syntax.md 第 16.1 节） | SQLite | 公有领域 |
| `compress` | deflate / gzip / zlib（先做）、zstd。第十三批做了 deflate（`std/compress/`）：`compress.decompress(a, bytes, .gzip)` / `compress.compress(a, data, .{ .level, .container, .pool })` 一次做完（给了线程池的分段一起压：每段 256 KiB，带着前一段最后 32 KiB 当历史，只大千分之一；这台机器上照片那样的数据 6 级从 9 到 122 MB/s，2026-12-27）；流式的 `Decompressor` 包一个 `io.Reader`、自己也是 `io.Reader`（坏数据时 read 报 `read_failed`，原因在 `failure`：`truncated` / `bad_header` / `bad_code_lengths` / `bad_distance` / `checksum_mismatch`……；流后面多读进来的在 `rest()`），`Compressor` 包一个 `io.Writer`、自己也是 `io.Writer`（`flush` 同 zlib 的 Z_SYNC_FLUSH，`finish` 写最后一块和尾）；gzip 连着的几个成员当一个流、头里的字段都认（FHCRC 查）。解压照 libdeflate 的做法（64 位位缓冲、输入够 8 个字节一次补满、一级主表 + 子表、表项带额外位、匹配按 16 字节拷），输入快完了走慢路、按符号真要的位数补（对面 sync flush 过的部分不用等下一段就解得出来：要等底下读、手上又有解出来的就先交出去）；压缩 2026-12-31 改成照 libdeflate 的主意（1～4 级找到就用，5 级起先看看下一个位置是不是更划算——多几个字节、近多少，按大约省几位比；四个字节一样的串成链，三个字节一样的另记最近的一个；多短的匹配才算数按这一块用到几种字节定；字面量、匹配的比例变了就切开另起一块；一块里动态码 / 固定码 / 不压缩挑最短的，码长按 miniz 的办法限长）。对照（`tools/check/compress.py`，不进 CI）：1500 个随机用例（各级别、策略、容器，中间 sync / full flush，三分之一改坏）和 zlib 逐个一样——两边都解得出的结果一样、都报错的都报错，压出来的 zlib 都解得出；8 MB 像文字的数据（release 档，这台机器）：解压 264 MB/s（zlib-ng 252）、6 级压缩 29 MB/s（zlib-ng 45，小 1.6%；这份是随机拼的词，对沿着链找的不利）。真的文件上 6 级和 zlib-ng 平手（2026-12-31 量的，我们 / zlib-ng：检查器源码 5 MB 40 / 41 MB/s、小 1.0%，HTML 标准的前 8 MB 65 / 66、大 1.3%，维基百科的一页 49 / 59、小 0.9%，可执行文件 6 MB 33 / 31、小 2.1%；改之前是 31、47、43、20）。zstd 的解压也做了（`compress.zstd`，RFC 8878）：`zstd.decompress(a, bytes)` 一次解完（不经 `read`、窗口里就是全部的输出，直接交出去），流式的 `zstd.Decompressor` 同样包一个 `io.Reader`、自己也是 `io.Reader`，一次解一块，窗口里留往回找的历史（够两个窗口加一块时往前挪）；认几个帧连着、skippable 帧、原样 / RLE / 压缩的块、字面量的四种（霍夫曼树用 FSE 压的权重、复用上一块的树，1 或 4 条流）、序列的四种表（预设、RLE、FSE、复用），帧头写了内容长度的要对得上、XXH64 的校验；不认字典（`unsupported_dictionary`），窗口最大 128 MiB（同 zstd 命令行的默认上限）。倒着读的位照 zstd 的 BIT_DStream（64 位的容器、读时不重新装，一个序列装两次、霍夫曼四个符号装一次；读过了头最后一查就知道），匹配和 inflate 共用按 16 字节拷的 `lz.copy_match`。对照（`tools/check/zstd.py`，要 Python 3.14 的 `compression.zstd`，不进 CI）：4500 个随机用例（-5～22 级、带不带校验和内容长度、流式中间 flush、几个帧夹 skippable 帧，三分之一改坏）和 libzstd 一样；改坏了的有几个 libzstd 解得出、我们报错——libzstd 双符号的霍夫曼表解最后一个符号时把下一个符号的位一起吃掉，多一个符号的流它也认，我们要求每条流正好读完（RFC 8878），算对。8 MB 像文字的数据（3 级，release 档，WSL 里）：解压 250 MB/s 左右，原生的 libzstd（`zstd -b -d`）415 MB/s；剩下的差距主要是往回找得远的匹配缺缓存，libzstd 先解几个序列、预取匹配的来源（它的 long 路径），要的时候再做。zstd 的压缩 2026-12-28 也自己写了（`zstd.compress(a, data, .{ .level })`，1～12 级，一次压整份；`zstd_pack.bsl`）：同级别和 libzstd 差不多大（自己的检查器源码 2.26 MB，第 3 级 632 KB 对 625 KB，第 9 级 564 KB 对 537 KB），速度是它的六到八成（第 3 级 80～90 MB/s 对 107），高级别慢一倍多；没做最优解析（13～22 级）、字典。流式的写 2026-12-31 做了：`zstd.Compressor` 包一个 `io.Writer`、自己也是 `io.Writer`（整个流一个帧，往回看最近 2 MB、十级以上 4 MB，`flush` / `finish` 同 deflate 的那个）；`.pool` 给了线程池、16 MB 以上的切成 8 MB 一段一起压，每段一个帧。HTTP 服务器回文字时对面写明了认 zstd 就用它，不然 gzip；流着发的（`respond_stream`）也边写边压，`flush` 以后前面的对面马上解得出来（一百万行 JSON：原样 51 MB、1.0 秒，zstd 1.2 MB、0.6 秒），零碎的写攒成 2 KB 以上一个分块（以前一小段一个分块，那份原样的要 4.3 秒）。归档：`tar`、`zip` 读和写（2026-12-30 起 zip 也能写：文件夹、可执行位、修改时间、UTF-8 名字，多于 65535 项、一项或者整包过了 4 GiB 走 zip64；边写边出是 `zip.Writer`，和 `tar.Writer` 一个样子：`z.add(.{ .path, .data })` 一整块，`z.begin(.{ .path })` 以后往 `z.writer()` 里写多长都行，最后 `z.finish()`——给浏览器打包下载、几个 GB 的不用先攒在内存里，2026-12-31）；只要其中一两个文件的（xlsx、docx、apk）用 `zip.Archive.open`：先读目录，`read_file(a, "xl/workbook.xml")` 要哪个解哪个，大的 `write_to(member, w)` 边解边写出去（2026-12-31）；一个文件夹 `compress.pack(fs, a, "site", "site.zip")` 照扩展名打（.zip、.tar、.tar.gz、.tar.zst），`compress.unpack(fs, a, bytes, "out", .{ .strip = 1 })` 照内容认，路径想跑出去的（绝对的、有 `..`、带盘符）整个不解；和 Python 的 zipfile、tarfile 对拍：`tools/check/archive_same.py` | deflate 自己写（用户 2026-12-11 定“合适的自己写”，哪些合适是自己定的；参考 Zig 的 `std.compress.flate`、libdeflate、zlib）；zstd 的解压自己写（参考 RFC 8878、Zig 的 `std.compress.zstd`、libzstd），压缩也自己写（参考 libzstd 的 fse_compress / huf_compress / zstd_fast） | 我们的、BSD 带口令的 zip（2027-01-02，`zip_lock.bsl`，自己定的）：读 `zip.read(a, bytes, .{ .password = "…" })`、`compress.unpack_file(fs, a, 包, 文件夹, .{ .password = … })`，7-Zip、WinRAR、WinZip 的 AES 和老的 ZipCrypto 都认；写 `zip.write(a, entries, .{ .password = … })`、`compress.pack(…, .{ .password = … })` 只用 AES-256——老的那种几分钟就破得开，不拿它写，所以 Windows 资源管理器打不开，要对方用 7-Zip 这些。没给是 `error.needs_password`，不对是 `error.wrong_password`，密文被改过是 `error.authentication_failed`；往磁盘上解的先试口令，不对就一个文件也不写。对照在 `tools/check/zip_lock.py`（pyzipper、7z 互读）。 |
| `image` | 读写 PNG / JPEG / … | stb_image、stb_image_write | 公有领域 / MIT |
| `font` | 字体光栅化、排版 | FreeType、HarfBuzz | FTL、MIT |
| `audio` | 播放、录音、混音 | miniaudio | 公有领域 / MIT-0 |
| `gpu` | Vulkan 绑定 | Vulkan-Headers、volk、VMA | Apache-2.0、MIT |
| `window` | 窗口、输入、手柄（可选，引擎有自己的就不用） | SDL3 | zlib |
| `jsonrpc` | JSON-RPC 2.0：请求 / 回复 / 通知的分发、取消、两种分帧（LSP 的 `Content-Length` 头、MCP 的一行一条），跑在 `Io` 上（一个请求一个任务；`Handler.in_order` 说要的在读的循环里按顺序处理，`ep.stop()` 停读）。第十三批做了：`framing`（带缓冲的读、上限、坏头）、`endpoint`（`Handler` 接口收请求和通知，通知按顺序就地处理、请求进 `io.Group` 的任务，没回复的补 internal_error、`$/cancelRequest` 只停那一个请求（`Group.spawn_unit` / `cancel_unit`）并补 request_cancelled；`call` 往对面发请求等回复，给出 `.ok` / `.err`；`call_detached` 发了不等（回复到了丢掉：通知在读的循环里处理，在那里 `call` 等不到回复，`client/registerCapability` 这类用它）；`notify`；`req.params_or_fail(T)`：参数不对时回 invalid_params、说出错的路径（`json.parse_diag`））；批量的消息不支持（LSP、MCP 都不用） | 自己写（`std.core.json` 的 `Value` / `Raw`） | 我们的 |
| `lsp` | 写语言服务器：协议的类型（照官方的 metaModel.json 生成）、文档表（增量同步、UTF-16 的位置）、能力协商；basalt 自己的 LSP 和用 basalt 做的 DSL 都用它。第十三批做了：`protocol`（`tools/gen/lsp.py` 照 LSP 3.18 的 metaModel.json 生成，387 个结构、40 个枚举；字段 snake_case、键靠 `json_options` 的 camel 换回去，规格里 `_` 开头的底子类型叫 `…Base`）、`documents`（文档表：增量同步，列按协商的编码 UTF-8 / 16 / 32 换成字节偏移，超出行尾、末尾的落在边上；有锁，请求拿一份拷贝到自己的 arena——自己定的：比引用计数、不可变的绳子简单；文件的 URI 和路径互换 `lsp.uri_to_path` / `path_to_uri`，%xx 解开、Windows 的 `/C:/` 去掉打头的 `/`）、`server`（生命周期：initialize 协商位置编码（客户端列了 UTF-8 就用它）和增量同步，initialize 以前的请求回 -32002、通知丢掉，shutdown 以后到的请求回 invalid_request、之前到的照常做完，exit 的退出码先 shutdown 是 0；initialize / shutdown / 生命周期以外的请求靠 `jsonrpc` 新加的 `Handler.in_order` 在读的循环里按顺序处理，别的照旧一个任务一个；didOpen / didChange / didClose 先改文档表再交给 `Handler.notification`；`srv.call` / `call_detached` 往客户端发请求，`docs.uris` 列开着的文档）、`service`（2027-01-01，平常用它：结构体里会什么写什么——`hover`、`completion`、`definition`、`rename`、`formatting`、`semantic_tokens`、`diagnostics`……，名字照协议，参数按类型给（`lsp.Snapshot` 是问的文档、`usize` 是光标的字节偏移、`mem.Allocator` 是这次请求的 arena），能力、行列换算、回复、错误都由 `lsp.serve_stdio(&x, .{ .name = "…" })` 补上；名字写错、给的类型不对编的时候就说）、`test_client`（`lsp.TestClient`：测试里当编辑器，不开进程，走真的消息）、`client`（2027-01-01，`lsp.Client`：起一个服务器进程当它的编辑器，握手、只发改了的那一段、问和答、诊断送到 `lsp.Listener`，服务器没了、不答都不会一直等；拿 clangd、rust-analyzer 试过。协议的整数枚举都带 `@json.Other other`：各家发规格里没有的号，不让整个答复作废） | 自己写（`jsonrpc`） | 我们的 |
| `markdown` | Markdown → 语法树 → HTML（2026-12-29，自己定的）：只要网页时一句 `markdown.to_html(a, text)`；要目录、自己画的 `var doc = markdown.parse(a, text); defer doc.deinit();`，照树走（`doc.root.first`、`n.next`、`switch (n.what)`）或者 `doc.to_html(w, .{})`。CommonMark 0.31 官方的 655 条例子全对，加 GitHub 的表格、删除线、待办、裸网址、脚注；`Node.plain` 是里面的字，`line` / `last_line` 是源里的哪几行，`doc.headings()` 列标题和它们的锚点（同 GitHub 的算法）。`to_html` 能写标题的 id（`.heading_ids`）、自己给代码块上色（`.code`）、中文之间的换行不变成空格（`.join_wide`）。原样的 HTML、`javascript:` 的网址默认不出（`.unsafe` 才出）。60 MB/s，刁钻的输入（一串 `[`、`*a `）也是线性的。界面库的 `Markdown` 组件、`basalt doc --html` 用它。没做：LaTeX 公式。官方的例子不放进仓库（CC BY-SA），对的时候用 `tools/check/commonmark.bsl` | 自己写（结构照 commonmark.js、表格照 cmark-gfm） | BSD-2 |
| `mcp` | 写 MCP 服务器：工具 / 资源 / 提示的登记和分发（stdio） 。**结构体的方法直接当工具**（2026-12-28 自己定的）：标上 `@mcp.Tool` 的方法名是工具名、文档注释是说明，参数写成一个结构体、它的 JSON Schema 由 `json.schema` 从类型生成（字段的文档注释是各参数的说明、有默认值的能不写），返回文字 / 结构体 / 错误都接好；`mcp.serve_stdio(&app, .{ .name, .version })` 一句跑起来，一次只跑一个工具（不用自己加锁，能并发的标 `.parallel`）；要自己管的照旧写 `Handler`。第十三批做了：两代协议都认（规格的 dual-era，自己定的：2026-07-28 去掉了握手，客户端两代都有）——新版每个请求在 `params._meta` 里带版本（不认的回 -32022、`data` 带上认的；`server/discover` 给出认的版本和能力），旧版（2025-11-25、2025-06-18）走 `initialize` 握手、之后不用带；两样都没有的回 -32602。`Handler` 列出工具 / 资源 / 提示、处理调用（资源、提示有默认实现）；工具的实参按工具自己的 JSON Schema 原样的键读（`call.args(T)`），`call.text` / `call.fail`（isError，给模型看）；取消是 `notifications/cancelled {requestId}`（`jsonrpc` 的 `cancel_method`）。列表不分页；订阅、列表变了的通知、日志没做（先满足只读的工具服务器） | 自己写（`jsonrpc`） | 我们的 |
| `mcp_http` | MCP 的 Streamable HTTP 传输（只用 stdio 的不用拉 `http`） | 自己写（`mcp`、`http`） | 我们的 |

## 7. 和热重载、调试的关系

- 全局状态（锁、原子、容器）都在热重载的状态块里，全 0 能用，所以布局变了重新 `init` 时也不会留下半个锁。
- 后台线程、协程照样跑旧版本的代码（旧版本不卸载）；要让它们换到新代码，在 `on_reload()` 里通知它们重新取函数（build.md 第 4.4 节）。
- 线程名、协程、锁、任务都接 Tracy；调试器里线程有名字、协程有独立的栈，`std` 的类型（锁、`Future`、容器）都有调试器格式化（natvis、lldb、gdb）。

## 8. 要语言配合的（用户 2026-12-09 定，写法在 syntax.md）

| 特性 | syntax.md |
|---|---|
| `interface` + `where`：编译期当约束、运行时当胖指针；`Allocator`、`Io`、`Reader` / `Writer` 都是接口 | 第 12.1 节 |
| 类型函数里的 `#Struct` / `#Union` / `#Enum`（`Partial(T)`、`Cols(User)`、`select` 的结果联合） | 第 16.2 节 |
| 位置元组 `.{ a, "x" }`（`spawn(f, .{ … })` 的参数） | 第 5.3 节 |
| `threadlocal var` | 第 3 节 |
| `#Atomic(T)` 和 `#atomic_*` | 第 19 节 |
| SIMD 的内建 | 第 6.2 节 |
| 声明字面量 `.from_ms(16)` | 第 5.4 节 |
| 回调后的参数可有默认值 | 第 4 节 |
| 错误返回追踪（各档都记） | 第 10.2 节 |
| 编译器认的属性、位域 `@bits` | 第 4.1 节 |
| `unreachable`、`noreturn`、`#likely` / `#unlikely`、`#src()` | 第 4、11 节 |
| `switch` 捕获里解构 | 第 7 节 |
| 文档注释（贴在声明上面的 `//` 或 `//*` … `*//`） | 第 1 节 |
| 类型转换的规则 | 第 2.1 节 |

## 9. 钩子：给直接调的 C / C++ 库用的接口（用户 2026-12-09 定；12-10 改成不 fork）

中小的底层自己用 basalt 写，大的 C / C++ 库直接调（[build.md](build.md) 第 5.1 节，用户 2026-12-10 定）。和 C++ 只经 C 接口互通，
**直接调的库经钩子共用我们的线程池、内存、锁**：basalt 把这些操作导出成 C 的钩子，库用它们自己留的钩子接上（[syntax.md](syntax.md) 第 17.5 节）；
钩子不够的地方先忍着用，只有缺了非要不可的才 fork。两层：
- **basalt 这边的钩子**：std 导出的 C 函数和函数表（`basalt_std.h`，第 9.1 节），加上给 C++ 的几个只有头文件的适配器（`basalt_std.hpp`，第 9.2 节）。
- **每个库的接线**：把库自己的钩子（函数指针、回调结构体、虚接口、宏）填上我们的函数，几十行 C / C++，放在包里（第 9.3 节）。手写，不生成。

### 9.1 `basalt_std.h`

包的 package.jsonc 写 `"c": { "hooks": true }` 时，编译器把 `std/hooks/index.bsl`（`std.hooks`，里面是 `export fn bs_*`）编进来，
生成 `basalt-out/include/basalt_std.h`（带 `extern "C"`），把 `basalt_std.hpp` / `basalt_new_delete.hpp` 放在旁边；包里的 C / C++ 源文件直接 include。
不写就不编（export 的函数 GlobalDCE 删不掉，不让每个程序都带着）。第六批做了下表里分配、锁、线程、任务、日志这几组，第十批做了剩下的断言、IO、错误追踪、`BS_ZONE`、`attach`（用例 `run/hooks`）：

| 一组 | 函数 | 说明 |
|---|---|---|
| 分配 | `bs_gpa()`、`bs_alloc(a, size, align)`、`bs_resize`、`bs_free(a, p, size, align)`；`bs_c_malloc` / `bs_c_calloc` / `bs_c_realloc` / `bs_c_free`、`bs_c_aligned_alloc` / `bs_c_aligned_free` | `bs_Allocator` 就是 `mem.Allocator` 的接口值（basalt 那边 export 出来的分配器也是它）；`bs_c_*` 给只能换成 `malloc` 那种签名的库：块前放 16 字节的头记大小（`free` 不给大小），走 `heap.Gpa`，对齐最多 4096 |
| 日志、断言 | `bs_log(level, module, msg)`、`bs_panic(msg, file, line)`、`BS_C_ASSERT(cond)` | `bs_log` 走 `std.diag.log`（"级别(模块): 消息"，同 `log.scoped` 的；照 `log.level` 过滤、`log.format` / `log.output` 也管它、和别的行不交错）；printf 式的格式化在 C++ 的 `bs::log` 里（C 先自己格式化）；`BS_C_ASSERT` 不成立时 `bs_panic`（运行时的，打调用栈），宏在 `basalt_hooks.h`（生成的 `basalt_std.h` 末尾 include 它） |
| 线程 | `bs_thread_spawn(name, fn, ctx)`、`bs_thread_join`、`bs_thread_attach(name)`、`bs_thread_leave()` | C 线程第一次进入 Basalt 时调用 `attach`，结束前调用 `leave`。`std.sys.startup` 在 Windows 为栈溢出处理预留 64 KiB；POSIX 复用至少 256 KiB 的备用信号栈，没有或太小时临时安装 256 KiB。离开时仅当自己的栈仍已注册才还原之前的设置，恢复失败时不释放仍由系统使用的内存。POSIX 开启 ASan / TSan 时由消毒器处理。 |
| 任务 | `bs_tasks_default()`、`bs_tasks_spawn(pool, fn, ctx)`、`bs_tasks_wait(handle)`、`bs_tasks_parallel_for(pool, n, grain, fn, ctx)`、`bs_tasks_concurrency(pool)` | 进程只有一个任务池（第一次用时建，`cpu_count - 1` 个线程），C / C++ 库的线程池改成往这里投；等待的线程帮着跑别的任务（不死等） |
| 锁 | `bs_mutex_lock` / `unlock` / `trylock`、`bs_cond_wait` / `timedwait` / `signal` / `broadcast`、`bs_rwlock_lock` / `unlock` / `trylock` / `lock_shared` / `unlock_shared` / `trylock_shared` | 就是 `std.thread.sync` 的锁：`bs_Mutex` / `bs_Condition` / `bs_RwLock` 是固定大小的结构体、全 0 能用（能直接放进 C / C++ 的类型里）；锁顺序检查跟着 std.thread.sync（`--sanitize=thread`）。还没做：Tracy |
| IO | `bs_io_current()`、`bs_io_open` / `read` / `write` / `close`、`bs_io_sleep`、`bs_io_poll(fd, events, timeout)` | `bs_io_current()` 在事件版的循环里给那个循环、别处给阻塞版（`io.current()`）；在有栈协程里调时等待会让出（有栈协程上跑的 C 代码不用改结构），别处阻塞；出错返回负的错误编号（`-BS_ERR_名字`，`#error_code`）；`poll` 交给常驻线程用系统的 poll / WSAPoll 等 |
| 错误追踪、性能分析 | `BS_ERR_TRACE_BEGIN()` / `BS_ERR_TRACE()`、`BS_ZONE("name")` | 库里出错的起点 / 往上交的地方记进错误返回追踪（运行时的 `bs_err_trace`）；热点加 Tracy 区段：C 用 clang 的 `cleanup` 属性、C++ 用析构，块结束时自己关；`--profile` 时包里的 C / C++ 带 `BS_PROFILE` 编，不开时是空的 |

- 生成的头文件里 std 的类型叫 `bs_` 加名字（`std.core.mem.Allocator` → `bs_Allocator`、`std.thread.sync.Mutex` → `bs_Mutex`），包自己的头文件里也一样；
  泛型的实例在定义它的模块里起了名字的用那个名字（`pub const RwLock = RwLockOf(true);` → `bs_RwLock`，不是 `bs_RwLockOf_true_`；
  自己定的：只认那个模块里的第一个名字，用的人别处起的别名不改全程序共用的那个实例的名字）；
  每个类型的定义包一层 `#ifndef`，`basalt_std.h` 和包的头文件一起 include 不重复定义；`[*:0]const u8` 写成 `const char *`、`*fn` 写成按签名起名的函数指针 typedef（自己定的）。

### 9.2 `basalt_std.hpp`：给 C++ 的适配器

只有头文件，只调 `basalt_std.h` 的 C 函数；C++ 库的接线文件用它填上库的分配、锁、作业的钩子：

| 适配器 | C++ 那边得到什么 |
|---|---|
| `bs::memory_resource`（继承 `std::pmr::memory_resource`，包一个 `bs_Allocator`） | `std::pmr::vector` 这类容器走 basalt 的分配器（可以是调用方传进来的 arena） |
| `bs::allocator<T>` | 普通 STL 容器的分配器参数、库自己的 `Allocator` 模板参数 |
| `basalt_new_delete.hpp`：全局 `operator new` / `delete`（含对齐、`nothrow`、带大小的）换成 `bs_c_*` | 没留分配器钩子的 C++ 库也走我们的分配器；整个程序只能有一份（同 mimalloc 的 `mimalloc-new-delete.h`） |
| `bs::mutex` / `bs::shared_mutex`（满足 Lockable / SharedLockable） | `std::lock_guard`、`std::scoped_lock`、`std::unique_lock`、`std::shared_lock`、`std::condition_variable_any` 照用；给留了锁宏的库（VMA 的 `VMA_MUTEX`）填它 |
| `bs::parallel_for(n, grain, f)` / `bs::task_group` | 库自己的并行循环、任务组投到进程的任务池 |
| `bs::log(bs::level::info, module, fmt, …)` | 库的日志接到 `bs_log`（printf 式的格式化） |

- 第六批做了上表全部（`std/hooks/basalt_std.hpp`、`basalt_new_delete.hpp`）。用例 `run/hooks`：一个只认自己钩子的假 C++ 库（分配的函数指针、作业系统的虚接口、锁的模板参数）经接线文件跑在 basalt 的分配器、任务池、锁上，
  STL 容器和 pmr 走 basalt 那边 export 的数分配的分配器（回来数得出分配过、都放回了），纯 C 的线程 + 锁 + 条件变量。真的大库（VMA / Jolt）接上来在 L7 移植引擎用到时做。

- 钩子里不许抛 C++ 异常：适配器的函数都是 `noexcept`，分配失败时 `bs::allocator` / `operator new` 照 C++ 的规矩抛 `std::bad_alloc`（抛在 C++ 的帧里，不穿过 basalt）。

### 9.3 每一类接入点怎么接

"有现成钩子的"一栏里，标了✓的是 2026-12-09 对着 `C:\code\refs` 里的源码核实过的；表里列的 yyjson、PCRE2、libuv、enkiTS 现在自己写（第 1 节），留着当钩子写法的参考。
"改什么"一栏只在不得不 fork 时用。

| 接入点 | 改什么（fork 时） | 有现成钩子、不用改源码的 |
|---|---|---|
| 分配器 | `malloc` / `free` 改成 `bs_alloc` / `bs_free`，用调用方传进来的 `bs_Allocator`（加一个上下文参数）；只能全局换的用 `bs_c_malloc` 这组；C++ 库实在没有钩子就用 `basalt_new_delete.hpp` | C：yyjson（`yyjson_alc`）✓、zstd（`ZSTD_customMem`）、FreeType（`FT_Memory`）、miniaudio、PCRE2（general context）✓、SQLite（`SQLITE_CONFIG_MALLOC`）、stb（`STBI_MALLOC` 宏）、libuv（`uv_replace_allocator`）、meshoptimizer（`meshopt_setAllocator`）✓、HarfBuzz（`hb_malloc_impl` 这组宏）✓、flecs（`ecs_os_api_t` 的 `malloc_` 这组）✓；C++：Jolt（`JPH::Allocate` / `AlignedAllocate` 这几个全局函数指针）✓、enkiTS（`CustomAllocator`）✓、Recast / Detour（`rcAllocSetCustom` / `dtAllocSetCustom`）✓、ozz-animation（`SetDefaulAllocator`）✓、VMA（`VMA_SYSTEM_ALIGNED_MALLOC` 宏、`VkAllocationCallbacks`）✓ |
| 线程、线程池 | 开线程改成 `bs_thread_spawn`；自带的线程池改成 `bs_tasks_spawn` / `bs::parallel_for`（整个进程一个池子，不会几个库各开一堆线程抢 CPU） | Jolt（继承 `JobSystemWithBarrier`，`QueueJob` / `QueueJobs` 投到 `bs_tasks`，例子在 syntax.md 第 17.5 节）✓、flecs（`ecs_os_api_t` 的 `thread_new_` / `task_new_`）✓ |
| 锁 | 换成 `bs_Mutex` / `bs_Condition` / `bs_RwLock`；C++ 的 `std::mutex` 换成 `bs::mutex` | SQLite（`SQLITE_CONFIG_MUTEX`）、libcurl（share 接口的锁回调）、flecs（`mutex_new_` / `cond_new_` 这组）✓、VMA（`VMA_MUTEX` / `VMA_RW_MUTEX` 宏）✓ |
| 文件、网络 | 读写改成 `bs_io_*`：在事件版的 `Io` 里，C 库的"阻塞"读写自动变成协程让出；测试用阻塞版；资源打包成包文件时所有库都能读 | SQLite 的 VFS 直接接 `Io`；stb_image 用回调读；libcurl 的 multi socket 接口、c-ares、libpq 的异步接口接 `bs_io_poll` |
| 日志、断言 | 日志宏指到 `bs_log`（带模块名），`assert` 指到 `BS_C_ASSERT` | SQLite 的日志回调 |
| 全局状态 | 改成显式的上下文对象（多个实例、测试隔离、热重载都靠它） | — |
| 错误 | 加 `*_bs` 入口返回 `bs_res_*`（第 9.4 节）；出错的地方调 `bs_err_trace` | — |
| 性能分析、调试 | 热点加 `BS_ZONE`；库的类型写 natvis | — |

- 钩子在 IR 里怎么标（分配器只标大小和对齐、锁什么都不能标、函数表的槽标 `!invariant.load`）实测过，见 [llvm.md](llvm.md) 第 6 节。

### 9.4 `*_bs` 入口：C 里用我们的类型

给直接调的库写的 C 垫片（放在包的 `"sources"` 里，几十行）可以用我们运行时的类型当入口，basalt 那边看到的就是原生的签名（不必再包一层）：

```c
/* compress 包里的 zstd_bs.h：垫在 zstd 的 C 接口上 */
#include "basalt_rt.h"
#include "bs_errors.h"          /* 编译器生成：BS_ERR_dst_too_small …… */
bs_res_usize ZSTD_bs_compress(bs_Allocator a, bs_slice_u8 dst, bs_slice_const_u8 src, int level);
```

```zig
// 垫层返回的错误（error.dst_too_small、error.corrupted……）不用声明：编译器统一编号、生成 bs_errors.h

// 用的地方（package.jsonc 里 strip_prefix: ["ZSTD_bs_"]）
const n = try zstd.compress(a, buf, data, 3);
```

```c
bs_res_usize t1 = ZSTD_bs_compress(a, buf, data, 3);
if (t1.err) { BS_ERR_TRACE(); return t1.err; }
const size_t n = t1.value;
```

- 读头文件时 `bs_slice_*`、`bs_res_*`、`bs_opt_*`、`bs_err`、`bs_Allocator`、`bs_Io` 这些运行时类型映射回 basalt 的切片、错误联合、可选、`Allocator`、`Io`（[syntax.md](syntax.md) 第 17.7 节），所以 `*_bs` 入口在 basalt 里就是原生的签名，不要封装层。
- 构建顺序：先跑前端、生成 `bs_errors.h` 和 `basalt_std.h`，再编 C 源码（[build.md](build.md) 第 4.1 节的第 3、4 步本来就是这个顺序）。

### 9.5 直接调的库怎么接

| 库 | 接哪些（都用它自己的钩子，不改源码） |
|---|---|
| Tracy | v0.15 的客户端放在 `runtime/third_party/tracy`，`--profile` 时编进来；`std.core.prof` 包 `TracyC.h`，线程名、分配从 std 报过去（第八批）、锁也报（第十三批，`std.thread.lockhooks`） |
| VMA、HarfBuzz（C++ 引擎在用） | VMA：`VkAllocationCallbacks` / `VMA_SYSTEM_ALIGNED_MALLOC`、`VMA_MUTEX` / `VMA_RW_MUTEX` 填 `bs::mutex` / `bs::shared_mutex`；HarfBuzz：`hb_malloc_impl` 这组宏 |
| Jolt、meshoptimizer、Recast（用到时） | Jolt：分配的函数指针 + `JobSystem`；meshoptimizer、Recast：分配器钩子 |
| 官方包里的（SQLite、mbedTLS、FreeType、zstd、miniaudio……） | 用到时接各自的分配、锁、日志钩子（SQLite 的 `SQLITE_CONFIG_MALLOC` / `MUTEX` / VFS 接 `Io`） |

原来列在这里先 fork 的 libuv、enkiTS、minicoro、yyjson、PCRE2（还有 mimalloc、utf8proc、Ryu）改成自己写（用户 2026-12-10 定，第 1 节、build.md 第 5.1 节）。
