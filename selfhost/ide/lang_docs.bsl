//*
生成的（tools/gen/lang_docs.py 从 docs/syntax.md 抽的，别手改；文档改了重跑它，tools/check/docs.py 查是不是同步）：
编译器自带的属性（@inline）、内建（#Vector）在文档里的出处和那一行——LSP 的悬停显示它、跳转到那一行（ide/queries.bsl）。
*//

// 一个名字：在 docs/syntax.md 的第几行、第几列（从 1 起，列按 UTF-16），那一行的文字
pub const Doc = struct { name: []const u8, line: u32, column: u32, text: []const u8 };

pub const attributes = [_]Doc{
    .{
        .name = "align",
        .line = 415,
        .column = 5,
        .text = "`@align(64)` —— 结构体、字段（写在类型后面：`b: u32 @align(64)`）、变量 —— 变量是 `align 64`；字段、结构体同 C 的 `alignas`（前面补到对齐、整个按它对齐、大小补到它的倍数），IR 里在那个字段（或结构体的最前面）放一个零长的 `[0 x <64 x i8>]`——大小 0、对齐 64，LLVM 自己的布局就对上了（第六批，自己定的；目标的 DataLayout 给那个长度的向量写了别的对齐时换成没写明的 `<3n/4 x i8>`：s390x 的 128 位向量按 8）；参数是编译期算得出的 2 的幂，泛型里可以按实参写（`@align(#size_of(T))`：8 字节的原子要 8 对齐，i386 上 u64 照 C 只按 4）；和 packed struct、`@layout(.packed)` 不混"
    },
    .{
        .name = "allow",
        .line = 414,
        .column = 5,
        .text = "`@allow(.unused, .naming)` —— 任何声明、import、test、字段、局部变量、循环 —— 它管的那一段不报这几种警告（种类同 `package.jsonc` 的 `\"warnings\"`，[build.md](build.md) 第 4.5 节）；不生成东西"
    },
    .{
        .name = "also_called",
        .line = 423,
        .column = 5,
        .text = "`@also_called(\"include\", \"populate\")` —— 函数、方法、类型、字段（2026-12-29）、枚举成员和联合的变体、模块的常量（12-30） —— 别的库、别的语言里管它叫这些（同 Rust 的 `#[doc(alias)]`）：写了这些名字、这里又没有时报错直接说该用哪个，并带上它文档的头一句；补全里打这些名字也找得到它。调用还是只认本名（2026-12-27 自己定的）"
    },
    .{
        .name = "arena",
        .line = 417,
        .column = 5,
        .text = "`@arena` —— 类型是 `mem.Allocator` 的字段、参数，返回它的函数；只放内存的 `deinit` —— 说这个分配器要的内存最后一起放（区）：全用它要内存的容器没 `deinit` 不报 S106（2026-12-26 自己定的；`mem.Arena`、`mem.FixedBuffer` 的 `allocator()` 不用标）"
    },
    .{
        .name = "binding",
        .line = 2996,
        .column = 5,
        .text = "`@binding(b)`、`@group(g)`（不写是 0 号组） —— 模块里的资源变量（上面两行）在描述符集里的位置"
    },
    .{
        .name = "checked",
        .line = 419,
        .column = 5,
        .text = "`@checked(f)` —— 参数（写在名字前面：`@checked(why_not) level: u8`） —— 实参编译期就知道时（字面量、常量），编译器当场拿它跑 `f`——`fn(T) ?[]const u8`，说出哪里不对，没有不对是 `null`——说得出就是编译错误 S035，不等到运行时；运行时才知道的照旧由函数自己查。`#expect_error(…)` 里不报。编译期的参数也行（`comptime @checked(f) s: Style`，先后都认），值总是知道的。给日期的格式、正则这类“写在源码里的小语言”用（2026-12-31 自己定的：编译期能报的不留到运行时）"
    },
    .{
        .name = "cold",
        .line = 406,
        .column = 5,
        .text = "`@cold` / `@hot` —— 很少走 / 很热的函数 —— `cold` / `hot`（调它的分支跟着标权重）"
    },
    .{
        .name = "delegate",
        .line = 435,
        .column = 5,
        .text = "`@delegate(接口)` / `@delegate(.{ .名字 })` —— 字段 —— 生成转发到这个字段的方法，第 12.2 节"
    },
    .{
        .name = "deprecated",
        .line = 413,
        .column = 5,
        .text = "`@deprecated(\"改用 xxx\")` —— 任何声明 —— 用到时编译器警告"
    },
    .{
        .name = "derive",
        .line = 434,
        .column = 5,
        .text = "`@derive(.eq, …)` —— 结构体；带标签的联合（`.eq`、`.hash`、`.order`）；枚举（只有 `.order`） —— 第 5.2 节"
    },
    .{
        .name = "discardable",
        .line = 422,
        .column = 5,
        .text = "`@discardable` —— 函数、方法 —— 返回值可以不接：不写 `_ = f();` 也不报 S101（同 Swift 的 `@discardableResult`）。给“做事为主、顺便告诉你一声”的：`set.put(a, x)` 返回原来有没有、`map.remove(k)` 返回拿掉的那个。返回 `!T` 的错误照旧要处理，返回要 `deinit` 的照旧报（2026-12-26 自己定的）"
    },
    .{
        .name = "export",
        .line = 408,
        .column = 5,
        .text = "`@export(\"name\")` —— 函数、全局变量 —— 外部名字就是 `name`，走 C 的调用约定（给 C 调）"
    },
    .{
        .name = "finishes",
        .line = 426,
        .column = 5,
        .text = "`@finishes` —— 叫 `flush` 或 `finish` 的方法 —— 往它里面写过以后、离开以前要调的：没调就走到 `return`、块的末尾是警告 S133（2027-01-02 自己定的，safety.md 第 2.6 节）"
    },
    .{ .name = "flags", .line = 436, .column = 5, .text = "`@flags` —— 枚举 —— 位标志，第 7.1 节" },
    .{
        .name = "float_mode",
        .line = 431,
        .column = 5,
        .text = "`@float_mode(.fast)` / `@float_mode(.strict)` —— 函数、循环 —— 这里的浮点运算带 fast-math 标志；默认严格 IEEE。写在循环上只管这个循环（求和这种归约要能重排才能向量化，不必整个函数都开；用户 2026-12-11 同意）。着色器、计算核里默认许显卡的编译器把乘加合成一步、换结合的次序（同 GLSL、HLSL；自己定的：不许的话每条乘加都慢），要逐步算准、和处理器上每一位一样的写 `.strict`（SPIR-V 的 `NoContraction`；WGSL 没有这个开关）"
    },
    .{
        .name = "fragment",
        .line = 2995,
        .column = 17,
        .text = "`@vertex` / `@fragment` `pub fn f(…) R` —— 图形着色器的入口（一个模块里各一个以上都行），宿主按函数名建管线。片元函数的参数**照先后**接顶点函数给的结构体的字段，名字不看；用不着后面的可以不写全，中间用不着的前面加 `_`。名字都对得上、先后没有一个顶点函数对得上的是错误（S025，2027-01-02：在中间添了一个字段、别的片元函数没跟着改，编得过、读到的是别的东西）"
    },
    .{
        .name = "group",
        .line = 2992,
        .column = 5,
        .text = "`@group(g) @binding(b) var x: gpu.Uniform(T) = undefined;`（模块里，图形着色器的 uniform 块，2026-12-20；`gpu.Buffer(T)` / `RwBuffer(T)` 也能这么写成模块变量，不只是计算核的参数） —— 资源变量不是内存里的变量：用到的地方现造句柄（`llvm.spv.resource.handlefrombinding(g, b, 1, 0)`）。uniform 是 `target(\"spirv.VulkanBuffer\", [1 x T], 2, 0)`，`x[0]` 取那一个 T（`llvm.spv.resource.getpointer`，addrspace(12)），取字段不用写 `[0]`：`camera.view` 就是 `camera[0].view`；布局是 std140：成员对齐到 16、结构体大小补到 16 的倍数（所以示例里都用 `#Vector(4, f32)`）。WGSL 是 `@group(g) @binding(b) var<uniform> x: T;`，`x[0]` 就是 `x`。`tests/spirv/uniform.bsl`：SPIR-V 过 spirv-val，WGSL 在真 WebGPU 里画对"
    },
    .{
        .name = "hot",
        .line = 406,
        .column = 15,
        .text = "`@cold` / `@hot` —— 很少走 / 很热的函数 —— `cold` / `hot`（调它的分支跟着标权重）"
    },
    .{
        .name = "inline",
        .line = 405,
        .column = 5,
        .text = "`@inline(.always)` / `@inline(.never)` —— 函数 —— 只影响代码生成。前者请求优化器在可行时内联，后者阻止内联。默认由优化器选择。两者都不改变 `return` 所属函数"
    },
    .{
        .name = "instead",
        .line = 424,
        .column = 5,
        .text = "`@instead(\"where\", \"set\", \"db.from(T).where(…).set(…)\")` —— 类型、造类型的函数 —— 这里没有这几个名字、也不是换个叫法，整个是另一种写法：写了它们时报错照最后一段说该怎么写。能写几条（2026-12-27 自己定的；ORM 的 `Update`、`Delete` 用着）"
    },
    .{
        .name = "interrupt",
        .line = 411,
        .column = 5,
        .text = "`@interrupt(.SysTick)` —— 函数（没有参数） —— Cortex-M 的异常处理（第 19.3 节）：导出成那个名字（`SysTick`、`PendSV`、`HardFault`……，同 cortex-m-rt），链接脚本里它代替默认的 `DefaultHandler`"
    },
    .{
        .name = "keeps",
        .line = 421,
        .column = 5,
        .text = "`@keeps` —— 方法、参数 —— 标在参数上：交进来的会留到这次调用以后（界面库 `c.on(@keeps s, …)` 的处理函数用到它），局部变量的地址交给它就报 S130，隔着几个函数传过去的也跟得到（2026-12-31 自己定的）。标在方法上：把实参留在接收者里面（自己写的容器的 `push`、`put`）：指着局部变量的地址存进活得更久的容器时报 S130（safety.md 第 2.2 节）；标准库的容器都算（2026-12-30）"
    },
    .{
        .name = "kernel",
        .line = 2984,
        .column = 5,
        .text = "`@kernel(x)` / `@kernel(x, y)` / `@kernel(x, y, z)` `pub fn f(…) void` —— 生成没有参数的入口 `void f()`，带 `\"hlsl.shader\"=\"compute\"`、`\"hlsl.numthreads\"=\"x,y,z\"`；参数在入口里造好（下面两行）再调体"
    },
    .{
        .name = "layout",
        .line = 427,
        .column = 5,
        .text = "`@layout(.packed)` —— 结构体 —— 按字节紧排、没有填充（同 C 的 `__attribute__((packed))`）；按位排的是 `packed struct`（第 5 节）"
    },
    .{
        .name = "naked",
        .line = 412,
        .column = 5,
        .text = "`@naked` —— 函数（参数是标量，返回 `void` / `noreturn`） —— 没有序言、尾声（LLVM 的 `naked` + `noinline`，同 Zig 的 `callconv(.naked)`、clang 的 `__attribute__((naked))`；第 19.3 节）：体只能是 `#asm`，参数、返回值由汇编按调用约定自己从寄存器取、放（`#asm` 的输入不能引用参数）；`export` 的不另造 C 的转接函数"
    },
    .{
        .name = "releases",
        .line = 425,
        .column = 5,
        .text = "`@releases` —— 方法、函数 —— 调它就算放掉了接收者（`thread.Thread` 的 `join` / `detach`）；函数的是交给它的那些局部变量（`json.free(T, a, v)`）：S106 不再报“有 deinit 却没放”（第六批，自己定的；`deinit` 本来就算）。标在 `close` 上：这个类型是打开着的东西（文件、连接），打开了没关也说（2027-01-02 自己定的，safety.md 第 3 节）"
    },
    .{
        .name = "runs_later",
        .line = 418,
        .column = 5,
        .text = "`@runs_later` —— 函数、方法 —— 收进来的 lambda 在它返回以后才跑（开线程、起任务、`Group.spawn`）：在循环里调、lambda 捕获了这个循环里的变量时报 S119（safety.md 第 2.2 节；2026-12-26 自己定的）"
    },
    .{
        .name = "section",
        .line = 409,
        .column = 5,
        .text = "`@section(\".x\")` —— 函数、全局变量 —— `section \".x\"`"
    },
    .{
        .name = "shared",
        .line = 2994,
        .column = 5,
        .text = "`@shared var x: T = undefined;`（模块里，只在 GPU 的模块） —— addrspace(3)（Workgroup）的全局变量；下标照常，同样不能取地址"
    },
    .{
        .name = "tag",
        .line = 432,
        .column = 5,
        .text = "`@tag(.ci, .net)` —— 测试块 —— 测试的标签，一个或几个（`basalt test --tags=ci,!slow` 按它选；运行器认 slow：默认不跑，serial：等并行的都跑完再一个个在主线程上跑；[build.md](build.md) 第 3 节）"
    },
    .{
        .name = "target",
        .line = 429,
        .column = 5,
        .text = "`@target(\"avx512f\")` —— 函数 —— `\"target-features\"=\"+avx512f\"`（第 6.2 节）"
    },
    .{
        .name = "unchecked",
        .line = 407,
        .column = 5,
        .text = "`@unchecked` —— 函数 —— 发布版里这个函数的 `.!`（可空的）和除以 0 也不查：空指针、0 是未定义的行为，同 C；调试版（和 `--checks`）照查。给 `translate-c` 翻出来的函数用的——C 里每次解引用都不查，指针用得密的代码差得多（翻出来的 Lua：递归 0.32 → 0.23 秒、排序 1.97 → 1.38 秒，和 clang 编的 C 一样，2026-12-30 自己定的）；一个函数改成地道的写法以后就去掉它。只管写着它的那个函数，里面的 lambda 不算；可能出错的值的 `.!` 照旧各档都查"
    },
    .{
        .name = "unroll",
        .line = 433,
        .column = 5,
        .text = "`@unroll` / `@unroll(4)` / `@vectorize` / `@vectorize(false)` / `@vectorize(8)` / `@vectorize(.independent)` / `@vectorize(.require)` —— 循环（写在 `for` / `while` 前面） —— `llvm.loop` 元数据（同 clang 的 `#pragma clang loop`）：整个展开 / 展开 n 次（1 是不展开）/ 要向量化 / 不要 / 指定宽度；只是建议（第六批做了）。`.independent`：写的人保证各轮互不依赖（同 OpenMP 的 `simd`），循环里读写内存的指令标上同一个访问组、`llvm.loop.parallel_accesses` 指着它，按下标散着读写的也能向量化（用户 2026-12-11 同意；保证错了是非法行为）。`.require`：一定要向量化——release 档优化完没有“向量化了”的备注就是错误 S032，附上 LLVM 说的原因（有这种循环的模块另外照一个模块一个目标文件的管线优化一遍收备注，ThinLTO 的构建在链接时才向量化；debug 档不向量化、不查；循环被整个算掉、展开没了的不算错）。注意：写了 `@vectorize`（要向量化）LLVM 就当作允许重排这个循环的浮点…"
    },
    .{
        .name = "until_next_call",
        .line = 420,
        .column = 5,
        .text = "`@until_next_call` —— 函数、方法 —— 给的是它自己缓冲里的一段，再调一次就被盖掉（`take_line`）：存起来的、又调过以后还读的报 S130（safety.md 第 2.3 节）。自己写的、每次给同一块缓冲的迭代器也标上（2026-12-31 自己定的）"
    },
    .{
        .name = "vectorize",
        .line = 433,
        .column = 32,
        .text = "`@unroll` / `@unroll(4)` / `@vectorize` / `@vectorize(false)` / `@vectorize(8)` / `@vectorize(.independent)` / `@vectorize(.require)` —— 循环（写在 `for` / `while` 前面） —— `llvm.loop` 元数据（同 clang 的 `#pragma clang loop`）：整个展开 / 展开 n 次（1 是不展开）/ 要向量化 / 不要 / 指定宽度；只是建议（第六批做了）。`.independent`：写的人保证各轮互不依赖（同 OpenMP 的 `simd`），循环里读写内存的指令标上同一个访问组、`llvm.loop.parallel_accesses` 指着它，按下标散着读写的也能向量化（用户 2026-12-11 同意；保证错了是非法行为）。`.require`：一定要向量化——release 档优化完没有“向量化了”的备注就是错误 S032，附上 LLVM 说的原因（有这种循环的模块另外照一个模块一个目标文件的管线优化一遍收备注，ThinLTO 的构建在链接时才向量化；debug 档不向量化、不查；循环被整个算掉、展开没了的不算错）。注意：写了 `@vectorize`（要向量化）LLVM 就当作允许重排这个循环的浮点…"
    },
    .{
        .name = "vertex",
        .line = 2995,
        .column = 5,
        .text = "`@vertex` / `@fragment` `pub fn f(…) R` —— 图形着色器的入口（一个模块里各一个以上都行），宿主按函数名建管线。片元函数的参数**照先后**接顶点函数给的结构体的字段，名字不看；用不着后面的可以不写全，中间用不着的前面加 `_`。名字都对得上、先后没有一个顶点函数对得上的是错误（S025，2027-01-02：在中间添了一个字段、别的片元函数没跟着改，编得过、读到的是别的东西）"
    },
    .{
        .name = "wasm_import",
        .line = 410,
        .column = 5,
        .text = "`@wasm_import(\"模块\", \"名字\")` —— `extern fn` —— WebAssembly 的导入从这个模块取这个名字（LLVM 的 `wasm-import-module` / `wasm-import-name`；WASI 的 `wasi_snapshot_preview1`）；不写时 wasm-ld 当作模块 `env` 里、和函数同名的导入"
    },
};

