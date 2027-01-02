# basalt 的写法和等价的 C（用户 2026-12-08 定稿，12-09 改成直接出 LLVM IR）

编译器（C++）直接生成 LLVM IR，不经过 C（用户 2026-12-09 定，[daemon.md](daemon.md)、[llvm.md](llvm.md)）。每一节左边是 basalt，右边是**等价的 C**——
它讲的是语义和调用约定（IR 照它生成），不是产物。影响优化的写法另写一行"IR 要点"。这一篇仍是转译手册：**看 basalt 代码能大概猜出等价的 C 和大致的机器码**，
猜不出的写法不进语言。条款式的规格等语言稳定以后写在 `spec/`（用户 2026-12-09 定，见 [plan.md](plan.md)），在那之前这一篇和用例语料就是规格。

**资源管理**见第 10.1 节和 [safety.md](safety.md)。优先用普通回调，复杂生命周期显式释放。明显的地址逃逸报 S031。

约定：等价的 C 里用 `geo_dot` 这样的名字（C 的标识符不能带点），真正的符号名是 basalt 的写法 `geo.dot`（第 1 节）；`bs_` 开头的是运行时的东西；
`BS_CHECK_INDEX` 这类宏表示 debug 档的检查（IR 里是内联的分支，失败时 panic 并报 `.bsl` 的位置；release 档没有）；`bs_arr_N_T` 这种包一层的结构体只是为了在 C 里写出"数组按值传"，
在 IR 里就是 LLVM 的数组。调试信息由编译器直接指向 `.bsl`（每条指令一个位置），没有 `#line`；要看生成了什么，用 `basalt dump ir`。

## 1. 文件、模块、包

一个 `.bsl` 文件是一个模块（编成一个或几个 LLVM 模块）。符号名就是 basalt 的写法：包名和模块的路径用 `.` 连（`geo.dot`、`std.List(u32).push`），
调试器、调用栈、性能分析里看到的就是源码里的名字，也不会和 C 的宏撞（用户 2026-12-09 按建议定，[llvm.md](llvm.md) 第 0 节）；给 C 用的照 `export` / `@export` 起名。编译器查撞名。import 的规则、可见性、包和名字前缀见 [build.md](build.md) 第 1、2 节：同一个文件夹里别的文件 `pub` 的直接用，`index.bsl` 里 `auto import` 的（父目录的也算）直接用，别的都写 import。

```zig
// geo.bsl
import std.core.mem;

pub const Vec2 = struct { x: f32, y: f32 };

pub fn dot(a: Vec2, b: Vec2) f32 {
    return a.x * b.x + a.y * b.y;
}

fn helper() void {}            // 没有 pub：只在这个文件里
```

```c
/* geo.h */
#pragma once
#include "basalt_rt.h"
typedef struct geo_Vec2 { float x; float y; } geo_Vec2;
float geo_dot(geo_Vec2 a, geo_Vec2 b);

/* geo.c */
#include "geo.h"
#include "std_mem.h"

float geo_dot(geo_Vec2 a, geo_Vec2 b) { /* geo.bsl:6 */
    return a.x * b.x + a.y * b.y;
}

static void geo_helper(void) { /* geo.bsl:10 */
}
```

- 包：有 `package.jsonc` 的目录（[build.md](build.md) 第 2 节）；`import std.core.mem;` 以后代码里写 `mem.copy(…)`，调的是符号 `std.core.mem.copy`（等价的 C 里写成 `#include "std_mem.h"` + `std_mem_copy(…)`）。
- 别的包只看得见它根 `index.bsl` 导出的。
- 选择性导入：`import std.core.mem.{copy, eql};` 以后直接写 `copy(…)` → `std_mem_copy(…)`（只是 basalt 这边的名字，符号不变；和本文件的名字撞了是编译错误）。
- 注释（用户 2026-12-10 定的）：`//` 到行尾；单独一行的 `//*` 到单独一行的 `*//` 是一段（块注释），正文不用前缀、不用缩进，能嵌套
  （按整行的 `//*`、`*//` 配对，注释掉的代码里本来有块注释也不会提前结束；正文里写 `/*`、`*/` 没事）。
  `//*`、`*//` 那一行只能有它（前后的空白除外），`//* 说明` 这样后面跟了字的是普通的行注释；没关上是 L011。
- 没解决的合并冲突（行首的 `<<<<<<<`、`=======`、`>>>>>>>`）只报一条 L012，照上面那一份接着查（2026-12-26；以前一处冲突冒出几十条看不懂的语法错误）。
  没有行中间的注释（C 的 `/* … */`），要的话写在行尾。几行的说明写成块，一两行的用 `//`（自己定的）；
  `basalt fmt` 让 `//*`、`*//` 跟着代码缩进，正文跟着一起挪。
- 不分普通注释和文档注释（用户 2026-12-10 定的）：贴在声明上面的那一段注释就是它的文档（第 1.2 节）；产物里不带。
### 1.1 命名约定（用户 2026-12-09 定）

| 东西 | 写法 | 例子 |
|---|---|---|
| 类型（结构体、枚举、联合、接口、返回类型的函数；返回类型的方法照方法起名） | `PascalCase` | `Vec2`、`HashMap`、`Partial` |
| 函数、变量、字段、参数、常量 | `snake_case`（常量也不全大写） | `parse_json`、`max_depth` |
| 枚举标签、错误名 | `snake_case` | `.red`、`error.bad_digit` |
| 文件、模块、包名 | `snake_case`（包名就是 C 的前缀，得是合法的标识符） | `hash_map.bsl`、`my_game` |
| 缩写 | 当一个普通的词 | `HttpServer`、`parse_url`（不写 `HTTPServer`） |
| 布尔 | `is_` / `has_` / `can_` 开头 | `is_empty`、`has_children` |
| 类型参数 | 一个大写字母或者 `PascalCase` | `T`、`Key` |

- 不合约定时编译器给警告 S107，带改好的名字（能按包关掉，[build.md](build.md) 第 4.5 节）；`basalt fmt` 只管排版，不改名字。
  布尔的 `is_` / `has_` / `can_` 前缀是约定，编译器不查（自己定的：`dirty`、`ok` 这样的名字很常见，查了全是噪音）。
- 字段、枚举和联合的成员可以就叫关键字：`struct { error: []const u8, if: i32 }`、`r.error`、`.{ .error = "" }`（2026-12-26，自己定的：JSON 里的 `error`、`if`、`null` 太常见；
  点后面、成员声明里后面跟着冒号 / 逗号的只能是名字，没有歧义；`Self` 不行）。别处（变量、函数、类型、参数）写反引号 `` `defer` ``，或者照下一条。
- 反引号里什么字都行，不只关键字：`` struct { `@type`: []const u8, `content-type`: []const u8, `订单号`: u32 } ``、`` x.`订单号` ``——外面定的名字（JSON 的键、CSV 和 Excel 的中文列名、表单）照原样写，
  json、csv、xlsx、表单、命令行都按它对（自己定的，2026-12-31 写进来：早就能用，一直没写）。
- 想用的名字撞上关键字、基本类型名时后面加 `_`（`error_`、`type_`，同读 C 头文件的规矩），S107 不查它；`std.core.json` 写键时去掉这个 `_`（第十三批，JSON-RPC 的 `"error"`）。
- C 的名字照 C 头文件里的原样（`sqlite3_open`、`GetTickCount`），不受这条约束；`c_` 开头的类型别名是照 C 起名的（`std.core.c` 的 `c_int`、`c_long`），也不查（自己定的）。标准库的动词约定在 [std.md](std.md) 第 0.2 节。
- 类型的别名也是类型名：值是类型的写法（`const Bytes = []const u8;`、`const Path = [4096]u8;`）或者调 PascalCase 的类型函数 / 构造器（`const L = List(u32);`）时按类型名查；值是 PascalCase 的名字或者成员（`const Edit = patch.Edit;`、`const Item = Other;`，第十一批加的）也按类型名查；值是内建的类型名（`const Index = u32;`）也按类型名查；
  值是别的小写的名字时（`const Float = my_float;`）分不出是类型还是常量，按常量查。
- 编译期 `if` 选类型（同 Zig，第十三批加的）：`const Slot = if (builtin.profile) Profiled else Empty;`、`const Word = if (#size_of(usize) == 8) u64 else u32;`，
  条件编译期就知道，只看选中的那支（另一支可以是别的平台才有的类型）；两支都像类型时按类型名查；`else if` 接着选也行。
  空的结构体（`struct {}`）放在别的结构体里不占地方，只在某种构建里才要的字段就这样写（用例 `run/comptime`）。

### 1.2 文档注释（2026-12-10 自己定的，照 TSDoc / KDoc 的块标签；用户要的“入参介绍、返回参数介绍”）

```zig
//*
矩形的面积。                         第一段是概要（补全、列表里只显示它）

宽乘高，不查溢出。                   后面的段落是正文（Markdown）
@param w - 宽度（像素）              参数；名字和说明之间可以有 - 或 :
@param h 高度
@return 面积                         返回值（@returns 一样）
@error overflow 结果装不下           会返回的错误（错误集里的名字）
@example                             下面几行是例子的代码（到下一个标签）
    const a = try area(3, 4);
@see Size                            相关的声明
*//
pub fn area(w: u32, h: u32) !u32 { … }

// 矩形的周长。                       一两行的用 // 一样
// @param w 宽
pub fn perimeter(w: u32) u32 { … }
```

- 不分普通注释和文档注释（用户 2026-12-10 定的，同 Go）：声明（函数、类型（结构体 / 枚举 / 联合 / 接口）、字段、成员、变体、常量和全局变量）
  上面紧贴着的一段注释（一串整行的 `//`，或者一个 `//*` … `*//`）就是它的文档；中间可以隔着属性行，隔了空行就不是。
  不想进文档的备注和声明之间空一行，或者写进函数体里。块的正文去掉共同的缩进。
- 模块的说明（自己定的）：文件第一行代码之前的最后一段注释；它紧贴着一个声明（不是 `import`）时是那个声明的文档，就取再前面那一段
  （所以开头可以先有一段版权说明，空一行再写模块说明）。
- 缩进四格以上、不在列表里的是例子（自己定的，2026-12-29；前面不用空一行）：悬停、`basalt doc` 里照 basalt 的代码显示。以前缩进被去掉，例子挤成一段话。
- 行首的 `@名字` 是块标签，后面的行接在它的说明后面；```` ``` ```` 围起来的代码块里的 `@` 不算。类型构造器（`const List(T: type) = …`）的类型参数也用 `@param`。
  参数上不单独写文档（自己定的：一个函数的说明写在一处，参数列表保持紧凑）。
- 废弃不用标签，用属性 `@deprecated("改用 …")`（编译器在用到的地方警告 S105）；写了 `@deprecated` 标签会提示改。
- 检查器核对标签（警告 S108）：`@param` 要是真有的参数、不重复；返回 `void` / `noreturn` 的不写 `@return`；
  `@error` 要是函数推得出的错误种类里有的（第 10.3 节；推不出的不查）；只有函数收 `@param` / `@return` / `@error`；像拼错了的标签（`@parm`、`@throws`、`@retrun`）报出来并给出想写的那个，别的 `@词` 开头的行是正文（不分普通注释和文档注释，注释里常这样说 `@derive` 之类的属性）。不要求每个参数都写。
- 用到的地方：LSP 的悬停（函数显示源码里的签名 + 整段文档，参数显示它的 `@param`）、补全项的说明、签名提示（当前参数的 `@param`）、
  MCP 的 `definition`、`basalt doc`（把包里 pub 的声明和它们的文档生成 Markdown，或者 `--html` 一个能搜的网站）。

## 2. 基本类型

| basalt | C |
|---|---|
| `i8` `i16` `i32` `i64` / `u8` … `u64` | `int8_t` … / `uint8_t` … |
| `i128` / `u128` | `__int128` / `unsigned __int128` |
| `u1` … `u8388608`、`i2` … `i8388608` 任意位宽（`u3`、`i24`、`u256`、`u4096`） | C23 的 `_BitInt(3)` / `unsigned _BitInt(24)`；IR 里就是 `i3`、`i24`、`i256`（用户 2026-12-09 按建议加回来，放进 `packed struct` 里按位排，第 5 节；用户 2026-12-11 定放开到 LLVM 的上限 2^23，2026-12-12 定只做 LLVM 支持的、不做模拟：多宽都直接是 LLVM 的 `iN`，宽了的代价——展开的代码、逐位的除法——用的人自己权衡；超过 128 位的在内存里按 16 字节对齐、大小取 16 的倍数，不能当原子、不能过 C 的接口、不能当枚举的标签） |
| `isize` / `usize` | `ptrdiff_t` / `size_t` |
| `f32` / `f64` | `float` / `double` |
| `#Fixed(i32, 16)`（二进制定点） | 没有 C 的对应（不能过 C 的接口）；IR 里就是那个整数类型，`*` / `/` 是 `llvm.smul.fix` / `sdiv.fix`（见下面的列表） |
| `d64` / `d128` / `d256` / `d512` | 没有 C 的对应（不能过 C 的接口）；IR 里是 `i64` … `i512`，运算调 `std.core.decimal`（十进制，见下面的列表） |
| `f16` / `bf16` / `f80` / `f128` | `_Float16` / `__bf16` / `long double`（x86-64 的两个平台都是 x87 的 80 位）/ `__float128`；IR 里是 `half` / `bfloat` / `x86_fp80` / `fp128`（用户 2026-12-11 定加 `f16` / `bf16`，2026-12-12 定只做 LLVM 有的浮点、不做模拟：见下面的列表） |
| `bool`、`true` / `false` | `bool`、`true` / `false`（C23 的关键字） |
| 字符 `'a'`、`'中'` | 整数字面量（码点），按用的地方落地：`c < '0'` 里是 `uint8_t` |
| `void` | `void` |

- 整数字面量按用的地方的类型落地；没有类型可落的变量（`var n = 1;`）要写类型：`var n: i32 = 1;`。`const` 不写类型时是没定类型的常量（第 3 节）。
- 数字字面量：`1_000_000` → `1000000`，`0xff`、`0b1010`（C23 也有）原样，`0o755` → `0755`，`1.5e-3` 原样（`f32` 加 `f` 后缀）。
- 转换写 `as`，隐式的只有不丢信息的那几种，规则见第 2.1 节。
- 十进制 `d64` / `d128` / `d256` / `d512`（数的类型 ③；用户定的：关键字一样的内建类型、短名字、能和整数混算、都给运算符、只隐式转不丢信息的、
  溢出和除以 0 两档都停、不能传给 C；自己定的：定点样子和运算的规矩，照 C# 的 decimal）：
  - 样子：N 位里低 N - 8 位是系数、往上 7 位是小数位数（0 … 127）、最高位是符号；有效数字 16 / 36 / 74 / 151 位（系数到 2^(N-8) - 1，再多一位只有一部分值放得下）。
  - 字面量精确落地：要是有限小数、小数位数至多 127、系数放得下，不然 S007（`const x: d64 = 1.0 / 3.0;` 是错，要舍入写 `as`）。
    没定类型的常量是有理数，写的末尾的 0 不留（`12.50` 落地是 `12.5`）。
  - 运算 `+ - * / %`、比较、取负、`#abs` / `#min` / `#max`、`#checked_add` / `_sub` / `_mul`（给 `?T`）：检查器换成调 `std.core.decimal` 的泛型函数
    （`sema/decimals.bsl`；规矩：加减取两边大的小数位数、乘法精确、除法精确时取最短不然占满有效数字、装不下从末尾去掉最少的几位只舍入一次，整数部分都放不下停）。
    比较、`#hash`、当哈希表的键按值（`2.50 == 2.5`）；插值 `{d}` 带上自己的小数位数，`{d:.2}` 舍入或补 0。
  - 隐式转：窄的十进制 → 宽的；系数装得下每个值的整数类型 → 十进制（`d64` 收 `i8` … `i32` / `u8` … `u32`，`i64` / `u64` 写 `as`；`d128` 起收 64 位以内的）。
    浮点和十进制不混（S008，写 `as`）。`as`：十进制 ↔ 整数（向 0 截断，装不下停）、↔ 浮点（经 `f64`；`f64` → 十进制取读回来一样的最短写法，`0.1` 是 `0.1`）、宽 → 窄（舍入）。
  - 编译期：`comptime (price * 2)` 照常算（解释器跑 `std.core.decimal`）；用到十进制的程序自动读进 `std.core.decimal`（源码里有 `d64` 这些名字时，不用 import）。
- 二进制定点 `#Fixed(T, F)`（数的类型 ④；用户定的：LLVM 的 `mul.fix` / `div.fix`；细节自己定的）：`T` 是整数类型（不是 `usize` / `isize`），
  `F` 是小数的位数（0 … 位宽，有符号的少一位）；存的是 `T` 的整数 raw，值是 raw / 2^F。
  - 字面量舍入到最近的一格（就近、一样近取偶；`0.1` 的 `#Fixed(i32, 16)` 是 6554 / 65536），装不下是 S007；只有字面量隐式地变成定点，别的写 `as`。
  - `+ -`、比较、取负、`+| -|`、`#min` / `#max` / `#abs`：raw 上的整数运算（溢出同整数：debug 档停，release 档当成不会发生）。
  - `*` / `/` / `*|`：`llvm.smul.fix` / `sdiv.fix` / `smul.fix.sat`（无符号的 `u…`），向下取整（LangRef 没规定方向，照它在 x86-64 上的展开，
    编译期求值一样）；debug 档用两倍宽的整数查溢出、除以 0（停）。`%`、按位的运算不收（S002）。不同的定点类型、定点和整数不混（S008）。
  - `as`：整数、浮点、别的定点按 2^F 缩放；变成整数向 0 截断，浮点变成定点同浮点变成整数（向 0 截断、饱和、NaN 是 0），定点之间少了的小数位向 0 截断。
  - 写出来（`{x}`，`std.core.math.fixed.write`）是最短的、按同样的规矩读回来还是这个 raw 的十进制；`{x:.N}` 是精确的值舍入到 N 位。
    调试器里是叫 `#Fixed(i32, 16)` 的 `{ raw }`，lldb 的格式化器写成十进制。
- 浮点的几种（自己定的做法，类型是用户定的）：
  - 大小：`f16` / `bf16` 2 字节，`f32` 4、`f64` 8，`f80` 存成 16 字节（对齐 16，同 C 的 `long double`；只用 10 个字节），`f128` 16 字节。
    `#bits` 给值的位数（`f80` 是 80）；`#Vector` 不收 `f80`（LLVM 的 `<N x x86_fp80>` 按 80 位挤在一起，和数组的样子不同，S002）；`f80` 只在 x86-64 上有。
  - 隐式转只往装得下每个值的一边（有效位数和指数范围都不比它少）：`f16` → `f32`、`bf16` → `f32`、`f32` → `f64` → `f80` → `f128`；
    `f16` 和 `bf16` 谁也装不下谁，混着算报 S008，写 `as`（`f16` ↔ `bf16` 经 `f32` 转，只在最后一步舍入）。整数隐式转成浮点同样要有效位数装得下（`u64` → `f80`、`f128` 行，`u64` → `f64` 不行）。
  - 运算照 IEEE 754（LLVM 的 `fadd` 这些）：x86 上 `f16` / `bf16` 提到 `f32` 算完舍入回去（`f32` 的 24 位够 `f16` 的 11 位两次舍入不出错），`f80` 用 x87，
    `f128` 调编译器运行时（compiler-rt 的 `__addtf3` 这些，两个平台都有）。
  - 字面量落到这几种上时舍入一次（`0.1` 的 `f16` 是 `0.0999755859375`、`f128` 是它自己最近的那个，不经 `f64`；没定类型的常量是精确的有理数，第 3 节）；
    有限的常量舍入成无穷是错（S007，`f16` 最大 65504）。
  - 编译期的值按 `f64` 存（第 16 节）：`f16` / `bf16` / `f32` 每一步舍入到自己的精度；`f80` / `f128` 只认 `f64` 装得下的值（字面量、转换、取反、比较、
    结果精确的加减乘除），别的报 S028（“needs more precision than an f64”），运行时照常算（同超过 512 位的整数）。
  - 和 C 互相调照 clang：SysV 上 `f16` / `bf16` 放 SSE 寄存器、`f80` 是 X87 类（参数在栈上、返回在 `st0`）、`f128` 是（SSE, SSEUP）；Win64 上 `f80` / `f128` 参数传地址、返回走 sret（同 mingw 的 gcc）。
    C 的 `...` 里 `f16` / `bf16` 提成 `f64`（C 里 `_Float16` 不提升，但 `printf` 这类只认 `double`），`f80` / `f128` 照原样。
  - 打印（`{x}`）是按它自己的精度最短、读回来一样的写法（`std.core.fmt` 的 `write_float`）；`{x:.N}` 按精确的二进制值舍入。
  - 调试器：十进制在两种调试信息里都是叫 `d64` 的 `{ w0, w1, … }`（64 位一段），basalt 的 lldb 格式化器写成 `12.50`。
  - 调试器：DWARF 里 `bf16` / `f80` 是指向 `__bf16` / `long double` 的 typedef（lldb 只按这两个名字认它们的格式）；PDB 里 `f80` 记 10 字节（Float80），
    `bf16` 记成 `{ bits: u16 }`（PDB 没有 bfloat）；`bf16` 的值两边都由 basalt 的 lldb 格式化器解开（lldb 只会把 `__bf16` 打成十六进制）。
- 整数溢出是非法行为：debug 档查（停下时说出当时的数：`250 + 10 doesn't fit in u8`，`as` 转不下的也一样）、release 档当成不会发生；要回绕写 `a +% b`，要查写 `#checked_add(a, b)` / `#checked_sub` / `#checked_mul`（`?T`，溢出是 `null`），要饱和写 `a +| b`；窄整数、混符号、移位、除法的规则见第 2.2 节。

`distinct` 造一个"同样的表示、不能混用"的类型（单位、编号）：

```zig
pub const Meters = distinct f32;
pub const UserId = distinct u32;

fn walk(d: Meters) void { … }

walk(3.5 as Meters);          // 要显式转；Meters 和 f32、别的 distinct 不能混着用
const total = a + b;          // a、b 都是 Meters：结果还是 Meters
```

```c
typedef float app_Meters;
typedef uint32_t app_UserId;

app_walk((app_Meters)3.5f);
```

- 没有运行时代价（IR 里就是底下的类型）；不能混用只在检查时查（混了报 S002 "doesn't mix with others" / "mixes Meters and Feet"）。同一个 distinct 类型之间的运算照底下的类型（整数的溢出照第 2.2 节是非法行为，要回绕写 `+%`），结果还是它，比较的结果是 `bool`。
- 底下的类型是数、`bool` 或指针。字面量没有类型，照样落到 distinct 上（`var b: Meters = 2;`、`d * 2`，同 Go 的无类型常量，自己定的）；有类型的值进出都写 `as`（按底下的类型转，`m as f64` 也行）。
- 自己的方法（`Meters.to_feet`）的写法还没定（`distinct f32 { … }` 还是别的），用到时再定。

### 2.1 类型转换

| 写法 | 什么时候 | 等价的 C |
|---|---|---|
| 隐式 | 只有不丢信息的：整数、浮点加宽（`i32` → `i64`、`f32` → `f64`）；`*T` → `?*T`、`*T` → `*const T`（包在 `?`、`!` 里也行：`?[]u8` → `?[]const u8`；可空的数一样加宽：`?u8` → `?u32`，有值才加宽，2026-12-30；外面只读的里面也行：`[][]u8` → `[]const []const u8`、`*[]u8` → `*const []const u8`，2026-12-28。外面能写的不行，经它放进去一个只读的，原来那边就能写它了）；数组的指针 → 切片、→ `[*]T`（首元素）；`&.{}` → 空切片，`&.{ 1, 2 }` / `&.{ a, b }` → 切片（元素都是常量、要的是 `[]const T` 时是只读的常量数据；有运行时的值、要可改的 `[]T` 时在函数的栈上放一个数组再切，同在这句前面写 `var t = [2]T{ a, b };` 再 `&t`，用户 2026-12-11 定；全局变量的初值里只收常量）（要的是 `?[]const T`、`![]const T` 时照里面的切片做）；`&.{ .n = 1 }` 落在 `*T` / `*const T`（也包在 `?` 里）上时在函数的栈上放一个临时值再取地址，同先写 `var t: T = .{ .n = 1 };` 再 `&t`（活到所在的块结束；2026-12-13 自己定的）；类型写在字面量上的 `&T{ .n = 1 }` 一样（得到 `*T`）；没有要的类型的地方（泛型的参数 `joins: *const $J`）`&.{ a, b }` 照字面量自己的类型（没写类型的结构体 / 元组，元素得有类型）放成临时值，得到 `*const`（2026-12-24 自己定的：查询里连接的源按地址交给数据源要用；以前报“要知道指着什么”，要的类型既不是指针也不是切片时照旧报）；算出来的值也能直接取：`&f(x)`、`&try f(x)`、`&(a ?? b)`，同先写 `const t = f(x);` 再 `&t`，得到 `*const T`（只读：改一个临时值没有意义；2026-12-22 自己定的，用例 `run/addr_of_call`），数字、切片这些字面量不行；字面量按期望的类型落地 | 直接赋值；数组转切片时生成切片，转 `[*]T` 是 `a.items`；空切片是 `(bs_slice_u32){ 0 }`；`&.{ 1, 2 }` 是私有的常量数组再切 |
| `x as T`：数值 | 整数之间、整数和浮点之间 | `(T)x`；debug 档装不下停：`BS_CHECK_FIT(x, T)` |
| `x as T`：浮点 → 整数 | 越界时饱和到最大 / 最小值、NaN 变 0（C 里直接转是未定义行为） | `bs_f32_to_i32(x)`；IR 要点：就是 `llvm.fptosi.sat` / `fptoui.sat`，语义一样；debug 档越界就停（来路不明的数用 `x.saturate(T)` / `x.checked_cast(T)`，第 8 节“数的方法”） |
| `x as T`：指针 | 指针之间、`?*anyopaque` 和别的指针之间；可空的之间也行，空的还是空的（`malloc(n) as ?[*]u8`；2026-12-30 起，以前要先判）。可空的转不可空的先 `.!` | `(T *)p` |
| `.{ … } as T`、`.名字 as T`、`null as ?T` | 没有类型的写法 | 照 `T` 查，就是给它一个类型（自己定的；`.{ .int = 5 } as Value`） |
| `x as T`：`distinct` | 进出 `distinct` 类型（第 2 节） | `(T)x`（都是同一个底下的类型） |
| `&x as I`：接口 | 转成运行时的接口值（第 12.1 节） | `(app_I){ &x, &app_I_for_app_T }` |
| `#trunc(T, x)` | 明确要截掉高位，不查 | `(T)x` |
| `#bit_cast(T, x)` | 按位重新解释（大小必须一样，检查时按生成时的布局查；编译期只算标量之间的） | `__builtin_bit_cast(T, x)`（clang 在 C 里也有） |
| `#int_from_ptr(p)` / `#ptr_from_int(T, n)` | 指针和整数互转；可空的指针空的是 0，`T` 写 `?*U` 时 0 是 `null` | `(uintptr_t)p` / `(T *)n` |
| `x.!`、`??`、`try`、`catch` | 解开可选值和错误（第 9、10 节） | 判 `.has` / `.err` |

- 没有用户定义的隐式转换（没有 `From` / `Into` 那一套）：要转换就写普通函数，`Meters.from_feet(f)`、`Color.from_hex(0xff8800)`，或者第 5.4 节的声明字面量 `.from_hex(0xff8800)`。
- 指针和整数、不同大小之间的转换都要显式写；`as` 不能把 `*const T` 转成 `*T`（去掉 const 要写 `#const_cast(p)`，C 里是 `(T *)p`；去掉 volatile 写 `#volatile_cast(p)`，2026-12-30）。

### 2.2 整数运算的规则（用户 2026-12-09 定）

目标：每种情况都有定义的结果，或者是 debug 档能查出来的非法行为（C 的整数提升、有符号溢出、移位、除法都有坑）。
溢出那一条用户 2026-12-09 按建议改了（[llvm.md](llvm.md) 第 0 节）：以前是回绕（`-fwrapv`），回绕时 LLVM 不能假设下标不溢出，拓宽下标、算循环次数、向量化都受影响。

| 情况 | C 的坑 | 规则 | 等价的 C / IR |
|---|---|---|---|
| `u8 + u8`、`i16 * i16` | C 先提升成 `int` 再算，比较、再参与运算时结果不对 | 按原来的位宽算，结果还是那个类型；装不下同下一行 | IR 要点：直接在 `i8` / `i16` 上算，没有提升 |
| `+ - *` 溢出 | 有符号溢出是未定义行为 | **非法行为**：debug 档停在 `.bsl` 那一行；release 档当成不会发生。要回绕写 `+%` `-%` `*%`（和 `+%=`），要查的写 `#checked_add`，要饱和的写 `+\|` | IR 要点：debug 是 `llvm.sadd.with.overflow` 这类 + 分支；release 是 `add nsw` / `nuw`；`+%` 是不带标志的 `add`；`+\|` 是 `llvm.sadd.sat` 这类 |
| 有符号和无符号比较 | `-1 < 1u` 是 false | 编译错误，先显式转换 | — |
| 有符号和无符号一起算 | 悄悄变成无符号 | 不隐式转，写 `as` | — |
| 隐式加宽 | — | 只有不丢信息的：`u8` → `i16` 行、`i32` → `u32` 不行；`i32` → `f64` 行、`i64` → `f64` 会丢精度要写 `as` | 直接赋值 |
| 移位的位数 ≥ 位宽 | 未定义行为 | 常量越界编译错误；运行时 debug 档停、release 档按位宽取模；位数的类型要是无符号的 | `x << (n & 31)` |
| 有符号数左移 | 负数左移是未定义行为 | 按无符号算再转回来 | `(int32_t)((uint32_t)x << n)` |
| 右移 | 有符号右移在 C 里是实现定义 | 有符号是算术右移、无符号是逻辑右移（clang 在两个平台上都是这样，写进规格） | 原样 |
| 除以 0（`/`、`%`） | 未定义行为（会崩） | **所有档都查**：panic "除以 0"（一个分支，代价很小，release 档也不留未定义行为） | `bs_div_i32(a, b)`（`static inline`） |
| `INT_MIN / -1`、`INT_MIN % -1` | 未定义行为（x86 上直接崩） | 按回绕：商是 `INT_MIN`、余数是 0 | 同上，在 `bs_div_i32` / `bs_rem_i32` 里处理 |
| 浮点转整数 | 越界是未定义行为 | 饱和、NaN 变 0（第 2.1 节） | `bs_f32_to_i32(x)` |
| `bool`、枚举和整数 | — | 不隐式转，写 `as`；整数转枚举 debug 档查是不是合法的值；来路不明的（文件、网络里的）写 `num.checked_cast(n, Kind)`，没有这个成员给 `null`。`b as f64` 是 0 或 1（2026-12-31 自己定的，同 C） | `(uint8_t)b`、`(app_Color)n` |
| 指针加减 | 越出对象是未定义行为 | 只有 `[*]T` 能加减整数（`p + n`、`p - n`、`p += n`，`n` 落成 `usize`；切片用下标、切片）；越界不查（不追求安全）。两个 `[*]T` 相减是隔几个元素（`usize`，后面的减前面的；倒过来 debug 档停下。2026-12-30 自己定的，同 Zig），也能比先后（`while (p < end)`，2026-12-30） | `p + n`、`end - p` |
| 没类型的整数常量 | 字面量是 `int`，算的时候就可能溢出 | 字面量和它们算出来的按 512 位有符号算完再落到类型上，装不下编译期报 S007（`const c: i8 = 100 + 100`）；字面量最多 511 位；比 2^511 大的 `u512` 要先落地再算（`~(0 as u512)`） | 落地以后的常量 |

## 3. 变量和常量

```zig
const limit: i32 = 100;          // 顶层
var counter: u32 = 0;

fn f() void {
    const x: f32 = 1.5;
    var buf: [64]u8 = undefined; // 不初始化
    var n = limit * 2;           // 类型从右边来：i32
}
```

```c
static const int32_t geo_limit = 100;
static uint32_t geo_counter = 0;     /* pub var 在 .h 里是 extern */

static void geo_f(void) {
    const float x = 1.5f;
    bs_arr_64_u8 buf;                /* undefined：不写初始值 */
    int32_t n = geo_limit * 2;
}
```

没定类型的常量（用户 2026-12-11 定，取代第 23 节第 5 条里 `const` 的部分；同 Go 的无类型常量、Zig 的 `comptime_int`）：

```zig
const page = 4096;                 // 模块里、函数里都行
const ratio = 0.5;
fn f() void {
    const n = 4;
    var buf: [n]u8 = undefined;    // 编译期就知道：能当数组的长度（调了函数的 [count(T)]u8 交给编译期的解释器算，同 Zig，不用写 comptime）
    const small: u8 = n;           // 用到的地方按那里的类型落地；装不下报在这里（S007）
    const big: u64 = page * 1024;
}
```

- `const` 不写类型、值是数字字面量（和它们算出来的）时，它是编译期的常量：不生成变量，用到的地方直接是这个值（C 里就是字面量），没有地址（`&n` 是编译错误）。
  要一个有类型、有地址的常量写类型：`const n: u32 = 4;`（两种意思不同，都留）。`var` 照旧要写类型（`var n: i32 = 1;`）。
  没定类型的整数常量取反按无限位的补码（同 Go 的 `^x`）：`~5` 是 `-6`，落到无符号类型上装不下是 S007；有要的整数类型时照它算（`const m: u8 = ~0;` 是 255）。
- 值是精确的（数的类型 ②，用户定的“同 Go”；做法自己定的）：整数按 512 位有符号算（字面量最多 511 位），小数是精确的有理数（`std.core.math.RatBig`，
  放在检查器的一块 arena 里）。常量之间的 `+ - * /` 不舍入（`0.1 + 0.2 == 0.3` 成立，`1e400 / 1e399` 是 10），和整数常量混着算时整数变成小数；
  除以 0 是错（S007：没定类型的 `1.0 / 0.0` 不是无穷，要无穷、NaN 用 `math.inf` / `math.nan`）；指数的绝对值至多 100000（L003）。
  落到浮点类型上时只舍入一次（就近、一样近取偶，`RatBig.to_float_bits`），落不下（舍成无穷）是 S007；转成整数（`1e30 as i128`）向 0 截断、精确。
  两个没定类型的常量比较：两边都能精确地落成 `i64` / `f64` 时照旧落了再比（`#expect` 照样打出两边的值），落不下的编译期精确地比。
  要的类型是浮点、运算的一边只是字面量（和它们的 `+ - * /`、取负）时，这一边先按没定类型的常量算完再整个落地（`const x: f64 = 0.1 + 0.2;` 是 `0.3`），
  别的照旧把要的类型交给这一边（`#sqrt(2.0) * k` 要知道类型）。编译期的解释器（第 16 节）里的值还是 `f64`：`f80` / `f128` 的常量里 `f64` 装不下的在 HIR 里记位模式，
  生成时按位模式出常量、解释器碰到它报 S028。

解构（用户 2026-12-06 定的 `.{ }` 写法，不带 `..rest`）：

```zig
const .{ .lo, .hi } = bounds(xs);
const .{ .x, .y = py } = p;           // 起别名
var .{ .w, .h } = size;               // var 也行
```

```c
geo_bounds_Result t1 = geo_bounds(xs);   /* 右边只算一次 */
const float lo = t1.lo;
const float hi = t1.hi;
const float x = p.x;
const float py = p.y;
float w = size.w;
float h = size.h;
```

- 只解构结构体的具名字段；没写的字段不管。`..rest`（剩下的字段成一个新类型）要在解构的地方造类型，不做；真要那个类型，写类型函数 `Omit(T, …)`（第 16.2 节）。
- 长度编译期就知道的切片后面写 `.*` 拷成数组：`const magic: [4]u8 = bytes[0..4].*;`、`xs[i..][0..4].*`（2026-12-26 自己定的，同 Zig；切的时候照常查界）。
  从哪开始运行时才知道、多长写着的也行：`xs[p .. p + 4].*`（2026-12-29 自己定的：两头得是同一个变量、它的同一个字段）。
- 全局的常量、变量也能指着写在那里的字面量：`const names = &[_][]const u8{ "a", "b" };`、`const origin = &Point{ .x = 1, .y = 2 };`、`const p: *const Point = &.{ … };`（2026-12-29 自己定的，同 Zig、C 的文件作用域复合字面量；原来要先另起一个名字再 `&x`）：指着的那个是只读的常量，类型是 `*const T`；要能改的照旧先声明一个 `var`。用例 `run/global_pointers`。
- 要 `*const T` 的地方能直接写字面量的地址：`&.red`、`&null`、`&1`（2026-12-31 自己定的，同 `&.{ … }`）：指着一份只读的常量，活得和程序一样长；要 `*T` 的不行（S016）。写了类型的字面量也一样（2027-01-01 自己定的）：要 `*const T`、`[]const T` 的地方，`&T{ … }`、`&[_]T{ … }` 里都是常量就放只读数据，能返回、能存起来；有运行时的值、要 `*T` 的照旧是栈上的临时值（带出去是 S031）。用例 `run/addr_of_literal`。
- 算出来的数组（调用的结果）能直接切：`$"{sha.hex()[0..7]}"`（2026-12-29 自己定的，同 `&f()`）：先放进临时值再切，切片只读；临时值活到所在的块结束，带出函数是 S031。
- 位置元组按位置解构：`const .{ n, name } = pair;`（不带点，第 5.3 节）；长度写在类型里的数组一样（2026-12-26 自己定的，同 Zig）：
  `const .{ x, y, w, h } = rect;`（`[4]f32`）、`for .{ lo, hi } in ranges`，个数要对上，`_` 不要那一个。
- 可以套：`const .{ .pos = .{ .x, .y }, .size } = rect;`。右边是变量（和它的字段、元素）时直接读，别的先存进临时变量（只算一次）。
- 要改原来那份时名字前面写 `*`，得到指着那个字段、元素的指针（同捕获的 `|*x|`；2026-12-28 自己定的，以前收下了却照旧给拷贝）：
  `for .{ .key = k, .value = *s } in map { s.count += 1; }`、`const .{ *first, _ } = pair;`。右边是临时的值时只能看（`*const T`）。
- 迭代器有 `next_ptr(self) ?*T` 的（`xs.reversed()`）也能 `for *x in …`：x 就是它给的指针，元素不拷（2026-12-30 自己定的）。
- 遍历一张表（`HashMap`、`ArrayHashMap`、`SortedMap` 和它的一段）时两个捕获就是一项的键和值（2026-12-28 自己定的）：`for k, v in m { … }` 同 `for .{ .key = k, .value = v } in m`；和别的序列一起走时表也占两个：`for k, v, i in m, [0..)`（2026-12-31 自己定的）；
  `for _, *v in m` 的 `v` 指着表里那个值。只对表这样：别的一个序列配两个捕获照旧报错（多半想要下标，写 `for x, i in xs, [0..)`）。
- 捕获和参数也能这样写，规则一样：`if (opt) |.{ .a, .b }|`、`.rect => |.{ .x, .y }|`、`for .{ k, v } in pairs`、lambda 的 `|.{ .x, .y }| => x + y`（要拆开的参数先进临时变量，体前面拆）。
- 解构也能赋给已有的变量（自己提的，用户 2026-12-09 同意）：`.{ a, b } = .{ b, a };`（交换）、`.{ .lo, .hi } = bounds(xs);`——右边是 `.{ … }` 时照左边的类型认（`.{ p, n } = .{ null, 3 };`，2026-12-28），先整个算出来放进临时变量，再逐个赋。
- `undefined` 的变量、字面量里写着 `.x = undefined` 的字段（256 字节以内的，再大的多半是缓冲；2026-12-29）：release 档不写初值；debug 档填 `0xAA`（同 Zig），帮着查读了没初始化的值，调试器里显示 `undefined`。把没初始化的值传进函数是非法行为
  （自己定的，同 C；IR 里参数都标 `noundef`，[llvm.md](llvm.md) 第 7 节）。IR 要点：块里的局部变量发 `llvm.lifetime.start` / `end`，栈槽能复用。
- 线程局部变量：`threadlocal var depth: u32 = 0;` → `thread_local uint32_t app_depth = 0;`（只能在顶层；热重载时原地保留，按函数打补丁不换模块，第 20 节）。
  IR 要点：每次访问都经 `llvm.threadlocal.address`（协程可能在别的线程恢复，不能把地址缓存过让出点）。

## 4. 函数

```zig
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn sq(x: f32) f32 { return x * x; }

extern fn puts(s: [*:0]const u8) c_int;     // C 的函数：原名，不加前缀
export fn basalt_version() u32 { return 1; } // 给 C 调：原名
```

```c
int32_t geo_add(int32_t a, int32_t b) {
    return a + b;
}

static inline float geo_sq(float x) { return x * x; }

int puts(const char *s);
uint32_t basalt_version(void) { return 1; }
```

- **参数不能改**（用户 2026-12-09 按建议定）；要改调用方的东西传指针，要在函数里改一份就先 `var x = p;`。语义上还是按值传：
  IR 要点：basalt 之间调用时，大结构体传"调用方拷贝的地址"（`readonly noalias captures(none)`），LLVM 能证明原值在调用期间没变时去掉拷贝——
  拿到 Zig "编译器决定按值还是按引用"的好处，没有它直接传原值地址的别名坑。
- **basalt 之间的调用不守 C 的调用约定**：切片拆成两个参数，`!T` / `?T` 用两个寄存器返回，大返回值直接写进目标位置（`var x = make();` 不经临时）；
  `export` / `extern`、`*fn` 函数指针、给 C 的回调走 C 的调用约定（按 clang 算的，[daemon.md](daemon.md) 第 2.2 节）。语言没有异常：所有函数都是 `nounwind`。
- `noalias` 参数：`fn axpy(noalias dst: []f32, src: []const f32, a: f32) void`，调用方保证不重叠（不查）；IR 里就是 `noalias`。语言不按类型假设不重叠（没有 TBAA）。
  只修饰指针（`*T`、`[*]T`）和切片的参数（切片是它的那个指针带 `noalias`），写在别的类型上是错（S025）。它值多少：
  `for x, i in src, [0..) { dest[i] = x; }` 这样的循环，没有它时优化器要防着两串重叠、只能一个个拷；有了就认成一次 `memcpy`
  （`std.core.mem.copy_disjoint` 就是这么写的；`tests/codegen/memory.bsl` 的 `blit` 盯着）。保证错了（实际重叠）是未定义行为，
  拿不准就不写。
- 多个返回值用结构体：`fn bounds(xs: []const f32) struct { lo: f32, hi: f32 }` → 返回一个生成的结构体 `geo_bounds_Result`，配第 3 节的解构用。外面包着 `?`、`!` 也能就地写：`fn find(…) ?struct { at: usize, exact: bool }`（2026-12-22）。
- 只有字段的结构体在哪都能就地写，不用先起名字（2026-12-26，自己定的）：`List(struct { a: i32, b: i32 })`、`Fn(f32) struct { q: u32, far: f32 }`、字段、联合的变体和参数的类型。字段名和类型一样就是同一个类型
  （没写类型的 `.{ .a = 1 as i32, … }` 也是它）。带缺省值、方法、属性、`///` 注释的（注释是 `#fields` 的 `doc`，2026-12-31），枚举、联合是写的那一处自己的类型：写在字段上（外面可以包着 `?`）——`state: enum { idle, busy } = .idle`、`pos: struct { x: f32 = 0 } = .{}`——叫 `Save.pos`；参数上（2026-12-28 自己定的）——`fn find(q: struct { text: []const u8, limit: u32 = 20 }, mode: enum { exact, fuzzy } = .exact)`——叫 `find.q`，调用处照样写 `.{ .text = "a" }`、`.fuzzy`；别的地方（`c.state(struct { on: bool = false })`、`List(struct { x: T, n: u32 = 1 })`）也行。变体以前一律是自己的类型，2026-12-28 改成和字段一样——`.insert => |x| .{ .remove = x }` 这种两个变体装一样东西的才写得成；两处写得一样也是两个类型，要在两处用同一个的先起名字（用例 `run/type_in_place`）。函数返回类型里就地写的照旧是那个函数自己的类型，可以带方法。
- 具名函数和方法写成 `fn square(x: u32) u32 { return x * x; }`。`void` 函数直接执行语句。旧的 `fn … => …;` 报 P001，`basalt fix` 可以展开函数体。lambda 和 `switch` 分支保留 `=>`。

参数默认值：**在调用处补上**，函数本身还是全部参数：

```zig
pub fn button(label: []const u8, opts: ButtonOpts = .{}) bool { … }
pub fn draw_text(s: []const u8, x: f32, y: f32, size: f32 = 16, color: Color = .white) void { … }

_ = button("OK");
draw_text("hi", 10, 20);
draw_text("hi", 10, 20, 24);
```

```c
(void)ui_button(BS_STR("OK"), (ui_ButtonOpts){ .size = 14, .flat = false });   /* .{} 按字段默认值填满 */
ui_draw_text(BS_STR("hi"), 10, 20, 16, ui_Color_white);
ui_draw_text(BS_STR("hi"), 10, 20, 24, ui_Color_white);
```

- 接口的方法一样能写默认值，经接口值调用时在调用处补（2026-12-28）。
- 默认值必须是编译期常量（补进 C 里就是字面量）；写 `#src()` 的（`at: builtin.Src = #src()`）补的是调用处的位置和调用方的函数（用户 2026-12-11 定，同 C# 的 `CallerLineNumber`、Swift 的 `#line`；日志、断言的辅助函数、分配器查泄漏用）；有默认值的参数放最后。没有具名参数：选项多的写成一个选项结构体（`opts: ButtonOpts = .{}`）。
- 不返回的函数写返回类型 `noreturn`（`pub fn fail(msg: []const u8) noreturn`）→ `[[noreturn]] void app_fail(…)`；调用它之后的代码编译器知道走不到。
- 函数的别名（同 Zig；第十三批加的）：模块里不写类型的 `const` 的值是一个函数时，这个名字就是那个函数（不是函数指针的变量）：
  `pub const area = geo.area;`、`pub const dot = Math(f32).dot;`（类型构造器实例里的函数）、`pub const ident = generic_id;`（泛型的照样按实参展开）。
  调它就是调那个函数（同一个符号，不生成转发）；要函数指针的变量写类型：`const f: *fn (i32) i32 = helper;`。
- 写在类型里的函数，类型里面不写类型名就能调、也能当值（`c.act(Edited, s, save)`）：从里往外一层层找，带 `self` 的排在模块里同名的后面；当值用时模块里同名的常量、变量优先（自己定的）。

### 4.1 编译器认的属性

下面这几个是编译器认的；别的名字是库定义的属性（第 4.2 节）。写在声明前（字段的写在类型后）：

内建的属性在一个声明上只写一次（P001，2026-12-29 自己定的：两个 `@also_called` 只有一个算数，另一个悄悄丢了）；`@derive`、`@allow`、`@tag`、`@instead` 和库自己的能分开写几个。
写错地方的报 S025（2027-01-01 起按“属性 × 声明”一张表查过，没有悄悄不管的）：函数、类型的别名上只认 `@deprecated`、`@also_called`、`@instead`、`@allow`；泛型函数、泛型类型的方法在声明上就查，不等有人用到；管函数体的（`@inline`、`@target`、`@naked`……）不能写在 `extern fn` 上；`@export`、`@section`、`@align` 的常量要写类型（没写类型的没有地方放）。

| 属性 | 用在 | 等价的 C / IR |
|---|---|---|
| `@inline(.always)` / `@inline(.never)` | 函数 | 只影响代码生成。前者请求优化器在可行时内联，后者阻止内联。默认由优化器选择。两者都不改变 `return` 所属函数 |
| `@cold` / `@hot` | 很少走 / 很热的函数 | `cold` / `hot`（调它的分支跟着标权重） |
| `@unchecked` | 函数 | 发布版里这个函数的 `.!`（可空的）和除以 0 也不查：空指针、0 是未定义的行为，同 C；调试版（和 `--checks`）照查。给 `translate-c` 翻出来的函数用的——C 里每次解引用都不查，指针用得密的代码差得多（翻出来的 Lua：递归 0.32 → 0.23 秒、排序 1.97 → 1.38 秒，和 clang 编的 C 一样，2026-12-30 自己定的）；一个函数改成地道的写法以后就去掉它。只管写着它的那个函数，里面的 lambda 不算；可能出错的值的 `.!` 照旧各档都查 |
| `@export("name")` | 函数、全局变量 | 外部名字就是 `name`，走 C 的调用约定（给 C 调） |
| `@section(".x")` | 函数、全局变量 | `section ".x"` |
| `@wasm_import("模块", "名字")` | `extern fn` | WebAssembly 的导入从这个模块取这个名字（LLVM 的 `wasm-import-module` / `wasm-import-name`；WASI 的 `wasi_snapshot_preview1`）；不写时 wasm-ld 当作模块 `env` 里、和函数同名的导入 |
| `@interrupt(.SysTick)` | 函数（没有参数） | Cortex-M 的异常处理（第 19.3 节）：导出成那个名字（`SysTick`、`PendSV`、`HardFault`……，同 cortex-m-rt），链接脚本里它代替默认的 `DefaultHandler` |
| `@naked` | 函数（参数是标量，返回 `void` / `noreturn`） | 没有序言、尾声（LLVM 的 `naked` + `noinline`，同 Zig 的 `callconv(.naked)`、clang 的 `__attribute__((naked))`；第 19.3 节）：体只能是 `#asm`，参数、返回值由汇编按调用约定自己从寄存器取、放（`#asm` 的输入不能引用参数）；`export` 的不另造 C 的转接函数 |
| `@deprecated("改用 xxx")` | 任何声明 | 用到时编译器警告 |
| `@allow(.unused, .naming)` | 任何声明、import、test、字段、局部变量、循环 | 它管的那一段不报这几种警告（种类同 `package.jsonc` 的 `"warnings"`，[build.md](build.md) 第 4.5 节）；不生成东西 |
| `@align(64)` | 结构体、字段（写在类型后面：`b: u32 @align(64)`）、变量 | 变量是 `align 64`；字段、结构体同 C 的 `alignas`（前面补到对齐、整个按它对齐、大小补到它的倍数），IR 里在那个字段（或结构体的最前面）放一个零长的 `[0 x <64 x i8>]`——大小 0、对齐 64，LLVM 自己的布局就对上了（第六批，自己定的；目标的 DataLayout 给那个长度的向量写了别的对齐时换成没写明的 `<3n/4 x i8>`：s390x 的 128 位向量按 8）；参数是编译期算得出的 2 的幂，泛型里可以按实参写（`@align(#size_of(T))`：8 字节的原子要 8 对齐，i386 上 u64 照 C 只按 4）；和 packed struct、`@layout(.packed)` 不混 |
| `@like(T)` | `$T` 的参数（写在名字前面：`@like(User) sets: $S`） | 交给它的 `.{ … }` 照 `T` 的同名字段定类型：`db.from(User).where(…).set(.{ .age = 7, .mode = .off, .note = null })` 不用写 `7 as u8`；`T` 里没有的字段在调用处报 S012。`$S` 还是只有写了的那几个字段的结构体，套着的 `.{ … }` 也一样（`.addr = .{ .city = "z" }` 只带 `city`；要整个的写 `Addr{ … }`）；`T` 是函数的类型时（`f: $F, @like(F) args: $A`）元组按位置照它的参数定类型，`spawn(load, .{ a, 10 })` 的 10 不用写 `as u32`，个数不对在调用处报 S010；`T` 能用类型的参数和前面的实参；交变量时照变量的类型（2026-12-22，自己定的：ORM 的 `set`、库里“只给一部分字段”的参数要它）。用例 `run/like_param` |
| `@arena` | 类型是 `mem.Allocator` 的字段、参数，返回它的函数；只放内存的 `deinit` | 说这个分配器要的内存最后一起放（区）：全用它要内存的容器没 `deinit` 不报 S106（2026-12-26 自己定的；`mem.Arena`、`mem.FixedBuffer` 的 `allocator()` 不用标） |
| `@runs_later` | 函数、方法 | 收进来的 lambda 在它返回以后才跑（开线程、起任务、`Group.spawn`）：在循环里调、lambda 捕获了这个循环里的变量时报 S119（safety.md 第 2.2 节；2026-12-26 自己定的） |
| `@checked(f)` | 参数（写在名字前面：`@checked(why_not) level: u8`） | 实参编译期就知道时（字面量、常量），编译器当场拿它跑 `f`——`fn(T) ?[]const u8`，说出哪里不对，没有不对是 `null`——说得出就是编译错误 S035，不等到运行时；运行时才知道的照旧由函数自己查。`#expect_error(…)` 里不报。编译期的参数也行（`comptime @checked(f) s: Style`，先后都认），值总是知道的。给日期的格式、正则这类“写在源码里的小语言”用（2026-12-31 自己定的：编译期能报的不留到运行时） |
| `@until_next_call` | 函数、方法 | 给的是它自己缓冲里的一段，再调一次就被盖掉（`take_line`）：存起来的、又调过以后还读的报 S130（safety.md 第 2.3 节）。自己写的、每次给同一块缓冲的迭代器也标上（2026-12-31 自己定的） |
| `@keeps` | 方法、参数 | 标在参数上：交进来的会留到这次调用以后（界面库 `c.on(@keeps s, …)` 的处理函数用到它），局部变量的地址交给它就报 S130，隔着几个函数传过去的也跟得到（2026-12-31 自己定的）。标在方法上：把实参留在接收者里面（自己写的容器的 `push`、`put`）：指着局部变量的地址存进活得更久的容器时报 S130（safety.md 第 2.2 节）；标准库的容器都算（2026-12-30） |
| `@discardable` | 函数、方法 | 返回值可以不接：不写 `_ = f();` 也不报 S101（同 Swift 的 `@discardableResult`）。给“做事为主、顺便告诉你一声”的：`set.put(a, x)` 返回原来有没有、`map.remove(k)` 返回拿掉的那个。返回 `!T` 的错误照旧要处理，返回要 `deinit` 的照旧报（2026-12-26 自己定的） |
| `@also_called("include", "populate")` | 函数、方法、类型、字段（2026-12-29）、枚举成员和联合的变体、模块的常量（12-30） | 别的库、别的语言里管它叫这些（同 Rust 的 `#[doc(alias)]`）：写了这些名字、这里又没有时报错直接说该用哪个，并带上它文档的头一句；补全里打这些名字也找得到它。调用还是只认本名（2026-12-27 自己定的） |
| `@instead("where", "set", "db.from(T).where(…).set(…)")` | 类型、造类型的函数 | 这里没有这几个名字、也不是换个叫法，整个是另一种写法：写了它们时报错照最后一段说该怎么写。能写几条（2026-12-27 自己定的；ORM 的 `Update`、`Delete` 用着） |
| `@releases` | 方法、函数 | 调它就算放掉了接收者（`thread.Thread` 的 `join` / `detach`）；函数的是交给它的那些局部变量（`json.free(T, a, v)`）：S106 不再报“有 deinit 却没放”（第六批，自己定的；`deinit` 本来就算）。标在 `close` 上：这个类型是打开着的东西（文件、连接），打开了没关也说（2027-01-02 自己定的，safety.md 第 3 节） |
| `@finishes` | 叫 `flush` 或 `finish` 的方法 | 往它里面写过以后、离开以前要调的：没调就走到 `return`、块的末尾是警告 S133（2027-01-02 自己定的，safety.md 第 2.6 节） |
| `@layout(.packed)` | 结构体 | 按字节紧排、没有填充（同 C 的 `__attribute__((packed))`）；按位排的是 `packed struct`（第 5 节） |
| `@layout(.std430)` / `@layout(.std140)` / `@layout(.scalar)` | 结构体 | 按 GPU 缓冲的规则排（同 GLSL；用户 2026-12-11 点名要修“`Vec3` 加 `f32` 我们这边 32 字节、着色器那边 16 字节”）：标量按自己的大小对齐，两个分量的向量按 2 倍、三四个分量的按 4 倍，`Vec3` 只占 12 字节、后面的 `f32` 接上；矩阵按列向量排、数组的步长是元素按对齐取整，std140 另把数组和结构体的对齐取整到 16。我们这边的样子要和 GPU 上的一样才收（`bool` 写 `u32`、std140 的数组写 `#Vector(4, …)`、三行的矩阵写四行；套的结构体也要同样的 `@layout`），所以整块拷给 GPU 就对上。IR 里是带补齐字节的结构体，三个分量的向量按 `[3 x T]` 放。`.scalar`（`VK_EXT_scalar_block_layout`）没做：它的对齐比 LLVM 的自然对齐小，要另一套读写。`.scalar` 是 Vulkan 的标量块布局（`VK_EXT_scalar_block_layout`，1.2 起是核心特性；Slang 的 `-fvk-use-scalar-layout`）：向量、矩阵只按分量对齐、紧排（`Vec4` 也能接在 4 字节处），IR 里这些字段按分量的数组放 |
| `@target("avx512f")` | 函数 | `"target-features"="+avx512f"`（第 6.2 节） |
| `@target(.{ "avx512f", "avx2,fma" })` | 函数 | 多版本（第十五批，同 GCC 的 `target_clones`）：每组特性编一个版本（`f.avx512f`、`f.avx2_fma`，`"target-features"` 各是各的）、再加一个默认的（`f.default`），各自查体（`#lanes` 按各自的宽度）；`f` 本身是分派：第一次调时按写的先后挑第一个这台机器支持的（`#cpu_supports`），存进 `f.impl`，之后直接跳过去（`musttail`，参数原样转）。编译期调到时跑默认的。不用于导出、泛型、要求始终内联的函数。要把当前目标的向量宽度交给回调，显式传入 `#lanes(T)` |
| `@float_mode(.fast)` / `@float_mode(.strict)` | 函数、循环 | 这里的浮点运算带 fast-math 标志；默认严格 IEEE。写在循环上只管这个循环（求和这种归约要能重排才能向量化，不必整个函数都开；用户 2026-12-11 同意）。着色器、计算核里默认许显卡的编译器把乘加合成一步、换结合的次序（同 GLSL、HLSL；自己定的：不许的话每条乘加都慢），要逐步算准、和处理器上每一位一样的写 `.strict`（SPIR-V 的 `NoContraction`；WGSL 没有这个开关） |
| `@tag(.ci, .net)` | 测试块 | 测试的标签，一个或几个（`basalt test --tags=ci,!slow` 按它选；运行器认 slow：默认不跑，serial：等并行的都跑完再一个个在主线程上跑；[build.md](build.md) 第 3 节） |
| `@unroll` / `@unroll(4)` / `@vectorize` / `@vectorize(false)` / `@vectorize(8)` / `@vectorize(.independent)` / `@vectorize(.require)` | 循环（写在 `for` / `while` 前面） | `llvm.loop` 元数据（同 clang 的 `#pragma clang loop`）：整个展开 / 展开 n 次（1 是不展开）/ 要向量化 / 不要 / 指定宽度；只是建议（第六批做了）。`.independent`：写的人保证各轮互不依赖（同 OpenMP 的 `simd`），循环里读写内存的指令标上同一个访问组、`llvm.loop.parallel_accesses` 指着它，按下标散着读写的也能向量化（用户 2026-12-11 同意；保证错了是非法行为）。`.require`：一定要向量化——release 档优化完没有“向量化了”的备注就是错误 S032，附上 LLVM 说的原因（有这种循环的模块另外照一个模块一个目标文件的管线优化一遍收备注，ThinLTO 的构建在链接时才向量化；debug 档不向量化、不查；循环被整个算掉、展开没了的不算错）。注意：写了 `@vectorize`（要向量化）LLVM 就当作允许重排这个循环的浮点归约（同 clang 的 `vectorize(enable)`） |
| `@derive(.eq, …)` | 结构体；带标签的联合（`.eq`、`.hash`、`.order`）；枚举（只有 `.order`） | 第 5.2 节 |
| `@delegate(接口)` / `@delegate(.{ .名字 })` | 字段 | 生成转发到这个字段的方法，第 12.2 节 |
| `@flags` | 枚举 | 位标志，第 7.1 节 |

```zig
@cold
fn report(e: anyerror) void { … }

@float_mode(.fast)
fn dot8(a: []const f32, b: []const f32) f32 { … }       // 整个函数允许重排加法：求和能向量化
```

- 以前的 `@bits(n)`（照 C 的位域排，两个平台排法不完全一样）去掉了，换成任意位宽的整数 + `packed struct`（用户 2026-12-09 按建议定）。C 头文件里的位域照 clang 的布局读写。
- 实现的边界（2026-12-10 自己定的）：`@layout(.packed)` 的字段只收数、`bool`、枚举、指针、数组和别的紧排的结构体（读写按 1 字节对齐），字段不能取地址、不能当要指针的 `self`（地址可能没对齐，指针类型里又没有对齐）；
  `@align` 用在全局和局部变量、结构体和字段上（类型上的只用在结构体上）；`@float_mode` 只认 `.fast` / `.strict`，用在函数和循环上；`@deprecated` 用在函数、全局变量、类型、字段、枚举成员、联合的变体上（变体只在造它的地方警告，`switch`、`is` 里还得列着）。类型、函数的别名上也行（`@deprecated("改用 New") pub const Old = New;`），用旧名字的地方警告。说明写成 `改用 X…`、`use X…`，而声明它的文件里真有 `X` 的，警告带一键换过去的改法（2027-01-01 自己定的；别处还在用就可能要跟着改，算猜的：编辑器里点、`basalt fix --guesses`）；编辑器的补全、大纲里这些名字划掉，补全排到最后，悬停先说弃用了。

### 4.2 库定义的属性

用户 2026-12-12 定（第十六批 ①，照 D 的 UDA；推翻以前“不做库定义的注解”那条）：**属性就是一个普通的结构体类型**，写法和内建的一样，名字可以带路径。

```zig
// ui.bsl
pub const Range = struct { min: f32 = 0, max: f32 = 1 };
pub const Label = struct { text: []const u8 };

// 用的地方
const Settings = struct {
    @ui.Range(.{ .max = 100 })
    @ui.Label(.{ .text = "音量" })
    volume: f32 = 50,
    @ui.Range                            // 没写参数：.{}，各字段用默认值
    speed: f32 = 0.5,
};

for f in #fields(Settings) {
    if (#attr(f, ui.Range)) |r| slider(f.name, r.min, r.max);   // 编译期读出来
}
```

- 名字不是内建的属性时按类型找（同类型的写法：`ui.Range` 是 `ui` 这个模块里的 `Range`），要是结构体类型；参数是零个（就是 `.{}`）或者一个这个类型的值，
  要编译期算得出。值是编译期常量，不进运行时。只有一个字段的、别的字段都有默认值的，字面量直接写：`@ui.Label("音量")` 就是 `@ui.Label(.{ .text = "音量" })`，`@Pb(5)` 就是 `@Pb(.{ .n = 5 })`（2026-12-28、12-31 自己定的）。
- 挂在类型、字段、枚举成员、联合变体、函数上（`#attr` 读得到的地方）；写在全局变量、参数这些上面是错（S025），不是结构体类型、找不到的名字也是 S025。
- 读：`#attr(x, T)` 是 `?T`（x 上第一个 `T` 类型的属性），`#attrs(x, T)` 是 `[N]T`（全部，能写几个的那种）。`x` 是类型（声明上的）、函数，
  或者 `#fields(T)` 给的记录（`#StructField` / `#EnumField` 的 `.attrs` 带着字段、变体、成员上的）。
- 做法（自己定的）：值在解析声明时就查（同字段的默认值，`check_outside`），存在类型表的字段、成员、变体和具名类型、函数上；没有运行时的代价。

## 5. 结构体和方法

```zig
pub const Vec2 = struct {
    x: f32,
    y: f32 = 0,                          // 默认值

    pub fn len2(self: Vec2) f32 {
        return self.x * self.x + self.y * self.y;
    }

    pub fn scale(self: *Vec2, k: f32) void {
        self.x *= k;
        self.y *= k;
    }
};

fn use() void {
    var v = Vec2{ .x = 3 };              // y 用默认值
    v.scale(2);                          // 方法要指针：自动取 &v
    const l = v.len2();
}
```

```c
typedef struct geo_Vec2 { float x; float y; } geo_Vec2;

float geo_Vec2_len2(geo_Vec2 self) {
    return self.x * self.x + self.y * self.y;
}

void geo_Vec2_scale(geo_Vec2 *self, float k) {
    self->x *= k;
    self->y *= k;
}

static void geo_use(void) {
    geo_Vec2 v = (geo_Vec2){ .x = 3, .y = 0 };
    geo_Vec2_scale(&v, 2);
    const float l = geo_Vec2_len2(v);
}
```

- 字段同名简写（用户 2026-12-11 定，同 Rust / JS）：结构体字面量里单独写的 `.名字` 就是 `.名字 = 名字`：`return .{ .x, .y };`、`P{ .x, .y = 0 }`、
  没有期望类型时造的结构体 `.{ .n, .id }`。和解构 `const .{ .lo, .hi } = …` 对称（`=` 左边是拆、右边是装）。要的是元组、数组时 `.{ .red, .green }` 照旧是枚举字面量
  （语法上分不出，检查时按要的类型定）。
- 函数体里也能声明类型（`const Local = struct { … };`，enum / union / `distinct` / 接口一样；2026-12-13 自己定的，同 Zig）：当类型、当值用都是它，C 里的名字带着所在的函数（`mod.f.Local`），泛型实例里带着实例的绑定；里面能写自己的名字，也能用前面编译期就知道的局部常量和局部类型（`const n = 3;`、`const Word = if (…) u8 else u16;`；运行时的局部变量不行，要当参数交进来）；这个函数里的 lambda 也认得它，不算抓了变量。写在表达式里的 `struct { … }` 只在类型函数里（`return struct { … };`，名字是实例名，第 16.2 节）。
- 字段的默认值是编译期常量；要调函数算的写 `comptime f(…)`（`h: H = comptime H.init(21)`，同全局变量的初值：编译时跑函数要看得出来）。类型里写 `Self{ … }` 同 `T{ … }`。
- 方法就是 `类型_名字` 的普通函数；`x.f(…)` 第一个参数要指针时自动取地址（唯一的自动取址，规则固定）。`x` 是临时的值（调用的结果、字面量）时：只读的方法（`self: *const T`）照样能调——值放进一个临时的位置再取地址，一串方法能接着写（`a.moved(1, 2).grow(3)`，2026-12-24，同 `&f(x)` 只给 `*const T`）；要改 self 的方法（`self: *T`）是 S016（改的是谁也看不到的临时值）。
- 经一层指针取字段、调方法自动走过去（就是 C 的 `p->x`），指着什么都一样：结构体、联合、向量、切片（`for *s in names` 的 `s.len`、`s.trim()`、
  `xs.sort_by(|x, y| => x.len < y.len)`）、数（`|*n|` 的 `n.clamp(0, 9)`）。指着指针的指针要先写 `.*`（C 的 `(*pp)->x`）；下标也要（`p.*[i]`，和 `[*]T` 分得开）。
  2026-12-30 自己定的：以前指着切片、数的也要写 `.*`，编译器自己知道怎么补还要人写。
- 布局同 C（声明顺序、C 的对齐）；`@layout(.packed)` 按字节紧排，`@align(64)` 对齐。

按位排的结构体写 `packed struct(底下的整数)`（用户 2026-12-09 按建议加，同 Zig）：字段从低位往高位排、一位不差，两个平台一样，整个就是那个整数：

```zig
pub const Flags = packed struct(u8) {
    kind: u3,
    dirty: bool,
    level: u4,
};
var f: Flags = .{ .kind = 5, .dirty = true, .level = 0 };
f.level = 3;
const raw = f as u8;                      // 整个当整数（寄存器、协议头、文件格式）
```

```c
typedef uint8_t geo_Flags;                /* kind 在第 0～2 位，dirty 第 3 位，level 第 4～7 位 */
geo_Flags f = (geo_Flags)(5u | 1u << 3 | 0u << 4);
f = (geo_Flags)((f & ~(0xFu << 4)) | (3u << 4));
const uint8_t raw = f;
```

- 字段的位数加起来要等于底下整数的位数；字段只能是整数、`bool`、枚举、别的 `packed struct`；字段没有地址（`&f.level` 是编译错误）。IR 里就是在 `i8` 上移位、掩码（检查时就展开成整数的运算，全是常量的字面量直接算成一个常量）；整个能 `==` / `!=`（比那个整数）、`as` 成整数或者从整数 `as` 过来。

### 5.1 改几个字段的拷贝

```zig
const base = Style{ .bg = .SURFACE, .fg = .TEXT, .radius = 4 };
const hover: Style = .{ ..base, .bg = .ACCENT };
```

```c
const ui_Style base = (ui_Style){ .bg = ui_Token_SURFACE, .fg = ui_Token_TEXT, .radius = 4 };
ui_Style t1 = base;
t1.bg = ui_Token_ACCENT;
const ui_Style hover = t1;
```

- `..x` 只能写一个、写在最前面，类型必须和字面量的类型一样（不做字段平铺、不在编译期合成类型）。
- 全局变量的初值里 `x` 要是常量结构体，直接合成一个初值（`static const ui_Style app_hover = { .bg = …, .fg = … };`）。

### 5.2 `@derive`：按字段生成比较、哈希、打印、释放

```zig
@derive(.eq, .hash, .order, .format)
pub const Point = struct { x: i32, y: i32 };

const same = a == b;                 // 有了 .eq 才能写；没写 @derive 也没写 operator== 的结构体用 == 是编译错误
                                     // 可空的字段：两边都没有值，或者都有而且一样（.hash 里没有值的是 0）
var seen: HashMap(Point, void) = .{}; // 用 .hash
io.print($"{p}\n");                  // 用 .format：Point{ .x = 1, .y = 2 }
```

```c
bool geo_Point_eq(geo_Point a, geo_Point b) { return a.x == b.x && a.y == b.y; }
uint64_t geo_Point_hash(geo_Point p) { return bs_hash_mix(bs_hash_i32(p.x), bs_hash_i32(p.y)); }
bool geo_Point_lt(geo_Point a, geo_Point b) { return a.x != b.x ? a.x < b.x : a.y < b.y; }   /* .order：按字段顺序比 */
bs_err geo_Point_format(geo_Point self, std_io_Writer w) {   /* 同插值字符串的展开（第 15 节）；w 是接口值（第 12.1 节） */
    bs_err t1 = w.vt->write(w.ctx, BS_STR("Point{ .x = "));
    if (!t1) t1 = std_fmt_write_int(w, self.x, (std_fmt_Spec){ 0 });
    if (!t1) t1 = w.vt->write(w.ctx, BS_STR(", .y = "));
    /* … */
    return t1;
}

const bool same = geo_Point_eq(a, b);
```

- 生成的就是普通函数，名字同第 6 节的运算符（`_eq`、`_lt`），手写了的就用手写的；`.hash` 生成的方法叫 `hash`（`p.hash()` 也能调）。泛型类型的实例也能 derive（方法跟实例一样在用到的文件里生成）。装的类型没有 `==`（哈希、先后）时，这个实例就没有，别的照有，用到的地方才报、说是哪一格（同 Rust；2027-01-01 自己定的——原来 `EnumArray(Side, List(u32))` 整个编不过；用例 `run/derive_partial`）。不是泛型的照旧在声明上报。
- 类型里套的类型（`pub const Key = struct { … };` 写在另一个结构体里、类型函数 `return struct { … }` 里）上的属性同模块级的一样生效：`@derive`、`@flags`、`@layout`……（用例 `run/derive_nested`；2026-12-24 以前套在里面的把属性丢了）。
- 每个字段用它自己的 `==` / 哈希 / 打印：数、`bool`、枚举、指针照 C（`.order` 里 `bool` 和枚举按整数比），`[]const u8` 比内容（`.order` 按字节的字典序，同 `a.compare(b) < 0`），结构体字段用它的 `operator==` / `hash` / `operator<`（也可以是 derive 的）；
  `.eq` 收数组（逐个元素比，元素照上面的规矩；16 个以内展开写，更长的当切片比）；切片一样长、逐个元素比（`.hash` 把长度和每个元素的混在一起），循环在 `std.core.collections.slice` 的 `eql` / `hash` 里（程序要带着 `std.core.collections`，没带的报错里说）；字段不支持时编译错误，指到那个字段。
  `.order` 也收可空的（没有值的在前）、切片（字典序）、没名字的结构体和元组；带标签的联合先比是哪一支（照声明的先后）、同一支的比里面的（2027-01-01 自己定的，同 Rust）。
  元组直接写 `.{ a.total, a.last, a.name } < .{ b.total, b.last, b.name }` 也是这套规则：先比前面的，一样才看后面（同 Rust、Python，两边各只算一次；2027-01-01 自己定的，原来只有 `==`）。数组 `a < b` 一样（字典序），也能当 `.order` 的字段。
  枚举本来就有 `==`、`#hash`，印出来是名字，只收 `.order`：写明了才有 `<`，照成员的数比；没写的比先后照旧是编译错误。
- `.format` 写 `Point{ .x = 1, .name = "a", .c = .red }`（同 Zig 的写法：字符串加引号、不转义，枚举前面加点；字段按插值字符串的洞写，结构体字段要有自己的 `format`）；格式参数 `spec` 现在不看。要 `std.core.fmt`（用了 `std.core.io` 就有）。
- `.deinit`（用户 2026-12-09 按建议加）：生成 `deinit`，按声明的倒序调那些按值放着、自己有 `deinit` 的字段（指针、切片不调——它们不归这个结构体管）；
  字段的 `deinit` 要参数（分配器）时，生成的 `deinit` 也收同样的参数传下去。组合出来的类型不用手写释放，用的地方照第 10.1 节 用完调用 `x.deinit(…)`。
- `#hash(x)`（自己定的：容器要对任意的键算哈希，反射第四批才有）：整数、`bool`、枚举、指针、浮点 → 运行时的 `bs_hash_u64` / `bs_hash_f64`（IR 里直接展开成同一套乘法折叠、种子读运行时的 `bs_hash_seed`——**每次运行都不一样**，防人照着它造一堆撞在一起的键；要存进文件、发给别处的用 `hash.rapidhash(bytes, 0)`、`hash.xxh64(bytes, 0)`），`[]const u8` → `bs_hash_bytes(s.ptr, s.len)`，
  结构体 → 调它的 `hash` 方法（`geo_Point_hash(p)`）；`@derive(.hash)` 生成的函数就是 `bs_hash_mix(…, #hash(p.x))` 一路混下来。
  带标签的联合也能 `@derive(.eq, .hash)`（2026-12-26，自己定的）：标签一样、这一支的内容一样才相等，没有内容的只看标签；能当结构体的字段、`HashMap` 的键（用例 `run/derive_union`）。
  `packed struct` 不写 `@derive` 也算得出（2026-12-31：`==` 本来就是整个整数比，哈希、`@derive(.eq, .hash)` 的字段、数组和可空的里头也照它来；自己写了 `==` 的要自己写 `hash`；用例 `run/packed_hash`）。

### 5.3 位置元组

```zig
const pair = .{ 3 as i32, "three" };       // 元素要有类型（字面量写 as 或者有期望的类型）
const n = pair.0;
const .{ k, name } = pair;                 // 按位置解构（不带点）

_ = g.spawn(load_mesh, .{ a, "level.mesh" });   // 交给"函数 + 参数"的地方：按位置对上 load_mesh 的参数
```

```c
typedef struct bs_tuple_i32_bs_slice_const_u8 { int32_t f0; bs_slice_const_u8 f1; } bs_tuple_i32_bs_slice_const_u8;   /* 字段名 f0、f1…… */
const bs_tuple_i32_bs_slice_const_u8 pair = (bs_tuple_i32_bs_slice_const_u8){ .f0 = 3, .f1 = BS_STR("three") };
const int32_t n = pair.f0;
const int32_t k = pair.f0;
const bs_slice_const_u8 name = pair.f1;

/* spawn(load_mesh, .{ … })：按 load_mesh 的参数生成，字段名就是参数名 */
typedef struct app_load_mesh_Args { bs_Allocator a; bs_slice_const_u8 path; } app_load_mesh_Args;
```

- 同样的元素类型是同一个元组类型（结构一样就相等，不分在哪个模块写的）：C 名字是 `bs_tuple_` 加各元素的类型（同泛型实例的写法），不属于哪个模块，用到它的文件各写一份、带守卫（自己定的：每个模块各起名字的话，两个模块的同一个元组在 C 里是两个类型，传不过去）。
- 期望的类型已知时（`t = .{ 4, "x" }`、`t == .{ 4, "x" }`）元素按它查；不知道时元素要自己有类型（字面量写 `as`）。元组的类型写成 `.{ A, B }`（2026-12-22 自己定的，写法同值、同报错里打印的；从 Rust 转过来的签名里常有）：参数、结果、字段、类型实参（`List(.{ i32, u8 })`）都行，可选的是 `?.{ A, B }`。起名字照别的类型：`const Row = .{ i32, []const u8 };`——写法和几个类型组成的元组值一样，大写开头的是类型（2026-12-26 自己定的）。元素的意思看不出来的还是用具名的结构体。
- `t.0` 拿元素（能赋值）；元素的元素是 `t.0.1`（紧跟在 `.` 后面的数不带小数部分；2027-01-01 自己定的，同 Rust，以前要写 `(t.0).1`）。按位置解构个数要对上，`_` 不要那一个；可以套（第 3 节）。
- 元组能 `==` / `!=`（逐个元素，规则同 `@derive(.eq)`：`(a.f0 == b.f0 && bs_str_eq(a.f1, b.f1))`）、能 `#hash`（逐个元素混，同 `@derive(.hash)`），所以能当 `HashMap` 的键。
- 向量的 `==` 照旧得到掩码；当字段、元组的一格、数组的元素、可空的值时按“每个分量都一样”比，`#hash`、`HashMap` 的键也认它（2026-12-26 自己定的：不然一个带位置的结构体就不能 `@derive(.eq)`；用例 `run/derive_vector`）。
- 数组也按内容 `==` / `!=`、能 `#hash`（2026-12-26 自己定的：原来要写 `a[0..].eql(b[0..])`，和元组、字符串不一致，也当不了 `HashMap` 的键）：不超过 16 个的逐个元素展开，再大的当切片比、当切片算；元素自己得有 `==`、能算哈希。切片照旧写 `xs.eql(ys)`（`[]const u8` 是字符串，`==` 比内容）；字节的数组和文字混着也能 `==`（`head == "RIFF"`，`head` 是 `[4]u8`；2026-12-29 自己定的：两边各自都按内容比，混着的只是把数组当切片，用例 `run/text_and_array`）。
- 没有期望的类型时，带名字的 `.{ .n = 5 as i64, .id = x }`（和空的 `.{}`）是编译器造的结构体，规则同元组（自己定的，交给 `args: $A` 这种参数用，第 16.1 节）：字段名和类型一样的是同一个类型，C 名字 `bs_struct_n_i64_id_u32`（`.{}` 是 `bs_struct`），用到的文件各写一份、带守卫；字段要自己有类型、不能重名，名字要么都写要么都不写。
- 期望的类型是 `?T` / `!T` 时 `.{ … }` 按 `T` 查再包上（`return .{ .x = 1 };` 在返回 `?Point` / `!Point` 的函数里，同 Zig）。

### 5.4 声明字面量

期望的类型已知时，`.名字` 找那个类型的常量，`.名字(…)` 调那个类型的函数（同 Zig 的 decl literal）：

```zig
thread.sleep(.from_ms(16));                // 期望 Duration：Duration.from_ms(16)
const c: Color = .rgb(255, 128, 0);        // Color.rgb(255, 128, 0)
var opts: ButtonOpts = .compact;           // ButtonOpts.compact（一个 pub const）
```

```c
std_thread_sleep(std_time_Duration_ms(16));
const ui_Color c = ui_Color_rgb(255, 128, 0);
ui_ButtonOpts opts = ui_ButtonOpts_compact;
```

- 只找那个类型里 `pub` 的、返回（或者就是）那个类型的声明（泛型的也行，类型照实参推：`.init(a, app)`，2027-01-01）；枚举的标签和同名的声明不能并存（定义类型时报错），所以 `.red` 永远不含糊。
- **没有期望的类型时 `.名字` 是枚举字面量**（2026-12-21，自己定的，同 Zig 的 enum literal；ORM 的关系图要它：`query.one(Company, .{ .from = .company_id })`）：
  只在编译期有——能传给 `$T` 的参数、放进 `$T` 的匿名结构体，`#tag_name` 读它的名字，碰到枚举（`comptime c: $C` 在体里落到 `Color` 上）时照那个类型重新查；
  存进变量要写类型（`var x = .foo;` 是 S006）。签名里只有编译期类型（类型、放着它们的结构体）的函数只在编译期调、不生成。
  `.{ .a, .b }` 是字段的简写（`.a = a`），不是一串枚举字面量：几个要经函数的参数给（`keys(.tenant_id, .id)`）。
- `#Struct` / `#Union` / `#Enum` 造的类型在报错、悬停、`#type_name` 里叫它的第一个别名（`const User = query.table("t").fields(…)` 叫 `User`）。

## 6. 运算符重载

在类型里写 `operator` 函数；用到运算符就是调它，等价的 C 是一个普通的调用。符号名就是写的名字 `geo.Vec3.operator+`（自己定的，2026-12-11：
以前照 C 那版用 `geo.Vec3.add` 这样的词，和同名的方法撞上——`Decimal` 既有 `add` 方法又有 `operator+`——LLVM 悄悄给后一个加 `.1`，调试器里认不出、热重载按名字找函数也不稳）。能重载的：

| 运算符 | 运算符 |
|---|---|
| `+ - * / %`、一元 `-` | `== !=`、`< <= > >=` |
| `& \| ^`、`~` | `<< >>`、`[]`、`[..]` |
| 复合赋值 `+= -= *= /= %= &= \|= ^= <<= >>=` | |

返回类型随便（用户 2026-12-08 定）：比较可以返回 `bool`，也可以返回表达式之类的别的类型（写 DSL 用，第 6.1 节）。

```zig
pub const Vec3 = struct {
    x: f32, y: f32, z: f32,

    pub fn operator+(a: Vec3, b: Vec3) Vec3 { return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z }; }
    pub fn operator*(a: Vec3, k: f32) Vec3 { return .{ .x = a.x * k, .y = a.y * k, .z = a.z * k }; }
    pub fn operator==(a: Vec3, b: Vec3) bool { return a.x == b.x and a.y == b.y and a.z == b.z; }
};

fn step(p: Vec3, v: Vec3, dt: f32) Vec3 {
    const q = p + v * dt;
    if (q != p) { … }
    return q;
}
```

```c
/* C 的名字里不能有 +：这里写成 _add 这样的词；IR 里的符号是 geo.Vec3.operator+、geo.Vec3.operator*、geo.Vec3.operator== */
geo_Vec3 geo_Vec3_add(geo_Vec3 a, geo_Vec3 b) { return (geo_Vec3){ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z }; }
geo_Vec3 geo_Vec3_mul(geo_Vec3 a, float k) { return (geo_Vec3){ .x = a.x * k, .y = a.y * k, .z = a.z * k }; }
bool geo_Vec3_eq(geo_Vec3 a, geo_Vec3 b) { return a.x == b.x && a.y == b.y && a.z == b.z; }

static geo_Vec3 geo_step(geo_Vec3 p, geo_Vec3 v, float dt) {
    const geo_Vec3 q = geo_Vec3_add(p, geo_Vec3_mul(v, dt));
    if (!geo_Vec3_eq(q, p)) { … }
    return q;
}
```

- 同一个运算符按右边的类型写几份时，名字带参数的类型：`operator*(a: Mat4, b: Vec4)` → 符号 `geo.Mat4.operator*(geo.Mat4,geo.Vec4)`（只有一份的不带，就是 `geo.Mat4.operator*`；全部参数都带是因为左边是标量的那份和两边都是自己的那份右边一样，2026-12-10 实现时自己定的）；按实参的类型选，先找一模一样的、再找不丢信息能转过去的（按声明的先后）；参数类型一样的写两次是 S003。`.{ … }`、`.名字` 这种要类型的右边，只有一份重载时按它的参数类型查。
- 参数里能有推断变量（`operator*(a: Self, b: Mat(C, $K)) Mat(R, K)`，2026-12-25 自己定的）：先挑没有推断变量的，都收不了再按实参造；编译期的参数没处传，不能写（S005）。
- 只写了返回 `bool` 的 `==` / `<` 时，别的比较由它们推出：`!=` 是 `!(a == b)`，`>` 是 `<` 两边换，`<=` / `>=` 同理；写了的就用写了的。返回别的类型的不推，用到哪个写哪个。
  两边换的时候先按从左到右把两边存进临时变量（变量本身不用存），求值顺序照旧。
- 运算符看左边的类型；`operator` 函数要写在结构体、联合、枚举里（写在外面是 S005）。第一个参数是指针（`self: *Grid`）时自动取地址，同方法。枚举本来就有 `==`，写了 `operator<` 就能比大小（没写的运算符照枚举自己的规矩）。不能重载的写法（`operator()`、`operator.`、`operator=`……）是 S005，参数个数不对是 S010。
- `a[i]` → `geo.Grid.operator[](&a, i)`（自己定的）：`operator[]` 返回指针时解一层，`a[i]` 能赋值、取地址（`*geo.Grid.operator[](&g, 2) = 99;`）；返回值时是右值。
- `a += b`（没写 `operator+=` 时）→ `a = geo.Vec3.operator+(a, b);`；左边不是变量、字段这样写两遍也没事的（`vs[i()]`），先取地址存进临时变量，只算一次。
- `and` / `or` / `!` 不能重载（短路、只认 `bool`）；`if`、`while` 的条件必须是 `bool`。
  左边编译期就知道、已经定了结果时（`false and …`、`true or …`）右边不查也不生成（第五批，自己定的，同 Zig；和编译期就知道条件的 `if` 只查走得到的那支一样）：
  `#type_kind(T) == .slice and #elem(T) == u8` 在 `T` 不是切片时不查 `#elem`。
- SIMD 的 `#Vector(N, T)`、矩阵 `#Matrix(R, C, T)` 见第 6.2、6.3 节：运算符原样就是向量 / 矩阵运算，不经重载。

下面几条是直接出 IR 以后加的（用户 2026-12-09 让运算符重载和语法糖适当考虑，自己提的这几条用户同意）：

```zig
pub const Vec3 = struct {
    x: f32, y: f32, z: f32,
    pub fn operator*(a: Vec3, k: f32) Vec3 { return .{ .x = a.x * k, .y = a.y * k, .z = a.z * k }; }
    pub fn operator*(k: f32, a: Vec3) Vec3 { return a * k; }      // 左边是标量：2 * v
    pub fn operator+=(a: *Vec3, b: Vec3) void { a.x += b.x; a.y += b.y; a.z += b.z; }   // 原地改，不拷
};

pub const Grid = struct {
    cells: []f32, w: usize,
    pub fn operator[](g: *Grid, x: usize, y: usize) *f32 { return &g.cells[y * g.w + x]; }        // g[x, y]
    pub fn operator[](g: *const Grid, x: usize, y: usize) f32 { return g.cells[y * g.w + x]; }    // 只读的 g
    pub fn operator[..](g: *Grid, lo: usize, hi: usize) []f32 { return g.cells[lo..hi]; }         // g[lo..hi]
};

const p = 2 * v + w;
g[3, 4] = 1;
acc += v;
```

- **左边是基本类型**（`2 * v`）：左边的类型没有这个运算符时，到右边的类型里找第二个参数是它自己的 `operator`（不自动交换两边，要交换就写一行转过去）。
- **复合赋值单独重载**：写了 `operator+=`（第一个参数是 `*T`、返回 `void`，不是这个样子报 S002）就用它，矩阵、大向量、字符串拼接不用拷；没写就照旧 `a = a + b`（左边不是变量时先取地址存进隐藏的变量，只算一次）。
- **多个下标**：`operator[]` 可以收几个参数，`g[x, y]`（图像、网格、矩阵）；返回指针时能赋值、取地址，同一个下标。
  可写的（`*Self` → `*T`）和只读的（`*const Self` → `T`）能写在一起：改得了的用前一种，`const` 的、经 `*const` 拿着的用后一种（2026-12-28 自己定的，同 C++）。
- **切片**：`operator[..]` 让容器也能写 `xs[lo..hi]`、`xs[lo..]`（缺的那一边传 `0` / 长度，长度取容器的 `len()`）。
- **成员判断 `in` / `not in`**（用户 2026-12-15 同意）：`x in xs` 调 `xs.contains(x)`。有地址的数组、指向数组的指针和切片沿用普通方法查找，字节切片优先用字符串的 `contains` 查子串；左边是一个 `u8` 时查有没有这个字节（`c in "abc"`，2026-12-27 自己定的）。先保存左操作数的值，再算容器，各一次。区间 `x in [lo..hi)` 先取一次 `x`，再算下界，满足下界才算上界；`[lo..hi)` 不含上界，`[lo..hi]` 含上界。`x not in xs` 等价于 `!(x in xs)`，区间同理。右边直接列出几个值 `x in .{ a, b, c }` 等于 `x == a or x == b or x == c`（自己定的，移植时到处要写）：`x` 只算一次，列出的按 `x` 的类型查（枚举写 `.red`），存成常量的一样用（`const pictures = .{ ".png", ".jpg" };`、`ext in pictures`，2026-12-31），`x` 是没有自己的 `==` 的联合时比标签，类型也能列（`T in .{ u8, u16 }`，编译期就知道），一段数写区间（`c in .{ '_', in ['a'..'z'], in ['0'..'9'] }`，和 `switch` 的分支同样写法，2026-12-29 自己定的），对上了后面的就不算。两个词同左操作数的结尾写在一行，按上下文识别，`not` 和 `in` 仍能用作名字。两种成员判断和比较同一级，不能连写。
- 不加的：`operator()`（看不出调了什么，用方法）、`operator.`（同理）、三路比较 `<=>`（`==` + `<` 和 `@derive(.order)` 够用）、赋值 `=` 重载、隐式转换运算符。

### 6.1 表达式式的 DSL

运算符返回表达式节点，就能把 `u.age >= 18 & u.name.like("张%")` 这样的写法搭成一棵树（ORM、符号数学、约束、着色器）：

```zig
pub const Expr = struct {
    node: u32,                                   // 表达式树在查询的 arena 里的下标
    pub fn operator&(a: Expr, b: Expr) Expr { … }
    pub fn operator|(a: Expr, b: Expr) Expr { … }
};

pub const Col(T: type) = struct {
    name: []const u8,
    pub fn operator>=(c: Self, v: T) Expr { … }
    pub fn operator==(c: Self, v: T) Expr { … }
};

pub const Text = struct {
    name: []const u8,
    pub fn like(c: Text, pattern: []const u8) Expr { … }
};
```

```c
orm_Expr orm_Expr_band(orm_Expr a, orm_Expr b) { … }
static orm_Expr orm_Col_i32_ge(orm_Col_i32 c, int32_t v) { … }   /* 泛型实例：用到它的文件里一份（第 12 节） */
orm_Expr orm_Text_like(orm_Text c, bs_slice_const_u8 pattern) { … }
/* u.age >= min_age & u.name.like("张%") 就是： */
orm_Expr_band(orm_Col_i32_ge(u.age, min_age), orm_Text_like(u.name, BS_STR("张%")))
```

列代理结构体（`UserCols { age: Col(i32), name: Text, … }`）每个实体一份，手写或者构建时由工具从表结构生成 `.bsl`（不在编译期造类型）；配合 lambda 的写法见第 13.2 节。

### 6.2 SIMD

CPU 档（用户 2026-12-13 定照推荐做）：整个程序按一个 CPU 档选指令、自动向量化，`--cpu=` 选（包里也能写；默认 x86-64 是 `x86-64-v3`——AVX2、FMA、BMI2，aarch64 是 `armv8-a`，macOS 上 `apple-m1`）：
x86 的 `x86-64` / `x86-64-v2` / `x86-64-v3` / `x86-64-v4`（照 psABI 的几档）、aarch64 的 `armv8-a` / `neoverse-n1` / `apple-m1` / `neoverse-n2`，别的 LLVM 认的 CPU 名字（`znver4`、`cortex-a76`……），`native`（这台机器）。
它管函数的 target-cpu、运行时 C 的 `-march` / `-mcpu`、`#lanes` 的宽度（v4 是 512 位），这一档一定有的特性 `#cpu_supports` / `simd.has` 检查时就是 `true`；
基线以上的才运行时问，热点函数用 `@target(.{ … })` 编几个版本、第一次调时挑（x86 和 aarch64 都行）。
整个程序按几档各编一份（用户 2026-12-18 定）：`basalt build app.bsl --cpu=x86-64-v2,v3,v4,native`，写了几档就编几份，产物名带档
（`app-x86-64-v3.exe`，写了 `-o out/app.exe` 的是 `out/app-x86-64-v3.exe`），标准输出一行一个路径；只写 `v2` / `v3` / `v4` 是那几档的简写。
只有 `build` 认几档（`run`、`test` 要在这台机器上跑，它不一定跑得了每一档）；不做一个文件里装几档、启动时分派的胖包。
不是上面这些有名字的档时，名字先问工具链的 clang 认不认（`clang --target=… --print-supported-cpus` 列的那些），不认的报错、给出相近的名字。
标注 `@inline(.always)` 的函数 的实例的体就是 `return 常量` 时调用处直接是那个常量（`simd.has` 这类，`#is_constant`、编译期的 `if` 都认）。


```zig
const F8 = #Vector(8, f32);

fn saxpy(a: f32, xs: []const f32, ys: []f32) void {
    var i: usize = 0;
    while (i + 8 <= xs.len) : (i += 8) {
        const x = #load(F8, xs[i..]);
        const y = #load(F8, ys[i..]);
        #store(ys[i..], x * a + y);        // 标量自动广播到每个分量
    }
    while (i < xs.len) : (i += 1) ys[i] += a * xs[i];
}
```

```c
typedef float bs_f32x8 __attribute__((ext_vector_type(8)));

static void app_saxpy(float a, bs_slice_const_f32 xs, bs_slice_f32 ys) {
    size_t i = 0;
    for (; i + 8 <= xs.len; i += 8) {
        const bs_f32x8 x = bs_load_f32x8(xs.ptr + i);     /* memcpy，不要求对齐 */
        const bs_f32x8 y = bs_load_f32x8(ys.ptr + i);
        bs_store_f32x8(ys.ptr + i, x * a + y);
    }
    for (; i < xs.len; i += 1) ys.ptr[i] += a * xs.ptr[i];
}
```

| basalt | IR |
|---|---|
| `#Vector(8, f32)` | `<8 x float>`（等价的 C 是 `float __attribute__((ext_vector_type(8)))`）；大小、对齐同 LLVM（`#Vector(3, f32)` 占 16、按 16 对齐）；分量是整数、浮点或 bool，1～256 个 |
| `const F8 = #Vector(8, f32);`、`F8{ 1, 2, … }`、`#Vector(4, i32){ … }`、`.{ … }` | 类型的别名、按位置初始化（常量的是常量向量，别的是一串 `insertelement`） |
| `a * b + c`、`v * 2.0`、`2.0 * v`、`v +% w`、`v << 3`、`-v`、`v += w` | 逐个分量的 `fmul` / `fadd` / `add` / `shl`……（另一边是标量时广播；字面量写在哪一边都行：`v + .{ 1, 0, 0 }`、`.{ 1, 0, 0 } + v`，照另一边认类型）；规则和标量一样：整数 `+ - *` debug 档查溢出（哪个分量溢出都停）、除以 0 都查；移位的位数是和分量一样宽的无符号数（或这样的向量） |
| `a < b`、`v == w` | 得到 `#Vector(N, bool)`（掩码，`<N x i1>`），不是 bool；要“全部 / 任一”用 `#reduce_and` / `#reduce_or`；掩码之间 `& \| ^ !` |
| `v.x`、`v.xy`、`v.zyx`、`v.x = 1`、`v.len`（几个分量，编译期常量；类型上也问得出：`V.len`，数组的类型一样，2027-01-02） | 分量（用户 2026-12-11 同意，同 HLSL / GLSL / Odin）：按 `x y z w` 编号，一个字母是那个分量（能赋值，就是 `v[0]`），几个是 `shufflevector` 出来的新向量（只读）；超出向量的分量是 S012。可直接使用常量下标 `v[0]` |
| `v[i]`、`v[i] = x` | 一个分量（按分量的大小算地址，SROA 换成 `extractelement` / `insertelement`）；常量下标编译期查，运行时的 debug 档查 |
| `v as #Vector(8, i32)`、`arr as F8`、`v as [8]f32` | 同样长的向量逐个分量转（规则同标量的 `as`）；`[N]T` 和 `#Vector(N, T)` 按内存里的样子互转，元素的类型能一起换（`px as #Vector(4, f32)`，`px: [4]u8`，逐个分量转；2027-01-01 自己定的）；标量不能 `as` 成向量（写 `#splat`） |
| `#load(F8, xs[i..])` / `#store(ys[i..], v)` | `load <8 x float>` / `store`，按分量的对齐（不要求按向量对齐）；切片 debug 档查长度够不够，`[*]T` 不查 |
| `#load_aligned` / `#store_aligned` | 按向量的大小取 2 的幂对齐（debug 档查地址） |
| `#store(ys[i..], v, .{ .nontemporal = true })` | 非时序存储（`!nontemporal`，x86 上是 `movnt*`）：绕过缓存直接写，写了不马上读的大块用（上传到 GPU 的缓冲、大的清零）；用户 2026-12-11 同意 |
| `#assume_aligned(p, 64)` | 告诉优化器指针（或切片的 `.ptr`）按 n 字节对齐（n 是编译期的 2 的幂，最多 4096）：`llvm.assume` 的 `"align"` 绑定，debug 档查地址；用户 2026-12-11 同意 |
| `#masked_load(F8, xs, mask[, fill])` / `#masked_store(ys, v, mask)` | `llvm.masked.load` / `store`：mask（`#Vector(N, bool)`）是的分量才读写，读时不是的取 fill（不写是 0）；处理尾巴上不满一个向量的部分；切片 debug 档只查 mask 是的分量没越界（第七批） |
| `#gather(F8, xs, idx[, mask[, fill]])` / `#scatter(ys, idx, v[, mask])` | `llvm.masked.gather` / `scatter`：按下标向量（长度一样的整数向量）散着读写；切片 debug 档查 mask 是的下标没越界；这四个只收浮点和整字节的整数向量（第七批） |
| `#splat(F8, 1.0)`、`#zero(F8)` | 广播（`insertelement` + `shufflevector`；常量的是常量向量）；类型从要它的地方看得出来时不用写：`const one: F8 = #splat(1.0);`（2026-12-26 自己定的，同 Zig 的 `@splat`） |
| `#shuffle(v, .{ 3, 2, 1, 0 })`、`#shuffle(a, b, .{ 0, 4, 1, 5 })` | `shufflevector`：下标是编译期的常量，两个向量时 b 的分量接在 a 后面编号；结果的长度是下标的个数 |
| `#select(mask, a, b)` | 向量的 `select`；mask 是同样长的 bool 向量，a、b 是标量时广播 |
| `#where (x < z) { y = -x; } else { y = x * 2; }` | 向量掩码上的分支（用户 2026-12-11 定，同 Fortran 的 `WHERE`）：两个块都跑，块里给向量的赋值只写掩码是 true（`else` 块里是 false）的分量——就是 `y = #select(m, 新的, y)`，复合赋值一样；套着的 `#where` 和外层的掩码与起来。块里只收给向量的赋值、局部常量和套着的 `#where`（每个分量都在跑，`return` / `break` 会把一部分分量甩下，S002）。等价的 C 是一串 `select` |
| `#bitmask(m)` | bool 向量（比较的结果）→ `uN`，第 i 个分量是第 i 位（`bitcast <N x i1>`，x86 上选成 `vpmovmskb` 这类；大端的目标上 bitcast 把第 0 个分量放在最高位，先把分量倒过来；同 Zig 把 `@Vector(N, bool)` `@bitCast` 成 `uN`；第十一批移植 rope 时加的） |
| `#reduce_add` / `#reduce_mul` / `#reduce_min` / `#reduce_max` / `#reduce_and` / `#reduce_or` / `#reduce_xor` | `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool |
| 整数的 `#min` / `#max` / `#abs`、`+\|` / `-\|` | `llvm.smin` / `smax` / `abs` / `sadd.sat` / `ssub.sat`（无符号的是 `u` 开头那组）；向量逐个分量，另一边是标量时广播。两边都是没定类型的常数时（`#max(16, #lanes(u8))`）编译期算出来、还是没定类型的常数，能当数组、向量的长度 |
| 浮点的 `#min` / `#max` | `llvm.minimumnum` / `maximumnum`（有 NaN 时取不是 NaN 的那个） |
| `#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)`、`#round_even(v)`、`#copy_sign(v, s)` | `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）/ `rint`（正中间的取偶数：2.5 是 2、3.5 是 4，IEEE 754 默认的那种，JS 以外的多数语言叫 round half to even；2026-12-29）/ `copysign`（v 的大小、s 的正负）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断） |
| `#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` | `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算 |
| `#cpu_supports("avx512f")` | 这台机器有没有这个特性（第十三批，同 clang 的 `__builtin_cpu_supports`）：x86 读 compiler-rt / libgcc 启动时填的 `__cpu_model` / `__cpu_features2`（位按 `X86::getCpuSupportsMask`），aarch64 问运行时（`bs_cpu_has_arm`：Linux / 安卓读 `AT_HWCAP`，macOS 问 `sysctl`；2026-12-13 加的）；名字编译期按架构查（x86 是 `X86TargetParser.def` 里的特性和 `x86-64-v4` 这些级别，aarch64 是 LLVM 函数多版本的叫法：`neon`、`dotprod`、`sve2`、`i8mm`……）；`--cpu` 的档一定有的检查时就是 `true`（判断和另一支都消掉），配 `@target` 写的那份用 |
| `#lanes(T)` | 正在查的函数的目标上一个向量寄存器装几个 `T`（编译期常量，第十五批）：默认的 x86-64-v3（AVX2）是 256 位，特性里有 `avx512f` 的是 512 位——`#lanes(f32)` 是 8 或 16；`T` 是 8 / 16 / 32 / 64 位的整数、浮点。配 `@target(.{ … })` 写一份体、每个版本按自己的宽度：`#splat(#Vector(#lanes(f32), f32), 0)` |
| `#read_mxcsr()` / `#write_mxcsr(v)` | x86 的 MXCSR（舍入、FTZ / DAZ，按线程）：`llvm.x86.sse.stmxcsr` / `ldmxcsr`；`std.core.simd.set_flush_denormals` 用 |
| `#read_fpcr()` / `#write_fpcr(v)` | aarch64 的 FPCR（舍入、FZ，按线程，`u64`）：`llvm.aarch64.get.fpcr` / `set.fpcr`；别的目标上报 S033 |
| `#hot_moves(T)` | 热重载：`T` 的布局变了程序自己搬（第 20 节），不留下代码 |
| `#wasm_memory_size()` / `#wasm_memory_grow(n)` | WebAssembly 的线性内存（64 KiB 一页）：现在几页、多要 n 页（返回原来的页数，要不到是 `usize` 的最大值）——`llvm.wasm.memory.size` / `grow`；不链 C 库时 `std/crt/wasi` 的堆用 |
| `#black_box(x)` | 值原样给回，优化器看不见它（同 Rust 的 `std::hint::black_box`、Zig 的 `doNotOptimizeAway`）：存进一格、地址交给空的、有副作用的内联汇编（会改内存）、再读回来；基准测试、要真算一遍的地方用；编译期就是 `x` |

- 第六批做了上表除 masked / gather / scatter 以外的。自己定的几条：编译期也算向量（第十批：解释器里向量、矩阵就是一串分量，运算符、比较、转换逐个分量，`#splat` / `#select` / `#shuffle` / `#reduce_*` / `#transpose` / 矩阵乘和 `#min` `#sqrt` 这类逐个分量的内建都算，`const m = comptime f()` 得到常量；读写内存的 `#load` / `#store` / `#gather` 这些只在运行时，S028）；
  bool 向量在内存里是一个分量一字节（同标量的 bool，不是 clang 的按位压）。
  向量按值过 C 的接口（第七批）：`extern` / `export` 的参数、返回值可以是 `#Vector`，翻成 clang 的 `ext_vector_type`（生成的头文件里叫 `bs_vec4_f32` 这样），
  传法照 clang 算（和编 C 源码一样用 `-march=x86-64-v3`，SysV 上 256 位的向量放 YMM）；bool 向量（clang 按位压）和 `#Matrix` 不按值过，传指针。
- 按向量宽度切循环、传 NaN 的 `minimum`、运行时按 CPU 分派、非规格化浮点、对齐这些在 `std.core.simd`，见 [std.md](std.md) 第 4 节。
- 平台专用的指令把 `immintrin.h` 当 C 模块 import：`x86._mm256_fmadd_ps(…)`（`static inline` 的由 clang 生成定义，内联进来）；`@target("avx512f")` 的函数里能用 AVX-512。
- 循环里的 `sin` / `exp` 这类数学函数要向量化，靠 LLVM 的向量库映射（SLEEF 这类，[llvm.md](llvm.md) 第 3 节，以后做）。

### 6.3 矩阵：`#Matrix(R, C, T)`

用户 2026-12-09 定加。和 `#Vector` 一样是编译器认的类型，运算符原样就是矩阵运算；引擎的 4×4 变换直接出 SIMD（clang 的 `matrix_type` 扩展走的是同一套）。

```zig
const M4 = #Matrix(4, 4, f32);
const V4 = #Vector(4, f32);

fn transform(model: M4, view: M4, proj: M4, p: V4) V4 {
    const mvp = proj * view * model;           // 矩阵乘
    return mvp * p;                            // 矩阵 × 向量
}

var m: M4 = #identity(M4);
m[0, 3] = 5;                                   // 第 0 行第 3 列
const t = #transpose(m);
const n = #load(M4, buf[0..]);                 // 按列主序连着读 16 个
```

| basalt | IR |
|---|---|
| `#Matrix(4, 4, f32)` | 内存里是按列主序的 `[16 x float]`（按分量对齐，放进结构体里和 C / GLSL 的布局一样）、值是 `<16 x float>`（同 clang 的 `matrix_type`）；分量是整数或浮点，最多 256 个 |
| `M4{ … }`、`.{ … }` | 按列主序写（一列一列，和内存里的样子一样）；写成一行行套着的是编译错误，改法照行给出来（2026-12-31） |
| `a * b`（矩阵 × 矩阵、矩阵 × `#Vector`、`#Vector` × 矩阵） | 按列展开：结果的第 j 列 = Σ a 的第 k 列 × b[k, j]（`shufflevector` + `llvm.fmuladd`，整数回绕）；向量在右边当一列、在左边当一行 |
| `a + b`、`a - b`、`m * 2.0`、`m *= 2.0` | 逐个元素的向量运算（`*=` 只接标量，矩阵乘写 `m = m * n`） |
| `#transpose(m)` | `shufflevector` |
| `#identity(M4)` | 常量 |
| `#load(M, xs)` / `#store(ys, m)` | 同向量的 `#load` / `#store`（按列主序连着的） |
| `#load(M, xs, .{ .stride = n })` / `#store(ys, m, .{ .stride = n })` | 带步长：一列 R 个连着，列和列隔 n 个分量（n ≥ R；从行主序的、大缓冲里的子矩阵读写，同 `llvm.matrix.column.major.load` 的 stride）；编译期就知道的 n 现在查，debug 档查 n 和切片够不够长（第十批） |
| `m[r, c]` | 取 / 改一个元素（第 `c * R + r` 个分量）；常量编译期查，运行时的行、列 debug 档各查各的 |
| `m as #Vector(16, f32)` | 分量一样、个数一样的矩阵和向量互转（表示一样） |

- 行数、列数是编译期的整数；乘法的尺寸对不上是编译错误；矩阵不比较（转成 `#Vector` 再比）。调试器里矩阵是 `[C][R]` 的数组（一列一组）。
- 自己定的（第六批）：不生成 `llvm.matrix.*`，乘法和转置在生成时就拆成向量指令（同 LowerMatrixIntrinsics 的拆法）——那个 pass 只在进程级的 `-enable-matrix` 开着时进流水线，
  常驻进程里不动全局的开关；4×4 以内的矩阵 SLP / instcombine 收拾得很干净。带步长的读写经一块临时内存逐列拷（SROA 折掉，第十批）。
- 矩阵按值过 C 不做（第十批自己定的）：clang 的 `matrix_type` 是扩展、要 `-fenable-matrix`，GCC / MSVC 没有，C 的库都收 `float[16]` 的指针或者结构体；
  basalt 这边传 `&m`（`*[16]f32`、按列主序）或者包进 `extern struct`。
- 求逆、行列式、投影矩阵这些在 `std.core.math` 里（普通函数）。

### 6.4 自定义中缀运算符（用户 2026-12-14 定）

写 DSL 用（集合、矩阵、解析器组合子、管道）。用户 2026-12-14 定的方案：**语言给一组固定的新符号、优先级按符号固定**（不让用户造符号、不声明优先级：词法和语法不依赖声明，
并行解析、格式化、LSP 照旧不用等检查；读代码不用找声明就知道怎么结合）；`|>` 和 `**` 是全局内建的。用户 2026-12-15 同意数学符号在语义明确时全局可用，保留原有重载优先级。

| 一级（从松到紧） | 符号 | 结合 | 内建或默认含义 |
|---|---|---|---|
| 管道（比 `or` 还松） | `\|>`、`<\|` | `\|>` 左、`<\|` 右 | `x \|> f(a)` 就是 `f(x, a)`、`x \|> f` 就是 `f(x)`（左边插成第一个实参；纯语法糖）；`<\|` 没有内建的 |
| 比较（同 `==`，不能连写） | `≈ ≡ ∈ ∉ ⊂ ⊆ ⊃ ⊇` | — | `≈` 浮点近似相等，`∈ ∉` 成员判断与否定 |
| 没有值时换一个（同 `??`、`catch`） | `<\|>`、`~>` | 左 | 没有 |
| 加法（同 `+`） | `<>`、`<+>`、`⊕`、`∪` | 左 | `@flags` 的对称差、并集 |
| 乘法（同 `*`） | `<*>`、`⊗`、`⊙`、`×`、`⋅`、`∩` | 左 | `⊗ × ⋅` 向量外积、叉积、点积，`∩` 是 `@flags` 交集 |
| 幂（比乘法紧） | `**` | 右 | 整数、浮点的幂：`2 ** 10`、`x ** 0.5`（整数的指数要无符号，溢出同 `*` 的规矩；浮点照 `llvm.pow`） |
| 组合（最紧） | `∘` | 左 | 没有 |

- **全部的级**，从松到紧：`|>` → `or` → `and` → 比较、`in` → `??`、`catch` → `|` → `^` → `&` → 移位 → 加减 → 乘除 → `**` → `∘`。
  位运算之间照 C、Rust、Go：`x & ~m | v & m` 就是 `(x & ~m) | (v & m)`，不用写括号；它们都比 `==` 紧（C 反过来，是公认的坑）。
  以前三个同级、从左到右（照 Zig），上面那句会悄悄算成 `(x & ~m | v) & m`——从 Rust 转整形引擎时踩了四处，2026-12-22 改的（自己定的，用户同意）。
- **定义**：写在类型里同第 6 节的 `operator`（`pub fn operator⊗(a: Mat, b: Mat) Mat`，按左边的类型找、左边是基本类型时再看右边的）；
  给基本类型、别人的类型加的写成模块里的函数（`pub fn operator∪(a: []const u32, b: []const u32) []u32`），**显式 import 了才生效**
  （`import sets.{operator∪};`），作用域就是 import 的范围。查找：内建的意思（`|>`、数的 `**`）→ 左边的类型 → 右边的类型 → import 了的模块函数 → 数学符号的默认实现；都没有报错，说找过哪些。
  第 6 节那些原有的运算符（`+`、`==`……）照旧只能写在类型里。
- **模块里的运算符**（自己定的细节）：同一个运算符按参数的类型能写几份（符号名带参数的类型，同类型里的重载）；挑的先后是普通的一模一样的 →
  普通的能不丢信息落过去的 → 泛型的（按实参推得出、收得下的，挑中了才展开）；挑中的经过哪条 import 就记那条用过（S102 照常报没用到的）。
  `pub import m.{operator∪}` 能转出；`import m.*`、`auto import` 不带运算符（要写明是哪个运算符，同“显式 import 了才生效”）；不是 `pub` 的只在自己的模块里用。
  模块里写原有的运算符（`operator+`）报 S005，`operator|>` 报 S005（内建的），参数不是两个报 S010，import 不存在的报 S012。
- **`|>` 的右边**：调用 `f(a)`、内建 `#sqrt()`、函数名或成员 `f` / `obj.m`（`x |> obj.m(a)` 就是 `obj.m(x, a)`）；
  别的报 S002。管道左值作为第一个实参，回调和其他参数都在括号里，例如 `xs |> each(|x| => { sum += x; });`。
- **`**` 的细节**（自己定的）：整数的指数要无符号（字面量落成 `u32`、负的报 S007），平方乘的循环、乘法照 `*`（debug 档溢出时报在 `**` 这里），
  编译期求值、常量折叠一样；浮点的指数是整数（字面量、32 位以内的整数）时是连乘（`x ** 3` 就是 `x * (x * x)`，负的次数是它的倒数；编译期、debug、release、显卡上同一个次序，每一位都一样），是浮点时走 `llvm.pow`
  （f128 同 `#pow`，只有有四精度数学函数的 C 库上能用）；浮点的向量逐个分量；两边都是没定类型的常量时精确地算（`2 ** -1` 是有理数 0.5，指数最多 4096），
  没定类型的整数底数配有类型的整数指数要写类型（S006，同移位）；`-x ** n` 是语法错误（写 `(-x) ** n` 或 `-(x ** n)`，同 JavaScript）。
- **全局默认实现**（`run/infix_global`、`run/infix_std`）：`std.core.math` 的 `⋅`（点积）、`×`（叉积）、`⊗`（外积，得 `#Matrix`）、
  `≈`（照 Julia 的 `isapprox`：相对误差 √ε，浮点和浮点的向量），按需加载 `math/operators.bsl`，仍可显式导入。NaN 不相等，无穷只与同号无穷相等；`IntBig` 的 `**`、`BitSet` 的 `⊆ ⊂ ⊇ ⊃`（子集，不分配）写在类型里。
  `∈` 和 `∉` 默认同 `in` 和 `not in`，容器只提供 `∈` 时 `∉` 对它取反。`∪ ∩ ⊕` 在同类型 `@flags` 上对应 `| & ^`，不替动态集合分配。`∘` 的闭包环境、`<>` 的分配以及 `<|>` `~>` `<*>` 的组合方式由库显式定义。
- **生成**：就是一次调用（`a ⊗ b` → `geo.Mat.operator⊗(a, b)`，IR 里的符号名照第 6 节的写法），看 C 照旧一一对应；LSP 的悬停、跳到定义指向那个函数。
- **不做的**（用户 2026-12-14 定）：扩展函数（`x.f()` 调 import 了的自由函数；维持 2026-12-11 定的“内建类型上的方法只来自 std 的两个模块”）、
  invoke 约定 / `operator()`（维持第 6 节的结论：看不出调了什么）、具名中缀（`v dot w`，同一天先定了加、又定不加；照旧写 `dot(v, w)` 或 `v.dot(w)`）。

## 7. 枚举和带标签的联合

```zig
pub const Color = enum(u8) { red, green, blue };

pub const Shape = union(enum) {
    circle: f32,
    rect: Vec2,
    none,
};

fn area(s: Shape) f32 {
    return switch (s) {
        .circle => |r| 3.14159 * r * r,
        .rect => |r| r.x * r.y,
        .none => 0,
    };
}
```

```c
typedef enum geo_Color : uint8_t { geo_Color_red, geo_Color_green, geo_Color_blue } geo_Color;

typedef enum geo_Shape_Tag : uint8_t { geo_Shape_circle, geo_Shape_rect, geo_Shape_none } geo_Shape_Tag;
typedef struct geo_Shape {
    geo_Shape_Tag tag;
    union { float circle; geo_Vec2 rect; };
} geo_Shape;

static float geo_area(geo_Shape s) {
    float t1;
    switch (s.tag) {
    case geo_Shape_circle: { float r = s.circle; t1 = 3.14159f * r * r; break; }
    case geo_Shape_rect: { geo_Vec2 r = s.rect; t1 = r.x * r.y; break; }
    case geo_Shape_none: t1 = 0; break;
    }
    return t1;
}
```

- `switch` 必须穷尽（编译期查），没有贯穿；区间分支写在 `in` 后面：`in [1..5] =>` → `case 1 ... 5:`（clang 的扩展；端点读法同第 11 节，`in (..0) =>` 是负数）。IR 要点：穷尽过的 `switch` 的默认分支是 `unreachable`（debug 档 panic）。
- 守卫、嵌套模式、元组（用户 2026-12-09 按建议加）：

  ```zig
  const label = switch (s) {
      .circle => |r| if (r > 10) "大圆" else "小圆",            // 分支里照旧能写 if
      .rect => |.{ .x, .y }| where (x == y) "正方形",            // 守卫：不满足就落到下一个分支
      .rect => "长方形",
      .none => "空",
  };
  switch (.{ a, b }) {                                           // 元组上 switch：逐个元素匹配
      .{ .none, .none } => {},
      .{ .some, _ } => |.{ x, _ }| use(x),
      else => {},
  }
  ```

  守卫写在捕获后面、分支体前面（`where (条件)`，和 `if (条件) 表达式` 一个样子；`where` 在这里是上下文关键字）；带守卫的分支不算穷尽，后面还得有不带守卫的同一个变体或者 `else`。
  元组上 switch：分支写 `.{ p0, p1, … }`，每个位置是 `_`、`.名字`（枚举成员、联合的变体）、编译期的常量或者整数的区间 `in [a..b]`，按顺序展开成一串 `if`；
  捕获 `|.{ x, _ }|` 按位置拿，匹配了变体的位置是它的载荷、别的是那个元素（`|*x|` 不行）。自己定的：不查组合的穷尽（组合数会爆），要有 `else` 或者全是 `_` 的分支（S021）。
  切片上也能 switch（2026-12-30 自己定的，写法同元组；命令行、词法单元、协议的一行都要）：长度和每个位置一起配，`..` 是剩下的几个（零个也行，一个分支最多一个，
  放哪儿都行），捕获里它的位置拿到的是那一段切片：

  ```zig
  switch (args) {                                                // []const []const u8
      .{} => help(),
      .{ "get", _ } => |.{ _, key }| get(key),                   // args.len == 2 && args[0] 是 "get"：key = args[1]
      .{ "run", .. } => |.{ _, rest }| run(rest),                // args.len >= 1 && …：rest = args[1..]
      .{ _, .., "--dry" } => |.{ name, _, _ }| dry(name),        // 末尾的从后面数：args[len - 1]
      else => unknown(),
  }
  ```

  等价的 C 是 `if (args.len == 2 && bs_str_eq(args.ptr[0], "get")) { key = args.ptr[1]; … }` 这样一串，长度比过了、下标不再查。全是 `_` 的分支凑齐了每个长度（`.{}` 和 `.{ _, .. }`）
  算穷尽，不然要 `else`。名字写进模式里（`.{ "get", key } =>`）报 S001、带改法。
  捕获里的解构可以套（`.pair => |.{ .a = .{ .x, .y }, .b }|`）。等价的 C 就是按顺序的 `if` / `switch`。
- 带标签的 `switch`（用户 2026-12-11 同意，同 Zig 0.14）：`sw: switch (state) { .a => { …; continue :sw .b; }, … }`——分支里 `continue :sw 值` 拿这个值再分派一次，分支走完就出去；状态机、词法、解释器的分派这样写。等价的 C：被 switch 的值放进一个变量，整个包在 `for (;;) { switch (v) { … } break; }` 里，`continue :sw x` 是 `v = x; continue;`（值编译期就知道的 `continue :sw .b` 直接进那个分支，同 C 的 `goto`、贯穿，2026-12-30——以前也回到开头再分派，指望 LLVM 穿透，分支一多它就当成几层套着的循环，把各分支的计算都提到最外面；值跑起来才知道的有四处以上时，release 档照 C 的 computed goto：基本块的地址排成表、每个 `continue :sw` 自己间接跳，CPU 按“刚跑的是哪条”各猜各的下一条，2026-12-29——WebAssembly 解释器上量的快一成半。`pc`、栈顶这些放在局部变量里、别把地址交出去，不然每条指令都要读写内存）。不带标签的 `break` / `continue` 不认它（照旧是外面的循环）；`break :sw` 跳出；捕获只按值（分派的是自己的那份，S002）。
- 联合分支捕获多个变体的值时，编译器按每种载荷类型分别检查分支体。`.circle, .square => |shape| shape.area()` 可以调用两种形状各自的 `area`。`else => |*d| d.reader()` 处理其余变体。没有载荷的项要单独处理，同一处重复的诊断只报一次。
- 被分的值编译期就知道（`switch (builtin.os)`、`switch (#type_kind(T))`、常量、联合的常量）时只查走到的那个分支，等价的 C 就是那个分支的体（第 16 节，用户 2026-12-14 要的）。
  被分的也能是类型（2026-12-28 自己定的，同 Zig；用例 `run/switch_type`）：`switch (T) { i32, u32 => …, []const u8 => …, else => … }`、`switch (#TypeOf(x)) { Position => …, else => #compile_error(…) }`，
  同一串 `if (T == i32) … else if …`；每一项是个类型，没有捕获和守卫，没有对上的又没写 `else` 报 S021。当值、当类型函数的结果都行。
- 捕获里能解构：`.rect => |.{ .x, .y }| x * y` → `case geo_Shape_rect: { float x = s.rect.x; float y = s.rect.y; t1 = x * y; break; }`。
- `|*r|` 拿载荷的指针，改的是被 switch 的变量（`switch (s.*) { .circle => |*r| r.* *= 2, … }` → `geo_Shape *t1 = s; … float *const r = &t1->circle;`）；被 switch 的不能改（`const` 的、参数、算出来的值）时 `r` 是 `*const T`，只看不拷（用户 2026-12-11 定；`if (opt) |*v|`、`if (可能出错的值) |*v| … else |e| …` 同样）。
- 字面量 `.red` 按期望的类型找：`geo_Color_red`；期望 `?Color` 时落到 `Color` 再包成可选（`return .red;`，同 Zig），期望 `!Color` 时同样落到 `Color` 再包（`return if (warm) .red else .green;`，第十三批补的）；造带载荷的：`Shape{ .circle = 2 }` → `(geo_Shape){ .tag = geo_Shape_circle, .circle = 2 }`。
- 读错变体：debug 档 `s.circle` 前查 `tag`（`BS_CHECK_TAG`）。

### 7.1 位标志

枚举前面写 `@flags`（用户 2026-12-09 定：属性放在声明前，和 `@derive` 一样；不加关键字）：每个成员是一位，值是这些位的组合：

```zig
@flags
pub const Mods = enum(u8) { shift, ctrl, alt };

fn on_key(m: Mods) void {
    if (m.ctrl and !m.shift) { … }
    const both: Mods = .{ .shift, .ctrl };
    var x = m;
    x.alt = true;
    x.shift = false;
}
```

```c
typedef uint8_t app_Mods;
enum { app_Mods_shift = 1u << 0, app_Mods_ctrl = 1u << 1, app_Mods_alt = 1u << 2 };

static void app_on_key(app_Mods m) {
    if ((m & app_Mods_ctrl) != 0 && !((m & app_Mods_shift) != 0)) { … }
    const app_Mods both = app_Mods_shift | app_Mods_ctrl;
    app_Mods x = m;
    x |= app_Mods_alt;
    x &= (app_Mods)~app_Mods_shift;
}
```

- `m.ctrl` 读一位（`bool`，`(m & app_Mods_ctrl) != 0`）、`x.alt = true` / `false` 改一位；值不是字面量时 `if (v) x |= app_Mods_alt; else x &= (app_Mods)~app_Mods_alt;`（左边不简单的先取地址）；
  经指针也行（`p.alt = true` → `*p |= app_Mods_alt`）；一位没有地址（`&m.ctrl` 报错）。
- 还能 `a | b`、`a & b`、`a ^ b`、`|=` `&=` `^=`、`==`；`~a` 只留定义了的位：`(app_Mods)(~a & 0x7)`（紧跟着又 `&` 的 `a & ~b`、`x &= ~b` 不用截：`(app_Mods)~b`）；
  `Mods{}` 和 `.{}` 是全不选（`0`）；`switch` 不收位标志（值是组合，不是一个成员）；`m as u8` 拿到整数，`x as Mods` 转回来：成员的哪种组合都行，有定义以外的位和别的枚举一样（常量是编译错误，带检查的档当场停）。
- 成员最多是标签类型的位数（`u8` 的 8 个；不写标签时按个数选 `u8` / `u16` / `u32` / `u64`），标签要是无符号的；成员不能写值（位置就是第几位，第 32 位起写 `1ull << i`）。
  C 头文件里的标志照旧是整数常量。

## 8. 指针、切片、数组、字符串

先看参数或字段要求的类型。写在类型里的 `*T` 表示指向一个 `T` 的指针，表达式 `&x` 取得变量的地址，`p.*` 访问指针指向的值。

```bsl
fn reset(n: *u32) void {
    n.* = 0;
}

fn example() u32 {
    var count: u32 = 7;
    reset(&count);
    return count; // 0
}
```

例如 `io.ListWriter{ .list = &out, .a }`。字段 `list` 要求 `*RawList(u8)`，变量 `out` 是 `RawList(u8)`，取地址让写入器更新原列表的长度、容量和数据指针。如果已有 `p: *RawList(u8)`，直接写 `.list = p`。字段 `a` 要求 `mem.Allocator`，同名变量已经是这个接口值，`.a` 就是 `.a = a`。复制接口值仍使用同一个分配器。取地址不会分配内存，也不会延长变量的寿命。

| basalt | C |
|---|---|
| `*T` / `*const T`（非空） | `T *` / `const T *` |
| `?*T`（可以为空） | `T *`（`null` 是 `nullptr`） |
| `*anyopaque` | `void *`：任何指针（`*T`、`[*]T`，2026-12-29 起后一种也行：`c.fwrite(buf.ptr, 1, n, f)`）不用写 `as` 就能给它（只能加 `const`），回去要写 `as`（第六批） |
| `[*]T`（多元素、没有长度） | `T *` |
| `[]T` / `[]const T` | `bs_slice_T` / `bs_slice_const_T`：`struct { T *ptr; size_t len; }` |
| `[N]T` | `bs_arr_N_T`：`struct { T items[N]; }`（按值：能整个赋值、返回） |
| `[_]T{ a, b, c }` | 长度是元素的个数（`[3]T`）；`_` 只在数组字面量里用（自己定的，同 Zig） |
| `"abc"` | `BS_STR("abc")` → `(bs_slice_const_u8){ (const uint8_t *)"abc", 3 }` |
| `[:0]const u8`（C 字符串） | `const char *` 加长度（`ptr[len]` 是 0，长度不算它） |
| `[*:0]const u8` | `const char *`（以 0 结尾、没有长度） |

编译期拼接（用户 2026-12-11 同意，同 Zig）：`a ++ b` 拼字符串、同样元素类型的数组，两边都要编译期就知道，结果是常量（只读数据）：
`const banner = greeting ++ "!";`、`const all = lows ++ [_]u32{ 3, 4, 5 };`。编译期跑出来的切片（`[]const T`）和它切出来的一段也能拼，结果是 `[]const T`、指着只读数据（2026-12-26：`base ++ comptime css(.{ … })`，或者一个 `comptime` 管整个式子：`comptime base ++ css(.{ … })`）。
两个**数组**（不是切片）的值跑起来才知道也能拼：几个元素是编译时就定的，不用分配，`hand ++ board` 就是两次 `memcpy` 写进结果里（同 Zig；2027-01-01 自己定的，用例 `run/join_arrays`）；一边写 `.{ … }` 的照另一边装的类型落。切片、文字运行时拼要分配，写 `fmt.alloc_print` / `List`（看得出在哪里分配）。
收 `fmt.Interp` 的地方（`io.println`、`w.print`、`fmt.alloc_print`）几段插值字符串也能用 `++` 接，一行写不下时拆开写（2026-12-29 自己定的）：`io.println($"{n} files, " ++ $"{size} bytes")`。
不拼、不分配：一段接一段直接写出去，洞从左到右各算一次；段里还能是 `(if (c) $"…" else "")`。
编译期跑的代码里（`comptime { … }`、类型函数；2026-12-21 自己定的：ORM 按属性里的前缀造列名要它）两边是字符串就行，检查时还不是常量也可以（属性里的值、
块里的变量）：交给编译期的解释器拼，结果照样能放进常量表。
自己定的：不做 Zig 的 `**`（重复）——和 C 互通里的 `**T`（指针的指针）抢记号，Zig 要在类型里把它拆开；重复用编译期的循环、`#zero`、`#splat`。

倒数下标（用户 2026-12-11 定，同 C#）：下标和切片的一头写 `^n` 是从末尾数，就是 `长度 - n`：`xs[^1]`（最后一个）、`xs[1..^1]`（去掉头尾）、`xs[^2..]`。
只用在数组和切片上（`[*]T` 没有长度）；`xs` 不是变量（调了函数）时先存进临时变量、只算一次；常量的 `n` 比数组长时编译期报 S007，运行时 debug 档查（`index ^1 is out of bounds for length 0`：`n` 比长度大说的是下标越界，不是减法溢出）。
别的地方写 `^n` 是 S002（`^` 在两个值之间照旧是按位异或）。

以 0 结尾的（第五批做了；自己定的：结束符只认 0，就是 C 的字符串，`[*:1]u8` 报 P001）：`[*:0]T` / `[:0]T` 和 `[*]T` / `[]T` 表示一样，
去掉结束符、加 `const` 不用写 `as`，加上结束符要写 `as`（`p as [*:0]u8`、`s as [:0]const u8`，自己保证那里是 0）；
`[:0]T` 的 `.ptr` 是 `[*:0]T`；字符串字面量本来就以 0 结尾，能直接给 `[:0]const u8` 和 `[*:0]const u8`；
正好 N 个字节的也能直接给 `[N]u8`（文件头的 `magic: [2]u8 = "BM"`，同 C；多了少了都报错；2026-12-27 自己定的），别处要数组写 `"PK".*`。

```zig
fn sum(xs: []const i32) i64 {
    var total: i64 = 0;
    for x in xs { total += x; }
    return total;
}

fn demo() void {
    var a: [4]i32 = .{ 1, 2, 3, 4 };
    const s = sum(a[1..3]);          // 切片
    a[0] = 9;
    const name: []const u8 = "basalt";
    const first = name[0];
}
```

```c
static int64_t geo_sum(bs_slice_const_i32 xs) {
    int64_t total = 0;
    for (size_t i = 0; i < xs.len; i++) {
        int32_t x = xs.ptr[i];
        total += x;
    }
    return total;
}

static void geo_demo(void) {
    bs_arr_4_i32 a = { { 1, 2, 3, 4 } };
    const int64_t s = geo_sum(BS_SLICE(bs_slice_const_i32, a.items, 4, 1, 3)); /* 查 1 <= 3 <= 4 */
    a.items[BS_CHECK_INDEX(0, 4)] = 9;
    const bs_slice_const_u8 name = BS_STR("basalt");
    const uint8_t first = name.ptr[BS_CHECK_INDEX(0, name.len)];
}
```

- 切片的类型按元素生成一次（`bs_slice_geo_Vec2`），基本类型的运行时里都有。
- `[]const u8` 的 `==` 比内容：`a == b` → `bs_str_eq(a, b)`。
- **内建类型上的方法**（第十五批，用户 2026-12-11 定）：`s.trim()`、`line.split(",")`、`xs.contains(x)`、`xs.sort()` 就是调 std 里的函数，
  接收者当第一个实参——`std.core.str` 的 `trim(s)`、`std.core.slice` 的 `contains(xs, x)`；等价的 C 是一次普通的调用。方法只来自 std 固定的
  两个模块（用户不能往里加）：字节的切片（`[]u8`、`[]const u8`、字符串字面量）先找 `str` 再找 `slice`，别的切片找 `slice`；数组（变量这样的位置）
  和指向数组的指针当成整个数组的切片（`xs.sort()` 原地排 `[5]i32`）；写着的 `.{ a, b }` 里是同一种类型的也照数组找（`.{ xs, ys }.concat(a)`，2026-12-28）。同名时 `str` 的优先（`s.contains("ab")` 找一段，找一个字节写
  `s.index_of_byte('a')`：字符字面量是没定类型的整数，不靠它分）。它们由 `std.core` 的 index.bsl 转出：程序 import 了任何一个 `std.core` 的模块就在（一个都没有时报 S012 并提示 import `std.core.str`，同插值字符串要 `std.core.fmt`；
  自己定的：不为它们每个程序都多读一串模块——读 `text/str.bsl` 连带各层的 index.bsl，会把 Unicode 的表、容器都读进来）。
  `str`：`trim` / `trim_start` / `trim_end`（不写去掉什么是空白，`s.trim_end("/")` 去掉末尾的 `/`）、`starts_with` / `ends_with` / `strip_prefix` / `strip_suffix`、`index_of` /
  `index_of_byte` / `last_index_of` / `contains` / `count`、`split`（迭代器）/ `lines` / `split_once` / `before`（第一个分隔符前面的，没有就是整个）、要分配的 `to_lower_ascii` / `to_upper_ascii` /
  `replace` / `repeat`（收分配器），正则 `s.matches(&re)` / `s.has_match(&re)` / `s.find(&re)`（`std.core.regex` 编好的）；`slice`：`contains` / `index_of` / `last_index_of` / `count` / `eql`、按条件的 `find`（第一个 `f` 说是的，没有是 `null`）/ `index_where` / `any` / `all` / `count_where`、`reverse` / `fill` /
  `swap`、`min` / `max` / `sum`、`sort`（原地、不稳定、不分配：快排 + 太深时换堆排序，最坏 n log n）/ `sort_by(less)`（`less` 能用外面的变量） / `sort_stable(a, less)`（归并，要缓冲）、
  `is_sorted` / `binary_search` / `lower_bound` / `upper_bound` / `partition_point`（按条件二分：`log.partition_point(|x| => x.time < from)`；2026-12-29），几段字符串的 `parts.join(a, sep)`（以前的 `str.join(a, sep, parts)` 分配器在前、当不了方法，挪过来了）。
  **数的方法**（2026-12-13 方法写法盘点时加的，自己定的）：整数、浮点、十进制的值（定了类型的；字面量先写 `as`）找 `std.core.math.num`：`x.clamp(lo, hi)`、`x.abs()`、`x.min(y)` / `x.max(y)`、`x.sign()`，浮点和十进制的 `x.round_to(2)`（留两位小数，一半的远离 0；负的往左数），十进制的 `x.floor_to(2)`、`x.ceil_to(2)`（往下、往上，按数轴的方向；2026-12-31），浮点的 `a.lerp(b, t)`、`x.is_nan()`、`x.is_finite()`，无符号整数的 `x.next_multiple_of(m)`（往上取到倍数，同 Rust）。整数方法 `div_ceil` / `div_floor` / `div_trunc` 指定取整方向，`div_exact` 只在有可表示的精确商时返回值，否则为 `null`，`is_multiple_of` 检查整除。位掩码与 `@flags` 用 `has_any` / `has_all`，空掩码分别是 `false` / `true`。另有 `checked_add` / `checked_sub` / `checked_mul` / `checked_div`（除以 0、装不下的是 `null`；十进制也收）、`rotate_left` / `rotate_right`、`count_ones` / `leading_zeros` / `trailing_zeros`、`reverse_bits` / `swap_bytes`、无符号的 `is_power_of_two` / `next_power_of_two`。来路不明的数收窄：`x.checked_cast(T)` 放不下是 `null`，`x.saturate(T)` 停在两头；两个都收浮点（前者只收正好是整数的，后者去掉小数部分、NaN 是 0），调试档不停；`checked_cast` 的 `T` 也可以是十进制（`v.checked_cast(d64)`：`as d64` 装不下时停下来，2026-12-29）。别的包里按模块写时是 `import std.core.num;`（std.core 导出的名字，不是文件夹里的 `std.core.math.num`）。可选、错误联合不加方法：`?.` / `orelse` / `.!` / `catch` 就是它们的写法。
- 原样字符串 `r"C:\dir\n.txt"`：不认转义，等价的 C 里把反斜杠写成转义：`BS_STR("C:\\dir\\n.txt")`。
- 多行字符串（Zig 的写法）：每行 `\\` 开头、不认转义，行之间是 `\n`，最后一行后面没有（要带洞的，那一行写 `$\\`，第 15 节）：

```zig
const usage =
    \\用法：basalt <命令>
    \\  build   编译
    \\  run     编译并运行
;
```

```c
static const bs_slice_const_u8 app_usage = BS_STR("用法：basalt <命令>\n  build   编译\n  run     编译并运行");
```

## 9. 空值和多种结果

### 9.1 可空类型 `?T`

```zig
fn find(xs: []const i32, want: i32) ?usize {
    for x, i in xs, [0..) {
        if (x == want) return i;
    }
    return null;
}

fn use(xs: []const i32) usize {
    if (find(xs, 7)) |at| return at;
    const k = find(xs, 9) ?? 0;
    return k;
}
```

```c
static bs_opt_usize geo_find(bs_slice_const_i32 xs, int32_t want) {
    for (size_t i = 0; i < xs.len; i++) {
        int32_t x = xs.ptr[i];
        if (x == want) return (bs_opt_usize){ .has = true, .value = i };
    }
    return (bs_opt_usize){ 0 };
}

static size_t geo_use(bs_slice_const_i32 xs) {
    bs_opt_usize t1 = geo_find(xs, 7);
    if (t1.has) { size_t at = t1.value; return at; }
    bs_opt_usize t2 = geo_find(xs, 9);
    const size_t k = t2.has ? t2.value : 0;
    return k;
}
```

- `?T`（不是指针的）→ `bs_opt_T { bool has; T value; }`；`?*T` 就是可以为空的指针。`T | null` 就是 `?T`。
- **`a ?? b`**：`a` 没有值时取 `b`，`a` 只算一次。`b` 可以是值、同样的 `?T`（有一支写着 `null` 的也是：`a ?? if (c) v else null`，结果还是 `?T`），或者离开语句：`?? return`、`?? return null`、`?? continue`、`?? break`、`?? { …; return; }`。取地址 `&(a ?? return)`：`a` 是放得住的位置（变量、字段、元素）、右边离开时，指着 `a` 里面的那个值，不是拷贝（2026-12-26 自己定的：以前指着临时的一份，存下来就悬空了）；右边是值的照旧是一份只读的临时值。
- **捕获**：`if (x) |v| … else …`、`while (next()) |v| …`，`|*v|` 拿指针改原值（`if (v is .circle) |*c|` 也是，2026-12-29：以前收下了 `*` 却照旧给拷贝）。
  `x` 只算一次：`if (xs[next()]) |*v|`、`switch (f().*) { .a => |*x| … }`、`for *x in f()` 里的函数只调一回（2026-12-29：以前调两回、`for` 的每走一格调一回，用例 `run/once`）。
- **判空以后缩小**：判过 `x != null`（或 `x == null` 的分支离开了）以后，`x` 就当 `T` 用。`try #expect(x != null)` 过了以后也是（没过就带着错误出去了；2026-12-31 自己定的，`x.!` 照样能写、不说多余）。写在 `!( … )` 里的反过来算（`if (!(p != null and p.on)) return;` 以后 `p` 非空，2026-12-26）。存了非空的值以后也是（`x = make();` 以后 `x` 当 `T` 用，字段路径 `a.next = b;` 一样；同 TypeScript，2026-12-26 自己定的），到下次可能存空的为止。`defer` 的体里用判过空的 `var`，取的时候再查一次——它到离开时才跑，那时可能又是空的（以前不查，直接崩）。`const`、形参和 `var` 都行，`and`、`or` 两边也算。`var` 赋了可能为空的值以后失效，循环里赋过的进循环前就失效；`while` 的条件判过空的，循环体里到给它赋值之前都算判过（条件每一轮重新判；步进语句 `: (…)` 不算，用户 2026-12-17 定）；对它取过地址、闭包里给它赋值、或经闭包读外层的 `var`，不缩小。
  **`if`、`switch`、`while` 走完以后接着算数**（同 TypeScript 的合并，2026-12-28 自己定的）：每条走得下来的路上都不是空的，后面就当非空用——`if (p == null) { p = make(); } p.n`、
  `if (p == null or !p.fits(n)) p = blank();`、`switch` 的每一支都存了值、`while (p == null) p = next();`（里面没有 `break`）。有一条路上可能还是空的（又赋了 `null`、那支里有 `defer`、带标签的 `switch` 半路 `break` 出来）就不算。
  借此补了两处漏报：判过空的那支里又设成空、另一支离开了的，以前后面还当非空用；带标签的 `switch` 跳回来时，别的分支里赋过的以前没有作废。
  **字段路径也缩小**（用户 2026-12-25 定，取代“字段不缩小”；同 TypeScript 对属性路径的做法）：判过 `b.inner != null`（或者 `== null` 的分支离开了）以后，`b.inner` 读起来就是里面的值，
  `if (p.report != null and p.report.errors.len != 0)`、`if (f.lang != null) f.lang.inlays()` 都不用再写 `.!`。路径是从一个局部变量（参数、`self`）起一路取字段，中间能经指针、
  能经已经判过的那一段；有调用、下标的不算（每次算出来的不一定是同一个）。给这条路径、它的前面一段或者根上的变量赋过值（`b.count = …`、`b.* = …`）以后失效，循环里赋过的进循环前就失效；给旁边的字段、它里面的字段、下标的元素赋值不碍它（`b.n = 3`、`b.inner.x = 1`；同 TypeScript，2026-12-28，以前同一个变量底下的都作废）。
  要可空值本身的写法照旧：`== null`、`??`、`?.`、`.!`、捕获、赋值的左边、`&b.inner`。
  **和 TypeScript 不一样的一处**（自己定的）：TypeScript 判完以后一直信到底，中间的调用把它改掉了也不管。我们只在根是 `const` 的值、一路没经过指针时才直接当里面的值（那里的字段变不了）；
  经指针的、根是 `var` 的，判完到用之间可能被方法、别名改掉，检查器看不全——取的时候查一下，等于替你写了 `.!`（没有值就停、打出位置，各档都查），只省手写、不放松检查。
  **对以前的代码不兼容的一处**：判过的字段拿去填没写类型的地方（`.{ .f = p.on_command }`、`const y = b.count`），得到的是里面的类型、不再是 `?T`（局部变量缩小一直是这样），
  后面再把它当可空的用（`if (x.f) |f| …`）会报“这里要一个可空的”。改法是判的时候就起个名字：`if (p.on_command) |run| … .{ .f = run }`（新旧编译器都认）。
  发这一版以前查过：selfhost、std、ORM 没有这种写法，界面库两处、已改。
  这些路径上多余的 `.!` 报 S116（警告，同局部变量的；`basalt fix --only=S116` 能去掉）。`&b.inner.!`、`&x.!` 不算多余：那是取里面那个值的地址。
  头一版只是提示级：那时的种子不认这个缩小，selfhost、std 里的 `.!` 去不得；种子换成 seed-2026-12-25 以后升成警告，仓库里约 110 处、界面库 105 处、ORM 2 处一次清掉。
  路径可以经过联合的变体（`n.data.leaf.next != null` 以后 `n.data.leaf.next` 是里面的值；2026-12-25，变体对不对由取它的那次检查管）。最后一步是解引用的也算（`slot.* != null` 以后的 `slot.*`，2026-12-28）。
  合并来的（上面 `if` 走完以后那条）、给旁边的字段赋过值还留着的、`slot.*.!`，多余的 `.!` 一样报 S116（换成 seed-2026-12-28 以后放开的，编译器、标准库、界面库里的一次清掉）。
  替写的那次检查没过时说的是 “a value that was checked for null is null now (it was changed after the check)”（代码里没有 `.!`，不说 unwrapped；2026-12-25，`hir.OptValue.narrowed`）。
  **条件先起了名字的也算**（同 TypeScript 4.4，2026-12-30 自己定的）：`const is_dir = e != null and e.mode == 0o40000;` 以后 `if (is_dir) e.name`、`if (!missing) …`。
  名字要是 `const`；它说的是声明那一刻，所以只认以后变不了的：`const`、形参，和它们底下没经过指针的字段（`var`、`p.next` 这种中间可能被改掉的照旧要自己取）。
  多余的 `.!` 暂时不报（现在的种子不认，换了种子放开）。用例 `run/named_conditions`、`sema/named_conditions`。
  取地址不算读：`&x` 是变量自己的地址，判过不空也按声明的类型（`*?T`；给 C 传 `&handle` 就这么写），要里面那个值的地址写 `&x.!`（`?*T` 里面的指针和它自己在同一个位置上，2026-12-24）。
- **`x is T name`**：`?T` 上判断有值并起名字，`T` 只能是它的载荷类型。
- `x == null` / `x != null` 问有没有值；指着同一种类型的指针用 `==` / `!=` 比地址，只读不只读、可空不可空都能比（`p == self.last`，`*T` 和 `?*const T`；就是 C 里比两个指针，没有值的是空指针；2026-12-11 自己定的，同 Zig：通用分配器比“这页是不是我的”要用）。
  `?T` 和 `T` 能用 `==` / `!=` 直接比：没有值就不等于任何值（`a == 5` 就是“有值，而且是 5”，`a != 5` 正好反过来，同 Zig；`T` 是数、布尔、枚举、错误、字符串）；
  两边各算一次。两边都是 `?T` 时，都没有值算相等，只有一边有就不相等（同 Rust、Swift、Kotlin、C#；自己定的）。载荷是数、布尔、枚举、指针、字符串，或者写了 `==` 的类型（`@derive(.eq)`）。
  比大小还是要先解开：没有值算大还是算小看不出来（2026-12-22 自己定的，之前要写 `(a ?? -1) == 5`）。
- **`x.!`**：确信有值时取值；没有值就停（两档都查）。
- 一支是 `null` 的 `if` 当值、又没有期望的类型时，类型是另一支的类型包成可选（用户 2026-12-11 定，同 Zig）：`const r = if (c) p else null;` 里 `r` 是 `?*T`；一支已经是 `?T`、另一支是 `T` 时结果也是 `?T`（2026-12-22 自己定的）。一支是 `&.{}` 时落到另一支的类型（`if (n == 0) &.{} else xs[0..n]`）；一支是 `.名字` 时照另一支的类型查（`if (c) .r else prev`）；两支都是时等落到有类型的地方再查（经泛型的参数传的 `xs.fill(if (c) .l else .r)`）。几支的类型不一样时合成装得下它们的那个（2026-12-26 自己定的，同 Zig 的 peer type）：`[]u8` 和 `[]const u8` 是 `[]const u8`，`*T` 和 `*const T` 是 `*const T`，同符号的整数、小数取宽的，和先后没有关系；合不成的（一个有符号一个无符号、不相干的类型）报 S002。`if`、`else if` 串、`switch` 当值、lambda 的几个 `return` 都照这一条；`switch` 有一支是 `null` 时也包成可选，字面量的分支（`0 => 0`）落到合成的类型上，一个有类型的都没有时报 S006。
  没有类型的元组字面量 `.{ … }` 里，一格正好是 `if` / `switch` 时多一条（2026-12-31 自己定的）：几支是不同的结构体（或者有的是文字、`null`）、合不成一种时，这一格的类型是 `A | B`（有 `null` 的是 `A | B | null`）——`div(c, .{}, .{ if (busy) Spinner{} else Icon{ .icon } })` 不用把两边各包一层 `c.el(…)`。
  只在这里：别处（`const x = if (c) A{} else B{}`）照旧报 S002，要写 `const x: A | B = …`；数字混在一起（`u32` 和 `f64`）多半是写错了，元组里也照旧报。收元组的泛型函数看 `#type_kind(T) == .union_`、按 `#tag_name(x)` 取是哪一支。
- `??` 的类型一般是左边的载荷类型；左边是 `[]T`、右边是 `[]const T`（字符串字面量）时合成 `[]const T`：`const name = lookup(k) ?? "unknown";`。
- 可选链 `?.`：左边没有值时整条链就是没有值（结果是可选的），每一段只算一次：

```zig
const city = user?.address?.city ?? "未知";    // user: ?*User，address: ?*Address
const n = maybe_list?.items.len;                     // ?usize
```

```c
bs_opt_bs_slice_const_u8 t3;                 /* 整条链的结果 */
if (user != nullptr) {
    app_Address *t1 = user->address;         /* 每一段只算一次 */
    bs_opt_bs_slice_const_u8 t2;
    if (t1 != nullptr) {
        t2 = (bs_opt_bs_slice_const_u8){ .has = true, .value = t1->city };
    } else {
        t2 = (bs_opt_bs_slice_const_u8){ 0 };
    }
    t3 = t2;
} else {
    t3 = (bs_opt_bs_slice_const_u8){ 0 };
}
const bs_slice_const_u8 city = t3.has ? t3.value : BS_STR("未知");
```

- 链的末尾本来就是可选的就不再包一层（`user?.address` 是 `?*Address`，不是 `??*Address`）；末尾是不返回值的调用（`w?.flush()`）时整条是一句语句。

### 9.2 用 `|` 列出几种结果

函数要返回几种不同类型的值时，在签名里用 `|` 列出来；每次只返回其中一种。

```zig
const Result = u32 | bool | null;

fn read(mode: u32) Result {
    if (mode == 0) return 7;
    if (mode == 1) return true;
    return null;
}

fn show(v: Result) u32 {
    return switch (v) {
        u32 n => n,
        bool ok => if (ok) 8 else 0,
        null => 10,
    };
}
```

- `switch` 用 `类型 名字 => …` 绑定该分支的值，不用时可以省略名字。遗漏分支报 S021，写了 `else` 才接收其余情况。被检查的调用只执行一次。
- `parse(s) is error.no_time`：`!T` 出了错、而且就是这个错误（2026-12-28 自己定的）；没出错、别的错误都是 false，只算一次。`is not` 反过来。
  要值的照旧 `if (x) |v| … else |err| …`（写明是 `!void` 的没有值可捕获；泛型里 `T` 正好是 `void` 的能写，`v` 就是个 `void`，2026-12-30）；测试里写 `#expect_error(error.x, e)`，失败时说得出拿到的是什么。
- `if (v is T)` 按运行时标签判断，`if (v is T name)` 顺便取值；对不可变的局部变量和参数缩小类型。`is not` 也缩小（剩下的只有一种就当它用）；缩小以后再问 `is`、和 `null` 比，问的还是整个联合（2026-12-26）。`union(enum)` 上写 `v is .名字 x`；`?U` 上也直接这样问（2026-12-26 自己定的）：没有值的不是，判过的局部变量后面当有值的用，不必先 `v != null and`。反过来是 `v is not T`、`v is not .名字`，就是 `!(v is …)`，后面不能取名字（自己定的）。
  条件用 `and` 串着时每一段都能取名字，在它后面的几段和 then 里看得见（2026-12-22 自己定的，同 Rust 的 let 链）：`if (ready and s is .box b and b.w > 0) …`、`while (it.next() is Item x and x.ok) …`，`if` 当值也行；
  走到那一段才算 `s`、才赋 `b`。条件以外的 `and` 串也行（2026-12-25），名字只在它后面的几段看得见：`const over = hit is .edge k and k == i;`。
  单独一个、`or` 的一边、后面没有 `and` 的取不了名字（没有地方能用它，S002）。用例 `run/is_chain`。
- 类型别名展开后各项必须不同，顺序不影响类型。已定类型的值按该类型装入，没有这一种、又只有一种是不写 `as` 就能过去的（`u32` 给 `i64 | []const u8`、`[]u8` 给它）就落在那种上（2026-12-30）；几种都比得了、哈希得了的，直接能 `==`、能 `#hash`（当 `HashMap` 的键），同元组：是同一种、内容一样才相等（没有名字，没处写 `@derive`）；整数等字面量不能在多个候选里猜，返回 `u8 | u32` 时写 `return 7 as u8;`；没有整数的那种时 `0` 落在唯一的浮点上（`f64 | Fault`）。`x catch y`、`x ?? y` 的左边正是其中一种时，两边都照要的装（`return parse_float(f64, s) catch Fault.value;`，2026-12-30）。`.名字`、`.{ … }` 只有一个成员认得时（枚举有这个成员、联合有这个变体、结构体有这些字段）就落到它上面，几个都认得的要写明（2026-12-22，自己定的：参数写 `Color | Gradient` 时还能直接交 `._accent`；用例 `run/choice_literal`）。值表达式里的 `a | b` 仍是按位或。
- 自己定用带标签联合表示：普通类型按类型键排序，`null` 放最后、没有载荷。内部标签不作为跨语言 ABI。

## 10. 错误

照 Zig：错误是返回值，每个可能出错的调用在原地写明怎么办。没有异常展开，没有 `throw`，错误不带数据（用户 2026-12-16 定；取舍标准是语法优雅，不是字数少）。

```zig
fn load(a: mem.Allocator, path: []const u8) !Model {
    var m = try Model.init(a);
    errdefer m.deinit(a);                    // 出错离开才释放，成功则交给调用方
    if (path.len == 0) return error.not_found;
    try m.read(path);
    return m;
}

fn start(a: mem.Allocator, path: []const u8) !void {
    var m = load(a, path) catch |e| switch (e) {
        error.not_found => return,
        else => return e,
    };
    defer m.deinit(a);
    run(&m);
}
```

```c
bs_res_app_Config t2 = app_parse(text);
if (t2.err) { BS_ERR_TRACE(); return (bs_res_app_Config){ .err = t2.err }; }
/* BS_ERR_TRACE：把 .bsl 的文件和行记进线程局部的环形缓冲；release 档也记（只在出错的路上走，函数标成冷的） */
```

- **错误** 写 `error.名字`，随写随有，不用声明；不带载荷，要细节写进调用方给的诊断结构体。全程序一张表里的编号（`uint16_t`，0 是没错）。没有错误集：签名里不列会出哪几种（`E!T`、`error{…}`、`T | !E` 都删了，用户 2026-12-16 定）。
- **`!T`**：要么是 `T`，要么是一个错误 → `bs_res_T { T value; bs_err err; }`；`!void` → `bs_err`。又可能出错又可能没有值写 `!?T`（先 `try`，再 `??`）；`?!T` 编译报错。一个“错误值”本身的类型写 `anyerror`（字段、参数；用户 2026-12-16 定保留）。
- **`!noreturn`**：只会失败的函数（记下说明、报一个错的助手，同 Zig；2026-12-28 自己定的）。`try self.fail(…)` 以后走不到，能放在要值的地方；
  `return self.fail(…)` 在返回任何 `!T` 的函数里都行；`self.fail(…) catch 0` 就是右边的值。布局同 `!void`。
- **`try f()`**：出错就把错误交给调用方。**`catch |e| …`**、`if (f()) |v| … else |e| …`：就地处理。对不会出错的值写 `try` / `catch` / `.!` 报 S002、带删掉它的改法。
- **用不着 `!` 的**：推得出一种错误都不会出（只分配，分配失败直接停，std.md 第 0.1 节）却返回 `!T` 的函数报 S117 警告、带删掉 `!` 的改法（`basalt fix --only=S117`；种类按第 10.3 节推）。不报的：当值用到的（函数指针、`Fn`、接口表，签名要对得上）、和接口方法同名的方法、`extern` / `export`、`main`、测试、生成器、有 `errdefer` 的、按平台各写一份的（`x.windows.bsl` 和它的兄弟，签名要一样）、有编译期就知道走不到的分支的（`if (builtin.os == …)` 的另一支，别的目标上可能出错），以及调到的还会出错的函数（按不动点传）。
- **`void` 函数里 `return f();`**：`f()` 也是 `void` 时可以（先算它再返回，同 Zig、C++；自己定的：`!` 去掉以后 `return self.error_at(…)` 这样的写法照样成立）。
- **结果必须处理**：`f();` 和 `_ = f();` 都报 S002。只丢成功值写 `_ = try f();`，明确忽略 `!void` 的错误写 `f() catch {};`。
- **`x catch y`**：出错时取 `y`。`y` 可以是值（`f() catch 0`），也可以是离开语句（`catch return`），和 `??` 一个规矩、同 Zig（用户 2026-12-17 定）；`x catch null` 得到 `?T`。
- **`switch` 错误**：种类按函数推断（第 10.3 节）。推得出时分支齐了可以不写 `else`，写了不可能出现的名字报错；推不出的必须写 `else`。
- **`x.!`**：出错就停（用户 2026-12-11 定，同 Swift 的 `try!`）：所有档都查，先打错误返回追踪，再打 `'.!' got error.名字`、位置和调用栈，退出码 101。分配失败这种在这里处理不了、也不该往上交的用它。和 `catch #unreachable` 不同：那是“不会出错”，release 档不查。
- **`defer` / `errdefer`**（照 Zig；不要 `finally`，也不要 `try (… using …)`）：离开所在块时倒着做，`errdefer` 只在出错返回时做；里面不许 `return`、`break`。`errdefer |e| log.err($"…: {#error_name(e)}");` 拿到是哪个错误（2026-12-31 自己定的，同 Zig；用例 `run/errdefer_capture`）——出错返回以前写进一个藏着的变量，`e` 就是它。
- `#error_name(e)` 取错误的名字；`#error_code(e)` 是它在全程序里的编号（`u16`，同 C 那边生成的 `BS_ERR_名字`，给 C 的钩子、日志用；自己定的）。错误名全程序编号（按名字排，从 1 起），生成在 `bs_errors.h`。
- `main` 可以返回 `u8`（退出码）、`!void`、`!u8`：返回了错误时打出错误名和错误返回追踪（第 10.2 节），退出码 1。测试里用 `#expect_error(error.missing, read())`。
- 跨边界（用户 2026-12-16 定）：导出给 C 的函数（`export fn`）不能返回错误，函数里自己 `catch`，转成返回码或出参；任务池不在任务边界拦 panic，整个进程结束，要能接住的失败返回错误。
- 对外传输时由服务显式映射业务标识（例如邮箱冲突映射为 HTTP 409 和稳定标识 `account.email-taken`），不要把错误编号或名字当协议。

### 10.1 清理：`defer` / `errdefer` 按作用域，回调只留给临界区

通用的清理照 Zig，写在取得资源的下一句（用户 2026-12-17 定）：`defer` 在离开所在块时做，`errdefer` 只在出错返回时做（成功时资源交给调用方）。同一块里的几条倒着做。中途就要放掉的（锁住的一小段），抽成一个函数、在里面 `defer`。

```zig
fn load(io: Io, a: mem.Allocator, path: []const u8) ![]Item {
    const f = try io.open(path, .{});
    defer io.close(f);
    var list = List(Item).init(a);
    errdefer list.deinit(); // 出错时放；成功时交给返回值
    try read_items(io, f, &list);
    return list.to_owned_slice();
}
```

进入和离开之间本身有含义的（锁住的临界区、读写锁的读段和写段）用同步回调。库先取得锁，同步调用一次，再解锁。回调里的 `return` 只结束回调。不能把保护中的数据指针留到回调之后使用。

```zig
var counter = sync.Locked(u32){ .value = 9 };
counter.with_lock(|count| => {
    if (count.* >= 10) {
        return;
    }
    count.* += 1;
});

mutex.with_lock(|| => { update(); });
counter.with_lock(|_| => { record_visit(); });
```

`||` 表示没有回调参数，`|_|` 表示收到一个参数但不用它。读写分别用 `RwLocked(T).with_read` 和 `with_write`。回调不能跳到外层循环。需要影响外层流程时，先保存结果，解锁后再判断。

具体例子见 [锁的用例](../tests/cases/run/paired_locks.bsl) 和 [资源的用例](../tests/cases/run/paired_resources.bsl)。

### 10.2 错误返回追踪

首次返回错误时记录起点（各档都记，release 档也是：用户 2026-12-21 定）。直接写 `return load();`、返回之前保存的联合，或在 `catch` 里改成另一种错误时，编译器在实际失败的路径追加当前位置。完整结果只计算一次。成功和 `null` 不追加记录。强制尾调用 `#tail` 不保留当前调用帧。

入口可写 `pub fn main() !void`，成功时退出码为 0；写 `pub fn main() u8` 或 `!u8` 时返回值就是退出码（用户 2026-12-26 定，同 Zig；`defer` 照常跑完）。错误到达入口时打印最终错误名并返回退出码 1。还会按从内到外的顺序打印文件、行号和函数名。中途处理完的错误不输出：更早处理掉的、出错以后跑的 `defer` / `errdefer` 里处理掉的都不混进来（[用例](../tests/cases/run/error_trace_cleanup.bsl)）；函数算出来的错误（`return os_error(code)`）从交出去的那一行记起。见 [四层转交和映射](../tests/cases/run/error_chain.bsl) 与 [运行时测试](../tests/cases/run/error_trace.bsl)。

普通回调也按返回顺序记录。比如 `run(|| => allocate()) catch return error.unavailable`，分配失败后，lambda 把结果交给 `run`，`run` 返回给 `serve`，后者把错误改成 `unavailable`。不需要各层调用日志函数。输出中的 `serve.l1` 是 `serve` 内的第一个 lambda，两个位置可以在同一行。见[回调转交与就地恢复](../tests/codegen/error_callback.bsl)。

```text
error.unavailable
  error_callback.bsl:6  allocate
  error_callback.bsl:21  serve.l1
  error_callback.bsl:10  run
  error_callback.bsl:21  serve
  error_callback.bsl:26  main
```

`try` 和 `catch |err| return err` 追加转交位置。`main` 返回错误、测试报告未处理的错误或者 `.!` 解包失败时打印路径。

```zig
fn load(a: mem.Allocator, path: []const u8) !Config {
    const text = try fs.read_all(a, path);
    return parse(text);
}
```

```c
bs_res_app_Config t2 = app_parse(text);
if (t2.err) { BS_ERR_TRACE(); return (bs_res_app_Config){ .err = t2.err }; }
/* BS_ERR_TRACE：把 .bsl 的文件和行（编译器直接填）记进线程局部的环形缓冲；release 档也记（只在出错的路上走，函数标成冷的） */
```

```
error.bad_digit
  config.bsl:31  parse
  config.bsl:12  load
  main.bsl:8     main
```

- 宿主端的 `std/diag/runtime/trace.bsl` 每个线程保留最近 32 处，超过时报告省略数量。`return error.x` 从头记录，`catch |err| return err` 往上追加。`catch` 自身不修改记录。每个测试、每次模糊测试输入前重置。输出回调中嵌套的错误报告不会覆盖正在打印的路径。

### 10.3 错误种类的推断（做法自己定的）

推断只用来核对对接住的错误做的 `switch`（和文档注释里的 `@error`）：分支齐了可以不写 `else`，写了不可能出现的名字报错。运行时的表示不变，签名里也不写。

**一个函数的种类集合**，取它所有出错返回的并集：

- `return error.x`：`x`；贴进调用处的函数（收 `fmt.Interp` 的，`return diag.fail(error.x, $"…")`）交出来的照它自己的 `return` 算；
- `try g()`、`return g()`，或接住 `g()` 的错误原样返回：`g` 的集合；
- `catch` 里换成 `return error.y`：只算 `y`；
- 别的来源一律是“任意”：函数指针、接口方法、`Fn` 值、C 函数、存进变量或字段再返回的错误、类型是 `anyerror` 的参数。

互相递归的函数一起求不动点。泛型按实例分别算。集合里只要有“任意”，整个就是“任意”。集合是空的（推得出一种都不会出）就是 S117 报的“用不着 `!`”。

**实现上**：函数体全部查完以后，在 HIR 上求不动点，再回头核对记下来的 `switch`；不能在语法树上猜，`return x` 带不带错误要看类型。漏掉一个来源会让没有 `else` 的 `switch` 在运行时走到不可达分支，所以默认是“任意”，认得出的才收窄；不可达分支在各档都停下来报错。

**必须仍然要求 `else` 的反例**（[用例](../tests/cases/sema/error_switch.bsl)，实现在 [errsets.bsl](../selfhost/front/sema/errsets.bsl)）：

- 经函数指针、接口方法调来的错误；
- `var last = error.a; … return last;`；
- `catch |err| return err;` 里的 `err` 来自“任意”的调用；
- 递归链上有一个函数是“任意”；
- `errdefer` 不改变返回的错误，不能因为它多算或少算。

## 11. 控制流

条件和分派对象统一加圆括号，写 `if (ready) { … } else { … }`、`while (i < n) { … }`、`switch (value) { … }`。循环体用花括号，变量写在数据源前，例如 `for item in items { … }` 和 `for item, i in items, [0..) { … }`。
数据源能直接写写明类型的数组字面量：`for name in [_][]const u8{ "a", "b" } { … }`（自己定的，2026-12-23：数组类型后面的 `{` 不会是循环体，
同 Go 的 `range []int{ … }`；以前报三条看不出原因的错）；`for s in Bits{ .left = b } { … }` 也行（2027-01-01：循环体开头写不出 `.名字 =`），空的 `for x in Count{} { … }`、`for x in Made{}.iter() { … }` 也行（后面紧接着循环体或者点）。
别的 `T{ … }`（按位置的）里的 `{` 还是循环体，要放进圆括号。

区间只写在 `in` 后面（用户 2026-12-17 定）：`for i in`、成员测试（`in` / `not in`、`∈` / `∉`）和 `switch` 的区间分支（`in [1..5] =>`），都按两端各自的括号读：方括号包含端点，圆括号排除端点。不带括号的 `lo..hi` 只是切片的下标。

| 区间 | 逐个遍历的整数 |
|---|---|
| `(1..5)` | 2、3、4 |
| `[1..5)` | 1、2、3、4 |
| `(1..5]` | 2、3、4、5 |
| `[1..5]` | 1、2、3、4、5 |

`temperature in (..0)` 等价于 `temperature < 0`。缺失端必须开着，至少给一端。遍历必须有起点，省略终点时要由并排的数据源确定长度。倒着数、隔几个数是序列的事（`import std.core.seq`）：`for i in seq.range_down(0, n)`、`seq.range(0, n).step_by(3)`；区间不是值，后面不能跟方法。升序遍历空区间执行零次，包含整数上界时在最后一次迭代后停止，不回绕。切片 `xs[1..5]` 的方括号属于下标，左闭右开，取下标 1 到 4（长度就是 `hi - lo`，`xs[0..k]` 接 `xs[k..]` 拼回整段）。循环写 `for i in [1..5) { … }`，两端的括号只表示端点是否包含。两端都写着数、反了的（`for i in [10..0)`）和常量切片反了的（`"abc"[2..1]`）编译期报（S007，2026-12-28 自己定的）；倒着走写 `for k in [0..9] { const i = 10 - k; … }`。
以前的 `for i in 1..5`、`1..=5`、`1..` 和元组分支的 `a...b` 去掉了（用户 2026-12-17 定，取代 12-16 的不带括号的写法），写成 `[1..5)`、`[1..5]`、`[1..)`、`in [a..b]`。

```zig
const sign: i32 = if (x < 0) -1 else 1;      // if 是表达式（两支都是字面量：要写类型）

var i: usize = 0;
while (i < n) : (i += 1) { … }               // 带继续表达式

for k in [0..n) { … }                          // 区间（不包括 n）
for k in [1..n] { … }                         // 闭区间（包括 n；用户 2026-12-09 按建议加）
for x, y in xs, ys { … }                     // 几个切片一起（等长）
for x, k in xs, [0..) { … }                    // 带下标
for k in set { … }                           // 迭代器：有 next() ?T 的值、有 iter() 的容器、生成器（第 19.1 节）

outer: for row in rows {
    for cell in row {
        if (cell == 0) continue :outer;
        if (cell < 0) break :outer;
    }
}
```

```c
const int32_t sign = x < 0 ? -1 : 1;

size_t i = 0;
for (; i < n; i += 1) { … }

for (size_t k = 0; k < n; k++) { … }
BS_CHECK_SAME_LEN(xs.len, ys.len);
for (size_t i1 = 0; i1 < xs.len; i1++) { T x = xs.ptr[i1]; U y = ys.ptr[i1]; … }
for (size_t k = 0; k < xs.len; k++) { T x = xs.ptr[k]; … }

for (size_t i2 = 0; i2 < rows.len; i2++) {
    bs_slice_i32 row = rows.ptr[i2];
    for (size_t i3 = 0; i3 < row.len; i3++) {
        int32_t cell = row.ptr[i3];
        if (cell == 0) goto outer_continue;
        if (cell < 0) goto outer_break;
    }
outer_continue:;
}
outer_break:;
```

- 几个序列一起的 `for` 先查一样长（`BS_CHECK_SAME_LEN`，debug 档）；`0..` 放在哪都行、只能有一个；`|*x|` 拿元素的指针（`T *x = &xs.ptr[i];`，切片看它的 `const`，数组要是变量）。
- 带标签的 `break` / `continue` 是等价的 C 里唯一的 `goto`（同 C 程序员手写的那样）。
- 花括号跟随函数、方法、lambda、测试、条件、循环、`switch` 分支和 `comptime` 等结构。不能单独写 `{ … }`、`名字: { … }`，也不能给 `break` 附带结果。标签只用于循环和 `switch`。类型声明、接口和初始化的花括号照旧。
- 多条语句共同计算结果时，写成函数或方法并用 `return` 交出结果。回调中的 `return` 只退出当前回调。分支直接给出值时可以用表达式，需要中途结束的分支可以写多条语句，每条路径都要通过 `return`、`break`、`continue` 等退出。
- 例如调试器把命令循环写成 `run_commands`，读到输入结束返回 0，读写失败返回 1。调用方先保存退出码，再统一释放资源。

字符串 `switch`（必须有 `else`，按写的顺序比，重复的分支是编译错误）和带捕获的 `while`：

```zig
switch (cmd) {
    "build" => build(args) catch |err| return err,
    "run", "r" => run(args) catch |err| return err,
    else => return error.unknown_command,
}

while (lex.next()) |tok| { … }       // next 返回 ?Token，没有值就停
while (it) |c| : (it = c.next) { … } // 继续表达式看得见捕获（走链表，同 Zig）
```

- 以块结尾的语句（`for` / `while` / `if` / `switch` / `{ … }`）后面换了行，下一行是新的语句，不接成二元运算（第十一批：`for` 块后面另起一行的 `in.x = 1` 以前被当成 `for … in …`）。

- 和别的序列并排的区间照它自己写的整数类型数（2026-12-26 自己定的）：`for x, i in xs, [0 as u32..)` 的 `i` 是 `u32`，`[-1 as i32..)` 是 `i32`；没写类型的是 `usize`。以前一律当 `usize`，写了也白写。
- 循环里改了正走着的那一列（2027-01-02 写明）：转几圈是开始时的长度，元素每一圈现取（`xs.items[i]`）。往里放没事，放进去的不走；
  往外拿的（`xs.remove(i)`、`xs.clear()`）后面挪上来、末尾那几圈过了界：debug 档按界停下（以前悄悄读过头，`deinit` 以后读的是放掉的内存），release 档不查；
  看得出来的编译时警告（S130）。拿掉一些写 `xs.retain(|x| => …)`，要下标的倒着走：`for i in seq.range_down(0, xs.items.len)`。
  拿着元素地址的 `for *x in xs.items` 往里放也不行（列表可能搬家）。切片本身不会变的（`const`、参数、经 `*const` 看的）不查。
- `for x, i in it, [0..)`：迭代器旁边可以有一个数数的 `[lo..)`（2026-12-25 自己定的；别的序列不行：迭代器不知道有几个，对不齐）。
- `for x in it`（第七批）：只有一个操作数、它的类型有 `next(self: *Self) ?T`（或者有 `iter()` 给出这样的迭代器）时，就是不停地 `next()` 到 `null`；
  变量里的迭代器经它的地址走（循环完了接着用），临时的（`for (xs.iter())`、`for (count(10))`）归这个循环，有 `deinit` 的在循环结束时调（`break` / `return` 出去也调）；捕获按值。

```c
if (bs_str_eq(cmd, BS_STR("build"))) {
    bs_err t1 = app_build(args);
    if (t1) return t1;
} else if (bs_str_eq(cmd, BS_STR("run")) || bs_str_eq(cmd, BS_STR("r"))) {
    bs_err t2 = app_run(args);
    if (t2) return t2;
} else {
    return BS_ERR_unknown_command;
}

for (;;) {
    bs_opt_app_Token t3 = app_Lexer_next(&lex);
    if (!t3.has) break;
    app_Token tok = t3.value;
    …
}
```

`unreachable`、`#likely` / `#unlikely`、`#branch_hint`、`#unpredictable`、`#src()`：

```zig
const w: u32 = switch (k) { .small => 1, .large => 4, .none => unreachable };   // 走到就是 bug
if (#unlikely(err_count > 0)) report();
const n = parse(s) catch |e| {
    #branch_hint(.cold);                       // 分支体的第一句：这边几乎不走
    return report(e);
};
switch (op) {
    .add => { #branch_hint(.likely); acc += x; },
    else => step(op),
}
const m = if (#unpredictable(a < b)) a else b;  // 走哪边猜不准：后端用 cmov / select，不跳
log.debug($"{#src().file}:{#src().line} 进了 {#src().func}");
```

分支的提示（自己定的，2026-12-13 按用户“分支预测这些优化手段没有的话适当加上并适当使用”加的，写法照 Zig 的 `@branchHint`）：
- 条件上的 `#likely(c)` / `#unlikely(c)` 是 `#expect(c, true / false)`；`#unpredictable(c)` 的值就是 `c`，当分支的条件时跳转标 `!unpredictable`（clang 的 `__builtin_unpredictable`）。
- 块上的 `#branch_hint(.likely / .unlikely / .cold / .unpredictable)` 只能是 if / else、switch 的分支、`catch`、`??` 的块的**第一句**（别处 S002）；
  if / else、`catch`、`??` 的检查时换算到条件上（likely / unlikely 是 `llvm.expect`，cold 是 `expect.with.probability`、走到的概率 1 / 2^20，同检查失败的分支；
  两边说反了——都 likely、都 unlikely——S002），switch 的分支生成时给 switch 指令出 `!prof` 权重（照 clang：likely 2000、不标的 1、unlikely / cold 0）。
- `catch |err| return err` 显式返回的那一路自动当 unlikely（同 Zig）；panic、`.?` / `.!` 失败、越界这些走 `unreachable` 和 `cold` 的运行时函数，LLVM 本来就当冷路径；函数整个冷热用 `@cold` / `@hot`。
- 按实际跑出来的计数排冷热（PGO：`--pgo-gen` / `--pgo-use=`）见 [build.md](build.md) 第 4.6 节。

```c
case app_Kind_none: BS_UNREACHABLE();      /* debug 档 panic 打位置；release 档是 IR 的 unreachable，LLVM 据此删分支 */
if (__builtin_expect(err_count > 0, 0)) app_report();   /* IR：llvm.expect + 分支权重 */
/* #src() → (builtin_Src){ "main.bsl", 3, "main" }：编译器直接填 .bsl 的位置和 basalt 的函数名 */
```

别的内建（自己定的，std 要用；名字同 Zig 的 `@ctz` 这些）：

| basalt | 意思 | C |
|---|---|---|
| `#panic(msg)` | 打消息和调用栈、结束（测试里这个测试算失败）；类型是 `noreturn`。消息能直接带运行时的值：`#panic($"bad port {port}")`，停下的时候写进这个线程自己的一小块（1024 字节，太长的截掉），不分配（2026-12-28 自己定的） | `bs_panic_bytes(msg.ptr, msg.len, BS_HERE)` |
| `#eval_quota(n)` | 这次编译期求值（`comptime` 表达式、块）最多走 n 步，默认 500 万（防死循环），真要算很多的函数里写（同 Zig 的 `@setEvalBranchQuota`；2026-12-11 自己定的，`regex.compile_static` 编 `\p{L}` 这种大字符类用）；n 要编译期就知道 | 不生成 |
| `#ctz(x)` / `#clz(x)` / `#pop_count(x)` | 末尾 / 开头的 0 有几个（`x` 是 0 时是位宽）、1 有几个；结果是 `u32`。向量逐个分量数，结果还是那样的向量（2027-01-02） | `(uint32_t)__builtin_ctzg((uint32_t)(x), 32)` 这类（有符号的先当无符号） |
| `#min(a, b)` / `#max(a, b)` | 两个数落到同一个类型上取小 / 大，三个以上也行（`#max(x, y, z)`，2026-12-27）；有先后的类型（写了 `@derive(.order)` 或 `operator<` 的结构体、枚举，日期、时长，元组）照它的 `<` 挑，一样大的给前一个（2027-01-01，用例 `run/max_ordered`；原来要写 `if`）（几支都是字面量的 `if` 照另一边的落：`#min(w, if (big) 48 else 96)`）；浮点有 NaN 时取不是 NaN 的那个 | `__builtin_elementwise_min((int32_t)a, (int32_t)b)`；浮点是 `minimumnum` / `maximumnum` |
| `#tag(u)` | 带标签的联合现在是哪个变体：一个枚举值（`#tag(c) as usize` 当表的下标，自己定的，同 Zig 的 `std.meta.activeTag`） | `u.tag` |
| `#tag_name(v)` | 枚举成员、联合标签的名字（`[]const u8`） | `bs_tag_name_app_Color(v)`（用到的文件里生成的 `switch`） |
| `#Item(x)`（2026-12-20） | 序列 / 迭代器 / 容器 / 查询值 / 计划的元素类型（x 是值或者类型）：切片、数组取元素，指针先解引用，类型自己写了 `pub const Item` 的用它（`co.Generator`、`Plan`、查询值），带 `next()` 的取 `?T` 里的 T，带 `iter()` 的先取迭代器，`List` / `RawList` 取 `items` 的元素；认不出是 S002 | 同 `std.core.collections.seq.Item` |
| `#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#has_decl(T, 名字)` / `#has_default(T, 名字)`（字段写没写默认值）/ `#type_name(T)` | 编译期的反射（第 16 节） | 不留下调用：`#field` 就是 `v.名字`，别的是常量 |
| `#union_init(T, 名字, 载荷)` / `#union_init(T, 名字)` | 按编译期的名字造带标签的联合的一个变体（同 Zig 的 `@unionInit`；没有载荷的不写第三个；第十三批加的，json 读联合用） | 就是 `.{ .名字 = 载荷 }` |
| `#call(f, args)` | 拿元组里的字段按顺序当实参调 `f`（`Fn` / `*fn` 的值，同 Zig 的 `@call`；`thread.spawn`、`tasks` 的“函数 + 参数元组”靠它） | 元组放进一个局部变量、各字段当实参的一次调用（第六批） |
| `#return_type(F)` | 函数类型（`Fn(…) R`、`*fn (…) R`）的 `R` | 编译期的类型（第六批） |
| `#splat(T, x)` / `#splat(x)`（T 从要它的地方来） | 每个元素都是 x 的数组（向量也行，见 SIMD 那张表）；x 只算一次（2026-12-26 自己定的：`count: [n]u32 = #splat(0)`、`.{ 0xff }` 的重复） | 全 0、同一个字节的一次 `memset`，别的一个循环；常量的是常量数组 |
| `#zero(T)` / `#zero`（T 从要它的地方来） | 全 0 的值：整数 / 浮点的 0、`false`、`null`、有 0 这个成员的枚举、它们组成的结构体 / 数组，`void` 就是它唯一的值（泛型的字段默认值用；非空的指针、切片、联合、函数报错） | 常量（第六批）；`void` 的字段不占地方（IR 里是空结构体，导出 C 时不写）：按编译档选成 `void` 的字段（`std.thread.sync` 的锁的持有者）release 档不占内存 |
| `#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)` / `#atomic_cmpxchg_weak(…)`（可能无故失败，放在循环里用）/ `#fence(序)` / `#spin_hint()` | 原子操作（第 19 节） | `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause` |
| `#size_of(T)` / `#align_of(T)` | C 里的大小、对齐（`usize`）；编译期（`comptime`、数组的长度）按 x86_64 上 clang 的布局算 | `sizeof(T)` / `alignof(T)` |
| `#src()` | 写它的地方：`builtin.Src{ .file, .line, .func }`（类型在 `import builtin` 里，不 import 也能用） | 见上 |

直接出 IR 以后加的内建（用户 2026-12-09 定，[llvm.md](llvm.md) 第 1 节）：

| basalt | 意思 | IR |
|---|---|---|
| `#assume(c)` | 告诉优化器 `c` 成立（debug 档查，不成立就 panic） | `llvm.assume` |
| `#expect(x, v)` / `#expect(x, v, p)` | `x` 多半是 `v`（可以给概率）；`#likely` / `#unlikely` 是它的简写 | `llvm.expect` / `expect.with.probability` |
| `#unpredictable(c)` | `c` 走哪边猜不准：当分支的条件时后端少用跳转（第 11 节） | 跳转上的 `!unpredictable` |
| `#branch_hint(.likely / .unlikely / .cold / .unpredictable)` | 分支体的第一句：这一支多半走 / 不太走 / 几乎不走 / 猜不准（第 11 节） | 条件上的 `llvm.expect`、switch 的 `!prof` 权重 |
| `#is_constant(x)` | 优化以后 `x` 是不是常量（是就走快路径；两条路结果要一样） | `llvm.is.constant` |
| `#prefetch(p, .{ .rw = .read, .locality = 3 })` | 预取（只是提示；p 是指针，选项都可以不写：默认读、locality 3） | `llvm.prefetch` |
| `return #tail f(x);` | 保证尾调用，debug 档也不长栈；解释器的分派、状态机用。要求（对不上是编译错误 S011）：直接调 basalt 的函数、参数和返回类型和调用方的一样、不按地址传（结构体、数组传指针）。协程和需要释放临时迭代器的循环里不能强制尾调用，改用普通 `return` 完成收尾；实参里不要传局部变量的地址（被调的跑时调用方的栈帧已经没了）。也能经 `*fn`（分派表 `return #tail ops[op](vm, pc)`，第十批）：参数和返回值只能是 32 / 64 位的整数、浮点、指针、底下是这些的枚举——C 和 basalt 传法一样，普通函数当 `*fn` 时不套转接函数；`Fn` 不行（调它先传上下文，原型对不上）。powerpc64le 上只能直接调同一个模块里的函数（经 `*fn` 的、调别的模块里的报 S033：ELFv2 调完要恢复 TOC） | `musttail`（C 保证不了） |
| `#return_address()` / `#frame_address()` | 返回地址 / 帧地址 | `llvm.returnaddress` / `frameaddress` |
| `#trap()` / `#breakpoint()` | 立刻终止 / 停在调试器里 | `llvm.trap` / `llvm.debugtrap` |
| `#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` | 整数，或者整数的向量（逐个分量，n 给一个数或者一个向量，2026-12-30）。`#byte_swap` 按字节反序，要求整数至少两字节且位宽是 8 的倍数。旋转量按位宽取模 | `llvm.bitreverse` / `bswap` / `fshl` / `fshr`。奇数字节先在高位补一个零字节，交换后去掉低字节 |
| `#deposit_bits(x, mask)` / `#extract_bits(x, mask)` | x 的低位依次放进 mask 置位的地方 / 反过来把 mask 置位处的位收到低位（u32、u64；“第 n 个置位在哪”是 `#ctz(#deposit_bits(1 << n, m))`；第十一批移植 rope 时加的） | LLVM 通用的 `llvm.pdep` / `llvm.pext`（x86-64-v3 上选成 BMI2 的 `pdep` / `pext`） |
| `#clmul(a, b)` | 无进位乘（GF(2) 上的多项式乘法）的低位，无符号整数、两边同类型；要 64 × 64 的全部乘积先扩成 `u128`（`#clmul(a as u128, b as u128)`）；编译期也能算（第十三批 `std.crypto` 的 GHASH 加的，自己定的：同 `#deposit_bits` 对着 LLVM 通用的内建） | `llvm.clmul`；128 位的用到它的函数自动带上 `+pclmul`，选成 `pclmulqdq` |
| `#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` | x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports("aes")`） | `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes` |

## 12. 泛型

参数前写 `$` 是从实参推出来的类型，`comptime` 是调用方显式给的编译期值；类型构造器是返回类型的函数。**每个用到的组合展开一份**，名字带上类型。
约束可选：不写就像模板一样按实例检查（同 Zig），实例里出错时报在出错的那一行，后面跟着"在哪里实例化"的 note（实例套实例时一层层往上列）；
写 `where T: 接口`（第 12.1 节）时先在调用处查，报错更清楚。

实参按先后对：后面参数的类型里用到的 `T` 由前面的实参定了，就照它查实参——`mem.copy(buf[0..2], &.{ 1, 2 })`、`set(&p, .{ .x = 3 })`、
`set(&color, if (big) .green else .red)` 都不用写类型；编译期参数的类型也能用（`fill_many(parents: []const $P, comptime key: Field(P))`）。

还没人用的泛型，编译（build、run、test）时不查它的体；`basalt check` 和编辑器里照样查一遍，**跟类型参数无关的错**当场就报（2026-12-25 自己定的）：
不认识的名字、重名，两个写死的类型对不上，`[]const T` 没有的成员……要看 `T` 是什么的（`x.name`、`x + 1`）不报，等有人用它。
编译期就知道不走的那支（`if (builtin.os == .linux)` 在 Windows 上）也一样：体不查，只报里面不认识的名字——不用换平台编才发现写错。

```zig
pub fn max(a: $T, b: T) T {
    return if (a > b) a else b;
}

pub const List(T: type) = struct {
    items: []T = &.{},
    cap: usize = 0,
    a: mem.Allocator,

    pub fn init(a: mem.Allocator) Self { return .{ .a }; }
    pub fn push(self: *Self, x: T) void { … }        // 内存不够停下；要接住用 try_push
};

fn demo(a: mem.Allocator) void {
    const m = max(3 as i32, 7);
    var xs = List(u32).init(a);
    defer xs.deinit();
    xs.push(5);
}
```

```c
/* 用到的实例在用它的模块里生成：IR 里是 linkonce_odr + COMDAT（能内联、链接时去重）；等价的 C 里没有这种链接属性，写成 static */
static int32_t geo_max_i32(int32_t a, int32_t b) { return a > b ? a : b; }

typedef struct std_List_u32 { bs_slice_u32 items; size_t cap; } std_List_u32;
static bs_err std_List_u32_push(std_List_u32 *self, bs_Allocator a, uint32_t x) { … }

static bs_err geo_demo(bs_Allocator a) {
    const int32_t m = geo_max_i32(3, 7);
    std_List_u32 xs = (std_List_u32){ .items = { 0 }, .cap = 0 };
    bs_err t1 = std_List_u32_push(&xs, a, 5);
    if (t1) return t1;
    return 0;
}
```

- 实例名：符号就是 basalt 的写法 `std.HashMap([]const u8, u32).put`（等价的 C 里写成 `std_HashMap_bs_slice_const_u8_u32_put`），调试器里认得出来。
- 默认类型参数（用户 2026-12-09 按建议加）：`pub const HashMap(K: type, V: type, Ctx: type = AutoContext(K)) = struct { … };`，`HashMap([]const u8, u32)` 用默认的 `Ctx`；默认值能用前面的参数。
- `comptime n: usize` 的参数也展开：`fill(4, …)` → `geo_fill_4(…)`。
- 推断（自己定的）：`$T` 在第一次出现的地方声明，后面的参数、返回类型、函数体里写 `T`；按位置对实参的类型（`$T`、`[]$T`、`*const $T`、`?$T`、`[N]$T`、`List($T)` 都认；`#Vector($N, $T)`、`#Matrix($R, $C, $T)` 的分量个数绑成编译期的 `usize`、元素绑成类型，2026-12-14 加的，用例 `run/generic_vectors`；
  `[$N]T` 的长度、类型函数的实例里不是类型的参数（`Mat($R, $C)`、`Mat(C, $K)`）一样绑，2026-12-25 自己定的，用例 `run/matrix_type`），
  参数是 `[$N]T`、`*const [$N]T`（`T` 不用推断）时实参能直接写 `.{ … }`、`&.{ … }`：个数照写了几个，元素照 `T` 查，不用各自写类型（2026-12-26 自己定的，用例 `run/infer_count_literal`），
  第一个实参推不出时后面写 `T` 的实参也能推（`max(3, x)`）；参数的类型不靠推断时（`d: time.Duration`）实参照它查（`.from_ms(30)`、`.{ … }`、`null` 能落地，第七批）；只有没类型的字面量、哪个实参都推不出时报 S026（写 `3 as i32`）。`comptime` 的实参要是编译期的整数、`bool`、字符串（第 16.1 节）或者类型，可以是常量算出来的。
  类型构造器的参数（`List(T: type)`）、返回 `type` 的函数的参数（`fn Mat(R: usize, C: usize) type`，2026-12-25 自己定的）都是编译期的，不用写 `comptime`；函数的参数写 `T: type`（类型只能在编译期给；以前也能写 `comptime T: type`，第十五批删了）。
  类型构造器的 `comptime` 参数（2026-12-13 放开的，自己定的：`std.core.fsm` 的转移表、`ecs.World` 的类型元组要它）同函数的：整数、`bool`、字符串，或者由它们（和类型、枚举成员）组成的结构体、元组、数组、切片；
  参数写了类型时照它查实参（`comptime edges: []const Edge(S, E)` 里 `.closed` 落到 `S`，类型里能用前面的参数），写 `comptime t: $T` 的按常量的类型绑 `T`；
  一样的值是同一个实例（按渲染出的键分），实例名里复合的写成 `.{…}` / `&.{…}`（`Machine(Door, DoorEvent, &.{…}, &.{…})`）；实参里有报过错的不造实例。用例 `run/type_ctor_values`。泛型函数的参数能有默认值（`fn bump(x: $T, by: T = 1)`，实例化以后按实例的类型查）；`comptime` 参数也能（2026-12-18 补的：`fn width(x: $T, comptime n: usize = #size_of(T) * 2)`，在调用处按实例的绑定算，能用从前面的实参推出来的 `T`；没给又没有默认值的报 S010），有默认值的参数（编译期的也算）排在最后（S024，模板用到才查）。
- **实例是 `linkonce_odr` + COMDAT**（用户 2026-12-09 按建议定，取代生成 C 时定的"每个文件一份 `static` + `--icf=all`"）：C++ 模板的做法，
  每个用到它的模块各生成一份、能内联，链接时只留一份；不用 `--icf=all`（它会把碰巧一样的不同函数合成一个，调用栈里显示成别的名字）。
  以前实测的"clang 不内联弱函数"说的是 `weak`（不保证各份一样），`linkonce_odr` 保证一样、能内联。调试信息指回模板的 `.bsl`。
  要省体积时，调用处写 `&x as I` 转成接口值走函数表（第 12.1 节），不再按类型展开。
- **只看大小的模板写成"壳 + 字节级的本体"**（2026-12-18 自己定的，量过）：本体只用到 `#size_of(T)` / `#align_of(T)` 的（扩容、`realloc`），按类型的那层标 `@inline(.always)`、
  把大小和对齐当运行时的参数交给一份不是泛型的本体（`mem.realloc_bytes`、`List` 的 `grow_bytes`）——不再每个类型展开一份。自举的编译器量的：
  泛型实例占机器码的 1/4（1503 KB），`list.grow` 248 份、`mem.try_realloc` 120 份；改了以后机器码少 243 KB（4.1%），函数少 1338 个。
  release 档再开 LLVM 的 MergeFunctions 合并剩下的机器码一样的函数（剩 9 KB）：被合掉的留一个跳过去的入口、符号照旧，调用栈停在合并后的体里时显示留下的那个实例的名字；
  debug 档不合（调试器里实例的名字、`T` 的类型要对）。
  反射展开的（`std.core.fmt.json` 按字段展开，31 个类型 290 KB）是另一类：每个类型的字段不同，要省得改成按类型生成描述表、一份代码按表走（plan.md 记着）。
- 实例的函数体用到模板所在模块**不 `pub`** 的函数、全局变量时（自己定的）：它们在自己的 `.c` 里不写 `static`，用到的文件里补一条声明——不进头文件，别的模块的代码照样看不见它们。
- **泛型类型实例的方法用到才定签名、查体、生成**（第七批，自己定的，同 C++ 类模板的成员函数）：造实例时只定字段，方法登记名字；
  调用、当值、满足接口、`@delegate`、`@derive`、`for` 要它的时候才定（签名里会造新的实例：`Seq(I).filter` 返回 `Seq(Filter(I))`，一造实例就定全部签名的话没完没了）。
  用不到的方法里写错了不报（同 C++ / Zig）；不是泛型的类型照旧全查。实例里报的错带一条附注指到造实例的地方（泛型函数的签名里报的也是）。
- **泛型的方法**（第五批，自己定的，同 Zig 的 `anytype` 方法）：方法的参数里有 `$T`、`comptime`、`T: type` 时不先解析签名，`x.f(…)` / `Type.f(…)` 调用时按实参造实例
  （普通类型和泛型类型的都行；`x` 是 self，自动取地址同普通方法；签名里能用实参推出来的类型造新的类型，如 `fn with(self: Self, o: $G) Object(Merged(F, G), T)`——先解析的话每个实例的这个签名又造一个实例，没完没了）。
  实例名同泛型函数：`app.Scale.apply(u32)`。泛型的方法不算实现接口的方法（接口要确定的签名）。
- 类型构造器写在值的位置上（`return Int(T);`、`.type = List(u8)`）是它造出的类型当值（只在编译期有，同写一个类型名）。
- 类型里能套类型（第六批）：`pub const Guard = struct { … };` 写在 `Mutex` 里就是 `Mutex.Guard`，泛型实例里的跟着实例（`Locked(u64, Mutex).Guard`，能用 `T`）；
  外面类型的方法和它自己的方法里直接写 `Guard`（一层层往外查）。字段的默认值能写常量的名字（`state: u32 = unlocked`）。
  第十一批移植 sum_tree 时补全了（自己定的，同 Zig 的容器作用域）：字段、变体的类型能直接写同一个类型里后面才声明的里层类型、常量（`root: ?*Node`）；里层类型的方法里直接写的函数名也一层层往外找（`Cursor.next` 里调外层的 `count_of`）。
  类型里的名字先于模块里的（第十三批统一的，里层盖住外层）：常量、类型别名和不带 `self` 的函数都是先找类型（一层层往外）、再找模块——
  `Math(T)` 里的 `dot(a, a)` 是这个实例的 `dot`，不是模块里同名的 `pub const dot = Math(f32).dot;`（以前函数是模块里没有才找类型里的）；
  带 `self` 的方法照旧排在模块后面（方法里直接写 `close(fd)` 是模块里的 C 函数，不是同名的方法 `self.close(f)`；要调方法写 `self.close(…)`）。
- 泛型函数 / 方法的 `comptime` 参数的类型不靠推断时（`comptime order: Order`），实参照它查：`.acquire` 这样的字面量有地方落（第六批）。
- 泛型类型里的 `var` / `const` 每个实例一份（`Pool(u8).made`、`pub const empty: Self = .{}`、`pub const Item = T;`）：用到时按实例的参数实例化，C 名字 `app_Pool_u8_made`，定义在模板所在模块的 `.c` 里（只一份，`pub` 的进头文件做 `extern`；自己定的：整个程序一起编、实例都知道，不用以前打算的弱符号）；方法里直接写 `made` 就是这个实例的那份。

### 12.1 接口：编译期当约束，运行时当胖指针

一种声明，两种用法（用户 2026-12-09 定，取代以前去掉的 trait / `dyn`）。**按结构满足**：一个类型有这些方法就算满足（同 Go），不写 `impl`。

```zig
pub const Shape = interface {
    fn area(self: *const Self) f32;
    fn name(self: *const Self) []const u8;
    fn describe(self: *const Self, w: io.Writer) !void {        // 写了函数体的是默认实现（类型能覆盖），用上面两个实现
        try w.print($"{self.name()}：{self.area()}");
    }
};

// 编译期：泛型约束，只检查、不生成东西
fn total_area(xs: []const $T) f32 where T: Shape {
    var s: f32 = 0;
    for *x in xs { s += x.area(); }
    return s;
}

// 运行时：接口值是胖指针，转换要显式写 as
fn draw_all(shapes: []const Shape) void {
    for s in shapes { io.print($"{s.name()}\n"); }
}
const s = &circle as Shape;
```

```c
/* total_area(circles)：普通的实例，和没写 where 时一样 */
float app_total_area_app_Circle(bs_slice_const_app_Circle xs) { … app_Circle_area(&xs.ptr[i]) … }

/* 接口值：和运行时的 bs_Allocator 同一个样子（上下文 + 函数表） */
typedef struct app_Shape_VTable {
    float (*area)(void *ctx);
    bs_slice_const_u8 (*name)(void *ctx);
} app_Shape_VTable;
typedef struct app_Shape { void *ctx; const app_Shape_VTable *vt; } app_Shape;

/* &circle as Shape：每对（类型，接口）一张表（IR 里是 linkonce_odr，全程序一份）；转接函数不带调试位置（单步不进去） */
__attribute__((nodebug)) static float app_Shape_for_app_Circle_area(void *ctx) { return app_Circle_area(ctx); }   /* void * → 具体类型，避开函数指针类型不符的未定义行为 */
__attribute__((nodebug)) static bs_slice_const_u8 app_Shape_for_app_Circle_name(void *ctx) { return app_Circle_name(ctx); }
static const app_Shape_VTable app_Shape_for_app_Circle = { app_Shape_for_app_Circle_area, app_Shape_for_app_Circle_name };

const app_Shape s = (app_Shape){ (void *)&circle, &app_Shape_for_app_Circle };
/* s.name() → */ s.vt->name(s.ctx)              /* 经指针（self: *const Self 里的 self.name()）：self->vt->name(self->ctx) */
/* 默认实现：接口自己的普通函数，经接口值调其它方法；它也占函数表的一个槽 */
bs_err app_Shape_describe(const app_Shape *self, std_io_Writer w) { … self->vt->name(self->ctx) … }
/* Circle 没写 describe：槽里放默认实现；Square 自己写了：槽里放 Square 的（覆盖） */
static const app_Shape_VTable app_Shape_for_app_Circle = { …, app_Shape_describe_default_thunk };
static const app_Shape_VTable app_Shape_for_app_Square = { …, app_Shape_for_app_Square_describe };
/* s.describe(w) → */ s.vt->describe(&s, w)
```

- 满足的条件（S027）：方法名、`self` 的形式（`*Self` / `*const Self` / 按值）、参数和返回类型（`Self` 换成那个类型）都对上；接口写 `*Self` 时，收 `*const T` 的方法也算（不改自己的方法哪里都能调）。
  不满足时报"`Square` doesn't satisfy `Shape`: it has no method 'area' of type fn (*const Square) f32"。基本类型的数满足只有比较、算术运算符的接口（`where T: Ord` 收 `i32`）。
- 约束能写几个：`where T: Shape, W: io.Writer`；同一个参数要几个接口写 `where T: Hash + Eq`（用户 2026-12-12 定，第十六批；就是同一个 `T` 的几项，`T` 没有的方法用各自接口的默认实现；拼起来的接口里有同名的方法时用哪个的默认实现看不出来，报 S027——合成一个 `use` 它们的接口）；接口能包含别的接口：`interface { use io.Reader; use io.Writer; }`，带进来的方法签名里的 `Self` 换成外面的接口。
- 运行时用的接口里，方法只能收 `*Self` / `*const Self`，别处不能出现 `Self`；没有函数体的不能是泛型的、不能有 `comptime` 参数（转成接口值、经接口值调的时候报，指出是哪个方法）。**带默认实现的能是泛型的**（2026-12-30 自己定的：写 zip 工具时想要 `w.write_value(x, .little)`）：不进函数表，经接口值调时照这次的类型造一份，里面的 `Self` 就是这个接口（类型自己写的同名方法在接口值上看不见，在 `where T: Shape` 里照旧用它自己的）；用例 `run/iface_generic_default`。只当约束用的接口没有这些限制（C 里它的函数表只声明不定义）。
- **默认参数照接口的**（2026-12-28 自己定的）：接口的方法写了 `scale: i32 = 1`、类型自己那份没写，在接口管着的地方（接口值、`where T: Shape` 里、默认实现里、`Shape.area(&x)`）
  没给的就照接口的；类型自己写了的照自己的（接口值上看不见是什么类型，总是接口的）。直接在类型上调 `x.area()` 只看类型自己写的（用例 `run/iface_defaults`）。
- **默认实现能覆盖**（用户 2026-12-09 定，同 Java 的 `default` 方法）：接口里写了函数体的方法是默认实现，类型自己写了同名、同签名的方法就用它自己的：
  - 经接口值调：默认实现也占函数表的一个槽，`&x as Shape` 时类型有自己的就填自己的，没有就填默认实现按这个类型展开的那份（和下一条同一份；里面对 `self` 的调用是直接调用，调到的就是这个类型自己的、包括覆盖的，结果和经函数表一样；2026-12-10 实现时自己定的，上面 C 里的 `app_Shape_describe` 只是样子）。
  - 在 `where T: Shape` 的泛型函数里：`T` 有自己的就直接调（能内联），没有就调默认实现——按 `T` 展开一份（和普通泛型一样，里面对 `self` 的调用都是直接调用）。
  - 直接对具体类型调（`circle.describe(w)`）：有自己的调自己的；没有而又满足这个接口时，要写明是哪个接口的：`Shape.describe(&circle, w)`（不自动去所有接口里找，看代码就知道调的是谁）。
  - 同名但签名对不上是编译错误（转成接口值、当约束用的时候报）："`Square.describe` doesn't match the default in `Shape`: …"。覆盖不用写关键字；要在覆盖里调默认的，写 `Shape.describe_default(self, w)`。
- 接口值不拥有 `ctx` 指向的东西（就是借来的指针，被指的东西谁管照 C 的规矩）；转接函数 clang 会内联掉。
- `ctx` 是 `void *`（`Allocator`、`Writer`、`Io` 的方法都要改自己的状态）；把 `*const T` 转成接口值时，接口里的方法都得收 `*const Self`，不然是编译错误（自己定的）。
- 函数表是 `linkonce_odr` + COMDAT（名字 `接口.for(类型)`），在哪个模块转换就在哪放一份，链接时留一份；槽里直接放方法本身（IR 的指针不分类型，用不着 C 里的转接函数），读槽标 `!invariant.load`。IR 要点：release 档给函数表挂 `!type` 元数据，全程序优化时 WholeProgramDevirt 把只有一个实现的接口调用改成直接调用（跟 release 档的 ThinLTO 一起做，plan.md）。
- **关联类型和常量**（用户 2026-12-09 按建议加）：接口里写 `const Item: type;` / `const max_len: usize;`，满足它的类型写同名的 `pub const`；在约束里用 `I.Item`：

  ```zig
  pub const Iterator = interface {
      const Item: type;
      fn next(self: *Self) ?Item;
  };
  fn sum(it: $I) I.Item where I: Iterator, I.Item: Numeric {
      var s: I.Item = 0;
      var x = it;
      while (x.next()) |v| s += v;
      return s;
  }
  ```

  **绑了关联类型的接口**（2026-12-18 加的，自己定的写法：用现成的结构体字面量，不加新的语法）：`Iter(.{ .Item = u32 })` 是 `Item` 定成 `u32` 的接口，
  关联类型都绑了就能当运行时的接口值（一个切片里装不同的迭代器：`[]const Iter(.{ .Item = u32 })`，方法签名里的 `Item` 就是 `u32`），当约束时满足它的类型的 `Item` 要正好是 `u32`（不是的报 S027）。
  同样的绑法是同一个类型（写的先后不同也是），名字 `Iter(Item = u32)`；没绑全的照旧只能当约束；只能绑接口里有的名字。用例 `run/interfaces`、`sema/interfaces`。
  `for` 和查询写法照旧按名字找 `next`，不要求写这个接口。
- `mem.Allocator`、`io.Io`、`io.Reader` / `io.Writer` 都是接口。`Allocator`（`alloc` / `resize` / `free` 三个槽）在生成给 C 的头文件里是 `bs_Allocator`（两个指针：上下文、函数表），
  C / C++ 经 `basalt_std.h` 的 `bs_alloc` / `bs_resize` / `bs_free` 调它的槽（std.md 第 9 节；第六批把生成 C 那版留在运行时里的 `bs_Allocator_VTable` 这套删了）。

### 12.2 组合：`@delegate` 生成转发方法

没有继承；复用状态和代码靠组合——把另一个类型放成字段。要把它的方法露出来时，在字段上写 `@delegate`，编译器生成转发方法（用户 2026-12-09 定）：

```zig
pub const Widget = struct {
    bounds: Rect,
    dirty: bool = true,
    pub fn invalidate(self: *Widget) void { self.dirty = true; }
    pub fn resize(self: *Widget, w: f32, h: f32) void { … }
    pub fn rect(self: *const Widget) Rect { return self.bounds; }
};

pub const Layoutable = interface {
    fn invalidate(self: *Self) void;
    fn resize(self: *Self, w: f32, h: f32) void;
    fn rect(self: *const Self) Rect;
};

pub const Button = struct {
    base: Widget @delegate(Layoutable),         // 按接口转发：接口里的方法都转给 base
    icon: Icon @delegate(.{ .set_tint }),       // 按名字转发几个
    label: []const u8,

    pub fn resize(self: *Button, w: f32, h: f32) void {   // 自己写了的不生成（覆盖）
        self.base.resize(w, @max(h, 24));
    }
};

var b = Button{ … };
b.invalidate();                                 // 转发到 b.base.invalidate()
const v = &b as Layoutable;                     // Button 满足 Layoutable（转发的方法就是它自己的方法）
```

```c
/* 生成的转发方法：普通的方法，名字是 Button 的；IR 里 alwaysinline、不带调试位置（单步直接进 Widget 的） */
void ui_Button_invalidate(ui_Button *self) { ui_Widget_invalidate(&self->base); }
ui_Rect ui_Button_rect(const ui_Button *self) { return ui_Widget_rect(&self->base); }
void ui_Button_set_tint(ui_Button *self, ui_Color c) { ui_Icon_set_tint(&self->icon, c); }
/* resize：Button 自己写了，不生成 */
```

- `@delegate(接口)` 转发接口里的全部方法（包括默认实现：字段的类型覆盖了就转到它的，没覆盖就是默认的）；`@delegate(.{ .名字, … })` 只转发点名的。字段的类型要有这些方法，没有是编译错误。
- 转发出来的就是这个类型自己的普通方法：`b.invalidate()` 直接调、满足接口、能转成接口值、LSP 里跳到字段上的 `@delegate`。
- 自己写了同名方法的不生成（覆盖）；要调被覆盖的那个就直接写 `self.base.resize(…)`（没有 `super`，也用不着）。
- 两个字段转发了同一个名字、类型自己又没写是编译错误（指出两个 `@delegate`，要么去掉一个，要么自己写一个决定转给谁）。
- 方法的 `self` 形式跟着字段的方法（`*Self` / `*const Self` / 按值）；参数、返回类型里出现字段自己的类型（比如返回 `Widget`）的方法照样转发，不替换成 `Button`（看签名就知道）。
- 只转发方法，不平铺字段：`b.base.dirty` 照写（字段平铺以前去掉过，理由是看不出字段在哪、布局不好猜）。

## 13. 函数、lambda 和 DSL

函数类型两种（用户 2026-12-08 定：lambda 的几种用法全加）：

| basalt | C | 用在哪 |
|---|---|---|
| `*fn (A, B) R` | `R (*)(A, B)`：纯 C 的函数指针 | 和 C 互通；没有捕获的 lambda、普通函数能直接给；C 的变参函数写 `*fn ([*:0]const u8, ...) i32`，多出来的实参照 C 的默认提升（2026-12-30）；`f as *fn () void` 换成别的样子存着，调以前换回来 |
| `Fn(A, B) R` | `bs_fn_A_B_R { R (*call)(void *ctx, A, B); void *ctx; }`：函数 + 上下文 | basalt 里交出去的行为；`f(x)` → `f.call(f.ctx, x)` |

参数可以带上名字，只给人看（`Fn(line: u32, text: []const u8) bool`、`*fn (ctx: ?*anyopaque) void`，同 C、Zig；2026-12-29），不算类型的一部分。

`Fn(A) R` 在要值的地方也按类型读（`Fn` 后面跟 `(` 就是函数类型，不是调用）：`const Task = Fn() !void;`、`List(Fn() !void)`；返回 `!R` 的照样写。

lambda 的参数后统一写 `=>`。表达式体直接给出结果，块体用 `return` 显式返回。参数类型从上下文推断，也可以写成 `|x: i32| => x + 1`。lambda 和其他实参一样放在调用的括号里。保存带捕获的闭包见第 13.3 节。

```zig
const twice: Fn(u32) u32 = |n| => n * 2;
const increment: Fn(u32) u32 = |n| => { return n + 1; };
const zero: Fn() u32 = || => 0;
const fixed: Fn(u32) u32 = |_| => 7;

for n in items {
    io.println($"{twice(n)}");
}
```

体也可以是一句赋值，不用花括号（2026-12-28 自己定的，同 `switch` 的一支；用例 `run/lambda_assign`）：`|s, _| => s.page = .list`、`|x| => sum += x`——没有结果，
只能给返回 `void` 的函数类型；要一个 `bool` 的地方（`filter(|x| => x.id = 3)`）报错，说比较写 `==`。

没写函数类型的语句块 lambda，每条路都返回错误时结果是 `!noreturn`（2026-12-28 自己定的；用例 `run/listed_literal`）：
`const fail = |what: []const u8| => { …; return error.bad; };` 以后 `x ?? try fail("…")`、`return fail("…")` 都接得上。

函数外面也能写 lambda（全局的初值、常量表里的一项、字段的默认值、编译期的参数）：没有局部变量可抓，就是个普通的函数，给 `Fn` 和 `*fn` 都行
（2026-12-27 自己定的，以前报 S005；用例 `run/lambda_global`）：

```zig
const ops = [_]Op{ .{ .name = "add", .run = |a, b| => a + b } };
const Post = query.table("posts").fields(.{ .likes = col.int().default(|| => 0) });
```

`|| =>` 声明零个参数，`|_| =>` 声明一个未使用的参数。参数个数必须与函数类型相符。循环、条件、分支中的变量绑定和模糊测试输入仍用原来的竖线写法。格式化器会将紧凑的 `|n|=>n.xx` 写成 `|n| => n.xx`。旧 lambda 缺少箭头时会收到 P001 诊断，编辑器或 `basalt fix --only=P001` 可补上箭头。

### 13.1 返回边界

**`return` 只退出最近的函数或 lambda。** 需要从外层函数提前退出，就直接在外层写循环和判断。回调要告诉调用者发生了什么，可以把结果返回给调用者，再由调用者分支。优化器是否内联不改变这条规则。

```zig
fn each_positive(xs: []const i32, body: Fn(i32) void) void {
    for x in xs {
        if (x > 0) {
            body(x);
        }
    }
}

fn find(xs: []const i32) i32 {
    for x in xs {
        if (x > 10) {
            return x;
        }
    }
    return 0;
}

fn last_match(xs: []const i32) i32 {
    var last: i32 = 0;
    each_positive(xs, |x| => {
        if (x > 10) {
            last = x;
            return;
        }
    });
    return last;
}
```

对 `[-2, 3, 12, 20]`，`find` 返回 12。循环直接写在函数里，匹配时就退出函数。`last_match` 返回 20。遇到 12 时，`return;` 只结束这次回调，遍历还会继续。接收者也要显式传递，例如 `html(&page, |root| => { root.text("hi"); });`，字段和方法从参数访问。

### 多层回调怎样传回错误

每层都返回 `!T`。中间层直接交给下一层，负责清理的层先保存结果、释放资源，再原样返回。需要继续计算的一层才 `try`。

```zig
fn with_lock(mutex: *sync.Mutex, body: Fn() !u32) !u32 {
    mutex.lock_raw();
    const result = body();
    mutex.unlock();
    return result;
}

fn read_digit(mutex: *sync.Mutex, text: ?[]const u8) !u32 {
    return with_lock(mutex, || => with_text(text, parse_digit));
}

fn next_digit(mutex: *sync.Mutex, text: ?[]const u8) !u32 {
    const result = try read_digit(mutex, text);
    return result + 1;
}
```

这里的 `with_lock` 是示例中的函数。标准库的 `Mutex.with_lock` 接收 `Fn() void`，不传递返回值。[完整用例](../tests/cases/run/callback_results.bsl) 包含 `with_text`、`parse_digit` 和最外层的 `if … else |err|`，同时验证每条路径返回后都能重新加锁。

编译器通过 `fmt.Interp` 识别插值参数。若泛型参数只出现在回调的参数类型中（例如 SIMD 的 `Fn($X, $Y) void`），每次调用按当时的实参类型检查 lambda。即使向量批次和尾部元素的宽度不同，每次调用都有独立返回边界。

### 13.2 括号里的 lambda：单独的函数 + 上下文

交给普通函数的 lambda 生成一个 `static` 函数（名字是"所在函数_l序号"）和一个栈上的上下文结构体；**捕获一律取地址**，所以改外面的变量看得见：
写了类型的局部变量，初值的 lambda 里能用它自己（2026-12-26 自己定的）：`const walk: Fn(*Node) void = |n| => { … walk(kid); };`——捕获取的是地址，调到它的时候早就赋好了。
没写类型的推不出来（要先知道它才查得了自己的体），报 S001 说该写什么。

```zig
fn count_big(tree: *Node, limit: i32) usize {
    var n: usize = 0;
    tree.walk(|node| => { if (node.value > limit) n += 1; });   // walk(self: *Node, f: Fn(*Node) void) 是普通函数
    return n;
}

fn adults(q: *orm.Query(User, UserCols), min_age: i32) void {
    q.where(|u| => u.age >= min_age & u.name.like("张%"));       // 第 6.1 节的表达式 DSL
}
```

```c
typedef struct app_count_big_l1_ctx { size_t *n; const int32_t *limit; } app_count_big_l1_ctx;
static void app_count_big_l1(void *t1, app_Node *node) {
    app_count_big_l1_ctx *t2 = (app_count_big_l1_ctx *)t1;
    if (node->value > (*t2->limit)) *t2->n += 1;
}
static size_t app_count_big(app_Node *tree, int32_t limit) {
    size_t n = 0;
    app_count_big_l1_ctx t1 = (app_count_big_l1_ctx){ .n = &n, .limit = &limit };
    app_Node_walk(tree, (bs_fn_app_Node_ptr_void){ app_count_big_l1, &t1 });
    return n;
}

typedef struct app_adults_l1_ctx { const int32_t *min_age; } app_adults_l1_ctx;
static orm_Expr app_adults_l1(void *t1, app_UserCols u) {
    app_adults_l1_ctx *t2 = (app_adults_l1_ctx *)t1;
    return orm_Expr_band(orm_Col_i32_ge(u.age, (*t2->min_age)), orm_Text_like(u.name, BS_STR("张%")));
}
static void app_adults(orm_Query_app_User_app_UserCols *q, int32_t min_age) {
    app_adults_l1_ctx t1 = (app_adults_l1_ctx){ .min_age = &min_age };
    orm_Query_app_User_app_UserCols_where(q, (bs_fn_app_UserCols_orm_Expr){ app_adults_l1, &t1 });
}
```

- 上下文的参数和指向它的局部变量是临时变量（`t1`、`t2`，自己定的：叫 `ctx` 会和用户的参数撞名）；上下文结构体只写在用到它的 `.c` 里（带守卫）；改不了的外层变量（`const`、参数）抓成 `const` 的指针。
- 没有捕获的 lambda：上下文是 `nullptr`；交给 `*fn` 参数（比如 C 的 `qsort`）时直接生成签名对得上的 `static` 函数，用到外层的变量是编译错误。
- 普通函数交给 `Fn` 参数：在用到的文件里生成一个转接函数 `__attribute__((nodebug)) static … geo_foo_fn(void *ctx, …)`，里面调 `geo_foo(…)`；`*fn` 的变量也能直接给要 `Fn` 的地方：上下文就是那个指针，转接函数经它调（一种签名一份），不分配、不指着谁的栈，返回、存起来都行（2026-12-28 自己定的，取代“没有地方放它”；用例 `run/fn_from_pointer`）。反过来不行：`*fn` 装不下上下文。
  函数当值时没有期望的类型（`f: $F` 的实参、`const g = add;`）就是 `Fn(…) R`（第六批，自己定的：空的上下文、basalt 的约定，什么类型都能传）；
  别的模块的函数（`geo.dot`）、类型上的方法（`Vec2.add`、`Box(u64).run`，self 是第一个参数）也能当值，规矩一样；泛型函数不能（要先定下实例）。
- 调 `Fn`：`f(x)` → `f.call(f.ctx, x)`（`f` 不简单时先存临时变量）；字段里的 `Fn` 照样调（`self.on_tick(n)`）。
- 参数是 `Fn` 的普通函数接受表达式和语句块两种 lambda，两者的 `return` 边界一致。
- `Fn` 的 C 类型每种签名生成一次（用到的文件里带守卫）：`Fn(*Node) void` → `bs_fn_app_Node_ptr_void`，`Fn() void` → `bs_fn_void`；`*fn (i32, i32) i32` → `typedef int32_t (*bs_fnptr_i32_i32_i32)(int32_t, int32_t);`。光写 `fn (A) R` 不是值的类型（编译错误）。
- lambda 里的 lambda 用到最外层函数的变量：中间每层的上下文都抓它（里层的字段从外一层的上下文拿指针，`{ .k = t2->k, .x = &x }`）；`#fn_box` 里的 lambda 抓的是 box 里拷的值（`*const`，改不了）。lambda 的参数能解构（第 3 节）。
- 不查逃逸（不追求内存安全）；编译器只挡最明显的：带捕获的 lambda 直接返回出去、直接存进经指针的字段或全局变量（这一帧外面），报错要改用 `#fn_box`；存进局部变量（和它按值的字段）的、经局部变量转手的不管。
- **上下文活到哪**（2027-01-02 自己定的）：里面只有变量的地址，一帧里不变，所以它和函数帧一样长，**抓的变量都还在就能用**——里层的块里存、出了块再叫，循环里起线程、起任务、循环外面等，都行；
  抓了里层块的变量的，那个变量没了就不能再叫（S031、S130）。以前跟着写它的那个花括号走，循环外面等的线程读到的是别人的栈槽（写一个压网络的小程序时撞到的）。
  交给 `@runs_later` 的函数、写在循环里的，进函数时填一次：每一转重写同样的内容，和上一转起的线程正读着的是一处竞争。用例 `run/lambda_frames`。
- **结果类型从 lambda 推出来**（用户 2026-12-09 按建议定）：泛型函数的参数写 `f: Fn(T) $R` 时，`R` 从传进来的 lambda 的体推（`q.select(|u| => .{ u.id, u.name })` 的结果是那个编译器造的结构体），体是语句块时照里面的 `return` 推（几个里有一个可空、有 `null` 就是可空的）；
  照体推出来的落不到外面要的类型上时，换成外面要的再查一遍体（2026-12-31 自己定的）：`.items = c.map(&xs, |x| => .{ .value = x, .label = name(x) })` 要 `[]const Item`，`.{ … }` 就是 `Item`；
  `.values = c.map(months, |m| => m.total)` 要 `[]const ?f64`，`R` 是 `?f64`。本来落得上的一概不变：`const n: i64 = add_up(xs, |x| => x.small)` 照旧在 `small` 的类型里加完再转。用例 `run/lambda_wanted`。
  ORM、查询、方法链都靠它。做法（自己定的）：别的参数先推，推出 `T` 以后在调用处按 `T` 试着查一遍 lambda 的体得到 `R`（试查报的错不留，之后按 `Fn(T) R` 再正式查）；
  参数的类型都写了的 lambda（`|x: i32, s: []const u8| => …`）自己就有类型，不用外面给（体是语句块的照里面的 `return`：没有带值的是 `void`，2026-12-22 自己定的；体里有 `try`、`return error.名字` 的是 `!T`，2026-12-26 自己定的——返回类型没处写，不推出来就没法用 `try`）：`const add = |x: i32, y: i32| => x + y;`、交给 `f: $F` 的参数（结果用 `#return_type(F)` 拿），捕获照常（自己定的：参数个数不定的回调靠它，查询连几张表就几个参数）。`#TypeOf(表达式)` 拿任意表达式的类型（不求值：查一遍只拿类型），写在类型的位置、也能当类型值（`{#TypeOf(x)}` 打类型名）。
  体里给的全是没有类型的字面量（`0`、`1.5`、`.off`、`null`）时，照这次调用的结果要落到什么类型上推（2026-12-31 自己定的，用例 `run/lambda_literal_result`）：`pub fn main() !u8 { return io.run(|fs| => { …; return 0; }); }` 里是 `u8`；结果也没说要什么的报 S026，写成 `0 as u8`。只管从 lambda 推的这几个，别的只在结果里出现的类型参数照旧要写明。
- IR 要点：捕获的变量在调试器里照原名看得到：lambda 的入口给每个捕获一个放它地址的栈槽，调试信息的变量记成“在这个地址指着的地方”，看到、改到的是外层的变量本身。
  Linux（DWARF）是 `DW_OP_deref`；Windows（CodeView）记成引用 `T&` 放在那一格上（第十二批改的：deref 在 CodeView 里是 `S_DEFRANGE_REGISTER_REL_INDIR`，
  CLion 带的 LLDB 9 不认、把地址当成值；引用谁都认，调试器显示 `(int &) sum = 0x… (&sum = 1)`、变量窗口里顺着看到值）。
  （自己定的：不在上下文参数上直接写 deref + 偏移 + deref，CodeView 对栈上的变量只认一层 deref 或一个偏移，Windows 的 PDB 里会看不到。）

### 13.3 要存起来的：`#fn_box`

事件回调、任务队列这类要活得比当前函数长的，显式列出捕获（按值拷贝）、显式给分配器（V 的闭包也要显式写捕获列表）：

```zig
fn setup(a: mem.Allocator, button: *ui.Button, label: []const u8, id: u32) void {
    button.on_click = #fn_box(a, [label, id] |e| => log.info($"{label} #{id} at {e.x}"));
}
// 不要了：#fn_free(a, button.on_click);
```

```c
typedef struct app_setup_l1_ctx { bs_slice_const_u8 label; uint32_t id; } app_setup_l1_ctx;
static void app_setup_l1(void *t1, ui_Event e) {
    const app_setup_l1_ctx *t2 = (const app_setup_l1_ctx *)t1;
    /* log.info($"…") 的展开同第 15 节，用 t2->label、t2->id */
}
static void app_setup(bs_Allocator a, ui_Button *button, bs_slice_const_u8 label, uint32_t id) {
    app_setup_l1_ctx *t1 = (app_setup_l1_ctx *)bs_fn_box(a, sizeof(app_setup_l1_ctx), alignof(app_setup_l1_ctx));
    if (t1 == nullptr) bs_panic("out of memory");      /* 同 mem.create */
    *t1 = (app_setup_l1_ctx){ .label = label, .id = id };
    button->on_click = (bs_fn_ui_Event_void){ app_setup_l1, t1 };
}
/* #fn_free(a, button.on_click) → bs_fn_free(a, button->on_click.ctx) */
```

- `#fn_box(…)` 的结果是 `Fn(…)`，分配失败停下（同 `mem.create`，std.md 第 0.1 节）；它要知道是哪种 `Fn`（赋值的左边、变量的类型、参数）。
- 上下文前面放 16 个字节的头（大小、对齐，运行时的 `bs_fn_box`）：`#fn_free` 只拿到 `ctx` 也知道还多少（自己定的：分配器要给回大小）。
- 拷的是值本身：`label` 是切片，拷的是指针和长度，指向的字符串谁管照 C 的规矩（要拷内容就先 `mem.dupe`）；拷进去的值在 lambda 里改不了（上下文是 `const` 的）。
- 捕获列表只写在 `#fn_box` 里；没列的外层变量在 `#fn_box` 的 lambda 里用不了（编译错误）。

## 14. 链式的数据处理（内存：std.core.seq；数据库：编译器翻译调用链）

用户 2026-12-21 定：**去掉 `from … select` 的查询写法**，内存和数据库都写成链（照 Java Stream、Kotlin Sequence、Rust Iterator、
C# 的方法语法、easy-query-ts）。同一件事只有一种写法；lambda 的参数是真的类型、用原生的运算符。

### 14.1 内存：std.core.seq

```zig
const seq = std.core.seq;
for name in seq.items(users).filter(|u| => u.age >= 18).map(|u| => u.name) { … }          // 不分配：release 档就是一个循环
const top = seq.items(users).order_by(a, |u| => u.city).then_by_desc(|u| => u.age).take(3).to_list(a);
for g in seq.items(users).group_by(a, |u| => u.city) { io.println($"{g.key} {g.count()} {g.sum(|u| => u.age)}"); }
for p in seq.items(users).join(a, orders, |u| => u.name, |o| => o.user) { … p.a … p.b … }
const names = seq.items(users).map(|u| => u.name).join_text(a, ", ");
```

- 源头：`items(切片)`、`range(lo, hi)`、`of(迭代器)`（带 `next()` 的：容器的 `iter()`、生成器）、`rev(切片)`、`chunks(切片, n)`、`windows(切片, n)`。
- 不分配的一节：`filter` / `map` / `filter_map` / `flat_map` / `take` / `skip` / `take_while` / `skip_while` / `step_by` / `enumerate` / `zip` /
  `chain` / `inspect` / `scan` / `dedup` / `intersperse(x)`（每两个中间插一个，2026-12-29）；源头另有 `seq.cycle(切片)`（一圈圈没有头，配 `take`、`zip`）、`seq.repeat(值, n)`。
- 不是切片的从 `seq.of` 起：凡是能 `for` 走一遍的都收——迭代器（`text.chars(s)`、`s.split(",")`、生成器、自己写的带 `next()` 的）直接给，容器、数组给地址（`seq.of(&map).map(|e| => e.value)`：流水线只是借着它）；切片也行，和 `seq.items(xs)` 一样（2027-01-01 自己定的，用例 `run/seq_of_anything`；原来容器要写 `seq.of(m.iter())`）。
- 自己一个个取、要先看一眼的（词法、解析）：`var t = seq.items(xs).peekable()`，`t.peek()` 看下一个不取，`t.next()`、`t.next_if(|x| => …)` 合意才取（2026-12-29）。
- 要分配的一节，分配器写在调用处（不藏分配）：`order_by` / `order_by_desc` 后面接 `then_by` / `then_by_desc`（稳定排序，键是文本的按字节比、
  可空的 null 在前）；`group_by`（键按第一次出现的先后，组是 `Group`：`.key`、`.items`、`count` / `sum(|x| => …)` / `min` / `max` / `avg`）；
  `unique` / `unique_by`（`distinct` 是关键字）；`join` / `left_join` / `right_join`（哈希连接，给 `.{ .a, .b }`，left 的 `.b`、right 的 `.a` 可空）、
  `group_join`（每个配上它的一组，`.b` 是切片）、`cross_join`（每一对）；`union_distinct` / `intersect` / `except`（集合运算：去重、照自己这边的先后；
  `union` 是关键字，名字同数据库那边）；`batches(a, n)`（每 n 个一批，借到取下一批为止）；`reversed`。
- 出口：`collect` / `to_list` / `to_set` / `to_map(a, 键)` / `associate(a, 键, 值)` / `count_by(a, 键)` / `fold_by(a, 键, 初值, 折)`（按键各折各的，不留成员）/ `partition` / `join_text`（分配）；`count` / `sum` / `avg` / `fold` / `reduce` /
  `min` / `max` / `min_max` / `min_by` / `max_by` / `is_empty` / `equals`（和另一边逐个相等）/ `any` / `all` / `none` / `contains` / `find` / `position` / `first` / `last` / `nth` / `single` / `for_each`。
- 生命周期：链拿走它包的迭代器，跑完、`for` 结束或者 `deinit` 时放掉整条链（排序收的 List、分组表、连接表一起放）；带捕获的 lambda 的上下文
  在写它的函数的栈上，链要在这个函数里用完；`group_by` 的组的成员是借的，链放掉以后失效。

### 14.2 数据库：编译器翻译调用链（basalt-query）

SQL 数据源（类型带 `Entity` 和 `run_query`：`db.from(User)`、`query.Source(User){}`）上的**子句方法**由编译器拼成查询（`selfhost/front/sema/query_chain.bsl`），
照旧在编译期翻成 SQL 的计划，外面的变量当参数；翻译不了的写法（调用户的普通函数以外的、带捕获的 if、switch……）是编译错误：

```zig
const rows = try db.from(User).where(|u| => u.age >= min_age and u.company.name == "acme").order_by(|u| => u.name)
    .select(|u| => .{ .name = u.name, .titles = u.posts.where(|p| => p.published).select(|p| => p.title) }).to_list();
_ = try db.from(User).where(|u| => u.age < 18).set(.{ .status = "minor" });
```

- 子句：`where`（`group_by` 以后是 HAVING）、`order_by` / `order_by_desc`、`then_by` / `then_by_desc`、`join` / `left_join` / `right_join(源, |a, b| => a.x == b.y)`、
  `cross_join(源)`（条件写在后面的 `where`）、`group_by(|u| => 键)`（后面的 lambda 的参数是分组 `g`：`g.key`、`g.count()`、`g.sum(|x| => …)`）、`select`。
- lambda 的参数就是范围变量：同一条查询里名字要一样（自己定的：翻译按名字认范围变量）；join 以后多一个参数（`|u, p|`）。
  这个 lambda 用不到的写 `_`（`|a, _, c| => a.id == c.id`），第几个是哪张表看位置；一直写 `_` 的，后面第一个起了名的 lambda 定它的名字（2026-12-23 自己定的）。
- lambda 里写在关系上的链（`u.posts.where(…).select(…)`）是嵌套投影，`.posts = u.posts` 是 `u.posts.select(|p| => p)`（一对多、多对多的关系：子行整个读出来；2026-12-23 自己定的，以前给的是一个可空的实体）；别的数据源上的链（`x in db.from(E).where(…).select(…)`）是子查询，
  条件和 select 里也能直接写 `posts.any(|p| => p.author == u.name)`、`posts.count(…)`（`posts` 是任意的数据源，不要求声明关系）；
  `(….select(…)).where(…)` 是派生表（在投影的结果上再查）。
- 链里子句以外的（`take`、`skip`、`where_key`、`distinct_rows`、`with_deleted`、`no_interceptor`、`for_update`、出口 `to_list` / `first` / `count` / `set` / `delete` ……）
  是运行时的方法，接在拼好的查询值上。修饰写在子句中间也行（`db.from(User).where_key(1).select(…)`：编译器收起来、按写的先后接在后面，同 easy-query 的 whereKey
  写在哪都行）；只有一处例外：已经接了子句以后、直接接在投影（`….select(…)`）上的修饰属于那张派生表（`(….select(…)).take(2).order_by(…)`：take 在外层排序之前）。
  数据源上直接写出口或修饰是整行的查询（`db.from(User).count()`、`db.from(User).where_key(1).first()`）。（2026-12-21，自己定的）

## 15. 插值字符串

```zig
io.print($"共 {n} 项，平均 {avg:.2}，{name}\n");
```

```c
{   /* io.print 的插值参数在调用处展开，写进 io 模块的 Stdout */
    std_io_Writer t1 = (std_io_Writer){ (void *)&std_io_stdout_state, &std_io_Writer_for_std_io_Stdout }; /* 洞交给 std.core.fmt，要 io.Writer */
    bs_err t2 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("共 "));       /* 字面的一段 */
    if (!t2) {
        t2 = std_fmt_write_uint(t1, n, (std_fmt_Spec){ 0 });                    /* 洞：按类型调 std.core.fmt */
    }
    if (!t2) {
        t2 = std_io_Stdout_write(&std_io_stdout_state, BS_STR(" 项，平均 "));
    }
    if (!t2) {
        t2 = std_fmt_write_f64(t1, avg, (std_fmt_Spec){ .precision = 2, .has_precision = true });
    }
    if (!t2) {
        t2 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("，"));
    }
    if (!t2) {
        t2 = std_io_Stdout_write(&std_io_stdout_state, name);                   /* 不带格式的字符串：直接写 */
    }
    if (!t2) {
        t2 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("\n"));
    }
}   /* io.print 不往上交错误（#write(…) catch {}） */
```

`io.print("abc")` 是一句 `(void)std_io_Stdout_write(&std_io_stdout_state, BS_STR("abc"));`。

- **多行的**（2026-12-29 补上的，自己定的）：有洞的行写 `$\\`，没有洞的行写 `\\`，能混着写——写 HTML、SQL、代码的模板时没有洞的行照抄，花括号不用写两遍。
  两种行都不认转义；`$\\` 的行里字面的花括号还是 `{{`、`}}`。有一行是 `$\\`，整个就是插值字符串：

  ```zig
  try w.print(
      \\<style>body { margin: 0 }</style>
      $\\<title>{html.text(title)}</title>
  );
  ```
- `$"…"` 的类型是 `std.core.fmt.Interp`（编译器认，只在编译期有）：只能交给参数是这个类型的 `fn`（`io.print`、`io.println`、`w.print`），调用时贴进来（第 13.1 节），在那里 `#write(w, s)` 展开成一串写入；这种 `fn` 自己不生成 C。普通的字符串也能交给它（当成只有一段）。
  它把自己的 `fmt.Interp` 参数原样交给别的收 `fmt.Interp` 的 `fn` 也行（`fn note(s: fmt.Interp) void { io.print("[note] "); io.println(s); }`；
  洞照旧在最初的调用处算，每展开一次算一次；用例 `run/interp`）；拼进另一段也行（`$"[{level}] {s}"`、`s ++ $"!"`），它的几段就地摊开
  （2026-12-30 自己定的；用例 `run/interp_nested`）。（自己定的：编译期求值做好以前，格式字符串由编译器拆，不用库里的 `comptime` 解析。）
- **条件里的一段**（2026-12-28 自己定的）：洞里、收 `fmt.Interp` 的实参里，`if` / `switch` 的分支和 `??` 的右边直接写 `$"…"`：
  `$"{n} file{if (n == 1) "" else "s"}{if (owner) |who| $" of {who} (#{id})" else ""}"`、`io.println(if (left != 0) $"{left} left" else "done")`、
  `{who ?? $"#{id}"}`。走到哪支就写哪支（捕获、收窄照语句的规则，没走到的那支里的洞不算），不拼成一段文字、不分配；格式写在里面的洞上。用例 `run/text_branches`。
- 富文本插值（第十六批，用户 2026-12-12 定做、不加语法；2026-12-13 做的，记录的样子自己定的）：同一个 `fmt.Interp` 参数，`#parts(s)` 是它编译期的段——`#Part` 的数组
  `.{ .text, .hole, .spec }`（字面的一段 `.hole` 是 `false`；洞的 `.text` 是它的源码、`.spec` 是冒号后面的格式；空的字面段不算），`#hole(s, i)` 是第 `i` 段那个洞的值（`i` 编译期就知道，`for` 的下标）。
  库按段排成行内元素：`$"按 {Kbd("Ctrl K")} 搜索"` 交给界面库收 `fmt.Interp` 的 `fn`，`for p, i in #parts(s), [0..)` 里文字一段、按洞的类型（`#TypeOf(#hole(s, i)) == Kbd`，只查不算）排组件。
  `#hole(s, i)` 在写插值字符串的那一处算，每写一次算一次（同 `#write` 每展开一次算一次），要用几次先存进 `const`；交来的是算好的字符串时：常量是一段文字，运行时的是一个洞。
  错误（第 `i` 段是文字、没有第 `i` 段、下标不是编译期的）贴进来时报，报在调用处；用例 `run/interp_parts`、`sema/interp_parts`。
- `#write(w, s)` 的 `w`：接口值（字面的一段调它的槽 `w.vt->write(w.ctx, …)`），或者指向有 `write(self, bytes: []const u8) !void` 方法的类型的指针（直接调方法）；洞交给 `std.core.fmt` 的函数，它们收 `io.Writer`，`w` 不是的话转一下（`&x as Writer`，洞多于一个时先存临时变量）。
- 每句写入出错就不再写后面的，`#write` 的结果是第一个错误（`!void`）。洞在写它的时候才算（自己定的，同 C# 的插值字符串处理器）：按顺序、各算一次，前面的写出错了后面的洞就不算了；`io.print` 这几个一行攒好一次写出去，所以洞里的调用自己打的先出去（2026-12-30，看到的同 C#、Rust、Python）；洞里的 `catch`、`??` 这类要的前置语句也跟着它放在那一句的前面。
- 洞的类型决定怎么写：有符号整数 `write_int`（转成 `i64`）、无符号 `write_uint`、超过 64 位的 `write_int128` / `write_uint128`、超过 128 位的 `write_int_wide` / `write_uint_wide`（泛型，按值自己的类型展开）、浮点 `write_f32` / `write_f64`（没写精度时是最短的、读回来一样的写法，`f32` 按 `f32` 的精度找）、`bool` `write_bool`、带格式的 `[]const u8` `write_str`、枚举写成员名（`#tag_name`）、错误写错误名（`#error_name`）、写了 `format(self, w: io.Writer, spec: fmt.Spec) !void` 方法的结构体就调它（不管宽度、精度的可以不收 `spec`，2026-12-25 自己定的）、指着这样的结构体的指针也一样（`{e.l}` 就是 `e.l.format(w)`，2026-12-26；指着数的写 `{p.*}`）；不带格式的字符串（成员名、错误名也是）直接 `w.write`。别的是编译错误，报在那个洞上。
- 向量直接写（`{p}` 是 `[0.5, -2, 1]`），写了格式的数组、切片也行（`{xs:.2}`）：格式管里面每一个数（2026-12-27 自己定的；用例 `run/format_vectors`）。没写格式的数组、切片照旧要写 `:?`；`u8` 的切片是文字。
- `{d:yyyy-MM-dd HH:mm}`（2026-12-30 自己定的，同 C#、Python）：冒号后面不是上面那些写法时，整个交给值的类型——类型写了
  `pub fn format_as(self, w: io.Writer, comptime pattern: []const u8) !void` 就调它，写法是编译期的参数，写错了当场是编译错误
  （`#compile_error`）；没写的报 S002。`time.DateTime`、`time.Date` 认日期的格式。宽度、对齐不能和它一起写。用例 `run/format_as`。
- `{v:?}`（2026-12-22 自己定的，同 Rust 的 `{:?}`）：什么值都能写，照字面量的样子——`P{ .x = 3, .name = "ab" }`、`U{ .circle = 2 }`、`.red`、`[1, 2]`、`null`、`error.odd`，套着的照样展开；字符串带引号和转义。
  写了 `format` 的照它自己的；`List`、`Deque`、`Set` 写里面的元素，`HashMap` 写 `{"a": 1}`；指针只写地址。`?` 不能和别的格式一起写。实现是普通的库代码 `std.core.fmt.debug`（按类型展开一份），用例 `run/debug_print`。
- 自己写了 `format(self, w: io.Writer) !void` 的类型（派生的也是）：宽度、补什么字、对齐由库来补（`{p:>8}`；`format` 先跑一遍只量占几列），精度、进制这些写了报错；
  要自己看格式的写第三个参数 `spec: fmt.Spec`，那就全归它（2026-12-29 自己定的，以前两个参数的写了宽度悄悄不理；用例 `run/format_own_width`）。
- 运行时才排得出来的字和一段文字比，直接写：`$"{move}" == "e2e4"`、`line.starts_with($"{key}=")`、`ends_with`、`strip_prefix`、`strip_suffix`
  （2026-12-30 自己定的）。边排边比，不拼一个字符串出来（末尾的先攒在栈上，256 个字节以上才临时分配）；别的收 `[]const u8` 的地方照旧要自己拼好。
- 格式在编译期拆成 `fmt.Spec`：`[[填充]对齐][+][0][宽度][,][.精度][x X b o e E c]`（自己定的，同 Rust / Python 的写法）：`{n:>8}`、`{n:,}`（三位一组：1,234,567；`{money:>12,.2}`）、`{n:08}`、`{n:x}`、`{avg:.2}`、`{s:.3}`（字符串最多写几个字节，不把一个字切成两半）。
  浮点的科学计数法 `{x:.3e}` 是 `1.235e-5`（2026-12-31 自己定的：指数不补零，和 `{x}` 自己写成科学计数法时一样；按精确的二进制值舍入一次），没写精度时位数照最短的写法，`E` 是大写。
  填充是任意一个字（2026-12-28 自己定的，原来只许 ASCII）：`{"":─<{w}}` 画一条横线、`{"":█<{n}}` 是一根条；占两列的字填到放不下为止，剩的一列空着。
  文字的宽度照终端里占的列数算（汉字、全角的两列，叠在前一个字上的不占；`text.width`）：中文的表格照样对得齐（2026-12-27 自己定的；Rust、Python 按码点数，中文列是歪的；用例 `run/format_width`）。
  宽度、精度能是算出来的（2026-12-27 自己定的，同 Python 的写法）：`{name:<{w}}`、`{x:>{w}.{digits}}`——花括号里是无符号的整数，照洞的次序算；`Spec` 的那一项就是它，别的照旧是编译期的常量（用例 `run/format_width`）。
  `x` / `X` 也接字节：`[]const u8` 和 `[N]u8`（要是变量这样的位置）每个字节写两位十六进制（`{digest:x}`，自己定的，同 Zig 的 `{x}`）；`b` / `o` 只接整数。
  `c` 把一个字节（`u8`，照原样写）、一个码点（`u21`、`u32`，写成 UTF-8）打成字：`{s[i]:c}`（2026-12-26 自己定的，同 Zig 的 `{c}` / `{u}`；不写 `c` 打的是数）。洞里直接写着单个的字（`{'x'}`、`{if (on) 'x' else ' '}`）是编译错误：它是数，要文字写 `"x"`；`u21` 的值不写格式也是（2026-12-30：终端里翻文件夹的样例把过滤框里的字印成了数）：要字写 `{c:c}`，要数写 `{c as u32}`、`{c:X}`。
  编译期就算好的（当字符串常量用的）照同样的格式。没写格式的是 `(std_fmt_Spec){ 0 }`，写了的只列不是 0 的字段。
- `io.print` 写标准输出出错时不往上交（同 Zig 的 `std.debug.print`）；要处理错误的写 `w.print($"…") catch |err| return err`。
- 当值用（存进变量、交给普通的函数）：洞都是编译期就知道的时候就是一个字符串常量；有运行时的洞的不能当值——要一块内存放结果，不偷偷分配（自己定的，显式的行为），
  写 `fmt.alloc_print(a, $"…") catch |err| return err`（从分配器要）或者 `fmt.buf_print(&buf, $"…") catch |err| return err`（写进调用方的缓冲），它们也是收 `fmt.Interp` 的 `fn`。
- 和文字比不用先拼：`$"{m}" == "e2e4"`、`!=`（2026-12-30 自己定的）。边排边比，不要内存；另一边先算，洞一个不少都算一回。`#expect($"{m}" == "e2e4")` 没过时两边都打得出来。
  套在 `if` / `switch` 的分支里交给收 `fmt.Interp` 的函数（`f(if (c) $"a {x}" else $"b")`）也是当值用：实参得是插值字符串本身
  （自己定的，12-23：不替人把调用拆成两份）。报错说怎么挪——条件写到调用外面，或者写进洞里（`$"{if (c) "a" else "b"} {x}"`）。
## 16. 编译期

```zig
const crc_table = comptime make_table();     // 编译期跑函数，结果是常量

fn make_table() [256]u32 { … }

fn print_fields(p: Point) void {
    for f in #fields(Point) {         // 编译期展开
        io.print($"{f.name} = {#field(p, f.name)}\n");
    }
}
```

```c
static const bs_arr_256_u32 geo_crc_table = { { 0, 1996959894, 3993919788u, /* … 256 个，编译期算好 */ } };

static void geo_print_fields(geo_Point p) {
    /* for 展开：每个字段一段；f.name 编译期就知道，和字面的字合成一段（io.print 的展开同第 15 节） */
    bs_err t1 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("x = "));
    if (!t1) {
        t1 = std_fmt_write_f32((std_io_Writer){ (void *)&std_io_stdout_state, &std_io_Writer_for_std_io_Stdout }, p.x, (std_fmt_Spec){ 0 });
    }
    if (!t1) {
        t1 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("\n"));
    }
    bs_err t2 = std_io_Stdout_write(&std_io_stdout_state, BS_STR("y = "));
    /* … */
}
```

- `comptime 表达式`：管到比较为止，`and` / `or` 的另一边不管（2026-12-22 改的，自己定的：`comptime #type_kind(T) == .int`、`comptime f(x) != null and live` 照读的样子；以前只管第一项，要整个的得加括号）；另一边编译期算得出来的也跟着算，挑分支用（`if (comptime #type_kind(T) == .slice and is_text(#elem(T)))` 走不到的那支不查；2027-01-01 自己定的），算不出来的留到运行时；在 `+` 这样更紧的运算符右边时照那边停（`1 + comptime n * 2 < x` 是 `(1 + comptime (n * 2)) < x`）。检查时就算（编译器直接解释检查好的 HIR，`compiler/sema/comptime.cpp`），结果做成常量写进 C；函数里、全局常量的初值里都能写。能用的：字面量、全局常量、`comptime` 参数、`for` 的捕获，和它们调的任何不碰外部的函数（循环、`switch`、错误联合、可选、结构体、方法、泛型函数、递归都行）。读局部变量、`var`、调 `extern` 函数、经接口值或 `Fn` 调用是编译错误（S028，note 指出在哪、经过哪些调用）。运行时的规则照旧：整数回绕、除以 0 是错、`as` 装不下是错、越界是错。
- 全局常量的初值是别的常量算出来的（`const m: usize = n * 2;`）编译期直接算；要调函数的得写 `comptime`（自己定的：显式，看代码就知道哪里在编译时跑）。数组的长度可以是常量（`[m]u8`）。
- 全局的初值里也能放链接时才定的地址（同 C 的地址常量；2026-12-25，自己定的）：`&全局变量`、它的结构体字段、常量下标的数组元素（`&pair.b`、`&grid[0][2]`）、`#ptr_from_int(T, 常量)`、数组的地址加常数（`(&table as [*]const u8) + 2`，2026-12-30）、全局数组当切片和切出来的一段（`&table`、`grid[1][1..]`，两头是常量；2027-01-02），多一个 `const` 的类型也收，放在结构体、数组、可空里也行（`const op = Op{ .ctx = &state, .run = step };`），和要在编译期算的混着也行（`.size = #trunc(i32, #size_of(File))`）；别的常量全局的初值里读它，是把它的初值再放一份。线程局部变量的地址、经过指针的（`&p.a`）、下标不是常量的不行（S019）。写了类型的全局可以在初值里互相取地址（`const first: Node = .{ .next = &last };`）、取自己的地址；没写类型的互相指、互相要对方的值是 S015。在函数里读这样的全局照常从内存读（不折成它的值）。指着的是全局常量（`const all = [_]*const anyopaque{ &one, &two };`）时也是原来那个的地址，不是抄出来的一份（2026-12-29 修：以前抄一份，抹掉类型的还会指着空的）；函数里照样当常量用。
- 上限（自己定的）：一次求值最多 500 万步、调用最多套 200 层；结果里不能有指针和切片（字符串除外，C 里是字面量）。
- 普通 `for` 直接遍历 `#fields`、`#decls`、`#parts`、`#params` 的反射结果以及异构元组。编译器按项检查循环体，`break` 退出整个循环，`continue` 进入下一项。普通数组、切片和区间仍按运行时循环处理。只有确实需要每个下标在编译期可用时，才标明数据源，例如 `for k in comptime [0..3) { … }`。这里编译时确定下标，循环体仍能处理运行时输入。
- 一串类型（2026-12-30 自己定的）：`comptime list: []const type`，给的是 `&.{ Pos, Vel }`。`for T in list` 一个类型查一遍体，`T` 当类型用；`list[0]` 也是个类型（字段、返回值里都能写）；
  `types.TupleOf(list)`（`std.core.types`）排成元组。元组能一个个指着走：`for *c in &row { c.* = …; }`；按编译期就知道的下标取 `row[k]`（`for T, k in list, [0..)` 的 `k`），跑起来才知道的不行，
  直接写数的照旧是 `row.0`。按组件表生成存储、按组件挑实体的写法见用例 `run/type_lists`。
- `if` 的条件、`switch` 的被分的值编译期就知道时（`f.type == i32`、`#type_kind(T)`、`#attr(T, X) == null`、`if (#attr(f, X)) |v|`、`builtin.os`、常量）只查走得到的那支 / 那个分支，别的不查也不生成（`basalt check`、编辑器里报那里面不认识的名字，第 12 节）
  （同 Zig；`if` 的自己定的，`for` 里按字段的类型分开写要它；`switch` 的用户 2026-12-14 要的，分支的项照常查重复、穷尽，带标签的、有守卫的、按元组分的照常在运行时分派）。
  走到的那支走不下去（`return`、`break`、`continue`、`unreachable`、调 `noreturn` 的）时，同一块里后面的语句在这个实例 / 平台上也不查、不生成
  （用户 2026-12-14 要的，同 Zig）：`if (#type_kind(T) != .int) return 1;` 后面直接写只对整数成立的代码，和写成 `if` / `else` 链一样；
  别的实例、平台上它们走得到，所以不报走不到（S104），里面用到的参数、import 算用过。只有这种 `if` / `switch` 和 `return` 的标了 `@inline(.always)` 的小函数
  （`if (#type_kind(T) == .int) return true; return false;`）实例是常量时，调用处在检查时就是那个常量（第 6.2 节的 `simd.has` 一样）。
- `comptime f(x) ?? continue`、`comptime f(x) catch |e| …`、`if (comptime f(x)) |v| … else …`（`v` 也是编译期的值，能当 `#field` 的名字）（2026-12-29 自己定的）：先在编译期算出 `f(x)`，有没有值、是不是错误这时就定了，只查走得到的那边：有值就是那个常量；
  没有的话右边离开、后面的语句不再查（同上面的 `if`），`catch` 的 `e` 是哪个错误编译期就知道——`return comptime parse(text) catch |e| #compile_error($"cron: '{text}': {e}");` 写错了编译不过、说得清哪里错。
  体就是一句 `return comptime …` 的函数，调用处直接是那个常量（同 `@inline(.always)` 的），能写在全局的初值里：`const jobs = [_]Job{ .{ .when = cron.every("30 3 * * *") } };`。用例 `run/comptime_skip`、`run/comptime_catch`。
- 反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`；给函数的类型——泛型里从 `$F` 来的——只有 `.type`，配 `#Struct` 造出参数的元组、再 `#call(f, args)`，2026-12-28）、`#doc(x)`（类型、函数的文档注释：第一段和正文，不带 `@param` 这些标签；`#fields` / `#decls` / `#params` 的项给它的 `.doc`）（第十六批 ②，2026-12-13 做的；记录的样子自己定的）、`#parts(s)` / `#hole(s, i)`（插值字符串的段和洞，第 15 节）、`#field(v, 名字)`（`v.名字`，名字要编译期就知道，能读能写；`v` 是类型、模块时是里面的常量、函数、类型、枚举成员）、`#has_field(T, 名字)`、`#type_name(T)`。
  `#has_method(T, 名字)`（第七批）：类型上有没有这个函数（泛型的也算），不是具名类型就是 `false`（泛型代码里按有没有 `deinit` / `each` 分开写，`std.core.seq` 用它）。
  `#has_decl(T, 名字)`（2026-12-20，ORM 要按实体写没写 `relations` 分开处理）：类型里有没有这个常量 / 类型声明（`pub const 名字 = …`），不是具名类型就是 `false`；写成 `if (!#has_decl(T, "x")) return …;` 的形式时后面的代码按它剪枝（同 `#type_kind`）。
  类型自省（自己定的，第五批：按类型分开写的泛型代码要它们，`std.core.json`、`schema.of(T)`）：`#type_kind(T)` 是 `#TypeKind` 的成员（`.int`、`.float`、`.bool`、`.pointer`、`.slice`、`.array`、
  `.struct_`、`.enum_`、`.union_`、`.optional`、`.error_set`、`.error_union`、`.function`、`.closure`、`.decimal`、`.fixed`、`.vector`、`.matrix`……，和关键字同名的后面加 `_`），`#elem(T)` 是指针 / 切片 / 数组 / 向量 / 矩阵 / 可选的元素、错误联合的值的类型，
  `#bits(T)` 是整数 / 浮点 / 枚举 / `packed struct` 的位宽，`#is_signed(T)`、`#is_packed(T)`（是不是 `packed struct`：整个当整数读写，字段没有地址，2026-12-28）；都是检查时就知道的常量（`if (#type_kind(T) == .int)` 只查走得到的那支）。
  `#is_anon(T)`（2026-12-21，自己定的：ORM 解码查询的结果行时，select 里套着的对象 `.stats = .{ … }` 是没写类型的结构体、按列拆开读，具名的结构体是 JSON 列）：`T` 是编译器造的结构体（没写类型的结构体字面量、元组）时是 `true`。
  `#is_tagged(T)`（2026-12-22，自己定的）：`T` 是带标签的联合（能用 `#tag_name`）时是 `true`，C 头文件里来的联合、别的类型是 `false`。
  反过来按位宽造整数类型写 `#Int(.unsigned, n)` / `#Int(.signed, n)`（自己定的，同 Zig 的 `@Int`；泛型里要两倍宽的中间值时 `#Int(.unsigned, 2 * #bits(T))`，十进制的实现要它）。插值字符串里编译期就知道的洞（`{f.name}`、常量）直接写成字面的字。
  值是类型的式子（`f.type`）和类型名一样用：`f.type.声明`、`f.type.函数(…)`。
- 初值是常量的 `const` 局部变量（`const n = 4`、`const plan = comptime …`，以及由这些不调函数算出来的：`for` 里的 `const b = 1 << k`）编译期也能读：`[n]u8`、`comptime f(n)`、`if (n > 2)` 编译期就知道。`var` 和别的局部变量读到是错。
- `#offset_of(T, "字段")`：字段在结构体里的字节偏移（`usize` 常量，检查时照生成时的布局算，同 `offsetof`）；`#embed_file("路径")`：文件的内容当 `[]const u8` 常量（路径相对这个 `.bsl` 所在的文件夹，同 Zig 的 `@embedFile`；增量缓存做了以后文件的内容进缓存的键，文件改了跟着重编）。
- `comptime fn`（2026-12-31 自己定的，同 C++ 的 `consteval`；写“一段文字 → 包头的结构体”时撞出来的）：体是编译期的代码，同类型函数的体——
  `a ++ b` 能拼两串一样的东西（不光是文字）、`#compile_error` 跑到才报、局部变量随便改；调它总在编译期算，不用再写 `comptime`，实参要编译期就知道。
  不生成机器码，所以不能拿来当函数指针、不能 `export`。参数要用在类型里的（`[n]u8`）照旧写 `comptime n: usize`。用例 `run/comptime_fn`。
- `comptime { … }` 块和类型函数以外的 `comptime var`（用户 2026-12-09 按建议要做）：块里的代码全在编译期跑，`comptime var` 只在编译期有（循环里算表、拼字段列表用）。
  需要编译期的计算结果时，调用带返回值的函数，例如 `const states = comptime all_states();`。局部的 `const x = comptime …` 是静态的（2026-12-24，自己定的，同 Zig 里编译期就知道的 const）：`&x` 取的是一份常量的地址（生成时是私有的常量全局，每处 `&x` 各一份、不保证同一个地址），能带出函数——泛型函数里编译期算出来的表就这样交出去（`fn fields_of(T: type) []const Field { const all = comptime list(T); return &all; }`，用例 `run/comptime_static`）；没写 `comptime` 的 `const` 照旧是这个函数里的局部变量（带出去是 S031）。
  - `comptime var x: T = …;`（`comptime const` 同理）：不进 IR，读到的地方直接是它当时的值（常量）；类型、`#fields` 的项这些只在编译期有的值也能放。
    改它（`x = …`、`x += …`、`x.f = …`、`x[i] = …`）在检查时就算：只能在编译期跑的代码里改——`for` 的体、条件编译期就知道的 `if`、`comptime { … }`；
    声明它的地方以外套了运行时的循环、分支、`switch`、`catch` / `??`、lambda 时改它是错（S028：跑几次、走不走运行时才知道）。
  - 拼字符串（2026-12-28）：改 `comptime var` 的右边、`comptime { … }` 和类型函数里，`s = s ++ f.name`、`s = $"{s}, {f.name}"` 都行；洞里是文字、整数、bool，
    不写格式。用例 `run/comptime_text`。
  - 函数里的 `comptime { … }`：块里的循环、分支也在编译期跑；看得见的 `comptime var` 在块里是普通的变量，跑完把新值记回去；读运行时的局部变量是错（S028）；
    `return`、跳到块外面的 `break` / `continue` 不行。不生成代码。
  - 顶层的 `comptime { … }`：模块的函数体都查完以后在编译期跑一次（断言布局、查编译期算的表用，`if (#size_of(T) != 16) #compile_error("…")`）。
  - 类型里的 `comptime { … }`（2026-12-13 加的，自己定的，同 Zig 容器里的 comptime 块）：类型解析完时排上，函数体都查完以后在类型里跑——能直接写类型的成员和泛型的参数；
    泛型的每个实例跑一次，`#compile_error` 跑到才报、附注指到造实例的地方（库查自己的编译期实参用：`fsm.Machine` 查转移表、`ecs.World` 查组件有没有写两遍）。不收 `pub`、属性；用例 `sema/type_comptime`。
  - 块里的 `#compile_error(消息)` 跑到才报（同 Zig；块外照旧是查到就报），消息可以是块里算的字符串。
- 不能做的：在类型函数以外造类型（第 16.2 节）、库定义的注解。
- **并行**（第十五批原定给查询写法加 `.par()`，**改了做法**，2026-12-13 自己定的）：查询的子句要交给别的线程跑，检查器得把 `where` / `let` / `select` 改写成闭包、替它们造上下文，看代码猜不出会开几个线程、在哪里合并；改成 std 的 `tasks.parallel_reduce(pool, n, opts, init, |r, acc| => { … }, |acc, part| => { … })`：照 `parallel_for` 切块，每块从 `init`（单位元）起各自聚合，块里照常写链（`acc.* += seq.items(xs[r.start..r.end]).filter(|x| => …).sum();`），做完按块的先后合并——结果确定、收集的保序，并行在哪、怎么合并都写在调用处（std.md 第 3.1 节，用例 `run/parallel_reduce`）。

### 16.1 编译期解析字符串 DSL

参数写 `comptime s: []const u8` 的函数在编译期拿到字面量，可以拆它、查它、按它展开代码——格式字符串就是这么做的，库也能用同一套写 SQL、正则、路径模板
（Zig 的 `std.core.fmt` 同样的做法）：

```zig
pub fn exec(tx: *Tx, comptime sql: []const u8, args: $A) !void {
    const plan = comptime parse_sql(sql);        // 编译期拆成文本和 {名字} 占位符（写错的返回出错的位置）
    if (plan.bad_at != none) #compile_error_at(sql, plan.bad_at, plan.message);
    for p in comptime plan.params {
        if (!#has_field(A, p.name)) #compile_error_at(sql, p.offset, $"参数 {p.name} 没给");
    }
    var stmt = try tx.prepare(plan.text);         // "update acct set bal = bal - ? where id = ?"
    for p, i in comptime plan.params, [0..) {
        stmt.bind(i, #field(args, p.name)) catch |err| {
            stmt.finish();
            return err;
        };
    }
    const result = stmt.run();
    stmt.finish();
    return result;
}

const re = comptime regex.compile("[a-z]+[0-9]*");   // 编译期编成状态表
```

```c
/* tx.exec("update acct set bal = bal - {n} where id = {from}", .{ .n = n, .from = from }) 的实例（实参是没写类型的结构体，第 5.3 节） */
typedef struct bs_struct_n_i64_from_u32 { int64_t n; uint32_t from; } bs_struct_n_i64_from_u32;
static bs_err db_Tx_exec_s1_bs_struct_n_i64_from_u32(db_Tx *tx, bs_struct_n_i64_from_u32 args) {
    const db_Plan plan = (db_Plan){ .text = BS_STR("update acct set bal = bal - ? where id = ?"), .params = /* 编译期算好的切片 */ };
    bs_res_db_Stmt t1 = db_Tx_prepare(tx, BS_STR("update acct set bal = bal - ? where id = ?"));
    if (t1.err) return t1.err;
    db_Stmt stmt = t1.value;
    bs_err t2 = db_Stmt_bind_i64(&stmt, 0, args.n);
    if (t2) { db_Stmt_finish(&stmt); return t2; }
    bs_err t3 = db_Stmt_bind_u32(&stmt, 1, args.from);
    if (t3) { db_Stmt_finish(&stmt); return t3; }
    bs_err t4 = db_Stmt_run(&stmt);
    db_Stmt_finish(&stmt);
    return t4;
}

static const std_regex_State app_re_states[] = { /* 编译期算好的状态表 */ };
static const std_regex_Regex app_re = { .states = { app_re_states, 9 } };
```

- `comptime` 参数收字符串：每个不同的字符串一个实例，名字带序号（`_s1`），按检查的先后编号（同源码顺序；产物稳定、缓存命中）。整数、bool 的 `comptime` 实参也可以是常量算出来的。
- 解析的函数是普通的函数，在编译期跑（第 16 节）；结果里的切片做成常量数组再切（C 里是复合字面量）。`const plan = comptime …` 这种初值是常量的 `const` 局部变量编译期也能读：`plan.params` 能交给 `for`、`if (plan.bad_at != none)` 编译期就知道，只查走得到的那支。
- 写错了编译时报：`#compile_error(消息)`、`#compile_error_at(字符串参数, 偏移, 消息)` 查到就报错（S029；`comptime { }` 块里和只在编译期跑的函数里——返回 `type`、签名里有 `#StructField` 这些的——`#compile_error` 是编译期跑到才报，
- 编译期求值能通过函数指针调用具名函数（`*const fn`，结构体字段里的也行；2026-12-20），也能造、能调带捕获的 `Fn`（2026-12-28；带捕获的不能当结果留到运行时），
  整个向量的 `#load` / `#store` 照样能算——`s.index_of(…)`、`s.trim()` 这些走向量的方法在编译期解析的函数里直接用。按掩码、按下标读写内存的只在运行时，报 S028。
  条件要调函数才知道的 `if (a.starts_with(b)) #compile_error(…)` 也能写），`_at` 指到调用处那个字面量的第几个字节（中间有转义时会偏）；消息是字符串，或者洞都是编译期就知道的插值字符串。报了以后这个函数后面连带的错不再报（同 Zig 的 `@compileError`），它后面才造的泛型实例里的也不报（2026-12-31；别处正经用着的照报）。（自己定的：解析的函数先查过一遍、在编译期是解释着跑，里面写 `#compile_error` 不管走不走得到都会报，所以写错的地方由解析的函数当值返回，调它的泛型函数用编译期就知道的 `if` 报。）
- 只产生值和展开的调用，不造类型。

### 16.2 类型函数里造类型：`#Struct` / `#Union` / `#Enum`

只能在返回 `type` 的函数里用（用户 2026-12-09 定）：生成的类型名就是类型函数的实例名，每个造出来的类型在 C 里都有确定、好猜的名字。

```zig
pub fn Partial(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for f, i in #fields(T), [0..) { fs[i] = .{ .name = f.name, .type = ?f.type, .default = null }; }
    return #Struct(&fs);
}

pub fn apply(base: $T, patch: Partial(T)) T {                  // 只覆盖写了的字段
    var out = base;
    for f in #fields(T) {
        if (#field(patch, f.name)) |v| #field(out, f.name) = v;
    }
    return out;
}

const hover = apply(style, .{ .bg = .ACCENT });
const merged = apply(apply(base, theme_patch), user_patch);     // 层层合并（vue-tsx-pro 那种）
```

```c
typedef struct ui_Partial_ui_Style { bs_opt_ui_Token bg; bs_opt_ui_Token fg; bs_opt_f32 radius; } ui_Partial_ui_Style;

/* apply(style, …) 的实例：for 展开成每个字段一句 */
static ui_Style ui_apply_ui_Style(ui_Style base, ui_Partial_ui_Style patch) {
    ui_Style out = base;
    if (patch.bg.has) out.bg = patch.bg.value;
    if (patch.fg.has) out.fg = patch.fg.value;
    if (patch.radius.has) out.radius = patch.radius.value;
    return out;
}
```

- 类型函数：返回 `type` 的函数（名字用 PascalCase）。调用在检查时就跑完（第 16 节的解释器），得到类型；同样的参数是同一个类型（实例算过一次就记下）；类型函数自己不生成 C。返回的 `struct { … }` 里能用前面算好的局部常量和类型，也能写自己（`fn Chain(T: type) type { return struct { next: ?*Chain(T) = null }; }`，字段、方法、运算符的签名都行；写在 `struct { … }` 外面的不行，那时还没有它；2026-12-22 自己定的）。参数写 `T: type`（类型只能在编译期给）。里面的 `comptime var` / `comptime const` 就是 `var` / `const`（整个函数都在编译期跑），别处写还不支持。
- 方法也能是类型函数，接收者写 `comptime self`：`const Topic = query.table("t_topic").fields(.{ … });`（用户 2026-12-23 定：构建链的末尾直接就是类型，不用外面再包一层）。
  接收者要编译期就知道（链是写着的，或者存成了 `const spec = comptime table("t");`），运行时的值报 S028；写类型的地方都能这样写。
  这种方法读着是链上的一步，名字照方法用 `snake_case`；得到的常量是类型，按类型名查。普通方法也能写 `comptime self`，体里拿它当编译期的值用（用例 `run/type_method`）。
- `#Struct(字段)`：字段是 `#StructField` 的切片（或者指向数组的指针），每项 `.{ .name, .type }`；字段名正好是 `"0"`…`"n-1"`、都没有默认值时造出来的是元组（照着 `#fields(元组)` 抄的就是这样；能按位置解构，元素一样就是同一个类型，`std.core.io.all` 的结果靠它；自己定的）；造出来的类型名是类型函数的实例名（`Partial(Style)`，C 里 `ui_Partial_ui_Style`，同泛型实例在用到的文件里带守卫定义）。一个类型函数的实例只造一个；字段名重名、不合法、没填是编译错误（S028）。
- 编译期参数（`comptime spec: $S`）的实参调了函数时（构建链 `table("t").fields(.{ .id = Cols.i64_().primary() })`），交给编译期的解释器算成常量
  （2026-12-21，自己定的，同 Zig 的 comptime 参数；用例 `run/comptime_builder`）；算出来要是整数、bool、字符串或者由它们组成的结构体、数组。
  参数写了类型的，实参照它查（2026-12-27 修的：以前要函数的地方写 `0` 也收下，跑起来跳到空地址）；参数是函数的（`comptime f: *const fn () T`）体里直接调 `f()`（用例 `run/comptime_fn_param`）。
- 属性（2026-12-21，自己定的：ORM 的实体改成构建链以后，链在编译期变成属性，读属性的代码不用改）：`#StructField` 的 `.attrs` 收一组库定义的属性的编号——
  `#fields(T)` 抄来的照原样，或者 `#attr_set(.{ Pk{}, Column{ .name = n } })` 在编译期跑的代码里造（值按各项的类型落成常量；第二个参数给已有的一组时接在它后面，按条件一个个加）；`#Struct(字段, #attr_set(.{ … }))`
  的第二个参数是类型上的属性。`#attr(f, T)` / `#attr(类型, T)` 照常读（用例 `run/struct_attrs_built`）。
- `#StructField` 的 `.default`：字段的默认值（`.{ .bg = .ACCENT }` 没写的字段用它）；按同一项的 `.type` 查（`.type` 检查时就知道的话，`null`、字面量直接落到那个类型），不写是没有默认值。`#fields(T)` 给的项还不带原来的默认值。
- `#Union(变体)`：带标签的联合，变体也是 `#StructField`（自己定的：`#fields` 拿联合的变体给的就是它，不另造 `#UnionField`），`.type = void` 是没有载荷；标签枚举跟着造（`ui_OneOf_ui_Value_Tag`）。`#Enum(成员)`：成员是 `#EnumField .{ .name, .value: i64 }`，值不能重；标签是放得下这些值的最小整数。`#fields(枚举)` 给 `[N]#EnumField`。
- 只造数据（字段、变体），不造方法：要方法就让类型函数返回一个写好方法的 `struct { … }`（普通的泛型），或者写对它们通用的函数（上面的 `apply`）。
- 字段的顺序就是列表的顺序（C 的布局确定）；重名、不合法的名字是编译错误。同样的参数得到同一个类型（按"类型函数 + 参数"缓存）。
- 能做的：`Partial(T)`、`Pick(T, …)`、`Omit(T, …)`、ORM 的列代理 `Cols(User)`、`io.select` 的结果联合、从结构体推出校验和序列化。
- **std 的一套类型函数**（用户 2026-12-09 按建议定，照 TS 那套；2026-12-28 做进 `std.core.types`）：`Partial(T)` / `Required(T)` / `Pick(T, &.{ "id", "name" })` / `Omit(T, &.{ … })` /
  `Merge(A, B)`（同名的用 B 的）/ `KeyOf(T)`（字段名的枚举）/ `FieldType(T, "name")`（联合的是那一种带着的）/ `ArgsOf(F)`（参数的元组，配 `#call`）；字段的默认值跟着走，名字写错是编译错误、说有哪些。
  返回类型是内建的 `#return_type(F)`；条件类型就是类型函数里的编译期 `if`。没做 `Readonly`：字段没有只读这一说，不想让人改的给 `*const T`。

### 16.3 从值推类型：schema

类型函数能收编译期的结构体值（用户 2026-12-09 按建议定，zod 的做法）：一份定义同时得到类型、校验、解析和序列化，不用注解：

```zig
const user_schema = comptime schema.object(.{
    .name = schema.str().min(1).max(32),
    .age = schema.int(u8).range(0, 150),
    .email = schema.str().email().optional(),
});
pub const User = schema.Infer(user_schema);         // struct { name: []const u8, age: u8, email: ?[]const u8 }

var issues: [4]schema.Issue = undefined;
const n = user_schema.check(&u, &issues);           // 一共几处不对（嵌套的、数组里的每一处都算），前面的记进 issues；issues[0].at 印出来是 address.lines[2].text
const u2 = try user_schema.parse(a, json_text, &issues); // 解析（std.core.json）+ 校验

// 原因默认是一句英文；给人看的接 .msg(…)，改的是刚加的那条限制的（2026-12-23，界面库的表单要）
const mail = schema.str().min(1).msg("请填写邮箱").email().msg("邮箱格式不对");
const age = schema.int(u8).min(18).msg("要满 18 岁");  // 数除了 range 也有 min / max
const who = schema.str().max(4).must(no_spaces, "不能有空格"); // 长度按字数（码点）；没有现成的限制自己写个函数（2026-12-25）

// 已经有结构体时反过来：从类型推 schema，要加限制的字段用 with 换掉
const book_schema = comptime schema.of(Book).with(.{
    .title = schema.str().max(80),
    .tags = schema.array(schema.str().min(1)).max(8).optional(),
});
```

- `schema.object(…)` 这些是普通的函数，在编译期跑（全局常量的初值要调函数得写 `comptime`，第 16 节），结果是描述结构的常量值；
  `schema.Infer(comptime s: $S) type` 是类型函数，收编译期的结构体值，给出用 `#Struct` 造的类型。
- 做法（自己定的，`std/core/fmt/schema.bsl`）：每种 schema 是一个结构体（`Str`、`Num(T)`（整数、浮点，`int(T)` / `float(T)`）、`Bool`、`Array(S)`、`Any(T)`、`Optional(S)`、`Object(F, T)`），`Out` 是它描述的类型，`reason(v)` 给不对的原因；
  限制的方法（`min`、`range`、`email`、`optional`……）返回改过的一份。`check` 用 `for` 走字段，展开成一个字段一段的代码（没有运行时的反射），
  不分配：不对的写进调用方给的 `[]Issue`、返回个数。
- 要的语言能力：`comptime` 参数收编译期的结构体 / 数组 / 可选（实参要调函数的就在编译期算，参数写了 `comptime`，看签名就知道；实例的符号名里编序号 `v1`、`v2`，同字符串的 `s1`）；
  `comptime s: $S` 从实参推 `S`；类型里的类型别名当值（`return S.Out;`）；`const User = schema.Infer(s);` 是类型的别名（调的是 PascalCase 的类型函数 / 构造器时按类型名查命名）。
- `parse(a, text, &issues)` 是 `std.core.json` 按描述的类型解析、再 `check`，有不对的字段时返回 `error.invalid`（第五批做了）。
- `schema.of(T)`（第五批做了）：按字段的类型挑没有限制的 schema（字符串 `str`、数 `int` / `float`、`bool`、别的切片 `array`、枚举 `Any`、`?X`、嵌套的结构体递归 `of`，别的编译错），
  `Out` 就是 `T` 本身；`with(.{ … })` 换掉几个字段的 schema（换上的描述的类型要和字段一样、字段要有，不然编译错）。`with` 是泛型的方法（第 12 节）。
  字段的限制只能写在 schema 那边（语言里没有库定义的注解）。

## 17. 和 C、C++

**目标**（用户 2026-12-09 改）：能调 C、能导出给 C 用就够；**不保证 C 的每样东西都对得上**，对不上的跳过、报出来，要用就手写几行 C 包成对得上的函数。
C++ 一样：只经 C 接口互通；C++ 库要和 basalt 共用内存、线程池、锁时，经钩子（第 17.5 节、[std.md](std.md) 第 9 节），不生成 C++ 的转接层。

常驻进程里 clang 读头文件（C++ AST），把声明翻成一个 basalt 模块做类型检查；调用按 clang 算的 C 调用约定生成（结构体怎么拆、传地址还是按值），
结构体布局一律拿 clang 算的，`static inline` 由 clang 生成定义（[daemon.md](daemon.md) 第 2.2 节验证过）。下面的等价的 C 就是"照原名调用"。

### 17.1 在包里登记

```jsonc
// package.jsonc
{
  "name": "app",
  "c": {
    "sources": ["vendor/sqlite3.c", "shim/physics_c.cpp"],  // C / C++ 源文件：同一个 clang 编，和程序一起链，按内容缓存
    "include": ["vendor", "shim"],
    "defines": { "SQLITE_THREADSAFE": "1" },
    "libs": ["z"],                                         // 系统库、预编译好的库（.lib / .so）
    "hooks": true,                                         // 包里的 C / C++ 经 basalt_std.h / .hpp 用 std 的分配器、锁、任务池（std.md 第 9 节）
    "modules": {                                           // 头文件起名成模块
      "sqlite": { "headers": ["sqlite3.h"], "strip_prefix": ["sqlite3_", "SQLITE_"] },
      "win":    { "headers": ["windows.h"], "defines": { "WIN32_LEAN_AND_MEAN": 1 }, "link": ["user32"] },
      "phys":   { "headers": ["physics_c.h"], "strip_prefix": ["phys_"] }
    }
  }
}
```

- `"sources"` 能写通配（2026-12-26 自己定的，`std.core.text.glob` 的写法）：`["vendor/Jolt/**/*.cpp", "!vendor/Jolt/Compute/**"]`，`!` 去掉前面配上的，按名字排；一个文件也配不上的报 B001。
  文件夹里多了、少了文件会重编。
- `strip_prefix`：basalt 里写 `sqlite.open`、`sqlite.OK`，链接的符号还是 `sqlite3_open`、`SQLITE_OK`（只是 basalt 这边的名字，C 一个字不改）。
- 第三方库优先把源码放进 `"sources"`：只要我们的工具链就能编，调试信息齐全，按内容缓存只编一次。

### 17.2 调用：名字和类型照 C

| C | basalt |
|---|---|
| `int` / `unsigned` / `long` / `size_t` | `i32` / `u32` / Windows 上 `i32`、Linux 上 `i64` / `usize` |
| `T *` | `?*T`（C 的指针可能为空） |
| `const char *` | `?[*:0]const u8` |
| `const wchar_t *` / `wchar_t *`（`LPCWSTR` / `LPWSTR`） | `?[*:0]const u16` / `?[*]u16`（Linux 上是 `i32`）；文字换过去 `text.to_utf16(a, s)`，换回来 `text.from_utf16(a, w)`，定长的数组、缓冲区到头一个 0 为止用 `text.from_utf16_z(a, &info.szDevice)` |
| `void *` | `?*anyopaque` |
| `int (*)(void *, int)` | `?*fn (?*anyopaque, i32) i32` |
| `T[N]` | `[N]T`；参数写成数组的（`float m[16]`）在 C 里就是指针：`?[*]f32` |
| `struct` / `union` / `enum` | 同名；自然布局的结构体照字段翻；`_Alignas`、`#pragma pack`、位域、`union` 的字段经 C 包装读写（`x()` / `set_x(v)`，偏移和位布局由 clang 算） |
| 常量宏 `#define N 4` | 编译期常量。整数的照 C 用：放在要别的整数类型的地方、放得下，就是那个类型（`win.Sleep(win.INFINITE)`、`flags: u32 = win.A \| win.B`，2026-12-31；没人要类型时是它在 C 里的类型）；整数转成的指针（`INVALID_HANDLE_VALUE`、`IDC_ARROW`）是指针常量 |
| 函数式宏 `#define lua_pop(L, n) …` | 像函数一样调：`lua.pop(l, 1)`，参数的类型由 clang 推（见下） |
| 匿名成员 `struct { int kind; union { int a; float b; }; }` | 同 C 在外面取：`x.a()`、`x.set_a(3)`；`union { … } data` 叫 `thing_data`，`x.data.a()` |
| `static inline` 函数、变参函数（`printf`） | 直接调（`static inline` 由 clang 生成定义；变参按 C 的调用约定传，都验证过） |

对不上的（不保证；读头文件时跳过，`basalt dump c-import` 列出跳过了哪些、为什么）：`va_list` 参数、`long double`、`_Complex`、
`setjmp` / `longjmp`（会跳过 显式清理代码）、语句宏和拼名字（`##`）的宏、没有原型的旧式函数。要用就在包里写几行 C，把它包成参数、结果都对得上的函数。

没有头文件、只要一两个函数时自己声明就行：`extern fn printf(format: [*:0]const u8, ...) i32;`。标准库不链 C 库也有的（`malloc`、`strlen`、`sin`……）用它自己的，
别的自动链系统的 C 库（2026-12-30；以前 Linux 上要在包里写 `"libc": true`，Windows 的调试版报链不上 `printf`）。

做法（自己定的，第五批，`compiler/cinterop/`）：
- `import sqlite;` 时进程内的 clang 读模块的头文件，把声明翻成一段 basalt 源码当一个模块（照 Zig 的 translate-c），之后和别的模块一样检查、生成；
  只翻模块写的那几个头文件里的声明，连着它们带进来的、同一个文件夹里的（`hb.h`、`SDL.h` 这种总头文件；要在包给的 `include` 文件夹里找到的，它们带进来的系统头文件不算，自己定的）。写的就是系统的头文件时（`windows.h`、`sys/stat.h`），它带进来的系统头文件都算，C 标准库的那些除外（2026-12-31；以前 `CloseHandle`、`FILETIME`、`struct stat` 一个都没有）；它们用到的别处的结构体跟着翻，`size_t` / `int32_t` 这类常见的 typedef 直接对上。生成的模块的警告不报。
- 函数是 `extern fn`，`strip_prefix` 去掉的名字用 `@link_name("sqlite3_open")` 记着链接用的名字；全局变量是 `extern var`；
  `static inline` 函数生成一个 C 包装（`__bs_w_名字`，和包里的 C 源文件一起编），basalt 调包装；变参函数写 `...`。
- `void *` 是 `?*anyopaque`（新加的内建类型：没有字段的一块内存，只经指针用、`as` 转成别的指针）；`const char *` 是 `?[*:0]const u8`（C 的字符串），
  不带 `const` 的 `char *` 和 `signed` / `unsigned char *` 是 `?[*]u8`（多半是缓冲区；自己定的）；
  只有前置声明的结构体是空结构体（只当指针用）。
- 结构体的布局和按顺序排的自然布局一样时照字段翻；不一样的（`#pragma pack`、`alignas`、位域）和 C 的 `union` 翻成大小、对齐都对的一块（按值传、当指针用都对），
  字段经 C 包装读写：每个字段一对 `__bs_get_结构体_字段` / `__bs_set_…`（和 `static inline` 的包装一起编），结构体上是 `x()` / `set_x(v)` 方法（第五批做了）。
  自己定的：不给 basalt 加显式偏移的结构体——偏移、位域的布局交给 clang 算最不会错（位域在不同的 ABI 里排法不一样），多一次调用可以接受；
  数组、结构体字段的方法给指着它的指针（`e.key().code`、`d.i()[1]`，2026-12-29），翻不了类型的没有方法（生成的注释里列着）。包装都是 `weak`：两个包读同一个头文件时链接只留一份。
  这样的结构体（和含着它的）按值进出 C 函数时不直接调：SysV 按字段分类（packed 里没对齐的字段让整个走栈、只有浮点的走 SSE），
  一块字节的分类不一样——生成一个按指针收的 C 包装（`__bs_v_名字`，clang 照真的声明按值转交），basalt 这边的签名照旧是按值的。
- 枚举类型是整数类型的别名，枚举常量是同名的编译期常量（C 里它们就是整数，常拿来按位或）。
- 对象式的宏让 clang 求值（另跑一趟，每个宏一个 `static const __auto_type __bs_m_X = (X);`），整数、浮点、字符串的成了常量，类型照 C 的。
- **函数式的宏翻成函数**（2026-12-29 自己定的，取代“不翻、在包里写 C 包一层”：Lua 的 `lua_pop` / `lua_tostring`、zlib 的 `deflateInit`、Vulkan 的 `VK_MAKE_API_VERSION` 都是宏，
  不翻就等于这些库用不了）。类型不猜，让 clang 说（`selfhost/cinterop/cmacro.bsl`）：当 C++ 再读一遍头文件，每个宏拿“能转成任何类型”的实参调一次，它被转成了什么、那个参数就是什么类型；
  明写着转换的（`(char *)(L)`）给什么指针都行，是 `?*anyopaque`；参加算术、比较的转不了，当 `int`；拿来取字段的（`(B)->n`）看哪个结构体有这些字段，只有一个的就是它。返回类型是 `__typeof__(宏(…))`。之后和 `static inline` 一样走 C 包装，体里就是那个宏；
  没用到的包装不编进程序。体只是另一个函数的名字的（`#define lua_strlen lua_rawlen`）是它的别名。翻不了的列在跳过的里：参数拿去拼名字、变成字符串（`#`、`##`）、是类型名（`sizeof(t)`）、要求写字面量的，变参的。
  拿 `int` 当类型的宏（`MAX(a, b)`）只收 `int`。例子和取舍的用例：`run/package_c_macros`。
- 紧跟着长度的字符串（`const char *s, size_t len`：下一个参数是整数，名字是 `len`、`length`、`size`、`n`、`sz`、`nByte`，或者 `s` 的名字加上 `len` / `size`）
  不要求结尾有 0，是 `?[*]const u8`：`lua.pushlstring(L, s.ptr, s.len)`（2026-12-31 自己定的，以前要写 `s.ptr as [*:0]const u8`）。去掉前缀撞上关键字的加 `_`（`lua_type` 是 `lua.type_`）。
- `static const` 的一个数、一段字符串（代替宏的写法：Vulkan 的 64 位标志）值变不了，也成了常量；别的 `static` 变量每个 C 文件各有一份，不翻。
- **手感照 C**（2026-12-29 自己定的，拿 Lua、cgltf 写真程序撞出来的）：C 的结构体字面量里没写的字段是 0（同 C 的 `{ .x = 1 }`，`cgltf.options{}`）；`[:0]const u8` 和编译期就知道的文字直接当 `const char *` 交；
  `?*T` 能当 `?*anyopaque`（`void *`）；“指针 + 个数”用 `c.slice(d.meshes, d.meshes_count)` 当切片（空指针是空的）；`c.span(p)` 也收 `char *`；C 库用 `malloc` 要来、归你的用 `c.free`。
- 用到没翻过来的名字时报错说为什么、怎么办：翻不了的宏叫你包一层 C 函数；声明在模块没写的头文件里（只是被带进来）的，说是哪个头文件、加进 `"headers"`。
- 去掉前缀以后撞名的，先声明的用短的、后来的用全名：Lua 的 `lua_error` 是 `c.error_`，`luaL_error` 照旧叫 `c.luaL_error`（2026-12-28 自己定的，以前后来的那个没了）。
- C 的标签和普通的名字撞上时（`struct stat` 和 `stat()`）标签叫 `struct_stat`；和 basalt 的关键字、基本类型名撞的后面加 `_`。
- 翻不了的写在生成的源码末尾（名字 + 原因）；`basalt dump c-import 入口.bsl` 打出程序 import 到的 C 模块翻成的源码和 C 包装。
- 读头文件翻成的模块同样按读到的头文件缓存（第十二批，build.md 第 4.3 节）：头文件没变就不再让 clang 读一遍。
- `"sources"` 里的 C / C++ 源文件进程内编、按内容缓存（同 ccache 的 direct 模式：键里有参数、源文件和它实际读到的头文件的内容，clang 的依赖收集给出的清单；运行时也走这套），
  编的参数和读头文件的 `-I` / `-D` 一样，C++ 的（`.cpp` / `.cc` / `.cxx`）按 `gnu++23`；`"libs"` 和模块的 `"link"` 交给链接。
  有 C++ 源文件时按 C++ 链，C++ 的运行时静态链进去（Windows 是 llvm-mingw 的 libc++ / libunwind，Linux 是 libstdc++），产物只依赖系统的 C 运行时；
  C++ 只经 `extern "C"` 的接口互通，异常不能穿过 basalt 的栈帧（在 C++ 那边 catch）。

```zig
import sqlite;

pub fn open(path: [:0]const u8) !*sqlite.sqlite3 {
    var db: ?*sqlite.sqlite3 = null;
    if (sqlite.open(path.ptr, &db) != sqlite.OK) {
        _ = sqlite.close(db);
        return error.open_failed;
    }
    return db.?;
}
```

```c
#include "sqlite3.h"

bs_res_sqlite3_ptr app_open(bs_slice_const_u8 path) {   /* [:0]const u8：ptr[len] 是 0 */
    sqlite3 *db = nullptr;
    if (sqlite3_open((const char *)path.ptr, &db) != SQLITE_OK) {
        (void)sqlite3_close(db);
        return (bs_res_sqlite3_ptr){ .err = BS_ERR_open_failed };
    }
    return (bs_res_sqlite3_ptr){ .value = BS_CHECK_NONNULL(db) };
}
```

字符串：
- 字面量直接能给 `[*:0]const u8`（字面量本来就以 0 结尾）：`sqlite.exec(db, "begin", …)` → `sqlite3_exec(db, "begin", …)`；
- 切片给 C：`const z = c.dupe_z(a, s);`，用完调用 `c.free_z(a, z);`（`z` 是 `[:0]u8`，`z.ptr` 是 `[*:0]u8`）；
- C 给回来的：`c.span(p)` 给 `[:0]const u8`（不拷贝，长度是 `strlen(p)`）。还没做：栈上缓冲的 `c.buf_z(&buf, s)`。

运行时才载的库：`var lib = try c.Library.open("x.dll");`，用完所有符号再调用 `lib.deinit();`，`lib.symbol(*fn (i32) i32, "abs")` 给 `?*fn (i32) i32`
（`GetProcAddress` / `dlsym` 的结果写 `as` 转成函数指针，照 C 的调用约定调）。

指针之间的转换也写 `as`：`ud as *u32` → `(uint32_t *)ud`。

### 17.3 回调

- 没有捕获的 lambda 直接给 C 的函数指针参数，生成签名对得上的 `static` 函数（第 13.2 节）。
- 做法（自己定的，第五批）：`*fn` 一律按 C 的调用约定——经它调照 clang 算的传法拆参数；取 basalt 函数（或没有捕获的 lambda）的地址取的是一个按 C 约定的转接函数
  （`名字.cfn`，内联以后就没了），`extern` 的 C 函数就是它自己；C 里写不出来的签名（只在 basalt 里用的）照 basalt 之间的约定。
- 带捕获的：`Fn` 的布局是 `{ call(void *ctx, …), ctx }`，**上下文在第一个参数**，和 C 里"回调 + `void *userdata`"的惯例对得上，`.call`、`.ctx` 分开传就行：

```zig
fn count_rows(db: *sqlite.sqlite3) !u32 {
    var n: u32 = 0;
    const each: Fn(i32, ?[*]?[*:0]u8, ?[*]?[*:0]u8) i32 = |cols, vals, names| => { n += 1; return 0; };
    if (sqlite.exec(db, "select * from t", each.call, each.ctx, null) != sqlite.OK) return error.query_failed;
    return n;
}
```

```c
typedef struct { uint32_t *n; } app_count_rows_l1_ctx;
static int32_t app_count_rows_l1(void *ctx_, int32_t cols, char **vals, char **names) {
    app_count_rows_l1_ctx *ctx = ctx_;
    *ctx->n += 1;
    return 0;
}
static bs_res_u32 app_count_rows(sqlite3 *db) {
    uint32_t n = 0;
    app_count_rows_l1_ctx l1 = { &n };
    const bs_fn_i32_u8_ptr_ptr_u8_ptr_ptr_i32 each = { app_count_rows_l1, &l1 };
    if (sqlite3_exec(db, "select * from t", each.call, each.ctx, nullptr) != SQLITE_OK) return (bs_res_u32){ .err = BS_ERR_query_failed };
    return (bs_res_u32){ .value = n };
}
```

- `userdata` 在最后一个参数的 API：写没有捕获的 lambda，自己把 `userdata` 转回去（`ud as *State`）。

### 17.4 包一层：好用的接口

直接调 C 是第一层；常用的库在 basalt 里包一层薄的（结构体 + 方法 + 错误 + 切片 + 显式释放），不花运行时代价，等价的 C 也一眼看懂：

```zig
pub const Db = struct {
    raw: *sqlite.sqlite3,

    pub fn open(path: [:0]const u8) !Db { … }
    pub fn close(self: Db) void { _ = sqlite.close(self.raw); }
    pub fn exec(self: Db, comptime sql: []const u8, args: $A) !void { … }   // 第 16.1 节：编译期拆 SQL、查参数
};

fn demo(x: i64) !void {
    var db = try Db.open("app.db");
    const result = db.exec("insert into t values ({x})", .{ .x = x });
    db.close();
    return result;
}
```

```c
typedef struct app_Db { sqlite3 *raw; } app_Db;   /* 和一个指针一样大，放寄存器里传 */
```

### 17.5 C++：经 C 接口；C++ 库经钩子共用我们的资源

- **有 C 接口的 C++ 库**（`extern "C"` 的头文件，各家 SDK 的 C API、cimgui 这类）：和 C 一样登记、`import`；C++ 源文件进 `"sources"`，进程内用 clang++ 编，自动链 C++ 标准库。
- **只有 C++ 接口的**：在包里（或 fork 里）手写一个 `extern "C"` 的转接文件，只包要用的那几个，几十行：

```cpp
// shim/physics_c.h
#ifdef __cplusplus
extern "C" {
#endif
typedef struct PhysWorld PhysWorld;
PhysWorld *phys_world_new(float gravity);
int phys_world_step(PhysWorld *w, float dt);      // 0 = 成功
void phys_world_free(PhysWorld *w);
#ifdef __cplusplus
}
#endif

// shim/physics_c.cpp
#include "physics_c.h"
#include <physics/World.hpp>
extern "C" PhysWorld *phys_world_new(float g) { return reinterpret_cast<PhysWorld *>(new physics::World(g)); }
extern "C" int phys_world_step(PhysWorld *w, float dt) {
    try { reinterpret_cast<physics::World *>(w)->step(dt); return 0; } catch (...) { return 1; }   // 异常在这里接住
}
extern "C" void phys_world_free(PhysWorld *w) { delete reinterpret_cast<physics::World *>(w); }
```

```zig
import phys;
const w = phys.world_new(9.8) ?? return error.out_of_memory;
const code = phys.world_step(w, 1.0 / 60.0);
phys.world_free(w);
if (code != 0) return error.step_failed;
```

- C++ 的异常不能穿过 basalt 的栈帧（basalt 的函数都是 `nounwind`）：转接文件里接住，转成返回值。
- **C++ 调 basalt**：`#include` 生成的 C 头文件（第 17.6 节，带 `extern "C"`），要包成类就在 C++ 那边自己包。
- **只认 MSVC 的 C++ 库**：fork 一份改成能用 llvm-mingw 编，或者只用它的 C / COM 接口（[build.md](build.md) 第 5 节）。

**钩子**（用户 2026-12-09 定）：basalt 把分配器、任务池、锁、日志、IO 导出成 C 的钩子（`basalt_std.h`），C / C++ 库按自己留的钩子接上，
钩子不够就 fork 改——整个进程一个分配器、一个任务池、一套带顺序检查和 Tracy 的锁，不会几个库各开一堆线程抢 CPU。C++ 那边有几个只有头文件的适配器（`basalt_std.hpp`：
`std::pmr::memory_resource`、满足 Lockable 的 `bs::mutex`、并行循环……）。每个库怎么接、IR 里怎么标见 [std.md](std.md) 第 9 节、[llvm.md](llvm.md) 第 6 节。

```cpp
// fork 的 Jolt 里加的 basalt_glue.cpp（进 "sources"）：内存走 basalt 的分配器，作业投到进程的任务池
#include "basalt_std.hpp"
#include <Jolt/Jolt.h>
#include <Jolt/Core/JobSystemWithBarrier.h>

extern "C" void jolt_use_basalt(void) {
    JPH::Allocate = bs_c_malloc;                          // Jolt 留的钩子就是几个全局函数指针
    JPH::Reallocate = [](void *p, size_t, size_t n) { return bs_c_realloc(p, n); };
    JPH::Free = bs_c_free;
    JPH::AlignedAllocate = [](size_t n, size_t a) { return bs_c_aligned_alloc(a, n); }; // 先对齐、后大小，同 C11
    JPH::AlignedFree = bs_c_aligned_free;
}

class BasaltJobSystem final : public JPH::JobSystemWithBarrier {   // Jolt 的作业接口：队列换成 basalt 的任务池
    void QueueJob(Job *job) override {
        job->AddRef();
        bs_tasks_spawn(bs_tasks_default(), [](void *j) { static_cast<Job *>(j)->Execute(); static_cast<Job *>(j)->Release(); }, job);
    }
    // QueueJobs / FreeJob / GetMaxConcurrency（= bs_tasks_concurrency()）……
};
```

### 17.6 导出给 C

```zig
pub export fn geo_dist(a: Vec3, b: Vec3) f32 { … }          // C 名字就是 geo_dist，走 C 的调用约定
@export("geo_list_push") pub fn push(l: *List, x: u32) Status { … }
```

```c
/* 生成的 geo.h（C；带 extern "C"，C++ 直接 include）；省了每个定义外面的 #ifndef */
typedef struct geo_Vec3 geo_Vec3;
typedef struct geo_List geo_List;                       /* 不是 pub 的、只有指针指着：只有名字，C 那边当不透明的句柄 */

struct geo_Vec3 {
    float x;
    float y;
    float z;
};
typedef int32_t geo_Status;                             /* 枚举：标签那么大的整数，值另写一份 */
enum {
    geo_Status_ok = 0,
    geo_Status_full = 1,
};

float geo_dist(geo_Vec3 a, geo_Vec3 b);
/// 放进去一个                                           函数、类型、字段、枚举值上面的说明一起写过来
geo_Status geo_list_push(geo_List *l, uint32_t x);
```

- 导出的签名只能用对得上 C 的类型：整数（8 / 16 / 32 / 64 位）、浮点、`bool`、指针、结构体（布局本来就同 C）、带标签类型的枚举、位标志；
  切片、`?T`、接口值、`Fn` 导出成运行时的 C 结构体（`bs_slice_T`、`bs_opt_T`、`{ ctx, vt }`、`{ call, ctx }`，第 17.7 节反过来的那张表）。
  `!T` 不能导出（S030，用户 2026-12-16 定：错误的编号每次构建都会变）：在里面 `catch` 掉，给自己定的状态。
- 结构体里的字段写不写出来：按值用到的一定写；只有指针指着的，`pub` 的写、不是 `pub` 的和泛型的实例（`HashMap(…)`）只留名字。
- 导不出去的是编译错误（指到那个参数）：泛型和 `comptime` 参数（写一个具体类型的包装再导出）、带标签的联合、其它位宽的整数、`packed struct`（按它的整数导出）。
- IR 要点：导出函数的调用约定也让 clang 算——先生成头文件，再照读 C 头文件的那套算出参数怎么传（和给 C 的回调是同一条路，[daemon.md](daemon.md) 第 2.2 节验证过）。
- 做法（自己定的，第五批）：签名翻成 C 原型交给进程内的 clang 算传法（`cinterop/abi.cpp`）；export 的函数体按 basalt 之间的约定叫 `名字.impl`，
  导出的名字是一个按 C 约定的转接函数（内联后就没了）；头文件生成在 `basalt-out/include/包名.h`，结构体的 C 名字是 basalt 的符号名（`.` 换 `_`，如 `cpkg_main_Vec2`），
  签名里有错误的（钩子的 `basalt_std.h`）才把编号写成 `#define BS_ERR_名字 编号`（和头文件在一起，不另生成 `bs_errors.h`）；包里的 C 源文件的 include 路径里自动有它。

### 17.7 头文件里的运行时类型映射回 basalt 的类型

给直接调的 C 库写的垫片（少数不得不 fork 的库也一样）可以加一组用我们运行时类型的入口（`*_bs`，用户 2026-12-09 定，[build.md](build.md) 第 5.1 节、[std.md](std.md) 第 9.4 节）。
读 C 头文件时认出这些类型，映射回 basalt 的类型，所以这些入口在 basalt 里就是原生的签名（和第 17.6 节导出时是同一张表；只认这几个名字，别的照 C 的类型）：

| C 头文件里 | basalt 看到的 |
|---|---|
| `bs_slice_T` / `bs_slice_const_T` | `[]T` / `[]const T` |
| `bs_opt_T` | `?T` |
| `bs_res_T` / `bs_err` | `!T` / `!void`（错误编号是全程序的，见生成的 `bs_errors.h`） |
| `bs_Allocator`、`bs_Io` | `mem.Allocator`、`io.Io` |
| `bs_fn_…` | `Fn(…)` |

```c
bs_res_usize ZSTD_bs_compress(bs_Allocator a, bs_slice_u8 dst, bs_slice_const_u8 src, int level);
```

```zig
fn compress(a: mem.Allocator, dst: []u8, src: []const u8, level: i32) !usize     // basalt 看到的（strip_prefix 去掉 ZSTD_bs_）
```

- 没有垫片的库照第 17.1～17.4 节直接调、包一层薄的。


### 17.8 把 C 翻成 basalt：`basalt translate-c`

`basalt translate-c lz4.c [-o lz4.bsl] [-I… -D…]`（用户 2026-12-17 定要做的，2026-12-30 做了，`selfhost/cinterop/translate/`）：把一个 C 文件机械地翻成 basalt，
同 Zig 的 `translate-c`。先求跑起来一模一样，再由人（或者模型）改成地道的写法（指针加长度换切片、错误码换 `!T`、`goto` 清理换 `defer`、`malloc` 换分配器），
改一步拿 C 原版对拍一步。做法：进程内的 clang 给完整的语法树（隐式转换、运算是在哪个类型上做的都写着；`native/ast.cpp` 写成紧凑的一段字节，
clang 自己的 `-ast-dump=json` 要大一百多倍——没有进程内 clang 的 macOS 上才读它），照着写成 basalt，过一遍格式化器。二十七万行的 SQLite 翻一遍几秒。

| C | 翻成 |
|---|---|
| `T *` | 指着结构体的 `?*T`，别的 `?[*]T`（C 分不出指着一个还是一排）；`p->x` 是 `p.!.x`，`p[i]` 是 `p.![off(i)]`（下标有符号，`off` 是末尾补的小函数） |
| `char` | 摆着是 `u8`（字符串好用），参加运算时照有符号的展宽；`c == 'x'` 直接比 |
| 无符号的 `+ - *` | `+% -% *%`；有符号的照写（溢出在 C 里是未定义行为，debug 档停在那一行） |
| 隐式转换 | 变宽 `as`、变窄 `#trunc`、换符号 `#bit_cast` |
| `a = b = c`、`x[i++] = y`、`f(), g()` | 藏着的赋值先写成单独的语句；`&&` `\|\|` `?:` 的另一边藏着语句时展开成 `if` |
| `goto`、`case` 贯穿 | 带标签的 `switch`：一段一个分支，`continue :go 2` 就是跳到第 2 段 |
| `union`、位域 | 底下那几个字加按地址取的字段；`packed struct` 的一组 |
| 自己写的变参函数 | 多一个参数 `rest: []const u64`，一个实参一格；`va_arg` 从里面一格格取，能原样交给 `vsnprintf` |
| `__builtin_expect(x, 0)` | `#unlikely(x)` |
| 解引用、除法不查 | 函数上写着 `@unchecked`（第 4.1 节）：发布版和 C 一样快；改地道一个就去掉一个 |
| `#define SIZE (2 * N + 1)` | `const SIZE = 9;`，用的地方写名字；注释、对应的 C 行号都留着 |
| 外面的函数 | 末尾的 `extern fn` |

`#include` 进来的（不是系统的头文件）用到什么翻什么，几个 `.c` 包成一个文件也行。翻不了的写成走到就停的 `#panic("not translated …")`，并且一条条列出来：
内联汇编、SIMD 的内建、`long double`、`#pragma pack(2)` 这种、`_Complex`、变长数组；自己写的变参函数不能当函数指针交出去（写成 `null`）。只翻给本机的（类型的大小照这台机器的 clang 说的），C++ 还没做。

验过（和 clang 编的 C 原版比输出）：**整个 SQLite 3.55**（二十七万行 C，翻出来十二万行、2492 个函数，调试版、发布版的 `speedtest1 --verify` 校验值都和 C 一样，发布版慢 8%：3.7 对 3.4 秒）、整个 Lua 5.4（1075 个函数，官方测试集 31 个文件都过，和 C 一样快）、zlib 的压缩和解压、xxHash、stb_image / stb_image_write / stb_truetype、fastlz、smaz；平时的用例在 `tests/translate/`（`check.py`，调试版、发布版都比）。

### 17.9 调试和编译速度

- basalt、C 库、C++ 库的调试信息同一种（Windows 的 CodeView / PDB、Linux 的 DWARF）：调用栈从 basalt 一路进到 C、C++ 和 DLL，反过来也一样，一个调试器里单步；
  basalt 的帧显示 `.bsl` 的行，C、C++ 的帧显示它们自己的源码（2026-12-09 验证过两个方向）。
- 调试器格式化：运行时带 natvis（VS、VS Code）、lldb 和 gdb 的格式化脚本——切片显示成元素、可选显示值或 null、错误联合显示值或错误名、位标志显示名字。
- 读头文件的结果按头文件内容和宏缓存；`windows.h`、C++ 标准库这类大头文件用常驻进程内存里的预编译开头（[daemon.md](daemon.md) 第 2 节）；
  `"sources"` 里的第三方源码按内容缓存，改 basalt 代码不重编它们。

## 18. 测试和基准

```zig
test "geo：dot 垂直的是 0" {
    try #expect(dot(.{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }) == 0);
}
```

```c
static bs_err geo_test_1(void) { /* geo.bsl:42 "geo：dot 垂直的是 0" */
    const float l1 = geo_dot((geo_Vec2){ .x = 1, .y = 0 }, (geo_Vec2){ .x = 0, .y = 1 });
    const float r1 = 0;
    if (!(l1 == r1))
        return std_testing_fail_cmp_f32("dot(.{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }) == 0", l1, "==", r1, "geo.bsl", 43);
    return 0;
}
/* basalt test 生成一个跑测试的 main：一张表列出全部测试（名字、函数），运行时里的跑法筛选、接住崩溃、打结果 */
BS_TEST_TABLE(geo, { "geo：dot 垂直的是 0", geo_test_1 });
```

- 测试块只在测试构建里生成，和模块在同一个 LLVM 模块里（能调不 `pub` 的函数）；怎么跑、筛选、泄漏和 panic 的处理、`bench` 见 [build.md](build.md) 第 3 节。
- 这台机器跑不了的测试（没有显示器、没装那个字体、没有显卡）自己 `return error.skip;`（2026-12-29 自己定的）：打一行 `skip 名字`，算跳过、不算没过；
  平时就不想跑的打标签（`@tag(.slow)`，build.md 第 3 节）。
- 只给测试用的辅助函数、夹具、类型写 `test fn` / `test const` / `test var`（build.md 第 3 节）：普通构建里没有；普通代码用到报 S034。
- 模糊测试块（用户 2026-12-09 按建议加，LLVM 的 SanitizerCoverage + libFuzzer，两个平台都有）：

  ```zig
  fuzz "json：解析任意字节不崩、解出来的再写回去一样" |data| {
      const v = json.parse(testing.allocator(), data) catch return;
      const bytes = try json.write(testing.allocator(), v);
      const copy = try json.parse(testing.allocator(), bytes);
      try #expect(json.equal(v, copy));
  }
  ```

  （第八批做了）`data` 是 `[]const u8`，体和测试块一样（`#expect`、`testing.allocator()`）。
  带类型的输入（第十五批，做法自己定的，同 Go 的 `f.Fuzz(func(t, a int, s string))`、Rust 的 arbitrary）：`fuzz "…" |n: u16, p: Point, s: []const u8| { … }`，
  参数写了类型（写了一个就都要写）时，输入的字节按类型切成值（`std.diag.fuzz`，测试构建里有模糊测试块时自动读进来）：
  定长的（bool、整数、浮点、枚举、数组、结构体）从前面取、不够补 0，切片先取一个 u32 定长度（按剩下的字节收窄），最后一个参数是切片时拿走剩下的全部，
  可选的、联合先取字节定是哪种，指针指着新分配的一个；切片、指针从这个线程的一个 Arena 分配，下一轮整个放掉（不算泄漏）。
  同样的字节切出同样的值：语料、`basalt test`、`basalt fuzz` 照旧（块收的还是字节，开头切）。别的类型（函数、接口……）是编译错误。语料放在它所在的包的 `fuzz/<名字>/`
  （文件名里不能有的字符换成 `_`，中文照留）：
  - `basalt test`：语料里的每个文件跑一遍，各算一个测试（`json：…[crash-9f2c…]`）；还没有语料时拿空的输入跑一遍。
  - `basalt fuzz <文件> [--time=秒] [-- 名字片段]`：编一个模糊测试块交给 libFuzzer（程序里不止一个时用名字片段挑）。
    所有模块（包括 std）加 SanitizerCoverage（边的 8 位计数、PC 表、间接调用、比较的两边，同 clang 的 `-fsanitize=fuzzer`）和 ASan，
    还是 debug 档（越界、溢出这些检查都在：模糊测试要找的就是它们）。模糊测试块 panic、返回了错误、测试分配器里漏了块，都按崩溃算。
    新找到的输入放在构建目录的 `basalt-out/fuzz-found/<名字>-<语料路径的哈希>/`，下次接着用、不进仓库（自己定的，同 Go 的做法：跑几分钟就是几百个文件）；
    出事的输入先写到 `basalt-out/fuzz/<名字>/`，跑完拷进语料（自己定的：之后 `basalt test` 一直拿它跑，修好以前一直失败，等于自动加了回归测试）。不写 `--time` 就一直跑，到找到崩溃或者 Ctrl+C。
    Windows 上 mingw 的 clang 驱动不认 `-fsanitize=fuzzer`，直接链工具链里的 `libclang_rt.fuzzer`（按 C++ 链）。
  - `basalt fuzz <文件> --minimize [-- 名字片段]`（第十二批）：语料和平时找到的合起来，只留增加覆盖的输入，写进语料（libFuzzer 的 `-merge=1`，挑到临时目录、成功了才换掉语料，打出 N → M 个）。
    libFuzzer 的 merge 在子进程里重跑自己、拼命令行时参数不加引号（Windows 上还经 cmd.exe，正斜杠当开关），语料的目录名就是块的名字、常有空格：
    所以在 `basalt-out/fuzz/` 里、用没有空格的临时目录和相对路径（Windows 上换成反斜杠）跑。
  - 用例：`run/fuzz`（`// #test`，语料在旁边的 `fuzz/` 里）、`run/fuzz_find`（`// #fuzz`：固定的种子、至多一百万轮，要找到崩溃）、
    `run/fuzz_minimize`（`// #fuzz: minimize`：跑完再精简）。
- 覆盖率（第八批做了）：`basalt run / test --coverage`。编译器给用户自己的包（不含 std 和下载的包）插计数、直接写指向 `.bsl` 的 LLVM 覆盖映射，
  程序退出时计数写进 `basalt-out/coverage/<名字>.profraw`；跑完编译器在进程里合并、按行打印每个文件跑到的行和没跑到的行，
  旁边写 `.profdata`（`llvm-cov show` 能直接用）和 `.lcov`（编辑器、LSP 标没跑到的行，第九批接）：

  ```
  coverage: app/main.bsl: 22 of 30 lines (73.3%); not run: 23-25, 41-42; branches 14 of 18, one side never taken: 19, 40
  ```

  做法（自己定的）：一段代码一个真的计数——函数入口、每个分支（if / switch / 条件表达式 / and or 的右边）、循环体、
  跳出（return / break / continue）以后块里剩下的语句——不用映射里的计数表达式（clang 用表达式省计数；我们多几次加法，换来跟着生成走）。
  一行跑了几次按这行上各区域的最大值算（同 llvm-cov），空行、注释、只有括号的行不算。贴进来的 fn 的代码记在它自己的文件里，
  同一段代码在几个函数里（贴了几次、泛型的几个实例）的次数加起来。没实例化过的泛型函数不在报告里。
  按分支（第十二批）：`if`（语句和表达式）、`while` 的条件、`and` / `or` 的左边，真、假两条边各放一个小块插计数，映射里写分支区域（branch region，
  同 clang 的 `-fcoverage-mapping`；也是真计数、不用表达式）；报告里每个文件加“分支 X / Y、有一边没走过的行”，lcov 写 `BRDA` / `BRF` / `BRH`
  （VS Code 插件把它们挂到行上，覆盖率视图里有分支的比例）。编译期就定了的条件（两边都折掉的）不算；测试块里的、`#expect` 没过的那一边也不算（2026-12-25：没过的一边
  本来就不该走到，算进去报告全是“有一边没走过”）。没有能跑的代码的文件不列。
  用例写 `// #coverage`，报告接在输出后面（`run/coverage`）。
- 消毒器（第八批做了）：`basalt build / run / test --sanitize=address`（两个平台）/ `--sanitize=thread`（Linux；Windows 上报错）。
  定义的函数标 `sanitize_address` / `sanitize_thread`、优化管线最后加 LLVM 的插桩 pass（同 clang），运行时和包里的 C 也带 `-fsanitize` 编，链接交给 clang 驱动；
  Windows 的 ASan 是动态库，连同它用的 libc++ / libunwind 拷到 exe 旁边。`builtin.sanitize`（`.none` / `.address` / `.thread`）让 std 换做法：
  改了做法（自己定的）：`heap.Gpa` 在消毒时不自己切页、全都找系统（消毒器拦 malloc 这一族，每块的边界都准），不再手工给 ASan 标空闲的块；
  运行时让出自己的崩溃处理、标准输出不缓冲（消毒器报了错直接中止进程）。用例写 `// #sanitize: address`（`run/asan`、`run/tsan`）。
  还没做：有栈协程切栈时告诉 ASan（`__sanitizer_start_switch_fiber`，现在可能误报）、UBSan（basalt 自己的 debug 档检查已经盖了大半）。

- `#expect_snapshot(值)`：值写成文字（`{v}`），和测试文件旁边 `__snapshots__/<文件名>/<测试名>-<第几个>.txt` 里存着的比；不一样、还没有存过都算失败，看过没问题用 `basalt test --bless` 收下（build.md 第 3 节）。
- `#expect(比较)` 失败时打印原文和两边的值：`geo.bsl:43: dot(…) == 0 不成立：左边 0.5，右边 0`；两边各算一次。参数不是一个比较（`== != < <= > >=`）时只打印原文。
- power assert（第十五批，自己定的做法）：测试构建里，条件中能打出来的子表达式（数、`bool`、字符串、枚举、错误、十进制、定点；常量不算）按算的先后
  存进隐藏变量，失败时在那一行后面一个个打出 `  price * qty = 37.5`（运行器的 `expect_note`，按值的类型插值）——值还是只算一次、先后不变；
  按内容比的（可空、结构体、数组、元组、重载的 `==`）逐行写 `  left = Point{ .x = 1, .y = 2 }`、`  right = …`；枚举写名字；`x != null`、`s is .rect` 写 `x`、`s` 是什么；`xs.eql(ys)` 这种调用写两个切片（2026-12-28，以前只说 failed，或者报标签的编号）；
  `or` 的右边不提前存（左边不成立时才算），所以只打左边的；一个 `#expect` 至多记 16 个。不是文本的字节（图、压缩过的数据）只打开头十六个和一共多少，长的切片一样（2026-12-26）。
  `a and b and c` 一段段算（2026-12-28）：没过时先写是哪一段（`m.text.contains(want) = false`），再写那一段里的值；后面的段照短路的规矩不算。

## 19. 并发（库）

语言只给 `threadlocal`（第 3 节）、`#Atomic` 和 `#Vector`（第 6.2 节）；线程、锁、任务、协程、IO 都是库，完整的设计、各种锁、边界情况见 [std.md](std.md) 第 2、3 节。

```zig
var hits: #Atomic(u64) = 0;               // 平时用 std.core.atomic.Atomic(u64)，它包着这个
_ = #atomic_rmw(&hits, .add, 1, .relaxed);

fn load_level(pool: *tasks.Pool, a: mem.Allocator, lv: *Level) !void {
    return tasks.group(pool, |g| => {
        const mesh = try g.spawn(load_mesh, .{ a, "level.mesh" });
        lv.mesh = try mesh.wait();
    });
}

fn patrol(e: *Enemy) co.Error!void {                              // 按帧推进的脚本（有栈协程，co.spawn 起）
    while (true) {
        e.walk_to(.{ .x = 0 });  try co.wait_frames(60);          // 被取消时返回 error.canceled
        e.walk_to(.{ .x = 10 }); try co.wait_frames(60);
    }
}
```

```c
static _Atomic(uint64_t) app_hits = 0;
(void)atomic_fetch_add_explicit(&app_hits, 1, memory_order_relaxed);

static bs_err app_load_level(std_tasks_Pool *pool, bs_Allocator a, app_Level *lv) {
    /* tasks.group(pool) |g| { … } 展开 */
    std_tasks_Group g1;
    std_tasks_Group_init(&g1, pool);
    std_tasks_Future_app_Mesh *mesh = std_tasks_Group_spawn_app_load_mesh(&g1, (app_load_mesh_Args){ a, BS_STR("level.mesh") });
    bs_res_app_Mesh t1 = std_tasks_Future_app_Mesh_await(mesh);
    if (t1.err) { std_tasks_Group_cancel(&g1); return t1.err; }   /* 回调 出错：先取消、等其余的退出 */
    lv->mesh = t1.value;
    bs_err t2 = std_tasks_Group_wait(&g1);
    if (t2) return t2;
    return 0;
}
/* std.core.co 的有栈协程是运行时里的切栈 + basalt 写的调度；std.thread.tasks 是 basalt 写的工作窃取（std.md 第 3 节） */
```

- 原子（第六批做了）：`#atomic_load` / `#atomic_store` / `#atomic_rmw` / `#atomic_cmpxchg`（和 `_weak`）/ `#fence` / `#spin_hint` 收 `*T`，
  内存序写全名（`.relaxed` … `.seq_cst`，枚举字面量或者编译期就知道的枚举值），运算是 `.xchg .add .sub .and_ .or_ .xor .nand .min .max`（`and` / `or` 是关键字，同 `#TypeKind` 加 `_`）；
  不合法的组合（`load` 用 `.release`、`store` 用 `.acquire`、cmpxchg 失败的序带 release、`fence` 用 `.relaxed`）编译期报错；`cmpxchg` 给 `?T`：成功是 `null`、失败是当前的值（同 Zig）。
  改了做法（自己定的）：不做 `#Atomic(T)` 类型——生成 C 时它对着 `_Atomic`，直接出 IR 以后原子是读写指令上的、不是类型上的，
  少一种类型；`std.core.atomic.Atomic(T)` 包一层（方法收 `comptime order: Order`）。`threadlocal` 的每次访问经 `llvm.threadlocal.address`（第六批补上）。
  要按自己的大小对齐：32 位 x86 上 `u64` 平常只按 4 对齐、s390x 上 `u128` 按 8——给那个目标编的时候，原子操作作用在没写 `@align(8)` 的字段、变量上是错误（S025，2027-01-02）；经指针的看不出来，debug 档跑的时候查。
- `spawn` 收"函数 + 参数元组"（第 5.3 节），参数按值拷：循环里 spawn 也安全；不拷的场景（`parallel_for`）照常用 lambda。
- 等 IO 的函数照样显式收一个 `Io`（同 Zig 0.17 的 `std.Io`），同一段代码能跑在事件版（自己写的 IOCP / io_uring 事件循环 + 有栈协程）和阻塞版上；不分同步、异步两种函数（没有 `async` / `await`，第 19.1 节）。

### 19.1 协程和生成器：只有有栈的

用户 2026-12-17 定（取代 2026-12-09 加回的 `async` / `await` / `yield`）：语言里没有无栈协程，`async`、`await`、`yield` 不是关键字；协程都是 `std.core.co` 的有栈协程（自己写，切栈在运行时，[std.md](std.md) 第 3.2 节）。
理由：函数不分同步、异步两种（等 IO 的函数在事件版里就是让出协程，同 Zig 0.17 的 `std.Io` 和它的 fiber 后端），资源照常用 `defer` / `errdefer`、取消就是让出点返回 `error.canceled`，
调试器里协程的调用栈是完整的（一段独立的栈），编译器不用做协程的拆帧。

```zig
import std.core.co;

fn count(y: *co.Yielder(u32), n: u32) !void {        // 生成器的体：第一个参数是 Yielder
    for i in [0..n) { try y.put(i as u32); }           // 交出一个值、停下；被放掉时 put 返回 error.canceled
}

fn patrol(e: *Enemy) !void {                           // 按帧推进的脚本
    while (true) {
        e.walk_to(.{ .x = 0 });  try co.wait_frames(60);
        e.walk_to(.{ .x = 10 }); try co.wait_frames(60);
    }
}

pub fn main() !void {
    var sum: u32 = 0;
    for x in co.generator(u32, .{}, count, .{10 as u32}) { sum += x; }   // for 结束、提前 break 时放掉
    var c = try co.spawn(.{}, patrol, .{&enemy});
    defer c.deinit();                                  // 还挂着就取消，等它退出后再释放栈
    c.resume();                                        // 每帧一次
}
```

- `co.generator(T, opts, f, args)`：`f(y, args…)` 跑在自己的栈上，`next()` 跑到下一个 `y.put(x)`、给出 `x`，体做完是 `null`；体返回别的错误时 `next()` 给 `null`、`err()` 拿到它；栈要不到时停下（同 `mem.alloc`）。
  提前放掉还挂着的（`deinit`、`for` 里 `break`）：停着的 `put` 返回 `error.canceled`，体经 `defer` / `errdefer` 收尾退出。（查询写法去掉以后，惰性的序列是 std.core.seq 的链，第 14.1 节。）
- 热的循环里要零开销的序列，写带 `next()` 的迭代器结构体（`std.core.seq` 的做法），不用生成器。
- 并发等 IO：`io.Group`、`io.future`、`io.select`、`io.with_timeout`，事件版里每个是一个有栈协程（[std.md](std.md) 第 3.3 节）；协程绑在创建它的线程上，多核用多个循环或任务池。

### 19.2 GPU 的计算核（SPIR-V，用户 2026-12-14 定）

用户 2026-12-14 定：没有系统的目标先做 GPU；先做 **SPIR-V 计算核**（basalt 写的计算核编成 Vulkan 的 SPIR-V，引擎的计算 pass 用；AMDGPU 暂时不管）；
GPU 的代码写在**单独的模块**里、`--target=` 编，宿主经 std 加载；`@kernel` 标入口、std 给线程号、屏障、共享内存（自己定的：放在包 `std.gpu`——拆包以后的一个 std 包，`import std.gpu` 不用写 deps；计算核那边只用 `std.core`，宿主那边要 `std.sys`）；Windows 上的 SPIR-V 后端
由自己编的工具链带全部目标的 libLLVM（docs/toolchain.md 第 3 节）。12-11 定的“图形着色器用 Slang、basalt 用 `@layout` 对齐布局”照旧。
下面的细节是自己定的（照 clang 把 HLSL 的计算着色器编成 Vulkan 的 SPIR-V 的做法：入口、线程号、资源、共享内存、屏障的 IR 都照它）：

```zig
// kernels.bsl：宿主的 #gpu_module("kernels.bsl") 构建时把它编成 .spv、嵌进程序（单独编：basalt build kernels.bsl --target=spirv-vulkan）
import std.gpu;

@shared var tile: [64]f32 = undefined;                       // 工作组共享（Workgroup）

@kernel(64)
pub fn reverse_scale(out: gpu.RwBuffer(f32), src: gpu.Buffer(f32), k: f32) void {
    const i = gpu.global_id().x;
    const l = gpu.local_id().x;
    tile[l] = src[i];
    gpu.barrier();                               // 工作组里的都到这里、共享内存的写都看得见
    out[i] = tile[63 - l] * k;
}

// 宿主（普通的 basalt 程序）
var k = try dev.kernel(#gpu_module("kernels.bsl"), "reverse_scale");
try k.dispatch(.{ out, src, 2.0 as f32 }, .{ n / 64, 1, 1 });   // 缓冲按先后绑定，2.0 进 push constant
```

| basalt | IR / SPIR-V |
|---|---|
| `--target=spirv-vulkan` | 三元组 `spirv-unknown-vulkan1.3-compute`（Vulkan 1.3：Radeon、Mesa 的 lavapipe 都有）；出 `.spv`，没有运行时、没有 `main`。各模块照常生成（出 bitcode），最后在进程里链成一个模块：入口以外的函数改成内部的、标 `alwaysinline`，哪个档都跑 O2 再出码（存储缓冲的句柄当参数传给别的函数时 SPIR-V 的后端会崩，内联、SROA 以后才收得下，2026-12-14 试过） |
| `@kernel(x)` / `@kernel(x, y)` / `@kernel(x, y, z)` `pub fn f(…) void` | 生成没有参数的入口 `void f()`，带 `"hlsl.shader"="compute"`、`"hlsl.numthreads"="x,y,z"`；参数在入口里造好（下面两行）再调体 |
| 参数 `gpu.Buffer(T)` / `gpu.RwBuffer(T)` | 存储缓冲：按参数的先后是描述符集 0 的绑定 0、1、2……；值是句柄 `target("spirv.VulkanBuffer", [0 x T], 12, 0 / 1)`（`llvm.spv.resource.handlefrombinding`），能当值传给别的函数 |
| 别的参数：32 / 64 位的数、它们的向量、`@layout(.std430)` 的结构体（一份设置写成一个结构体，2026-12-29） | 一个 push constant 块：addrspace(13) 的全局变量 `名字.push`（`external hidden externally_initialized`，同 clang 的 `[[vk::push_constant]]`），字段按参数的先后、各按自己的对齐（`#size_of` / `#align_of`，宿主排字节的规矩一样），后端出 Offset、Block；一共不过 128 字节（Vulkan 保证的最小值），别的类型、超了都是检查时报（S025）。AMD 那条路（amdgcn）只收数 |
| `b[i]`、`b[i] = v` | `llvm.spv.resource.getpointer`（StorageBuffer，addrspace(11)）+ load / store；不能取地址（`&b[i]` 报错：Vulkan 的 SPIR-V 是逻辑寻址，指针不能存、不能乱指） |
| `b.len` | 还没有：LLVM 23.1.7 的 SPIR-V 后端只定义了 `OpArrayLength`、不生成它（`getdimensions` 是给图像的，2026-12-14 试过选不出指令），个数当 push constant 传；检查时报清楚 |
| 元素是 `@layout(.std430)` 的结构体 | 字段在算好的偏移上（宿主那边一样），GPU 的模块里补空用 `[n x i32]`、不放撑对齐的 `[0 x …]`（SPIR-V 里写不出零长数组、8 位的存储要额外的能力），偏移由后端按字段出 |
| `#atomic_rmw(&b[i], .add, 1, .relaxed)` 这些 | `&b[i]` 直接交给原子内建；指令标 `syncscope("device")`（不写是系统范围、SPIR-V 里的 CrossDevice，Vulkan 不认）。**临时的**：LLVM 23 的后端给 relaxed 的原子也带存储类的语义位，Vulkan 不认，GPU 上 relaxed 按 acquire / release / acq_rel 出（顺序更强，结果照样对），后端修了就撤 |
| 浮点 `as` 整数（饱和） | 不用 `llvm.fpto[su]i.sat`（后端出成带 SaturatedConversion 的，那是 OpenCL 的）：直接转，再用 select 处理低于下界、不低于上界、NaN（NaN 经 `llvm.spv.isnan`：`fcmp uno` 在 SPIR-V 里是 OpUnordered，也只有 OpenCL 有） |
| `@group(g) @binding(b) var x: gpu.Uniform(T) = undefined;`（模块里，图形着色器的 uniform 块，2026-12-20；`gpu.Buffer(T)` / `RwBuffer(T)` 也能这么写成模块变量，不只是计算核的参数） | 资源变量不是内存里的变量：用到的地方现造句柄（`llvm.spv.resource.handlefrombinding(g, b, 1, 0)`）。uniform 是 `target("spirv.VulkanBuffer", [1 x T], 2, 0)`，`x[0]` 取那一个 T（`llvm.spv.resource.getpointer`，addrspace(12)），取字段不用写 `[0]`：`camera.view` 就是 `camera[0].view`；布局是 std140：成员对齐到 16、结构体大小补到 16 的倍数（所以示例里都用 `#Vector(4, f32)`）。WGSL 是 `@group(g) @binding(b) var<uniform> x: T;`，`x[0]` 就是 `x`。`tests/spirv/uniform.bsl`：SPIR-V 过 spirv-val，WGSL 在真 WebGPU 里画对 |
| `@group(g) @binding(b) var t: gpu.Texture2D(f32) = undefined;`、`var s: gpu.Sampler() = undefined;`、`gpu.sample(t, s, uv)` / `gpu.sample_level(t, s, uv, lod)` / `gpu.load(t, coord, lod)`（纹理和采样器，图形着色器，2026-12-20；`load` 按整数坐标 `#Vector(2, i32)`（3D 和数组是 3 个分量）取一个像素、不用采样器，`OpImageFetch` / `textureLoad`，`tests/spirv/texture_load.bsl`）。纹理的分量类型：`f32`（能 `sample`）、`i32` / `u32`（整数纹理，只能 `gpu.load`，不插值；`load` 返回 `#Vector(4, 分量类型)`；SPIR-V：有符号的是 `spirv.SignedImage`，WGSL：`texture_2d<i32>` / `<u32>`；`tests/spirv/texture_int.bsl`）。1D 纹理 `gpu.Texture1D(T)`（`#GpuTexture(T, 3)`）：坐标是标量（采样 f32、`load` i32），SPIR-V 是 `Dim1D`（带 `Sampled1D` 能力）、WGSL 是 `texture_1d<T>`，`tests/spirv/texture1d.bsl`（真 WebGPU 里着色器模块编译无消息）；`gpu.TextureCube(T)`（`#GpuTexture(T, 4)`）：立方体纹理，坐标是 vec3 方向，只能采样、`gpu.load` 报错，SPIR-V `DimCube`、WGSL `texture_cube<T>`，`tests/spirv/texture_cube.bsl` | 和 uniform 同一套写法（模块变量）。结果是 `#Vector(4, f32)`；现在只认 f32 的 2D 纹理。SPIR-V：`target("spirv.Image", float, 1, 2, 0, 0, 1, 0)` 和 `target("spirv.Sampler")`，采样是 `llvm.spv.resource.sample` / `samplelevel`（过 spirv-val）；WGSL：`texture_2d<f32>` / `sampler` / `textureSample` / `textureSampleLevel`（真 WebGPU 里读回像素对）。`tests/spirv/texture.bsl` |
| `@shared var x: T = undefined;`（模块里，只在 GPU 的模块） | addrspace(3)（Workgroup）的全局变量；下标照常，同样不能取地址 |
| `@vertex` / `@fragment` `pub fn f(…) R` | 图形着色器的入口（一个模块里各一个以上都行），宿主按函数名建管线。片元函数的参数**照先后**接顶点函数给的结构体的字段，名字不看；用不着后面的可以不写全，中间用不着的前面加 `_`。名字都对得上、先后没有一个顶点函数对得上的是错误（S025，2027-01-02：在中间添了一个字段、别的片元函数没跟着改，编得过、读到的是别的东西） |
| `@binding(b)`、`@group(g)`（不写是 0 号组） | 模块里的资源变量（上面两行）在描述符集里的位置 |
| `#GpuBuffer(T, 可写)` / `#GpuTexture(T, 维)` / `#GpuSampler()` | `std.gpu` 的 `Buffer` / `RwBuffer` / `Uniform` / `Texture2D`…… / `Sampler` 包着的类型，程序里写 `gpu.` 的名字 |
| `#gpu_id(.global)`（`.local`、`.group`、`.groups`）/ `#gpu_barrier()` / `#gpu_vertex_index()` / `#gpu_instance_index()` / `#gpu_frag_coord()` / `#gpu_set_position(v)` / `#gpu_ddx(x)` / `#gpu_ddy(x)` / `#gpu_discard()` | `std.gpu` 同名函数包着的内建，程序里写 `gpu.` 的名字（下面几行）；只在 GPU 的目标上能生成 |
| `#gpu_sample(t, s, uv)` / `#gpu_sample_level(t, s, uv, lod)` / `#gpu_load(t, coord, lod)` | 同上：`gpu.sample` / `gpu.sample_level` / `gpu.load` 包着的 |
| `gpu.ddx(x)` / `gpu.ddy(x)`、`gpu.discard()`（`@fragment` 里，2026-12-26） | `x`（f32 或它的向量）在右边、下边那个像素上差多少：`llvm.spv.ddx` / `ddy`（`OpDPdx`），WGSL 是 `dpdx` / `dpdy`。`discard` 这个像素的颜色、深度都不写（SPIR-V 上到这里就结束，WebGPU 上后面的照样跑完，别指望哪一种）：`llvm.spv.discard`（`OpKill`）、WGSL 的 `discard`。`tests/spirv/cutout.bsl` |
| `gpu.global_id()` / `local_id()` / `group_id()` / `num_groups()` | `#Vector(3, u32)`：`llvm.spv.thread.id` / `thread.id.in.group` / `group.id` / `num.workgroups` |
| `gpu.barrier()` | `llvm.spv.group.memory.barrier.with.group.sync`（执行和工作组内存一起） |
| `#sqrt`、`#sin` 这些 | LLVM 照 GLSL.std.450 出 |
| 浮点的 `#min` / `#max` | `llvm.minnum` / `llvm.maxnum`（GLSL.std.450 的 NMin / NMax；别的目标用的 minimumnum / maximumnum LLVM 23 的 SPIR-V 后端选不出指令，2026-12-24） |
| 向量按运行时的下标取分量（`q.radius[i]`） | 整个向量读出来再 `extractelement`（OpVectorExtractDynamic）；向量在变量里时也不走分量的地址（那样后端翻 load 时崩，2026-12-24）。用例 `tests/spirv/quad.bsl` |
| 后端没有、算错的运算 | 饱和运算、`#clz` / `#ctz`、`#copy_sign`、是不是 NaN、有符号乘的溢出、`#round`：优化完以后换成它有的（`selfhost/llvm/spirv/ops.bsl`）；结果和处理器上一样（用例 `run/gpu_numbers`、`tools/check/gpu_same.py`，2026-12-29） |
| 数组、结构体的地址 | SPIR-V 里没有运行时挑出来的指针：优化器把 `if (c) xs[i] = v else ys[j] = v` 合成一处写、把 `xs[i + 1]` 写成两步走的，每个读写照变量的类型重新走一遍（`selfhost/llvm/spirv/pointers.bsl`）——几个变量里挑的，读都读出来再挑、写分支去做 |
| 出完的 `.spv` | 每个入口的接口只留它的调用树里用到的全局变量（`selfhost/llvm/spirv/index.bsl`，同 spirv-opt 的 `--remove-unused-interface-variables`）：LLVM 23 的后端把所有全局变量列进每个入口，几个计算核各有 push constant 时每个入口都“有几个”，Vulkan 不许 |

- GPU 的模块里不能用的（检查时报，只查走得到的代码）：分配、IO、线程、`Fn` 值和函数指针、递归、取存储缓冲 / 共享内存的地址、`[*]T`、`threadlocal`、协程；
  运行时检查（越界、溢出）在 GPU 上不做——没地方报（同 release 档）。std 里能用的：`std.core` 的基本类型和数学、编译期的东西、`std.gpu`。
- 缓冲的元素：数、向量、`@layout(.std430)` / `.scalar` 的结构体（和宿主那边一个定义，布局一样）。
- 计算核的模块**构建时自动编、嵌进程序**（用户 2026-12-14 定）：宿主的代码里 `const kernels = #gpu_module("kernels/k.bsl");`（路径相对这个文件），
  构建宿主时编译器另把那个模块按 `spirv-vulkan` 编成 `.spv`、把字节嵌进程序（同 `#embed_file`：改了它宿主跟着重编，进构建的指纹），
  值是 `[]const u8`；不用另跑一遍 `--target=spirv-vulkan`、不用在运行时找文件。`basalt check` 宿主时它按 `spirv-vulkan` 查那个模块（不编）。
  计算核放在自己的目录、自己一个包，`package.jsonc` 写 `"target": "spirv-vulkan"`（自己定的，build.md 第 2 节）：宿主的包 check / test 时不把它当宿主的代码查，
  两边共用的（设置的结构体、一样的算式）就写在计算核的包里，宿主照常引用：`import .kernels.blur.{Settings};`——那边的入口、`@shared`、
  资源变量在宿主这儿只登记，体不查，直接调入口报 S025 说要经 `dev.kernel` 下发（2026-12-29）。
  LSP 打开计算核的文件按 GPU 的目标查（`@kernel`、`@shared` 不报错）。
  入口只算要编的那个文件自己的（2026-12-26 自己定的）：同一个文件夹里几个着色器都叫 `vs` / `fs` 也不撞；那个文件自己没有入口时（只管把几个计算核凑到一起），带进来的每一个都算。
- 宿主那边的 `std.gpu`（`std/gpu/host.bsl`：Vulkan 1.3 的计算——选设备、缓冲、按 `.spv` 建管线、描述符集、下发、等完）经 `vulkan-1.dll` / `libvulkan.so.1` 调
  （`sys.Library` 运行时载，载不到时 `Device.init` 报 `error.no_vulkan`；绑定在 `std/gpu/vulkan.bsl`，照 Khronos 的 `vulkan_core.h` 手写计算用到的四十几个函数）：

  ```basalt
  var dev = try gpu.Device.init(a);                       // 第一个有计算队列的 GPU
  var out = dev.buffer(f32, n) catch |err| {
      dev.deinit();
      return err;
  };
  var k = dev.kernel(#gpu_module("kernels.bsl"), "reverse_scale") catch |err| {
      out.deinit();
      dev.deinit();
      return err;
  };
  const result = k.dispatch(.{ out, src, 2.0 as f32 }, .{ n / 64, 1, 1 });
  k.deinit();
  out.deinit();
  dev.deinit();
  return result;
  ```

  自己定的：缓冲先只做宿主看得见、不用刷新的（`HOST_VISIBLE | HOST_COHERENT`），宿主直接读写、不另拷；管线在第一次下发时按缓冲的个数建、以后照用
  （管线布局都声明 128 字节的 push constant 范围，计算核用的是前面一段）；元组里的元素编译期按类型分（缓冲 / 数），和计算核的参数对上靠先后；
  下发一次等一次（录命令、交给队列、等栅栏）。设备上的缓冲叫 `DeviceBuffer`，免得和计算核参数的 `gpu.Buffer` 撞名。
- 测试：用例标 `// #tags: gpu`（`run/gpu_dispatch`：几个入口、共享内存、再下发一次、push constant、结构体元素、原子加），载不到 Vulkan 的机器上跳过；
  出的 `.spv` 过 `spirv-val --target-env vulkan1.3`（CI 上也过：装 `spirv-tools`）。控制流在出 SPIR-V 之前先整理成结构化的（LLVM 的 `lower-switch`、`fix-irreducible`、`unify-loop-exits`、`structurizecfg`，2026-12-24：后端自己整理时，内联进几层 `if` 的提前 `return` 出不合法的模块、显卡驱动不一定挑出来），SPIR-V 不按 O2 选指令（机器级的公共子表达式消除会把指令插在 `OpSelectionMerge` 和分支之间），用例 `tests/spirv/flow.bsl`。出完的模块再修整四遍（`selfhost/llvm/spirv/index.bsl` 的 `tidy`）：入口的接口只留用到的变量；取成员的 64 位下标换成 32 位的（常量换成一样值的 32 位常量，从窄的整数扩出来的直接用扩之前的值）；后端补的辅助函数（循环移位没有对应的指令，补一个 `spirv.llvm_fshl_i32`）带的“对外可见”的修饰和 `Linkage` 的能力去掉；没人用的定义（资源名字的字符串留下的 8 位整数常量等）删掉——模块只声明用得到的能力（平常只有 `Shader`，不用设备开 `shaderInt8` / `shaderInt64`；向量按运行时的下标取分量时下标也用 32 位的）。源码里没写 8 位、64 位的整数，优化器自己引进来的也不留（2026-12-24，界面库画彩色字形的着色器撞上的）：SPIR-V 的函数带 `no-jump-tables`（一串“等于某个小整数”不并成 `i8` 的查表），缩成 8 / 16 位的 `switch` 在出之前放回 32 位（`selfhost/llvm/target.bsl` 的 `widen_switches`）；着色器里自己写 `u8` / `u64` 照旧可以，那时设备要开对应的特性。LLVM 23 的 SPIR-V 后端“把选择式认成 FaceForward”的合并规则有错（删掉别处还在用的指令、符号反），编译器初始化时把它关了（`selfhost/llvm/target.bsl`；给上游的说明草稿在 `basalt-out/upstream/spirv-faceforward.md`，没发）。范围的字面量（`for i in [0..16)`）是 `usize`、在 SPIR-V 上是 64 位：着色器里要 32 位的写 `[0 .. 16 as u32)`；参数的检查在 `sema/gpu_kernel`（`sema/` 的用例也照包里写的 `"target"` 查）；本机的 Radeon 经 Vulkan 跑，
  Linux 上（WSL、GitHub CI 装 `mesa-vulkan-drivers`）用 Mesa 的 lavapipe（CPU 实现的 Vulkan）跑。
- AMD 的 GPU 经 HIP（`std/gpu/hip.bsl`，2026-12-20）：`#gpu_module("k.bsl", "amdgcn-amdhsa")` 编出 `.hsaco`，`gpu.HipDevice.init(a)`、`dev.buffer(T, n)`、`dev.kernel(#gpu_module(…), "入口", .{ 64, 1, 1 })`（工作组的大小在这里给）、`k.dispatch(.{ out, src, 3.0 as f32 }, .{ n / 64, 1, 1 })`：缓冲和数都按先后成为计算核的参数（没有 push constant），缓冲整份拷上去、跑完整份拷回来；载不到 HIP 运行时是 `error.no_hip`、没有 AMD 的卡是 `error.no_gpu`。
- 分几步做：① 目标、入口、缓冲、线程号、屏障、共享内存、出 `.spv`（做了；Windows 上编译器载的是 `tools/toolchain/toolchain.ps1` 下的带全部目标的 libLLVM）；
  ② `#gpu_module`、宿主的 `std.gpu`、在 lavapipe / Radeon 上跑用例（做了）；③ push constant（数）、结构体元素、原子操作（做了，2026-12-14）；
  以后再说的：subgroup、向量和结构体的 push constant、④ 检查时报不能用的写法、⑤ LSP、调试信息。

- **光线查询**（2026-12-26 自己定的）：`gpu.trace(slot, from, way, near, far)` 给 `Hit{ t, u, v, triangle, tag }`（没打中 `t` 是负的；`tag` 是实例另外带的 24 位，写在加速结构的“着色器表偏移”里，拿来说是哪一个物件，2026-12-31），`gpu.blocked(…)` 只看有没有挡着。加速结构绑在描述符集 0 的第 `slot` 号（编译期的常量，一个模块一个）。
  显卡要有 `VK_KHR_ray_query`；LLVM 23 的 SPIR-V 后端没有这几条指令，它们先出成外部函数、修整产物时补上体（`selfhost/llvm/spirv/rays.bsl`）。WGSL 没有这个功能。用例 `tests/spirv/rays.bsl`。

### 19.3 嵌入式：裸机（用户 2026-12-14 定写法）

先 Cortex-M（`thumbv7em-none-eabihf` 这些），再 rv32imac、AVR、MSP430（plan.md“其他操作系统和 CPU 架构”一行）。没有系统：只用 `std.core`（std.md 第 0.3 节），
没有运行时的 C、线程、堆（要分配的自己给 `mem.Allocator`：`mem.FixedBuffer`、arena）。

```basalt
import std.cortex_m;                                 // 启动代码、中断、semihosting（std 的嵌入式包）

const Gpio = struct { data: u32, dir: u32 };                 // 布局同 C
const led: *volatile Gpio = #ptr_from_int(*volatile Gpio, 0x4002_5000);

pub fn main() noreturn {                             // 复位以后 std 的启动代码拷好 .data、清好 .bss 再调它
    led.dir = 1;
    while (true) {
        led.data ^= 1;                               // 经 *volatile 的每次读写都是 volatile：不合并、不删、不重排
        cortex_m.wfi();
    }
}

@interrupt(.SysTick)                                 // 进向量表的 SysTick 那一格
fn tick() void { … }
```

- **volatile 是指针上的修饰**（同 Zig、C；用户定的）：`*volatile T`、`[*]volatile T`，经它的每次读写是 volatile 的读写（LLVM 的 `load volatile` / `store volatile`），
  寄存器排成结构体（布局同 C）用一个指针整个指过去；`*T` 能当 `*volatile T` 用，反过来不行（`as` 也不行）。等价的 C 是 `volatile T *`。
  经它的字段、下标还是 volatile 的位置，取地址得 `*volatile`（`&regs.data` 是 `*volatile u32`）；`v |= m` 是一次 volatile 的读、一次 volatile 的写；
  整个结构体的读写是 volatile 的 `memcpy`；切片不带 volatile，所以不让切（要一段就下标 `[*]volatile T`）。C 头文件里的 `volatile T *` 导入成 `*volatile T`；
  CMSIS 那种字段上的 volatile（`__IO uint32_t CTRL`）还没带过来，指向它的指针自己写成 `*volatile`。
- **内联汇编是内建 `#asm`**（用户定的，不加新的语法）：`#asm("mrs {0}, primask", .{ .out = .{ "=r", u32 } })`、`#asm("cpsid i", .{ .clobber = .{"memory"} })`；
  模板照 LLVM 的内联汇编（约束串同 GCC / Clang），输入、输出、clobber 用匿名结构体具名给（同 Rust 的 `asm!`），有输出时结果是它的值，
  不写 `.pure = true` 的都当有副作用（不删、不挪）。写全了是
  `#asm("add {0}, {1}, {2}", .{ .out = .{ "=r", u32 }, .in = .{ .{ "r", a }, .{ "r", b } }, .clobber = .{"cc"}, .pure = true })`：
  模板里 `{0}`、`{1:w}`（带修饰）是第几个操作数（先输出、后输入，同 LLVM 的编号），`{{`、`}}` 是花括号本身，`$` 照写；
  约束、clobber、模板都是编译期的字符串；操作数是整数、浮点、指针、向量，输入要有类型（`3 as u32`）；`.pure` 的要有输出；
  输出先只有一个（要多个的以后按结构体返回做）；x86 上是 AT&T 的写法（LLVM 的默认）。
  x86 上每段汇编都当改了标志位（同 clang；LLVM 在 x86 上不认 `"cc"`，2026-12-31 因此算错过）。
  起了名字的标号（`done:`）每一处自动接上不一样的号（2026-12-31 自己定的，LLVM 的 `${:uid}`、同 clang 的 `%=`）：函数内联到几处不会重复定义；写了 `.globl` 的不动。
- **启动和中断由 std 给**（用户定的，同 Rust 的 cortex-m-rt）：std 的嵌入式包给向量表、复位处理（拷 `.data`、清 `.bss`、调 `main`）、默认的中断处理；
  `@interrupt(.名字)` 把函数放进向量表的那一格；`main` 返回 `noreturn`。芯片的内存（FLASH、RAM 的起点和大小）写在 `package.jsonc`，
  链接脚本由编译器按它生成（build.md）。panic 在嵌入式上停下来（调试器接着时先 `bkpt`），测试里经 semihosting 报出去再退出。
- **测试在 qemu 里跑**（用户定的）：`qemu-system-arm` 模拟 Cortex-M3 / M4 的板子（lm3s6965evb、mps2-an386），输出和退出码经 semihosting
  （std 给 semihosting 的 `io.Writer`），CI 和本机的 WSL 都能跑。
- 目标（自己定的：同 Rust 的这几个）：`--target=thumbv6m-none`（Cortex-M0、M0+）、`thumbv7m-none`（M3）、`thumbv7em-none`（M4F、M7F，
  硬浮点）、`thumbv8m.main-none`（M33、M55）；CPU 默认是每档最常见的核（cortex-m0plus / m3 / m4 / m33），别的用 `--cpu=cortex-m7` 选。
  产物是 `.elf`（qemu、烧录工具、调试器都认；要 `.bin` / `.hex` 另做）。`builtin.os` 是 `.none`。
- 内存写在根包的 `package.jsonc`：
  `"memory": { "FLASH": { "origin": "0x0800_0000", "length": "256K" }, "RAM": { "origin": "0x2000_0000", "length": "64K" } }`；
  编译器按它生成链接脚本（`selfhost/driver/bare.bsl`，照 cortex-m-rt 的 `link.x`：向量表在 FLASH 的开头、栈顶是 RAM 的末尾、
  `.data` 的初值在 FLASH）。固件的包可以同时写 `"target": "thumbv7em-none"`，`basalt build` 不用每次带 `--target=`、LSP 按它查（build.md 第 2 节）。目标是 Cortex-M 时编译器总读进 `std.cortex_m` 的 `rt.bsl`：向量表、复位（开 FPU、拷 `.data`、清 `.bss`、
  调编译器生成的 `bs_main`）、默认的异常处理、panic 和错误的报告、`memcpy` 这几个；`import std.cortex_m` 是写程序用的
  （`wfi`、开关中断、`critical`、`semihosting.print`）。`@interrupt(.SysTick)` 的函数导出成 `SysTick`，代替链接脚本里默认的 `DefaultHandler`。
- 芯片的外设中断（IRQ）按编号把名字写在根包的 `package.jsonc`：`"interrupts": ["WWDG", "PVD", "", …]`（自己定的，同 cortex-m-rt 的 `device.x`；名字照芯片手册 / SVD，
  空着的编号写 `""`）。编译器在 `bs_main` 旁边生成那段向量表（`__INTERRUPTS`，`.vector_table.interrupts` 段，接在内核的异常后面），链接脚本给每个名字
  `PROVIDE(名字 = DefaultHandler)`；`@interrupt(.USART1)` 也收这些名字。ARMv6-M 至多 32 个、别的至多 480 个。用例 `bare/interrupts` 往 NVIC 的 ISPR 写一位由软件触发。
- 测试：`tests/cases/bare/` 的用例是带 `package.jsonc` 的目录，`// #targets: thumbv6m-none, thumbv7em-none` 列编给哪几档，
  `basalt test-cases` 在 `qemu-system-arm` 上对应的板子（microbit、lm3s6965evb、mps2-an386、mps2-an505）跑、比输出和退出码；
  PATH 里没有 qemu-system-arm 时跳过（Windows 上；WSL、Linux 的 CI 里跑）。
- `@naked`（自己定的，同 Zig 的 `callconv(.naked)`）：没有栈帧的函数，体只能是 `#asm`——HardFault 的跳板（先看用的是 MSP 还是 PSP 再跳进处理函数）、
  按特殊约定返回的运行时函数（`__aeabi_uldivmod` 的商在 r0:r1、余数在 r2:r3）。汇编里要调别的函数时把它当 `"X"` 的输入（`.in = .{.{ "X", f }}`，模板里 `bl {0}`），
  LTO 看得见这个引用、不会把它删掉。参数只能是整数、浮点、`bool`、指针（按 C 的约定一个一个寄存器，汇编自己读；`#asm` 的输入只能是函数或常量，
  不能引用参数，同 clang），返回 `void` 或 `noreturn`，走到末尾是 `unreachable`。带参数是为了用 basalt 写有栈协程的上下文切换（`std.core.context` 各架构的 `context_switch`，自己定的）。
- LLVM 在 Cortex-M 上要调的运行时函数（compiler-rt 的 builtins 那一份）用 basalt 写在 `std/cortex_m/builtins.bsl`（自己定的，同 Zig 的 compiler_rt），
  和 `rt.bsl` 一起总读进来、没用到的链接时删掉：`memcpy` 这几个、M0 的 32 位除法和 clz、64 位的除法（`@naked` 的 `__aeabi_uldivmod`）、M0 上 64 位的乘和移位、
  M0 / M3 的 f32 和除了 M33 的 f64（`std.core.math.soft_float` 的 `Soft(F)`、`soft_int`）。`__aeabi_*` 在硬浮点的 eabihf 上也按基本的约定调
  （浮点放在整数寄存器里），签名都写成位模式的整数（`fn __aeabi_dadd(a: u64, b: u64) u64`），两种浮点 ABI 都对得上；实现里不用它们自己实现的那种运算（会调回自己）。
- 分几步做：① `*volatile`、`#asm`（做了）；② 目标、链接脚本、`std.cortex_m`、qemu 上的用例（做了）；
  ③ `@naked`、编译器要的内建（做了，`bare/builtins` 在三档上跑）、外设中断（IRQ）的那段向量表（做了，`"interrupts"`）；④ GitHub 的 CI 装 qemu 跑 bare/；
  之后 rv32imac、AVR、MSP430。
- 裸的 WebAssembly：`wasm32-none`（网页里跑的，2026-12-28；`wasm32-unknown-unknown`、`wasm32-freestanding` 也认）和 `wasm64-none`（memory64，2026-12-18；
  都是自己定的）走同一条路：`bare_runtime` 是 `std.wasm`（入口 `_start`、panic 和错误的报告、标准输出、`memcpy` 这几个），没有链接脚本（线性内存由 wasm-ld 排）。
  - 程序自己的 `extern fn` 是从模块 `env` 导入的（别的模块、别的名字写 `@wasm_import`），`export fn` 是导出的；它们在目标文件里另有前缀，和标准库里同名的
    （网页给的 `log`、对数 `log`）不撞。没有 `main` 也行，只要有 `export fn`。
  - 标准库要宿主给的只有几个（输出、退出、参数、钟、时区、随机数：`std/wasm/page.js`，Node 里 `tools/ci/wasm_run.mjs`）；数学函数用自己写的（`std/crt/libm`）。
    文件、进程、套接字、线程在这类目标上各有一份 `*.none.bsl`，都报 `unsupported`，所以 `import std.io` 照常。
  - 产物旁边放一份 `.js`（`std/wasm/page.js`，名字换好）；`--release` 把 DWARF 拆到 `名字.debug.wasm`，模块里留 `external_debug_info`。用例 `bare/wasm_page`。

## 20. 热重载：按函数打补丁

用户 2026-12-09 按建议定，取代 cr.h（整个 DLL 换）。`basalt run --hot`：常驻进程看文件变化，只编改了的函数（一个函数一个小模块，约 1 ms），
用补丁链接器链成补丁、装进在跑的程序，把旧函数的入口改成跳到新的。

```zig
pub fn main() !void { … }              // 照常写，不用改成每帧调的入口
pub fn on_reload() void { … }          // 可选：每次打完补丁调（重建缓存、重新登记回调）
```

- 哪个函数改了换哪个；正在跑的那一次跑完旧代码，下次调进来就是新的。不要求程序有帧循环。
- 全局变量和线程局部变量留在原地（补丁引用的是程序里的原地址），状态天然保留；改了全局变量的类型、加了全局变量、改了结构体的布局时打不了补丁，
  提示重启（用户 2026-12-09 定先不做按字段搬）。
- **旧版本的代码不卸载**（用户 2026-12-09 定，同 Live++）：存着的函数指针、字符串字面量照样能用，指的是旧代码和旧数据；`on_reload()` 里重新取一遍就换到新代码。
- 挂起的协程帧回旧代码跑完（第 19.1 节）。
- **程序自己定什么时候装**（自己定的，2026-12-22，界面库要的）：`std.diag.safe_point` 的 `adopt()` 以后，补丁等程序走到 `reached()` 才装（在调它的线程上装、`on_reload` 也在这里调），
  给 true 是刚装了；不调 `adopt` 的照旧随时装。
- **布局变了也能装**：`#hot_moves(T)` 标出“`T` 的布局变了我自己搬”的结构体（组件的状态、属性：每次重画都重新造，状态按字段名搬），改它的字段不用重启；没标的照旧提示重启。
- IR 要点：开发档函数入口留补丁位（`patchable-function-prefix` 16 字节 + `patchable-function-entry` 2 字节）、不跨函数内联（O0 只内联 `alwaysinline`，
  指纹按优化完的 IR 算，内联进来的体改了调用方也算改了）、不导出的函数也有外部可见的名字（先按内部链接生成、GlobalDCE 删过再改，
  只在别的平台的分支里用到的函数先删掉）；release 档没有这些（整个程序一起优化）。
- `run --hot` 由[自举编译器](../selfhost/driver/hot.bsl)在独立会话中管理。按源文件的父目录复用 `std.io.Watcher`，监视已加载的源文件和 `#embed_file` 资源。Windows 用目录变化通知，Linux 用 inotify 和 io_uring。
  连续写入按 16 毫秒的窗口合并，最多六轮。每秒用文件大小和修改时间补查可能遗漏的变化。系统通知不可用时，每 100 毫秒检查一次。编译期间再次保存的已有文件在下一轮检查。
  每次存盘重新检查程序。普通热会话的输入指纹和最近成功版本相同，就跳过 LLVM 生成和链接。输入变化时按优化后的 IR 计算函数指纹，包含指令、源码位置、常量和内联进来的函数体。
  主程序已有入口的函数只在本次变化时编入补丁。上轮修改过且仍有效的入口继续指向已加载的版本，恢复初始函数只需还原入口。运行中新增的函数没有主程序入口，仍随补丁提供，供其他模块解析。
  - **补丁由程序里的一个线程装载**。它从 `BASALT_HOT` 文件夹读取请求，通过 `LoadLibrary` 或 `dlopen` 装载补丁并更新函数入口。`on_reload` 在这个线程上调用，需要正常的线程同步。
  - **补丁用 lld 链接**。exe 导出全部符号（Windows `--export-all-symbols` 加导入库，Linux `-rdynamic`），补丁链成 DLL 或 .so（Linux 加 `-Bsymbolic`），Windows 生成 PDB。
  - 运行时按编号依次读取请求，编译器写出请求后才推进编号。编译失败、布局不兼容和没有代码变化的保存都不占号。只在安装成功后更新已生效的函数指纹。重复保存同一版本不会再调用 `on_reload`。
  - `on_reload` 必须是无参数、返回 `void` 的普通函数。改变已有函数签名或捕获环境、修改可变全局变量类型、增加可变全局变量、改变结构体布局、改变错误表或包里的 C 源码时，保留运行中的版本并提示重启。
    正在跑的 `main` 本身换不了（它不再被调用）。补丁里的函数读写线程局部变量照常（Windows 的补丁 DLL 拿不到 exe 的 TLS：
    每个线程局部变量有个取地址的函数“名字.tls_addr”，起的那版和补丁里都生成、exe 导出，补丁里取地址的地方换成调 exe 的那个；第十三批，用例 `run/hot_tls`）。
  - 用例写 `// #hot: 旧 => 新`（`run/hot`：起 `basalt run --hot` 子进程、程序打出一行改一处）。
- LLVM 的 JITLink 查过（ORC 的调试器登记没有 COFF），不用（[llvm.md](llvm.md) 第 5 节）。

## 21. 运行时

运行时由 Basalt 标准库和 `runtime/` 下的 C 适配代码共同提供。生成的代码经固定 ABI 调用，下列声明节选自 `runtime/basalt_rt.h`。

```c
[[noreturn]] void bs_panic(const char *msg, const char *file, int line);          /* 打消息和栈回溯（std.diag：Windows 读 PDB、Linux 读 DWARF、macOS 读 dSYM） */
[[noreturn]] void bs_panic_index(size_t i, size_t len, const char *file, int line);   /* debug 档的检查失败：下标、切片、溢出、除以 0、读错变体…… */
uint64_t bs_hash_bytes(const void *p, size_t n);                                    /* rapidhash */
void bs_err_trace(bool begin, const char *file, int line, const char *func);
int bs_report_error(bs_err e, const char *const *names);
```

- 切片、可选、错误联合这些在 IR 里就是 LLVM 的结构体类型，不是运行时的 C 类型；给 C / C++ 用的头文件（`bs_slice_*`、`bs_res_*`……）由编译器按 `export` 的声明生成（第 17 节）。
- 检查是内联分支，失败时调 `bs_panic_*`（`cold`、`noreturn`），调试信息指到 `.bsl` 出事的那一行。是否在 release 保留按各项语义决定，例如 `.!` 和除零检查始终保留。
- `std.diag.runtime` 负责宿主端的错误返回追踪、越界和解包等 panic 消息。`std.diag.runner` 负责测试调度和结果，C 层处理调用栈、崩溃上下文、测试中接住 panic 和退出。裸机使用各目标的运行时。

### 21.1 生成 IR 的通用规矩（自己定的，为了转得对、调得顺）

| 规矩 | 做法 |
|---|---|
| **求值顺序** | 从左到右（实参、运算符两边、结构体字面量的字段）；赋值先定左边在哪、再算右边（`xs[next()] = i`），`x += f(&x)` 加在原来的 `x` 上。编译期算的也一样（2026-12-29 随机程序对照翻出来以前编译期是反的；用例 `run/comptime_order`） |
| **名字** | 符号是 basalt 的写法（第 1 节）；局部变量、参数在调试信息里照原名；编译器自己的临时值不进调试信息 |
| **序言不带调试位置** | 同 clang：`prologue_end` 落在第一条语句上，step-in 停在参数存好以后（daemon.md 第 2.2 节踩过） |
| **编译器生成的转接代码单步跳过** | 接口的转接函数、普通函数交给 `Fn` 的转接函数不带调试位置；检查内联，调用栈里没有它们这一层 |
| **lambda 的捕获照原名看得到** | 调试信息的变量直接指到上下文里的那个字段 |
| **生成出来的代码的位置** | 协程关闭回调指向注册位置，回调体保留自己的源位置。`@derive` 生成的代码指向属性所在行。 |
| **泛型实例、函数表去重** | `linkonce_odr` + COMDAT（第 12 节） |
| **生成的 IR 必须过校验** | 每个模块先过 `verifyModule`（不过是编译器的 bug，报一条错、不进后端）；对生成器做模糊测试 |
| **输出确定** | 同样的输入产物一字不差（并行编也一样） |

## 22. 去掉的（和 2026-12-08 以前的语法比）

trait / `impl` / `dyn`（改成按结构满足的 `interface`，第 12.1 节）、`OwnedFn`（改成 `#fn_box`）、`scope` 块和 `scope` 声明（用户 2026-12-11 定照 Zig 写 `var` + 显式释放，第 10.1 节）、界面写法（`ctx` / `state` / `memo` / 组件调用；界面用括号内的回调）、
带载荷的错误、字面量协议、`operator.` / `operator()`、
`distinct` 的 `@niche` / `@check` / `@inherit`（`distinct` 本身留着，第 2 节）、字段平铺、带 `..rest` 的解构、多个类型的展开（解构和同类型更新留着，第 3、5.1 节）、在类型函数以外造类型（类型函数里的 `#Struct` 留着，第 16.2 节）、库定义的注解。

2026-12-09 改成直接出 IR 时去掉的：`#line` 和 `--debug-c`（调试信息直接指向 `.bsl`）、cr.h 整个 DLL 换（改成按函数打补丁，第 20 节）、`@bits` 位域（改成任意位宽整数 + `packed struct`，第 5 节）、
整数回绕（改成溢出是非法行为、`+%` 回绕，第 2.2 节）、泛型实例每个文件一份 `static` + `--icf=all`（改成 `linkonce_odr`，第 12 节）。以前去掉的"任意位宽整数"加回来了。

## 23. 定下来的几个取舍（用户 2026-12-08 都同意）

1. **名字**：符号带上模块的路径，一眼知道来自哪个模块；12-09 改成直接用 basalt 的写法 `geo.dot`、`std.List(u32).push`（第 1 节），等价的 C 里写成 `geo_dot`。
2. **配对操作**使用普通回调。回调的 `return` 只退出该回调。
3. **数组按值**：能整个赋值、传、返回；IR 里就是 LLVM 的数组，等价的 C 里写成包一层结构体 `bs_arr_4_i32 { items[4] }`。
4. **方法自动取地址**（`v.scale(2)` → `geo_Vec2_scale(&v, 2)`）——唯一的自动取址。
5. **没有类型可落的字面量要写类型**（`var n: i32 = 1;`）；用户 2026-12-11 改了 `const`：不写类型的是没定类型的常量（第 3 节）。
6. **等价的 C 按 C23 写**（`enum : uint8_t`、`nullptr`、`bool` 关键字、`[[noreturn]]`、`_BitInt`）——只是讲语义用的写法。
7. **函数类型两种**：`*fn (…) T` 是 C 的函数指针，`Fn(…) T` 是函数 + 上下文（用户 2026-12-08 先定了 `*fn` / `fn` 分开，同天改成 lambda 全套加回，见第 13 节）。
8. **lambda 和 DSL**：括号里的 lambda（独立函数和栈上的上下文）、`#fn_box`（显式捕获、显式分配）、
   运算符返回任意类型（第 6.1 节）、编译期解析字符串 DSL（第 16.1 节）。
9. **复杂生命周期显式释放**。成功交给调用方的资源由调用方释放，失败时按已取得的资源逐个回收。
10. **语法糖按推荐加**（用户 2026-12-09）：数字字面量、原样和多行字符串、带捕获的 `while`、选择性导入；参数默认值（调用处补）、解构（第 3 节）、同类型更新（第 5.1 节）、可选链 `?.`、字符串 `switch`、`@derive`（第 5.2 节）、位标志（第 7.1 节）、`distinct`、`#expect` 打印两边的值。不加：扩展方法（第 17.4 节的薄封装够用）、按参数类型的函数重载（C 的名字猜不出）、属性 getter / setter（看不出调了函数）、隐式的 `it`、隐式转换、宏。
11. **import 的规则**（用户 2026-12-09）：同一个文件夹里别的文件 `pub` 的声明直接用；`index.bsl` 里导出（`pub`）和这个文件夹的自动导入（`auto import`）分开写，父目录的自动导入对子文件夹也生效；别的都写 import。规则和冲突怎么办在 [build.md](build.md) 第 1 节。
12. **标准库要的语言特性按 [std.md](std.md) 定**（用户 2026-12-09）：`interface` + `where`（第 12.1 节）、类型函数里的 `#Struct` / `#Union` / `#Enum`（第 16.2 节）、位置元组（第 5.3 节）、`threadlocal`（第 3 节）、`#Atomic`（第 19 节）、SIMD 的内建（第 6.2 节）、声明字面量（第 5.4 节）、参数的默认值（第 4 节）、错误返回追踪（第 10.2 节）、编译器认的属性和位域（第 4.1 节）、`unreachable` / `noreturn` / `#likely` / `#src`（第 4、11 节）、`switch` 捕获解构（第 7 节）、文档注释（第 1 节）；类型转换的规则在第 2.1 节。
13. **报错和警告、整数运算、命名按推荐定**（用户 2026-12-09）：报错带编号、一次报完、带改法、`--format=json`，警告不挡本地运行、CI 当错误（[build.md](build.md) 第 4.5 节）；整数运算的规则（第 2.2 节：窄整数截断、混符号比较报错、移位取模、除以 0 所有档都查）；命名约定（第 1.1 节）和标准库的动词（[std.md](std.md) 第 0.2 节）。
14. **协程只留有栈的**（用户 2026-12-17，取代 2026-12-09 的“`async` / `yield` 加回来、用 LLVM 的协程 pass”和 12-16 的“两种都留”）：去掉 `async` / `await` / `yield` 和无栈协程，生成器、并发等 IO 都是 `std.core.co` 的有栈协程（第 19.1 节）。
15. **审计划时改的几处**（用户 2026-12-09）：查询写法的 14 个词和 `where` 是上下文关键字（第 14 节）；位标志写成 `@flags` 加枚举（第 7.1 节）；
    泛型实例当时定的"每个文件一份 `static` + `--icf=all`"直接出 IR 以后改成 `linkonce_odr`（第 16 条）。
16. **直接出 IR 以后按建议定的**（用户 2026-12-09，原话"其他大概按照建议""按照建议改"，[llvm.md](llvm.md) 第 0 节）：溢出是非法行为、`+%` 回绕（第 2.2 节）；
    不做 TBAA、显式 `noalias`、参数不能改、basalt 之间不守 C 的调用约定（第 4 节）；泛型实例 `linkonce_odr`（第 12 节）；符号名用 basalt 的写法（第 1 节）；
    任意位宽整数 + `packed struct`（第 2、5 节）；热重载按函数打补丁（第 20 节）；`#Matrix`（第 6.3 节）和新的内建（第 11 节）；`@float_mode`（第 4.1 节）；
    `@derive(.deinit)`（第 5.2 节）；查询当值、`into` 聚合、方法链、翻成 SQL（第 14.1 节）；
    结构化并发、取消（第 19.1 节；当时的 `co.Gen` / `Task` / `Stream` 写法 2026-12-17 随无栈协程去掉）；接口的关联类型、默认类型参数（第 12 节）；
    std 的类型函数、从值推类型（第 16.2、16.3 节）；lambda 的结果类型推导（第 13.2 节）；`switch` 的守卫、嵌套模式、元组（第 7 节）；闭区间 `[lo..hi]`（第 11 节）；
    `comptime` 块（第 16 节）；模糊测试块、覆盖率、消毒器（第 18 节）。仍不加：UFCS、管道运算符、具名参数、契约、函数重载、隐式转换、高阶类型。
17. **运算符重载和语法糖**（用户 2026-12-09 让"适当考虑"，自己提的这几条用户同意："都按你加的"）：左边是标量（`2 * v`）、复合赋值单独重载、多个下标 `g[x, y]`、切片 `operator[..]`、成员判断 `in`（第 6 节）；
    只有一个表达式的函数写 `=>`（第 4 节）；解构赋给已有的变量 `.{ a, b } = .{ b, a };`（第 3 节）。不加 `operator()`、`operator.`、`<=>`、赋值重载。
18. **组合代替继承的两处补充**（用户 2026-12-09）：字段上写 `@delegate` 生成转发方法（第 12.2 节）；接口的默认实现能被类型覆盖（第 12.1 节）。仍不做继承、抽象类、字段平铺。

## 24. 显式写法、简写与迁移

新增语法先检查能否通过普通函数或标准库完成。相同的写法在不同位置应能从语法或期望类型区分。每次改动都要检查自举、标准库、引擎和用户程序，再对照迁移前后的结果。

保留显式表达类型、来源和计算步骤的写法。`basalt fmt` 处理排版，`basalt fix` 和编辑器快速修复不把下面的显式写法改成缩写。淘汰旧语法时提供定位明确的诊断，在能确定语义时提供修复。

| 概念 | 写法 | 说明 |
|---|---|---|
| 遍历 | `for`、`seq` 方法链 | 链式的数据处理见第 14 节（2026-12-21 去掉了 LINQ 的查询写法）。管道 `\|>` 继续支持。 |
| 类型参数 | `T: type` | `comptime T: type`（同一个意思）第十五批删了（S115，改法去掉 `comptime`） |
| 整个模块的名字 | index.bsl 里的 `pub import x.*`（转出） | 普通文件里的 `import x.*` 第十五批删了（S115），写 `import x.{a, b}` |
| 字符串、切片 | `str.trim(s)`、`s.trim()` | 调用同一个函数 |
| 从末尾数 | `xs[xs.len - 1]`、`xs[^1]` | 长度来自同一个值时可以用倒数下标 |
| 旧接口失败 | `catch oom()`、`.!` | 自定义处理和内建报错的行为可能不同，不自动替换 |
| 同名字段 | `.x = x`、`.x` | 写出赋值可以区分字段与变量 |
| 结构体字面量 | `var p: P = P{ .x = x };` | 期望类型已知时也可写 `.{ .x }` |
| 向量的分量 | `v[0]`、`v.x` | 下标也能使用运行时的值 |
| 常量 | `const n = 4`（编译期常量，没有地址）、`const n: u32 = 4`（有类型、有地址） | 意思不同，都留 |
| 切片字面量 | `&.{ … }`（常量的放只读数据，别的放栈上，第 2.1 节） | — |
| 函数当值 | 括号里的 lambda（栈上的上下文）、`#fn_box`（存起来）、`*fn`（C 的函数指针） | 语义不同、看位置分得出，都留（第 13 节） |
| 可选、错误 | `?T`（`T \| null`）、`!T` | 用 `??`、`try`、`catch` 或 `if`，明确写出提前返回（第 9、10 节） |

**歧义表**：

| 记号 | 意思怎么分 |
|---|---|
| `.{ .x, .y }` | 要的是结构体（或者没有期望的类型）：同名字段的简写；要的是元组、数组：枚举字面量（第 5 节） |
| `^` | 两个值之间：按位异或；下标、切片的一头的前缀：从末尾数（第 8 节）；别处的前缀：S002 |
| `\|` | 两个值之间：按位或；`)` / `for` / `while` / `switch` 的分支后面紧跟 `{` 或体：捕获（第 13.1 节） |
| `where` | 泛型后面：约束；`switch` 分支的捕获后面：守卫；查询里：筛选（上下文关键字） |
| `const x = …` | 值是数字常量、不写类型：编译期常量；别的：普通的常量（第 3 节） |