pub const builtins = [_]Doc{
    .{
        .name = "Decl",
        .line = 2248,
        .column = 267,
        .text = "反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`；给函数的类型——泛型里从 `$F` 来的——只有 `.type`，配 `#Struct` 造出参数的…"
    },
    .{
        .name = "DeclKind",
        .line = 2248,
        .column = 326,
        .text = "反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`；给函数的类型——泛型里从 `$F` 来的——只有 `.type`，配 `#Struct` 造出参数的…"
    },
    .{
        .name = "Enum",
        .line = 666,
        .column = 28,
        .text = "`#Struct` / `#Union` / `#Enum` 造的类型在报错、悬停、`#type_name` 里叫它的第一个别名（`const User = query.table(\"t\").fields(…)` 叫 `User`）。"
    },
    .{
        .name = "EnumField",
        .line = 477,
        .column = 43,
        .text = "或者 `#fields(T)` 给的记录（`#StructField` / `#EnumField` 的 `.attrs` 带着字段、变体、成员上的）。"
    },
    .{
        .name = "Fixed",
        .line = 131,
        .column = 5,
        .text = "`#Fixed(i32, 16)`（二进制定点） —— 没有 C 的对应（不能过 C 的接口）；IR 里就是那个整数类型，`*` / `/` 是 `llvm.smul.fix` / `sdiv.fix`（见下面的列表）"
    },
    .{
        .name = "GpuBuffer",
        .line = 2997,
        .column = 5,
        .text = "`#GpuBuffer(T, 可写)` / `#GpuTexture(T, 维)` / `#GpuSampler()` —— `std.gpu` 的 `Buffer` / `RwBuffer` / `Uniform` / `Texture2D`…… / `Sampler` 包着的类型，程序里写 `gpu.` 的名字"
    },
    .{
        .name = "GpuSampler",
        .line = 2997,
        .column = 49,
        .text = "`#GpuBuffer(T, 可写)` / `#GpuTexture(T, 维)` / `#GpuSampler()` —— `std.gpu` 的 `Buffer` / `RwBuffer` / `Uniform` / `Texture2D`…… / `Sampler` 包着的类型，程序里写 `gpu.` 的名字"
    },
    .{
        .name = "GpuTexture",
        .line = 2993,
        .column = 549,
        .text = "`@group(g) @binding(b) var t: gpu.Texture2D(f32) = undefined;`、`var s: gpu.Sampler() = undefined;`、`gpu.sample(t, s, uv)` / `gpu.sample_level(t, s, uv, lod)` / `gpu.load(t, coord, lod)`（纹理和采样器，图形着色器，2026-12-20；`load` 按整数坐标 `#Vector(2, i32)`（3D 和数组是 3 个分量）取一个像素、不用采样器，`OpImageFetch` / `textureLoad`，`tests/spirv/texture_load.bsl`）。纹理的分量类型：`f32`（能 `sample`）、`i32` / `u32`（整数纹理，只能 `gpu.load`，不插值；`load` 返回 `#Vector(4, 分量类型)`；SPIR-V：有符号的是 `spirv.SignedImage`，WGSL：`texture_2d<i32>` / `<u32>`；`tests/spirv/texture_int.bsl`）。1D 纹理 `gpu.Texture1D(T)`（`#GpuTexture(T, 3)`）：坐标是标量（采样 f32、`load` i32），SPIR-V 是 `…"
    },
    .{
        .name = "Int",
        .line = 2256,
        .column = 18,
        .text = "反过来按位宽造整数类型写 `#Int(.unsigned, n)` / `#Int(.signed, n)`（自己定的，同 Zig 的 `@Int`；泛型里要两倍宽的中间值时 `#Int(.unsigned, 2 * #bits(T))`，十进制的实现要它）。插值字符串里编译期就知道的洞（`{f.name}`、常量）直接写成字面的字。"
    },
    .{
        .name = "Item",
        .line = 1608,
        .column = 5,
        .text = "`#Item(x)`（2026-12-20） —— 序列 / 迭代器 / 容器 / 查询值 / 计划的元素类型（x 是值或者类型）：切片、数组取元素，指针先解引用，类型自己写了 `pub const Item` 的用它（`co.Generator`、`Plan`、查询值），带 `next()` 的取 `?T` 里的 T，带 `iter()` 的先取迭代器，`List` / `RawList` 取 `items` 的元素；认不出是 S002 —— 同 `std.core.collections.seq.Item`"
    },
    .{
        .name = "Matrix",
        .line = 888,
        .column = 5,
        .text = "`#Matrix(4, 4, f32)` —— 内存里是按列主序的 `[16 x float]`（按分量对齐，放进结构体里和 C / GLSL 的布局一样）、值是 `<16 x float>`（同 clang 的 `matrix_type`）；分量是整数或浮点，最多 256 个"
    },
    .{
        .name = "Param",
        .line = 2248,
        .column = 458,
        .text = "反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`；给函数的类型——泛型里从 `$F` 来的——只有 `.type`，配 `#Struct` 造出参数的…"
    },
    .{
        .name = "Part",
        .line = 2168,
        .column = 104,
        .text = "富文本插值（第十六批，用户 2026-12-12 定做、不加语法；2026-12-13 做的，记录的样子自己定的）：同一个 `fmt.Interp` 参数，`#parts(s)` 是它编译期的段——`#Part` 的数组"
    },
    .{
        .name = "Struct",
        .line = 666,
        .column = 5,
        .text = "`#Struct` / `#Union` / `#Enum` 造的类型在报错、悬停、`#type_name` 里叫它的第一个别名（`const User = query.table(\"t\").fields(…)` 叫 `User`）。"
    },
    .{
        .name = "StructField",
        .line = 2382,
        .column = 5,
        .text = "`#StructField` 的 `.default`：字段的默认值（`.{ .bg = .ACCENT }` 没写的字段用它）；按同一项的 `.type` 查（`.type` 检查时就知道的话，`null`、字面量直接落到那个类型），不写是没有默认值。`#fields(T)` 给的项还不带原来的默认值。"
    },
    .{
        .name = "TypeKind",
        .line = 2251,
        .column = 84,
        .text = "类型自省（自己定的，第五批：按类型分开写的泛型代码要它们，`std.core.json`、`schema.of(T)`）：`#type_kind(T)` 是 `#TypeKind` 的成员（`.int`、`.float`、`.bool`、`.pointer`、`.slice`、`.array`、"
    },
    .{
        .name = "TypeOf",
        .line = 2027,
        .column = 309,
        .text = "参数的类型都写了的 lambda（`|x: i32, s: []const u8| => …`）自己就有类型，不用外面给（体是语句块的照里面的 `return`：没有带值的是 `void`，2026-12-22 自己定的；体里有 `try`、`return error.名字` 的是 `!T`，2026-12-26 自己定的——返回类型没处写，不推出来就没法用 `try`）：`const add = |x: i32, y: i32| => x + y;`、交给 `f: $F` 的参数（结果用 `#return_type(F)` 拿），捕获照常（自己定的：参数个数不定的回调靠它，查询连几张表就几个参数）。`#TypeOf(表达式)` 拿任意表达式的类型（不求值：查一遍只拿类型），写在类型的位置、也能当类型值（`{#TypeOf(x)}` 打类型名）。"
    },
    .{
        .name = "Union",
        .line = 2383,
        .column = 5,
        .text = "`#Union(变体)`：带标签的联合，变体也是 `#StructField`（自己定的：`#fields` 拿联合的变体给的就是它，不另造 `#UnionField`），`.type = void` 是没有载荷；标签枚举跟着造（`ui_OneOf_ui_Value_Tag`）。`#Enum(成员)`：成员是 `#EnumField .{ .name, .value: i64 }`，值不能重；标签是放得下这些值的最小整数。`#fields(枚举)` 给 `[N]#EnumField`。"
    },
    .{
        .name = "Vector",
        .line = 828,
        .column = 5,
        .text = "`#Vector(8, f32)` —— `<8 x float>`（等价的 C 是 `float __attribute__((ext_vector_type(8)))`）；大小、对齐同 LLVM（`#Vector(3, f32)` 占 16、按 16 对齐）；分量是整数、浮点或 bool，1～256 个"
    },
    .{
        .name = "abs",
        .line = 146,
        .column = 28,
        .text = "运算 `+ - * / %`、比较、取负、`#abs` / `#min` / `#max`、`#checked_add` / `_sub` / `_mul`（给 `?T`）：检查器换成调 `std.core.decimal` 的泛型函数"
    },
    .{
        .name = "acos",
        .line = 850,
        .column = 34,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "aes_inv_last_round",
        .line = 1635,
        .column = 65,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "aes_inv_mix",
        .line = 1635,
        .column = 87,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "aes_inv_round",
        .line = 1635,
        .column = 46,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "aes_keygen_assist",
        .line = 1635,
        .column = 105,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "aes_last_round",
        .line = 1635,
        .column = 26,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "aes_round",
        .line = 1635,
        .column = 5,
        .text = "`#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` —— x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports(\"aes\")`） —— `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes`"
    },
    .{
        .name = "align_of",
        .line = 1616,
        .column = 21,
        .text = "`#size_of(T)` / `#align_of(T)` —— C 里的大小、对齐（`usize`）；编译期（`comptime`、数组的长度）按 x86_64 上 clang 的布局算 —— `sizeof(T)` / `alignof(T)`"
    },
    .{
        .name = "asin",
        .line = 850,
        .column = 26,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "asm",
        .line = 412,
        .column = 162,
        .text = "`@naked` —— 函数（参数是标量，返回 `void` / `noreturn`） —— 没有序言、尾声（LLVM 的 `naked` + `noinline`，同 Zig 的 `callconv(.naked)`、clang 的 `__attribute__((naked))`；第 19.3 节）：体只能是 `#asm`，参数、返回值由汇编按调用约定自己从寄存器取、放（`#asm` 的输入不能引用参数）；`export` 的不另造 C 的转接函数"
    },
    .{
        .name = "assume",
        .line = 1623,
        .column = 5,
        .text = "`#assume(c)` —— 告诉优化器 `c` 成立（debug 档查，不成立就 panic） —— `llvm.assume`"
    },
    .{
        .name = "assume_aligned",
        .line = 838,
        .column = 5,
        .text = "`#assume_aligned(p, 64)` —— 告诉优化器指针（或切片的 `.ptr`）按 n 字节对齐（n 是编译期的 2 的幂，最多 4096）：`llvm.assume` 的 `\"align\"` 绑定，debug 档查地址；用户 2026-12-11 同意"
    },
    .{
        .name = "atan",
        .line = 850,
        .column = 42,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "atan2",
        .line = 850,
        .column = 95,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "atomic_cmpxchg",
        .line = 1615,
        .column = 86,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "atomic_cmpxchg_weak",
        .line = 1615,
        .column = 128,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "atomic_load",
        .line = 1615,
        .column = 5,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "atomic_rmw",
        .line = 2990,
        .column = 5,
        .text = "`#atomic_rmw(&b[i], .add, 1, .relaxed)` 这些 —— `&b[i]` 直接交给原子内建；指令标 `syncscope(\"device\")`（不写是系统范围、SPIR-V 里的 CrossDevice，Vulkan 不认）。**临时的**：LLVM 23 的后端给 relaxed 的原子也带存储类的语义位，Vulkan 不认，GPU 上 relaxed 按 acquire / release / acq_rel 出（顺序更强，结果照样对），后端修了就撤"
    },
    .{
        .name = "atomic_store",
        .line = 1615,
        .column = 28,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "attr",
        .line = 475,
        .column = 27,
        .text = "挂在类型、字段、枚举成员、联合变体、函数上（`#attr` 读得到的地方）；写在全局变量、参数这些上面是错（S025），不是结构体类型、找不到的名字也是 S025。"
    },
    .{
        .name = "attr_set",
        .line = 2380,
        .column = 28,
        .text = "`#fields(T)` 抄来的照原样，或者 `#attr_set(.{ Pk{}, Column{ .name = n } })` 在编译期跑的代码里造（值按各项的类型落成常量；第二个参数给已有的一组时接在它后面，按条件一个个加）；`#Struct(字段, #attr_set(.{ … }))`"
    },
    .{
        .name = "attrs",
        .line = 476,
        .column = 46,
        .text = "读：`#attr(x, T)` 是 `?T`（x 上第一个 `T` 类型的属性），`#attrs(x, T)` 是 `[N]T`（全部，能写几个的那种）。`x` 是类型（声明上的）、函数，"
    },
    .{
        .name = "bit_cast",
        .line = 215,
        .column = 5,
        .text = "`#bit_cast(T, x)` —— 按位重新解释（大小必须一样，检查时按生成时的布局查；编译期只算标量之间的） —— `__builtin_bit_cast(T, x)`（clang 在 C 里也有）"
    },
    .{
        .name = "bit_reverse",
        .line = 1632,
        .column = 5,
        .text = "`#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` —— 整数，或者整数的向量（逐个分量，n 给一个数或者一个向量，2026-12-30）。`#byte_swap` 按字节反序，要求整数至少两字节且位宽是 8 的倍数。旋转量按位宽取模 —— `llvm.bitreverse` / `bswap` / `fshl` / `fshr`。奇数字节先在高位补一个零字节，交换后去掉低字节"
    },
    .{
        .name = "bitmask",
        .line = 845,
        .column = 5,
        .text = "`#bitmask(m)` —— bool 向量（比较的结果）→ `uN`，第 i 个分量是第 i 位（`bitcast <N x i1>`，x86 上选成 `vpmovmskb` 这类；大端的目标上 bitcast 把第 0 个分量放在最高位，先把分量倒过来；同 Zig 把 `@Vector(N, bool)` `@bitCast` 成 `uN`；第十一批移植 rope 时加的）"
    },
    .{
        .name = "bits",
        .line = 163,
        .column = 7,
        .text = "`#bits` 给值的位数（`f80` 是 80）；`#Vector` 不收 `f80`（LLVM 的 `<N x x86_fp80>` 按 80 位挤在一起，和数组的样子不同，S002）；`f80` 只在 x86-64 上有。"
    },
    .{
        .name = "black_box",
        .line = 857,
        .column = 5,
        .text = "`#black_box(x)` —— 值原样给回，优化器看不见它（同 Rust 的 `std::hint::black_box`、Zig 的 `doNotOptimizeAway`）：存进一格、地址交给空的、有副作用的内联汇编（会改内存）、再读回来；基准测试、要真算一遍的地方用；编译期就是 `x`"
    },
    .{
        .name = "branch_hint",
        .line = 1626,
        .column = 5,
        .text = "`#branch_hint(.likely / .unlikely / .cold / .unpredictable)` —— 分支体的第一句：这一支多半走 / 不太走 / 几乎不走 / 猜不准（第 11 节） —— 条件上的 `llvm.expect`、switch 的 `!prof` 权重"
    },
    .{
        .name = "breakpoint",
        .line = 1631,
        .column = 17,
        .text = "`#trap()` / `#breakpoint()` —— 立刻终止 / 停在调试器里 —— `llvm.trap` / `llvm.debugtrap`"
    },
    .{
        .name = "byte_swap",
        .line = 1632,
        .column = 25,
        .text = "`#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` —— 整数，或者整数的向量（逐个分量，n 给一个数或者一个向量，2026-12-30）。`#byte_swap` 按字节反序，要求整数至少两字节且位宽是 8 的倍数。旋转量按位宽取模 —— `llvm.bitreverse` / `bswap` / `fshl` / `fshr`。奇数字节先在高位补一个零字节，交换后去掉低字节"
    },
    .{
        .name = "call",
        .line = 1611,
        .column = 5,
        .text = "`#call(f, args)` —— 拿元组里的字段按顺序当实参调 `f`（`Fn` / `*fn` 的值，同 Zig 的 `@call`；`thread.spawn`、`tasks` 的“函数 + 参数元组”靠它） —— 元组放进一个局部变量、各字段当实参的一次调用（第六批）"
    },
    .{
        .name = "ceil",
        .line = 849,
        .column = 44,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "checked_add",
        .line = 146,
        .column = 53,
        .text = "运算 `+ - * / %`、比较、取负、`#abs` / `#min` / `#max`、`#checked_add` / `_sub` / `_mul`（给 `?T`）：检查器换成调 `std.core.decimal` 的泛型函数"
    },
    .{
        .name = "checked_mul",
        .line = 178,
        .column = 151,
        .text = "整数溢出是非法行为：debug 档查（停下时说出当时的数：`250 + 10 doesn't fit in u8`，`as` 转不下的也一样）、release 档当成不会发生；要回绕写 `a +% b`，要查写 `#checked_add(a, b)` / `#checked_sub` / `#checked_mul`（`?T`，溢出是 `null`），要饱和写 `a +| b`；窄整数、混符号、移位、除法的规则见第 2.2 节。"
    },
    .{
        .name = "checked_sub",
        .line = 178,
        .column = 134,
        .text = "整数溢出是非法行为：debug 档查（停下时说出当时的数：`250 + 10 doesn't fit in u8`，`as` 转不下的也一样）、release 档当成不会发生；要回绕写 `a +% b`，要查写 `#checked_add(a, b)` / `#checked_sub` / `#checked_mul`（`?T`，溢出是 `null`），要饱和写 `a +| b`；窄整数、混符号、移位、除法的规则见第 2.2 节。"
    },
    .{
        .name = "clmul",
        .line = 1634,
        .column = 5,
        .text = "`#clmul(a, b)` —— 无进位乘（GF(2) 上的多项式乘法）的低位，无符号整数、两边同类型；要 64 × 64 的全部乘积先扩成 `u128`（`#clmul(a as u128, b as u128)`）；编译期也能算（第十三批 `std.crypto` 的 GHASH 加的，自己定的：同 `#deposit_bits` 对着 LLVM 通用的内建） —— `llvm.clmul`；128 位的用到它的函数自动带上 `+pclmul`，选成 `pclmulqdq`"
    },
    .{
        .name = "clz",
        .line = 1604,
        .column = 17,
        .text = "`#ctz(x)` / `#clz(x)` / `#pop_count(x)` —— 末尾 / 开头的 0 有几个（`x` 是 0 时是位宽）、1 有几个；结果是 `u32`。向量逐个分量数，结果还是那样的向量（2027-01-02） —— `(uint32_t)__builtin_ctzg((uint32_t)(x), 32)` 这类（有符号的先当无符号）"
    },
    .{
        .name = "compile_error",
        .line = 2179,
        .column = 6,
        .text = "（`#compile_error`）；没写的报 S002。`time.DateTime`、`time.Date` 认日期的格式。宽度、对齐不能和它一起写。用例 `run/format_as`。"
    },
    .{
        .name = "compile_error_at",
        .line = 2329,
        .column = 34,
        .text = "写错了编译时报：`#compile_error(消息)`、`#compile_error_at(字符串参数, 偏移, 消息)` 查到就报错（S029；`comptime { }` 块里和只在编译期跑的函数里——返回 `type`、签名里有 `#StructField` 这些的——`#compile_error` 是编译期跑到才报，"
    },
    .{
        .name = "const_cast",
        .line = 220,
        .column = 66,
        .text = "指针和整数、不同大小之间的转换都要显式写；`as` 不能把 `*const T` 转成 `*T`（去掉 const 要写 `#const_cast(p)`，C 里是 `(T *)p`；去掉 volatile 写 `#volatile_cast(p)`，2026-12-30）。"
    },
    .{
        .name = "copy_sign",
        .line = 849,
        .column = 96,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "cos",
        .line = 850,
        .column = 12,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "cpu_supports",
        .line = 851,
        .column = 5,
        .text = "`#cpu_supports(\"avx512f\")` —— 这台机器有没有这个特性（第十三批，同 clang 的 `__builtin_cpu_supports`）：x86 读 compiler-rt / libgcc 启动时填的 `__cpu_model` / `__cpu_features2`（位按 `X86::getCpuSupportsMask`），aarch64 问运行时（`bs_cpu_has_arm`：Linux / 安卓读 `AT_HWCAP`，macOS 问 `sysctl`；2026-12-13 加的）；名字编译期按架构查（x86 是 `X86TargetParser.def` 里的特性和 `x86-64-v4` 这些级别，aarch64 是 LLVM 函数多版本的叫法：`neon`、`dotprod`、`sve2`、`i8mm`……）；`--cpu` 的档一定有的检查时就是 `true`（判断和另一支都消掉），配 `@target` 写的那份用"
    },
    .{
        .name = "ctz",
        .line = 1604,
        .column = 5,
        .text = "`#ctz(x)` / `#clz(x)` / `#pop_count(x)` —— 末尾 / 开头的 0 有几个（`x` 是 0 时是位宽）、1 有几个；结果是 `u32`。向量逐个分量数，结果还是那样的向量（2027-01-02） —— `(uint32_t)__builtin_ctzg((uint32_t)(x), 32)` 这类（有符号的先当无符号）"
    },
    .{
        .name = "decls",
        .line = 2235,
        .column = 29,
        .text = "普通 `for` 直接遍历 `#fields`、`#decls`、`#parts`、`#params` 的反射结果以及异构元组。编译器按项检查循环体，`break` 退出整个循环，`continue` 进入下一项。普通数组、切片和区间仍按运行时循环处理。只有确实需要每个下标在编译期可用时，才标明数据源，例如 `for k in comptime [0..3) { … }`。这里编译时确定下标，循环体仍能处理运行时输入。"
    },
    .{
        .name = "deposit_bits",
        .line = 1633,
        .column = 5,
        .text = "`#deposit_bits(x, mask)` / `#extract_bits(x, mask)` —— x 的低位依次放进 mask 置位的地方 / 反过来把 mask 置位处的位收到低位（u32、u64；“第 n 个置位在哪”是 `#ctz(#deposit_bits(1 << n, m))`；第十一批移植 rope 时加的） —— LLVM 通用的 `llvm.pdep` / `llvm.pext`（x86-64-v3 上选成 BMI2 的 `pdep` / `pext`）"
    },
    .{
        .name = "doc",
        .line = 2248,
        .column = 639,
        .text = "反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`；给函数的类型——泛型里从 `$F` 来的——只有 `.type`，配 `#Struct` 造出参数的…"
    },
    .{
        .name = "elem",
        .line = 719,
        .column = 64,
        .text = "`#type_kind(T) == .slice and #elem(T) == u8` 在 `T` 不是切片时不查 `#elem`。"
    },
    .{
        .name = "embed_file",
        .line = 2259,
        .column = 77,
        .text = "`#offset_of(T, \"字段\")`：字段在结构体里的字节偏移（`usize` 常量，检查时照生成时的布局算，同 `offsetof`）；`#embed_file(\"路径\")`：文件的内容当 `[]const u8` 常量（路径相对这个 `.bsl` 所在的文件夹，同 Zig 的 `@embedFile`；增量缓存做了以后文件的内容进缓存的键，文件改了跟着重编）。"
    },
    .{
        .name = "error_code",
        .line = 1353,
        .column = 29,
        .text = "`#error_name(e)` 取错误的名字；`#error_code(e)` 是它在全程序里的编号（`u16`，同 C 那边生成的 `BS_ERR_名字`，给 C 的钩子、日志用；自己定的）。错误名全程序编号（按名字排，从 1 起），生成在 `bs_errors.h`。"
    },
    .{
        .name = "error_name",
        .line = 1353,
        .column = 5,
        .text = "`#error_name(e)` 取错误的名字；`#error_code(e)` 是它在全程序里的编号（`u16`，同 C 那边生成的 `BS_ERR_名字`，给 C 的钩子、日志用；自己定的）。错误名全程序编号（按名字排，从 1 起），生成在 `bs_errors.h`。"
    },
    .{
        .name = "eval_quota",
        .line = 1603,
        .column = 5,
        .text = "`#eval_quota(n)` —— 这次编译期求值（`comptime` 表达式、块）最多走 n 步，默认 500 万（防死循环），真要算很多的函数里写（同 Zig 的 `@setEvalBranchQuota`；2026-12-11 自己定的，`regex.compile_static` 编 `\\p{L}` 这种大字符类用）；n 要编译期就知道 —— 不生成"
    },
    .{
        .name = "exp",
        .line = 850,
        .column = 50,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "exp2",
        .line = 850,
        .column = 57,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "expect",
        .line = 1624,
        .column = 5,
        .text = "`#expect(x, v)` / `#expect(x, v, p)` —— `x` 多半是 `v`（可以给概率）；`#likely` / `#unlikely` 是它的简写 —— `llvm.expect` / `expect.with.probability`"
    },
    .{
        .name = "expect_error",
        .line = 419,
        .column = 175,
        .text = "`@checked(f)` —— 参数（写在名字前面：`@checked(why_not) level: u8`） —— 实参编译期就知道时（字面量、常量），编译器当场拿它跑 `f`——`fn(T) ?[]const u8`，说出哪里不对，没有不对是 `null`——说得出就是编译错误 S035，不等到运行时；运行时才知道的照旧由函数自己查。`#expect_error(…)` 里不报。编译期的参数也行（`comptime @checked(f) s: Style`，先后都认），值总是知道的。给日期的格式、正则这类“写在源码里的小语言”用（2026-12-31 自己定的：编译期能报的不留到运行时）"
    },
    .{
        .name = "expect_snapshot",
        .line = 2861,
        .column = 5,
        .text = "`#expect_snapshot(值)`：值写成文字（`{v}`），和测试文件旁边 `__snapshots__/<文件名>/<测试名>-<第几个>.txt` 里存着的比；不一样、还没有存过都算失败，看过没问题用 `basalt test --bless` 收下（build.md 第 3 节）。"
    },
    .{
        .name = "extract_bits",
        .line = 1633,
        .column = 32,
        .text = "`#deposit_bits(x, mask)` / `#extract_bits(x, mask)` —— x 的低位依次放进 mask 置位的地方 / 反过来把 mask 置位处的位收到低位（u32、u64；“第 n 个置位在哪”是 `#ctz(#deposit_bits(1 << n, m))`；第十一批移植 rope 时加的） —— LLVM 通用的 `llvm.pdep` / `llvm.pext`（x86-64-v3 上选成 BMI2 的 `pdep` / `pext`）"
    },
    .{
        .name = "fence",
        .line = 1615,
        .column = 170,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "field",
        .line = 1609,
        .column = 20,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "fields",
        .line = 1609,
        .column = 5,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "floor",
        .line = 849,
        .column = 32,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "fma",
        .line = 849,
        .column = 16,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "fn_box",
        .line = 2060,
        .column = 5,
        .text = "`#fn_box(…)` 的结果是 `Fn(…)`，分配失败停下（同 `mem.create`，std.md 第 0.1 节）；它要知道是哪种 `Fn`（赋值的左边、变量的类型、参数）。"
    },
    .{
        .name = "fn_free",
        .line = 2061,
        .column = 45,
        .text = "上下文前面放 16 个字节的头（大小、对齐，运行时的 `bs_fn_box`）：`#fn_free` 只拿到 `ctx` 也知道还多少（自己定的：分配器要给回大小）。"
    },
    .{
        .name = "frame_address",
        .line = 1630,
        .column = 27,
        .text = "`#return_address()` / `#frame_address()` —— 返回地址 / 帧地址 —— `llvm.returnaddress` / `frameaddress`"
    },
    .{
        .name = "gather",
        .line = 840,
        .column = 5,
        .text = "`#gather(F8, xs, idx[, mask[, fill]])` / `#scatter(ys, idx, v[, mask])` —— `llvm.masked.gather` / `scatter`：按下标向量（长度一样的整数向量）散着读写；切片 debug 档查 mask 是的下标没越界；这四个只收浮点和整字节的整数向量（第七批）"
    },
    .{
        .name = "gpu_barrier",
        .line = 2998,
        .column = 54,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_ddx",
        .line = 2998,
        .column = 170,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_ddy",
        .line = 2998,
        .column = 186,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_discard",
        .line = 2998,
        .column = 202,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_frag_coord",
        .line = 2998,
        .column = 123,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_id",
        .line = 2998,
        .column = 5,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_instance_index",
        .line = 2998,
        .column = 97,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_load",
        .line = 2999,
        .column = 68,
        .text = "`#gpu_sample(t, s, uv)` / `#gpu_sample_level(t, s, uv, lod)` / `#gpu_load(t, coord, lod)` —— 同上：`gpu.sample` / `gpu.sample_level` / `gpu.load` 包着的"
    },
    .{
        .name = "gpu_module",
        .line = 3048,
        .column = 51,
        .text = "AMD 的 GPU 经 HIP（`std/gpu/hip.bsl`，2026-12-20）：`#gpu_module(\"k.bsl\", \"amdgcn-amdhsa\")` 编出 `.hsaco`，`gpu.HipDevice.init(a)`、`dev.buffer(T, n)`、`dev.kernel(#gpu_module(…), \"入口\", .{ 64, 1, 1 })`（工作组的大小在这里给）、`k.dispatch(.{ out, src, 3.0 as f32 }, .{ n / 64, 1, 1 })`：缓冲和数都按先后成为计算核的参数（没有 push constant），缓冲整份拷上去、跑完整份拷回来；载不到 HIP 运行时是 `error.no_hip`、没有 AMD 的卡是 `error.no_gpu`。"
    },
    .{
        .name = "gpu_sample",
        .line = 2999,
        .column = 5,
        .text = "`#gpu_sample(t, s, uv)` / `#gpu_sample_level(t, s, uv, lod)` / `#gpu_load(t, coord, lod)` —— 同上：`gpu.sample` / `gpu.sample_level` / `gpu.load` 包着的"
    },
    .{
        .name = "gpu_sample_level",
        .line = 2999,
        .column = 31,
        .text = "`#gpu_sample(t, s, uv)` / `#gpu_sample_level(t, s, uv, lod)` / `#gpu_load(t, coord, lod)` —— 同上：`gpu.sample` / `gpu.sample_level` / `gpu.load` 包着的"
    },
    .{
        .name = "gpu_set_position",
        .line = 2998,
        .column = 145,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "gpu_vertex_index",
        .line = 2998,
        .column = 73,
        .text = "`#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` —— `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成"
    },
    .{
        .name = "has_decl",
        .line = 1609,
        .column = 83,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "has_default",
        .line = 1609,
        .column = 104,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "has_field",
        .line = 1609,
        .column = 38,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "has_method",
        .line = 1609,
        .column = 60,
        .text = "`#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` —— 编译期的反射（第 16 节） —— 不留下调用：`#field` 就是 `v.名字`，别的是常量"
    },
    .{
        .name = "hash",
        .line = 610,
        .column = 5,
        .text = "`#hash(x)`（自己定的：容器要对任意的键算哈希，反射第四批才有）：整数、`bool`、枚举、指针、浮点 → 运行时的 `bs_hash_u64` / `bs_hash_f64`（IR 里直接展开成同一套乘法折叠、种子读运行时的 `bs_hash_seed`——**每次运行都不一样**，防人照着它造一堆撞在一起的键；要存进文件、发给别处的用 `hash.rapidhash(bytes, 0)`、`hash.xxh64(bytes, 0)`），`[]const u8` → `bs_hash_bytes(s.ptr, s.len)`，"
    },
    .{
        .name = "hole",
        .line = 2169,
        .column = 99,
        .text = "`.{ .text, .hole, .spec }`（字面的一段 `.hole` 是 `false`；洞的 `.text` 是它的源码、`.spec` 是冒号后面的格式；空的字面段不算），`#hole(s, i)` 是第 `i` 段那个洞的值（`i` 编译期就知道，`for` 的下标）。"
    },
    .{
        .name = "hot_moves",
        .line = 855,
        .column = 5,
        .text = "`#hot_moves(T)` —— 热重载：`T` 的布局变了程序自己搬（第 20 节），不留下代码"
    },
    .{ .name = "identity", .line = 893, .column = 5, .text = "`#identity(M4)` —— 常量" },
    .{
        .name = "int_from_ptr",
        .line = 216,
        .column = 5,
        .text = "`#int_from_ptr(p)` / `#ptr_from_int(T, n)` —— 指针和整数互转；可空的指针空的是 0，`T` 写 `?*U` 时 0 是 `null` —— `(uintptr_t)p` / `(T *)n`"
    },
    .{
        .name = "is_anon",
        .line = 2254,
        .column = 5,
        .text = "`#is_anon(T)`（2026-12-21，自己定的：ORM 解码查询的结果行时，select 里套着的对象 `.stats = .{ … }` 是没写类型的结构体、按列拆开读，具名的结构体是 JSON 列）：`T` 是编译器造的结构体（没写类型的结构体字面量、元组）时是 `true`。"
    },
    .{
        .name = "is_constant",
        .line = 1627,
        .column = 5,
        .text = "`#is_constant(x)` —— 优化以后 `x` 是不是常量（是就走快路径；两条路结果要一样） —— `llvm.is.constant`"
    },
    .{
        .name = "is_packed",
        .line = 2253,
        .column = 68,
        .text = "`#bits(T)` 是整数 / 浮点 / 枚举 / `packed struct` 的位宽，`#is_signed(T)`、`#is_packed(T)`（是不是 `packed struct`：整个当整数读写，字段没有地址，2026-12-28）；都是检查时就知道的常量（`if (#type_kind(T) == .int)` 只查走得到的那支）。"
    },
    .{
        .name = "is_signed",
        .line = 2253,
        .column = 52,
        .text = "`#bits(T)` 是整数 / 浮点 / 枚举 / `packed struct` 的位宽，`#is_signed(T)`、`#is_packed(T)`（是不是 `packed struct`：整个当整数读写，字段没有地址，2026-12-28）；都是检查时就知道的常量（`if (#type_kind(T) == .int)` 只查走得到的那支）。"
    },
    .{
        .name = "is_tagged",
        .line = 2255,
        .column = 5,
        .text = "`#is_tagged(T)`（2026-12-22，自己定的）：`T` 是带标签的联合（能用 `#tag_name`）时是 `true`，C 头文件里来的联合、别的类型是 `false`。"
    },
    .{
        .name = "lanes",
        .line = 852,
        .column = 5,
        .text = "`#lanes(T)` —— 正在查的函数的目标上一个向量寄存器装几个 `T`（编译期常量，第十五批）：默认的 x86-64-v3（AVX2）是 256 位，特性里有 `avx512f` 的是 512 位——`#lanes(f32)` 是 8 或 16；`T` 是 8 / 16 / 32 / 64 位的整数、浮点。配 `@target(.{ … })` 写一份体、每个版本按自己的宽度：`#splat(#Vector(#lanes(f32), f32), 0)`"
    },
    .{
        .name = "likely",
        .line = 1567,
        .column = 17,
        .text = "`unreachable`、`#likely` / `#unlikely`、`#branch_hint`、`#unpredictable`、`#src()`："
    },
    .{
        .name = "load",
        .line = 835,
        .column = 5,
        .text = "`#load(F8, xs[i..])` / `#store(ys[i..], v)` —— `load <8 x float>` / `store`，按分量的对齐（不要求按向量对齐）；切片 debug 档查长度够不够，`[*]T` 不查"
    },
    .{
        .name = "load_aligned",
        .line = 836,
        .column = 5,
        .text = "`#load_aligned` / `#store_aligned` —— 按向量的大小取 2 的幂对齐（debug 档查地址）"
    },
    .{
        .name = "log",
        .line = 850,
        .column = 65,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "log10",
        .line = 850,
        .column = 80,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "log2",
        .line = 850,
        .column = 72,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "masked_load",
        .line = 839,
        .column = 5,
        .text = "`#masked_load(F8, xs, mask[, fill])` / `#masked_store(ys, v, mask)` —— `llvm.masked.load` / `store`：mask（`#Vector(N, bool)`）是的分量才读写，读时不是的取 fill（不写是 0）；处理尾巴上不满一个向量的部分；切片 debug 档只查 mask 是的分量没越界（第七批）"
    },
    .{
        .name = "masked_store",
        .line = 839,
        .column = 44,
        .text = "`#masked_load(F8, xs, mask[, fill])` / `#masked_store(ys, v, mask)` —— `llvm.masked.load` / `store`：mask（`#Vector(N, bool)`）是的分量才读写，读时不是的取 fill（不写是 0）；处理尾巴上不满一个向量的部分；切片 debug 档只查 mask 是的分量没越界（第七批）"
    },
    .{
        .name = "max",
        .line = 146,
        .column = 46,
        .text = "运算 `+ - * / %`、比较、取负、`#abs` / `#min` / `#max`、`#checked_add` / `_sub` / `_mul`（给 `?T`）：检查器换成调 `std.core.decimal` 的泛型函数"
    },
    .{
        .name = "min",
        .line = 1605,
        .column = 5,
        .text = "`#min(a, b)` / `#max(a, b)` —— 两个数落到同一个类型上取小 / 大，三个以上也行（`#max(x, y, z)`，2026-12-27）；有先后的类型（写了 `@derive(.order)` 或 `operator<` 的结构体、枚举，日期、时长，元组）照它的 `<` 挑，一样大的给前一个（2027-01-01，用例 `run/max_ordered`；原来要写 `if`）（几支都是字面量的 `if` 照另一边的落：`#min(w, if (big) 48 else 96)`）；浮点有 NaN 时取不是 NaN 的那个 —— `__builtin_elementwise_min((int32_t)a, (int32_t)b)`；浮点是 `minimumnum` / `maximumnum`"
    },
    .{
        .name = "offset_of",
        .line = 2259,
        .column = 5,
        .text = "`#offset_of(T, \"字段\")`：字段在结构体里的字节偏移（`usize` 常量，检查时照生成时的布局算，同 `offsetof`）；`#embed_file(\"路径\")`：文件的内容当 `[]const u8` 常量（路径相对这个 `.bsl` 所在的文件夹，同 Zig 的 `@embedFile`；增量缓存做了以后文件的内容进缓存的键，文件改了跟着重编）。"
    },
    .{
        .name = "panic",
        .line = 1602,
        .column = 5,
        .text = "`#panic(msg)` —— 打消息和调用栈、结束（测试里这个测试算失败）；类型是 `noreturn`。消息能直接带运行时的值：`#panic($\"bad port {port}\")`，停下的时候写进这个线程自己的一小块（1024 字节，太长的截掉），不分配（2026-12-28 自己定的） —— `bs_panic_bytes(msg.ptr, msg.len, BS_HERE)`"
    },
    .{
        .name = "params",
        .line = 2235,
        .column = 47,
        .text = "普通 `for` 直接遍历 `#fields`、`#decls`、`#parts`、`#params` 的反射结果以及异构元组。编译器按项检查循环体，`break` 退出整个循环，`continue` 进入下一项。普通数组、切片和区间仍按运行时循环处理。只有确实需要每个下标在编译期可用时，才标明数据源，例如 `for k in comptime [0..3) { … }`。这里编译时确定下标，循环体仍能处理运行时输入。"
    },
    .{
        .name = "parts",
        .line = 2168,
        .column = 83,
        .text = "富文本插值（第十六批，用户 2026-12-12 定做、不加语法；2026-12-13 做的，记录的样子自己定的）：同一个 `fmt.Interp` 参数，`#parts(s)` 是它编译期的段——`#Part` 的数组"
    },
    .{
        .name = "pop_count",
        .line = 1604,
        .column = 29,
        .text = "`#ctz(x)` / `#clz(x)` / `#pop_count(x)` —— 末尾 / 开头的 0 有几个（`x` 是 0 时是位宽）、1 有几个；结果是 `u32`。向量逐个分量数，结果还是那样的向量（2027-01-02） —— `(uint32_t)__builtin_ctzg((uint32_t)(x), 32)` 这类（有符号的先当无符号）"
    },
    .{
        .name = "pow",
        .line = 850,
        .column = 110,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "prefetch",
        .line = 1628,
        .column = 5,
        .text = "`#prefetch(p, .{ .rw = .read, .locality = 3 })` —— 预取（只是提示；p 是指针，选项都可以不写：默认读、locality 3） —— `llvm.prefetch`"
    },
    .{
        .name = "ptr_from_int",
        .line = 216,
        .column = 26,
        .text = "`#int_from_ptr(p)` / `#ptr_from_int(T, n)` —— 指针和整数互转；可空的指针空的是 0，`T` 写 `?*U` 时 0 是 `null` —— `(uintptr_t)p` / `(T *)n`"
    },
    .{
        .name = "read_fpcr",
        .line = 854,
        .column = 5,
        .text = "`#read_fpcr()` / `#write_fpcr(v)` —— aarch64 的 FPCR（舍入、FZ，按线程，`u64`）：`llvm.aarch64.get.fpcr` / `set.fpcr`；别的目标上报 S033"
    },
    .{
        .name = "read_mxcsr",
        .line = 853,
        .column = 5,
        .text = "`#read_mxcsr()` / `#write_mxcsr(v)` —— x86 的 MXCSR（舍入、FTZ / DAZ，按线程）：`llvm.x86.sse.stmxcsr` / `ldmxcsr`；`std.core.simd.set_flush_denormals` 用"
    },
    .{
        .name = "reduce_add",
        .line = 846,
        .column = 5,
        .text = "`#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` —— `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool"
    },
    .{
        .name = "reduce_and",
        .line = 831,
        .column = 81,
        .text = "`a < b`、`v == w` —— 得到 `#Vector(N, bool)`（掩码，`<N x i1>`），不是 bool；要“全部 / 任一”用 `#reduce_and` / `#reduce_or`；掩码之间 `& \\| ^ !`"
    },
    .{
        .name = "reduce_max",
        .line = 846,
        .column = 53,
        .text = "`#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` —— `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool"
    },
    .{
        .name = "reduce_min",
        .line = 846,
        .column = 37,
        .text = "`#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` —— `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool"
    },
    .{
        .name = "reduce_mul",
        .line = 846,
        .column = 21,
        .text = "`#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` —— `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool"
    },
    .{
        .name = "reduce_or",
        .line = 831,
        .column = 97,
        .text = "`a < b`、`v == w` —— 得到 `#Vector(N, bool)`（掩码，`<N x i1>`），不是 bool；要“全部 / 任一”用 `#reduce_and` / `#reduce_or`；掩码之间 `& \\| ^ !`"
    },
    .{
        .name = "reduce_xor",
        .line = 846,
        .column = 100,
        .text = "`#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` —— `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool"
    },
    .{
        .name = "return_address",
        .line = 1630,
        .column = 5,
        .text = "`#return_address()` / `#frame_address()` —— 返回地址 / 帧地址 —— `llvm.returnaddress` / `frameaddress`"
    },
    .{
        .name = "return_type",
        .line = 1612,
        .column = 5,
        .text = "`#return_type(F)` —— 函数类型（`Fn(…) R`、`*fn (…) R`）的 `R` —— 编译期的类型（第六批）"
    },
    .{
        .name = "rotl",
        .line = 1632,
        .column = 43,
        .text = "`#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` —— 整数，或者整数的向量（逐个分量，n 给一个数或者一个向量，2026-12-30）。`#byte_swap` 按字节反序，要求整数至少两字节且位宽是 8 的倍数。旋转量按位宽取模 —— `llvm.bitreverse` / `bswap` / `fshl` / `fshr`。奇数字节先在高位补一个零字节，交换后去掉低字节"
    },
    .{
        .name = "rotr",
        .line = 1632,
        .column = 59,
        .text = "`#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` —— 整数，或者整数的向量（逐个分量，n 给一个数或者一个向量，2026-12-30）。`#byte_swap` 按字节反序，要求整数至少两字节且位宽是 8 的倍数。旋转量按位宽取模 —— `llvm.bitreverse` / `bswap` / `fshl` / `fshr`。奇数字节先在高位补一个零字节，交换后去掉低字节"
    },
    .{
        .name = "round",
        .line = 849,
        .column = 67,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "round_even",
        .line = 849,
        .column = 79,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "scatter",
        .line = 840,
        .column = 46,
        .text = "`#gather(F8, xs, idx[, mask[, fill]])` / `#scatter(ys, idx, v[, mask])` —— `llvm.masked.gather` / `scatter`：按下标向量（长度一样的整数向量）散着读写；切片 debug 档查 mask 是的下标没越界；这四个只收浮点和整字节的整数向量（第七批）"
    },
    .{
        .name = "select",
        .line = 843,
        .column = 5,
        .text = "`#select(mask, a, b)` —— 向量的 `select`；mask 是同样长的 bool 向量，a、b 是标量时广播"
    },
    .{
        .name = "shuffle",
        .line = 842,
        .column = 5,
        .text = "`#shuffle(v, .{ 3, 2, 1, 0 })`、`#shuffle(a, b, .{ 0, 4, 1, 5 })` —— `shufflevector`：下标是编译期的常量，两个向量时 b 的分量接在 a 后面编号；结果的长度是下标的个数"
    },
    .{
        .name = "sin",
        .line = 850,
        .column = 5,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{
        .name = "size_of",
        .line = 1616,
        .column = 5,
        .text = "`#size_of(T)` / `#align_of(T)` —— C 里的大小、对齐（`usize`）；编译期（`comptime`、数组的长度）按 x86_64 上 clang 的布局算 —— `sizeof(T)` / `alignof(T)`"
    },
    .{
        .name = "spin_hint",
        .line = 1615,
        .column = 184,
        .text = "`#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` —— 原子操作（第 19 节） —— `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause`"
    },
    .{
        .name = "splat",
        .line = 841,
        .column = 5,
        .text = "`#splat(F8, 1.0)`、`#zero(F8)` —— 广播（`insertelement` + `shufflevector`；常量的是常量向量）；类型从要它的地方看得出来时不用写：`const one: F8 = #splat(1.0);`（2026-12-26 自己定的，同 Zig 的 `@splat`）"
    },
    .{
        .name = "sqrt",
        .line = 849,
        .column = 5,
        .text = "`#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` —— `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断）"
    },
    .{
        .name = "src",
        .line = 1617,
        .column = 5,
        .text = "`#src()` —— 写它的地方：`builtin.Src{ .file, .line, .func }`（类型在 `import builtin` 里，不 import 也能用） —— 见上"
    },
    .{
        .name = "store",
        .line = 837,
        .column = 5,
        .text = "`#store(ys[i..], v, .{ .nontemporal = true })` —— 非时序存储（`!nontemporal`，x86 上是 `movnt*`）：绕过缓存直接写，写了不马上读的大块用（上传到 GPU 的缓冲、大的清零）；用户 2026-12-11 同意"
    },
    .{
        .name = "store_aligned",
        .line = 836,
        .column = 23,
        .text = "`#load_aligned` / `#store_aligned` —— 按向量的大小取 2 的幂对齐（debug 档查地址）"
    },
    .{
        .name = "tag",
        .line = 1606,
        .column = 5,
        .text = "`#tag(u)` —— 带标签的联合现在是哪个变体：一个枚举值（`#tag(c) as usize` 当表的下标，自己定的，同 Zig 的 `std.meta.activeTag`） —— `u.tag`"
    },
    .{
        .name = "tag_name",
        .line = 1607,
        .column = 5,
        .text = "`#tag_name(v)` —— 枚举成员、联合标签的名字（`[]const u8`） —— `bs_tag_name_app_Color(v)`（用到的文件里生成的 `switch`）"
    },
    .{
        .name = "tail",
        .line = 1394,
        .column = 152,
        .text = "首次返回错误时记录起点（各档都记，release 档也是：用户 2026-12-21 定）。直接写 `return load();`、返回之前保存的联合，或在 `catch` 里改成另一种错误时，编译器在实际失败的路径追加当前位置。完整结果只计算一次。成功和 `null` 不追加记录。强制尾调用 `#tail` 不保留当前调用帧。"
    },
    .{
        .name = "tan",
        .line = 850,
        .column = 19,
        .text = "`#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` —— `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算"
    },
    .{ .name = "transpose", .line = 892, .column = 5, .text = "`#transpose(m)` —— `shufflevector`" },
    .{
        .name = "trap",
        .line = 1631,
        .column = 5,
        .text = "`#trap()` / `#breakpoint()` —— 立刻终止 / 停在调试器里 —— `llvm.trap` / `llvm.debugtrap`"
    },
    .{ .name = "trunc", .line = 214, .column = 5, .text = "`#trunc(T, x)` —— 明确要截掉高位，不查 —— `(T)x`" },
    .{
        .name = "type_kind",
        .line = 719,
        .column = 5,
        .text = "`#type_kind(T) == .slice and #elem(T) == u8` 在 `T` 不是切片时不查 `#elem`。"
    },
    .{
        .name = "type_name",
        .line = 666,
        .column = 47,
        .text = "`#Struct` / `#Union` / `#Enum` 造的类型在报错、悬停、`#type_name` 里叫它的第一个别名（`const User = query.table(\"t\").fields(…)` 叫 `User`）。"
    },
    .{
        .name = "union_init",
        .line = 1610,
        .column = 5,
        .text = "`#union_init(T, 名字, 载荷)` / `#union_init(T, 名字)` —— 按编译期的名字造带标签的联合的一个变体（同 Zig 的 `@unionInit`；没有载荷的不写第三个；第十三批加的，json 读联合用） —— 就是 `.{ .名字 = 载荷 }`"
    },
    .{
        .name = "unlikely",
        .line = 1567,
        .column = 29,
        .text = "`unreachable`、`#likely` / `#unlikely`、`#branch_hint`、`#unpredictable`、`#src()`："
    },
    .{
        .name = "unpredictable",
        .line = 1625,
        .column = 5,
        .text = "`#unpredictable(c)` —— `c` 走哪边猜不准：当分支的条件时后端少用跳转（第 11 节） —— 跳转上的 `!unpredictable`"
    },
    .{
        .name = "volatile_cast",
        .line = 220,
        .column = 111,
        .text = "指针和整数、不同大小之间的转换都要显式写；`as` 不能把 `*const T` 转成 `*T`（去掉 const 要写 `#const_cast(p)`，C 里是 `(T *)p`；去掉 volatile 写 `#volatile_cast(p)`，2026-12-30）。"
    },
    .{
        .name = "wasm_memory_grow",
        .line = 856,
        .column = 29,
        .text = "`#wasm_memory_size()` / `#wasm_memory_grow(n)` —— WebAssembly 的线性内存（64 KiB 一页）：现在几页、多要 n 页（返回原来的页数，要不到是 `usize` 的最大值）——`llvm.wasm.memory.size` / `grow`；不链 C 库时 `std/crt/wasi` 的堆用"
    },
    .{
        .name = "wasm_memory_size",
        .line = 856,
        .column = 5,
        .text = "`#wasm_memory_size()` / `#wasm_memory_grow(n)` —— WebAssembly 的线性内存（64 KiB 一页）：现在几页、多要 n 页（返回原来的页数，要不到是 `usize` 的最大值）——`llvm.wasm.memory.size` / `grow`；不链 C 库时 `std/crt/wasi` 的堆用"
    },
    .{
        .name = "where",
        .line = 844,
        .column = 5,
        .text = "`#where (x < z) { y = -x; } else { y = x * 2; }` —— 向量掩码上的分支（用户 2026-12-11 定，同 Fortran 的 `WHERE`）：两个块都跑，块里给向量的赋值只写掩码是 true（`else` 块里是 false）的分量——就是 `y = #select(m, 新的, y)`，复合赋值一样；套着的 `#where` 和外层的掩码与起来。块里只收给向量的赋值、局部常量和套着的 `#where`（每个分量都在跑，`return` / `break` 会把一部分分量甩下，S002）。等价的 C 是一串 `select`"
    },
    .{
        .name = "write",
        .line = 2173,
        .column = 5,
        .text = "`#write(w, s)` 的 `w`：接口值（字面的一段调它的槽 `w.vt->write(w.ctx, …)`），或者指向有 `write(self, bytes: []const u8) !void` 方法的类型的指针（直接调方法）；洞交给 `std.core.fmt` 的函数，它们收 `io.Writer`，`w` 不是的话转一下（`&x as Writer`，洞多于一个时先存临时变量）。"
    },
    .{
        .name = "write_fpcr",
        .line = 854,
        .column = 22,
        .text = "`#read_fpcr()` / `#write_fpcr(v)` —— aarch64 的 FPCR（舍入、FZ，按线程，`u64`）：`llvm.aarch64.get.fpcr` / `set.fpcr`；别的目标上报 S033"
    },
    .{
        .name = "write_mxcsr",
        .line = 853,
        .column = 23,
        .text = "`#read_mxcsr()` / `#write_mxcsr(v)` —— x86 的 MXCSR（舍入、FTZ / DAZ，按线程）：`llvm.x86.sse.stmxcsr` / `ldmxcsr`；`std.core.simd.set_flush_denormals` 用"
    },
    .{
        .name = "zero",
        .line = 1614,
        .column = 5,
        .text = "`#zero(T)` / `#zero`（T 从要它的地方来） —— 全 0 的值：整数 / 浮点的 0、`false`、`null`、有 0 这个成员的枚举、它们组成的结构体 / 数组，`void` 就是它唯一的值（泛型的字段默认值用；非空的指针、切片、联合、函数报错） —— 常量（第六批）；`void` 的字段不占地方（IR 里是空结构体，导出 C 时不写）：按编译档选成 `void` 的字段（`std.thread.sync` 的锁的持有者）release 档不占内存"
    },
};

// 名字 → 它的出处（没有的是 null）
pub fn find(list: []const Doc, name: []const u8) ?Doc {
    for d in list {
        if (d.name == name) return d;
    }
    return null;
}
