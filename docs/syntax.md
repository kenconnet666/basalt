# basalt 的写法和等价的 C（用户 2026-12-08 定稿，12-09 改成直接出 LLVM IR）

编译器（C++）直接生成 LLVM IR，不经过 C（用户 2026-12-09 定，[daemon.md](daemon.md)、[llvm.md](llvm.md)）。每一节左边是 basalt，右边是**等价的 C**——
它讲的是语义和调用约定（IR 照它生成），不是产物。影响优化的写法另写一行"IR 要点"。这一篇仍是转译手册：**看 basalt 代码能大概猜出等价的 C 和大致的机器码**，
猜不出的写法不进语言。条款式的规格等语言稳定以后写在 `spec/`（用户 2026-12-09 定，见 [plan.md](plan.md)），在那之前这一篇和用例语料就是规格。

**第十四批改了的**（用户 2026-12-11 定，[safety.md](safety.md)）：去掉 `scope` / `take`、资源照 Zig 写 `var` + `defer` / `errdefer`（第 10.1 节，带几条检查）；明显的地址逃逸是编译错误 S031。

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
  没有行中间的注释（C 的 `/* … */`），要的话写在行尾。几行的说明写成块，一两行的用 `//`（自己定的）；
  `basalt fmt` 让 `//*`、`*//` 跟着代码缩进，正文跟着一起挪。
- 不分普通注释和文档注释（用户 2026-12-10 定的）：贴在声明上面的那一段注释就是它的文档（第 1.2 节）；产物里不带。
### 1.1 命名约定（用户 2026-12-09 定）

| 东西 | 写法 | 例子 |
|---|---|---|
| 类型（结构体、枚举、联合、接口、返回类型的函数） | `PascalCase` | `Vec2`、`HashMap`、`Partial` |
| 函数、变量、字段、参数、常量 | `snake_case`（常量也不全大写） | `parse_json`、`max_depth` |
| 枚举标签、错误名 | `snake_case` | `.red`、`error.bad_digit` |
| 文件、模块、包名 | `snake_case`（包名就是 C 的前缀，得是合法的标识符） | `hash_map.bsl`、`my_game` |
| 缩写 | 当一个普通的词 | `HttpServer`、`parse_url`（不写 `HTTPServer`） |
| 布尔 | `is_` / `has_` / `can_` 开头 | `is_empty`、`has_children` |
| 类型参数 | 一个大写字母或者 `PascalCase` | `T`、`Key` |

- 不合约定时编译器给警告 S107，带改好的名字（能按包关掉，[build.md](build.md) 第 4.5 节）；`basalt fmt` 只管排版，不改名字。
  布尔的 `is_` / `has_` / `can_` 前缀是约定，编译器不查（自己定的：`dirty`、`ok` 这样的名字很常见，查了全是噪音）。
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
pub fn area(w: u32, h: u32) error{overflow}!u32 { … }

// 矩形的周长。                       一两行的用 // 一样
// @param w 宽
pub fn perimeter(w: u32) u32 { … }
```

- 不分普通注释和文档注释（用户 2026-12-10 定的，同 Go）：声明（函数、类型（结构体 / 枚举 / 联合 / 接口）、字段、成员、变体、常量和全局变量）
  上面紧贴着的一段注释（一串整行的 `//`，或者一个 `//*` … `*//`）就是它的文档；中间可以隔着属性行，隔了空行就不是。
  不想进文档的备注和声明之间空一行，或者写进函数体里。块的正文去掉共同的缩进。
- 模块的说明（自己定的）：文件第一行代码之前的最后一段注释；它紧贴着一个声明（不是 `import`）时是那个声明的文档，就取再前面那一段
  （所以开头可以先有一段版权说明，空一行再写模块说明）。- 行首的 `@名字` 是块标签，后面的行接在它的说明后面；```` ``` ```` 围起来的代码块里的 `@` 不算。类型构造器（`const List(T: type) = …`）的类型参数也用 `@param`。
  参数上不单独写文档（自己定的：一个函数的说明写在一处，参数列表保持紧凑）。
- 废弃不用标签，用属性 `@deprecated("改用 …")`（编译器在用到的地方警告 S105）；写了 `@deprecated` 标签会提示改。
- 检查器核对标签（警告 S108）：`@param` 要是真有的参数、不重复；返回 `void` / `noreturn` 的不写 `@return`；错误集写明了的（`error{…}` 或者本模块里这样的常量）
  `@error` 要在里面（推断的 `!T` 不查）；只有函数收 `@param` / `@return` / `@error`；像拼错了的标签（`@parm`、`@throws`、`@retrun`）报出来并给出想写的那个，别的 `@词` 开头的行是正文（不分普通注释和文档注释，注释里常这样说 `@derive` 之类的属性）。不要求每个参数都写。
- 用到的地方：LSP 的悬停（函数显示源码里的签名 + 整段文档，参数显示它的 `@param`）、补全项的说明、签名提示（当前参数的 `@param`）、
  MCP 的 `definition`、`basalt doc`（把包里 pub 的声明和它们的文档生成 Markdown）。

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
- 整数溢出是非法行为：debug 档查、release 档当成不会发生；要回绕写 `a +% b`，要查写 `#checked_add(a, b)`（`?T`），要饱和写 `a +| b`；窄整数、混符号、移位、除法的规则见第 2.2 节。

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
| 隐式 | 只有不丢信息的：整数、浮点加宽（`i32` → `i64`、`f32` → `f64`）；`*T` → `?*T`、`*T` → `*const T`（包在 `?`、`E!` 里也行：`?[]u8` → `?[]const u8`）；数组的指针 → 切片、→ `[*]T`（首元素）；`&.{}` → 空切片，`&.{ 1, 2 }` / `&.{ a, b }` → 切片（元素都是常量、要的是 `[]const T` 时是只读的常量数据；有运行时的值、要可改的 `[]T` 时在函数的栈上放一个数组再切，同在这句前面写 `var t = [2]T{ a, b };` 再 `&t`，用户 2026-12-11 定；全局变量的初值里只收常量）（要的是 `?[]const T`、`E![]const T` 时照里面的切片做）；`&.{ .n = 1 }` 落在 `*T` / `*const T`（也包在 `?` 里）上时在函数的栈上放一个临时值再取地址，同先写 `var t: T = .{ .n = 1 };` 再 `&t`（活到所在的块结束；2026-12-13 自己定的）；类型写在字面量上的 `&T{ .n = 1 }` 一样（得到 `*T`）；字面量按期望的类型落地 | 直接赋值；数组转切片时生成切片，转 `[*]T` 是 `a.items`；空切片是 `(bs_slice_u32){ 0 }`；`&.{ 1, 2 }` 是私有的常量数组再切 |
| `x as T`：数值 | 整数之间、整数和浮点之间 | `(T)x`；debug 档装不下停：`BS_CHECK_FIT(x, T)` |
| `x as T`：浮点 → 整数 | 越界时饱和到最大 / 最小值、NaN 变 0（C 里直接转是未定义行为） | `bs_f32_to_i32(x)`；IR 要点：就是 `llvm.fptosi.sat` / `fptoui.sat`，语义一样；debug 档越界就停 |
| `x as T`：指针 | 指针之间、`?*anyopaque` 和别的指针之间 | `(T *)p` |
| `x as T`：`distinct` | 进出 `distinct` 类型（第 2 节） | `(T)x`（都是同一个底下的类型） |
| `&x as I`：接口 | 转成运行时的接口值（第 12.1 节） | `(app_I){ &x, &app_I_for_app_T }` |
| `#trunc(T, x)` | 明确要截掉高位，不查 | `(T)x` |
| `#bit_cast(T, x)` | 按位重新解释（大小必须一样，检查时按生成时的布局查；编译期只算标量之间的） | `__builtin_bit_cast(T, x)`（clang 在 C 里也有） |
| `#int_from_ptr(p)` / `#ptr_from_int(T, n)` | 指针和整数互转 | `(uintptr_t)p` / `(T *)n` |
| `x.?`、`orelse`、`try`、`catch` | 解开可选值和错误（第 9、10 节） | 判 `.has` / `.err` |

- 没有用户定义的隐式转换（没有 `From` / `Into` 那一套）：要转换就写普通函数，`Meters.from_feet(f)`、`Color.from_hex(0xff8800)`，或者第 5.4 节的声明字面量 `.from_hex(0xff8800)`。
- 指针和整数、不同大小之间的转换都要显式写；`as` 不能把 `*const T` 转成 `*T`（去掉 const 要写 `#const_cast(p)`，C 里是 `(T *)p`）。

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
| `bool`、枚举和整数 | — | 不隐式转，写 `as`；整数转枚举 debug 档查是不是合法的值 | `(uint8_t)b`、`(app_Color)n` |
| 指针加减 | 越出对象是未定义行为 | 只有 `[*]T` 能加减整数（`p + n`、`p - n`、`p += n`，`n` 落成 `usize`；切片用下标、切片）；越界不查（不追求安全） | `p + n` |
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
    var buf: [n]u8 = undefined;    // 编译期就知道：能当数组的长度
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
- 位置元组按位置解构：`const .{ n, name } = pair;`（不带点，第 5.3 节）。
- 可以套：`const .{ .pos = .{ .x, .y }, .size } = rect;`。右边是变量（和它的字段、元素）时直接读，别的先存进临时变量（只算一次）。
- 捕获和参数也能这样写，规则一样：`if (opt) |.{ .a, .b }|`、`.rect => |.{ .x, .y }|`、`for (pairs) |.{ k, v }|`、lambda 的 `|.{ .x, .y }| x + y`、尾随块的 `|.{ k, v }|`（要拆开的参数先进临时变量，体前面拆）。
- 解构也能赋给已有的变量（自己提的，用户 2026-12-09 同意）：`.{ a, b } = .{ b, a };`（交换）、`.{ .lo, .hi } = bounds(xs);`——右边先整个算出来放进临时变量，再逐个赋。
- `undefined` 的变量：release 档不写初值；debug 档填 `0xAA`（同 Zig），帮着查读了没初始化的值。把没初始化的值传进函数是非法行为
  （自己定的，同 C；IR 里参数都标 `noundef`，[llvm.md](llvm.md) 第 7 节）。IR 要点：块里的局部变量发 `llvm.lifetime.start` / `end`，栈槽能复用。
- 线程局部变量：`threadlocal var depth: u32 = 0;` → `thread_local uint32_t app_depth = 0;`（只能在顶层；热重载时原地保留，按函数打补丁不换模块，第 20 节）。
  IR 要点：每次访问都经 `llvm.threadlocal.address`（协程可能在别的线程恢复，不能把地址缓存过让出点）。

## 4. 函数

```zig
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

inline fn sq(x: f32) f32 { return x * x; }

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
- **basalt 之间的调用不守 C 的调用约定**：切片拆成两个参数，`E!T` / `?T` 用两个寄存器返回，大返回值直接写进目标位置（`var x = make();` 不经临时）；
  `export` / `extern`、`*fn` 函数指针、给 C 的回调走 C 的调用约定（按 clang 算的，[daemon.md](daemon.md) 第 2.2 节）。语言没有异常：所有函数都是 `nounwind`。
- `noalias` 参数：`fn axpy(noalias dst: []f32, src: []const f32, a: f32) void`，调用方保证不重叠（不查）；IR 里就是 `noalias`。语言不按类型假设不重叠（没有 TBAA）。
- 多个返回值用结构体：`fn bounds(xs: []const f32) struct { lo: f32, hi: f32 }` → 返回一个生成的结构体 `geo_bounds_Result`，配第 3 节的解构用。
- 只有一个表达式的函数可以写 `=>`（自己提的语法糖，用户 2026-12-09 同意）：`pub fn len2(self: Vec2) f32 => self.x * self.x + self.y * self.y;`，就是 `{ return …; }`。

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

- 默认值必须是编译期常量（补进 C 里就是字面量）；写 `#src()` 的（`at: builtin.Src = #src()`）补的是调用处的位置和调用方的函数（用户 2026-12-11 定，同 C# 的 `CallerLineNumber`、Swift 的 `#line`；日志、断言的辅助函数、分配器查泄漏用）；有默认值的参数放最后——只有一个例外：尾随块的参数（`inline fn` 最后一个 `Fn` 参数）前面的参数也能有默认值，`io.group(.{}) |g|`、`tasks.group(&pool) |g|`（第 13.1 节）。没有具名参数：选项多的写成一个选项结构体（`opts: ButtonOpts = .{}`）。
- 不返回的函数写返回类型 `noreturn`（`pub fn fail(msg: []const u8) noreturn`）→ `[[noreturn]] void app_fail(…)`；调用它之后的代码编译器知道走不到。
- 函数的别名（同 Zig；第十三批加的）：模块里不写类型的 `const` 的值是一个函数时，这个名字就是那个函数（不是函数指针的变量）：
  `pub const area = geo.area;`、`pub const dot = Math(f32).dot;`（类型构造器实例里的函数）、`pub const ident = generic_id;`（泛型的照样按实参展开）。
  调它就是调那个函数（同一个符号，不生成转发）；要函数指针的变量写类型：`const f: *fn (i32) i32 = helper;`。

### 4.1 编译器认的属性

下面这几个是编译器认的；别的名字是库定义的属性（第 4.2 节）。写在声明前（字段的写在类型后）：

| 属性 | 用在 | 等价的 C / IR |
|---|---|---|
| `@inline(.always)` / `@inline(.never)` | 函数 | `alwaysinline` / `noinline` |
| `@cold` / `@hot` | 很少走 / 很热的函数 | `cold` / `hot`（调它的分支跟着标权重） |
| `@export("name")` | 函数、全局变量 | 外部名字就是 `name`，走 C 的调用约定（给 C 调） |
| `@section(".x")` | 函数、全局变量 | `section ".x"` |
| `@interrupt(.SysTick)` | 函数（没有参数） | Cortex-M 的异常处理（第 19.3 节）：导出成那个名字（`SysTick`、`PendSV`、`HardFault`……，同 cortex-m-rt），链接脚本里它代替默认的 `DefaultHandler` |
| `@naked` | 函数（没有参数，返回 `void` / `noreturn`） | 没有序言、尾声（LLVM 的 `naked` + `noinline`，同 Zig 的 `callconv(.naked)`、clang 的 `__attribute__((naked))`；第 19.3 节）：体只能是 `#asm`，参数、返回值由汇编按调用约定自己从寄存器取、放；`export` 的不另造 C 的转接函数 |
| `@deprecated("改用 xxx")` | 任何声明 | 用到时编译器警告 |
| `@allow(.unused, .naming)` | 任何声明、import、test、字段、局部变量、循环 | 它管的那一段不报这几种警告（种类同 `package.jsonc` 的 `"warnings"`，[build.md](build.md) 第 4.5 节）；不生成东西 |
| `@align(64)` | 结构体、字段（写在类型后面：`b: u32 @align(64)`）、变量 | 变量是 `align 64`；字段、结构体同 C 的 `alignas`（前面补到对齐、整个按它对齐、大小补到它的倍数），IR 里在那个字段（或结构体的最前面）放一个零长的 `[0 x <64 x i8>]`——大小 0、对齐 64，LLVM 自己的布局就对上了（第六批，自己定的；目标的 DataLayout 给那个长度的向量写了别的对齐时换成没写明的 `<3n/4 x i8>`：s390x 的 128 位向量按 8）；参数是编译期算得出的 2 的幂，泛型里可以按实参写（`@align(#size_of(T))`：8 字节的原子要 8 对齐，i386 上 u64 照 C 只按 4）；和 packed struct、`@layout(.packed)` 不混 |
| `@releases` | 方法 | 调它就算放掉了接收者（`thread.Thread` 的 `join` / `detach`）：S106 不再报“有 deinit 却没放”（第六批，自己定的；`deinit` 本来就算） |
| `@layout(.packed)` | 结构体 | 按字节紧排、没有填充（同 C 的 `__attribute__((packed))`）；按位排的是 `packed struct`（第 5 节） |
| `@layout(.std430)` / `@layout(.std140)` / `@layout(.scalar)` | 结构体 | 按 GPU 缓冲的规则排（同 GLSL；用户 2026-12-11 点名要修“`Vec3` 加 `f32` 我们这边 32 字节、着色器那边 16 字节”）：标量按自己的大小对齐，两个分量的向量按 2 倍、三四个分量的按 4 倍，`Vec3` 只占 12 字节、后面的 `f32` 接上；矩阵按列向量排、数组的步长是元素按对齐取整，std140 另把数组和结构体的对齐取整到 16。我们这边的样子要和 GPU 上的一样才收（`bool` 写 `u32`、std140 的数组写 `#Vector(4, …)`、三行的矩阵写四行；套的结构体也要同样的 `@layout`），所以整块拷给 GPU 就对上。IR 里是带补齐字节的结构体，三个分量的向量按 `[3 x T]` 放。`.scalar`（`VK_EXT_scalar_block_layout`）没做：它的对齐比 LLVM 的自然对齐小，要另一套读写。`.scalar` 是 Vulkan 的标量块布局（`VK_EXT_scalar_block_layout`，1.2 起是核心特性；Slang 的 `-fvk-use-scalar-layout`）：向量、矩阵只按分量对齐、紧排（`Vec4` 也能接在 4 字节处），IR 里这些字段按分量的数组放 |
| `@target("avx512f")` | 函数 | `"target-features"="+avx512f"`（第 6.2 节） |
| `@target(.{ "avx512f", "avx2,fma" })` | 函数 | 多版本（第十五批，同 GCC 的 `target_clones`）：每组特性编一个版本（`f.avx512f`、`f.avx2_fma`，`"target-features"` 各是各的）、再加一个默认的（`f.default`），各自查体（`#lanes` 按各自的宽度）；`f` 本身是分派：第一次调时按写的先后挑第一个这台机器支持的（`#cpu_supports`），存进 `f.impl`，之后直接跳过去（`musttail`，参数原样转）。编译期调到时跑默认的。不能是 `inline fn`、导出的、泛型的；贴进版本里的 `inline fn` 按贴到的版本算，别的函数照它自己的目标 |
| `@float_mode(.fast)` / `@float_mode(.strict)` | 函数、循环 | 这里的浮点运算带 fast-math 标志；默认严格 IEEE。写在循环上只管这个循环（求和这种归约要能重排才能向量化，不必整个函数都开；用户 2026-12-11 同意） |
| `@tag(.ci, .net)` | 测试块 | 测试的标签，一个或几个（`basalt test --tags=ci,!slow` 按它选；运行器认 slow：默认不跑，serial：等并行的都跑完再一个个在主线程上跑；[build.md](build.md) 第 3 节） |
| `@unroll` / `@unroll(4)` / `@vectorize` / `@vectorize(false)` / `@vectorize(8)` / `@vectorize(.independent)` / `@vectorize(.require)` | 循环（写在 `for` / `while` 前面） | `llvm.loop` 元数据（同 clang 的 `#pragma clang loop`）：整个展开 / 展开 n 次（1 是不展开）/ 要向量化 / 不要 / 指定宽度；只是建议（第六批做了）。`.independent`：写的人保证各轮互不依赖（同 OpenMP 的 `simd`），循环里读写内存的指令标上同一个访问组、`llvm.loop.parallel_accesses` 指着它，按下标散着读写的也能向量化（用户 2026-12-11 同意；保证错了是非法行为）。`.require`：一定要向量化——release 档优化完没有“向量化了”的备注就是错误 S032，附上 LLVM 说的原因（有这种循环的模块另外照一个模块一个目标文件的管线优化一遍收备注，ThinLTO 的构建在链接时才向量化；debug 档不向量化、不查；循环被整个算掉、展开没了的不算错）。注意：写了 `@vectorize`（要向量化）LLVM 就当作允许重排这个循环的浮点归约（同 clang 的 `vectorize(enable)`） |
| `@derive(.eq, …)` | 结构体 | 第 5.2 节 |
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
  `@align` 用在全局和局部变量、结构体和字段上（类型上的只用在结构体上）；`@float_mode` 只认 `.fast` / `.strict`，用在函数和循环上；`@deprecated` 用在函数、全局变量、类型、字段、枚举成员上。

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

inline for (#fields(Settings)) |f| {
    if (#attr(f, ui.Range)) |r| slider(f.name, r.min, r.max);   // 编译期读出来
}
```

- 名字不是内建的属性时按类型找（同类型的写法：`ui.Range` 是 `ui` 这个模块里的 `Range`），要是结构体类型；参数是零个（就是 `.{}`）或者一个这个类型的值，
  要编译期算得出。值是编译期常量，不进运行时。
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
- 函数体里也能声明类型（`const Local = struct { … };`，enum / union / `distinct` / 接口一样；2026-12-13 自己定的，同 Zig）：当类型、当值用都是它，C 里的名字带着所在的函数（`mod.f.Local`），泛型实例里带着实例的绑定；字段和方法按模块和绑定解析，看不到函数里的局部常量（要用的放到模块级）。写在表达式里的 `struct { … }` 只在类型函数里（`return struct { … };`，名字是实例名，第 16.2 节）。
- 字段的默认值是编译期常量；要调函数算的写 `comptime f(…)`（`h: H = comptime H.init(21)`，同全局变量的初值：编译时跑函数要看得出来）。类型里写 `Self{ … }` 同 `T{ … }`。
- 方法就是 `类型_名字` 的普通函数；`x.f(…)` 第一个参数要指针时自动取地址（唯一的自动取址，规则固定）。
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
var seen: HashMap(Point, void) = .{}; // 用 .hash
io.print($"{p}\n");                  // 用 .format：Point{ .x = 1, .y = 2 }
```

```c
bool geo_Point_eq(geo_Point a, geo_Point b) { return a.x == b.x && a.y == b.y; }
uint64_t geo_Point_hash(geo_Point p) { return bs_hash_mix(bs_hash_i32(p.x), bs_hash_i32(p.y)); }
bool geo_Point_lt(geo_Point a, geo_Point b) { return a.x != b.x ? a.x < b.x : a.y < b.y; }   /* .order：按字段顺序比 */
bs_err geo_Point_format(geo_Point self, std_io_Writer w, std_fmt_Spec spec) {   /* 同插值字符串的展开（第 15 节）；w 是接口值（第 12.1 节） */
    bs_err t1 = w.vt->write(w.ctx, BS_STR("Point{ .x = "));
    if (!t1) t1 = std_fmt_write_int(w, self.x, (std_fmt_Spec){ 0 });
    if (!t1) t1 = w.vt->write(w.ctx, BS_STR(", .y = "));
    /* … */
    return t1;
}

const bool same = geo_Point_eq(a, b);
```

- 生成的就是普通函数，名字同第 6 节的运算符（`_eq`、`_lt`），手写了的就用手写的；`.hash` 生成的方法叫 `hash`（`p.hash()` 也能调）。泛型类型的实例也能 derive（方法跟实例一样在用到的文件里生成）。
- 每个字段用它自己的 `==` / 哈希 / 打印：数、`bool`、枚举、指针照 C（`.order` 里 `bool` 和枚举按整数比），`[]const u8` 比内容（`.order` 不收），结构体字段用它的 `operator==` / `hash` / `operator<`（也可以是 derive 的）；
  `.eq` 收数组（逐个元素比，元素照上面的规矩；64 个以内展开写，第十三批移植引擎的 `[3]Vec2d` 时补的）；别的切片、更长的数组、可选（不是指针的）现在报错（要自己写）；字段不支持时编译错误，指到那个字段。`@derive` 现在只用在结构体上（联合以后）。
- `.format` 写 `Point{ .x = 1, .name = "a", .c = .red }`（同 Zig 的写法：字符串加引号、不转义，枚举前面加点；字段按插值字符串的洞写，结构体字段要有自己的 `format`）；格式参数 `spec` 现在不看。要 `std.core.fmt`（用了 `std.core.io` 就有）。
- `.deinit`（用户 2026-12-09 按建议加）：生成 `deinit`，按声明的倒序调那些按值放着、自己有 `deinit` 的字段（指针、切片不调——它们不归这个结构体管）；
  字段的 `deinit` 要参数（分配器）时，生成的 `deinit` 也收同样的参数传下去。组合出来的类型不用手写释放，用的地方照第 10.1 节 `defer x.deinit(…)`。
- `#hash(x)`（自己定的：容器要对任意的键算哈希，反射第四批才有）：整数、`bool`、枚举、指针、浮点 → 运行时的 `bs_hash_u64` / `bs_hash_f64`（IR 里直接展开成同一套乘法折叠、种子读运行时的 `bs_hash_seed`），`[]const u8` → `bs_hash_bytes(s.ptr, s.len)`，
  结构体 → 调它的 `hash` 方法（`geo_Point_hash(p)`）；`@derive(.hash)` 生成的函数就是 `bs_hash_mix(…, #hash(p.x))` 一路混下来。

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
- 期望的类型已知时（`t = .{ 4, "x" }`、`t == .{ 4, "x" }`）元素按它查；不知道时元素要自己有类型（字面量写 `as`）。元组的类型没有写法（自己定的，现在用不着）：局部变量推出来、泛型的 `$T` 推出来；签名里要写的用具名的结构体。
- `t.0` 拿元素（能赋值）；元素的元素写 `(t.0).1`（`t.0.1` 词法上是浮点数 `0.1`）。按位置解构个数要对上，`_` 不要那一个；可以套（第 3 节）。
- 元组能 `==` / `!=`（逐个元素，规则同 `@derive(.eq)`：`(a.f0 == b.f0 && bs_str_eq(a.f1, b.f1))`）、能 `#hash`（逐个元素混，同 `@derive(.hash)`），所以能当 `HashMap` 的键。
- 没有期望的类型时，带名字的 `.{ .n = 5 as i64, .id = x }`（和空的 `.{}`）是编译器造的结构体，规则同元组（自己定的，交给 `args: $A` 这种参数用，第 16.1 节）：字段名和类型一样的是同一个类型，C 名字 `bs_struct_n_i64_id_u32`（`.{}` 是 `bs_struct`），用到的文件各写一份、带守卫；字段要自己有类型、不能重名，名字要么都写要么都不写。
- 期望的类型是 `?T` / `E!T` 时 `.{ … }` 按 `T` 查再包上（`return .{ .x = 1 };` 在返回 `?Point` / `!Point` 的函数里，同 Zig）。

### 5.4 声明字面量

期望的类型已知时，`.名字` 找那个类型的常量，`.名字(…)` 调那个类型的函数（同 Zig 的 decl literal）：

```zig
thread.sleep(.ms(16));                     // 期望 Duration：Duration.ms(16)
const c: Color = .rgb(255, 128, 0);        // Color.rgb(255, 128, 0)
var opts: ButtonOpts = .compact;           // ButtonOpts.compact（一个 pub const）
```

```c
std_thread_sleep(std_time_Duration_ms(16));
const ui_Color c = ui_Color_rgb(255, 128, 0);
ui_ButtonOpts opts = ui_ButtonOpts_compact;
```

- 只找那个类型里 `pub` 的、返回（或者就是）那个类型的声明；枚举的标签和同名的声明不能并存（定义类型时报错），所以 `.red` 永远不含糊。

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
    pub fn operator*(a: Vec3, k: f32) Vec3 => .{ .x = a.x * k, .y = a.y * k, .z = a.z * k };
    pub fn operator*(k: f32, a: Vec3) Vec3 => a * k;              // 左边是标量：2 * v
    pub fn operator+=(a: *Vec3, b: Vec3) void { a.x += b.x; a.y += b.y; a.z += b.z; }   // 原地改，不拷
};

pub const Grid = struct {
    cells: []f32, w: usize,
    pub fn operator[](g: *Grid, x: usize, y: usize) *f32 => &g.cells[y * g.w + x];   // g[x, y]
    pub fn operator[..](g: *Grid, lo: usize, hi: usize) []f32 => g.cells[lo..hi];    // g[lo..hi]
};

const p = 2 * v + w;
g[3, 4] = 1;
acc += v;
```

- **左边是基本类型**（`2 * v`）：左边的类型没有这个运算符时，到右边的类型里找第二个参数是它自己的 `operator`（不自动交换两边，要交换就写一行转过去）。
- **复合赋值单独重载**：写了 `operator+=`（第一个参数是 `*T`、返回 `void`，不是这个样子报 S002）就用它，矩阵、大向量、字符串拼接不用拷；没写就照旧 `a = a + b`（左边不是变量时先取地址存进隐藏的变量，只算一次）。
- **多个下标**：`operator[]` 可以收几个参数，`g[x, y]`（图像、网格、矩阵）；返回指针时能赋值、取地址，同一个下标。
- **切片**：`operator[..]` 让容器也能写 `xs[lo..hi]`、`xs[lo..]`（缺的那一边传 `0` / 长度，长度取容器的 `len()`）。
- **成员判断 `in` / `not in`**（用户 2026-12-15 同意）：`x in xs` 调 `xs.contains(x)`。有地址的数组、指向数组的指针和切片沿用普通方法查找，字节切片优先用字符串的 `contains` 查子串。先保存左操作数的值，再算容器，各一次。区间 `x in lo..hi` 先取一次 `x`，再算下界，满足下界才算上界；`..` 不含上界，`..=` 含上界。`x not in xs` 等价于 `!(x in xs)`，区间同理。两个词同左操作数的结尾写在一行，按上下文识别，`not` 和 `in` 仍能用作名字。两种成员判断和比较同一级，不能连写。查询的 `from u in` 仍用原语法（第 14 节）。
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
基线以上的才运行时问，热点函数用 `@target(.{ … })` 编几个版本、第一次调时挑（x86 和 aarch64 都行）。不做整个程序按几档各编一份（自己定的：体积翻几倍，热点用多版本就够了）。
`inline fn` 的实例的体就是 `return 常量` 时调用处直接是那个常量（`simd.has` 这类，`#is_constant`、编译期的 `if` 都认）。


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
| `a * b + c`、`v * 2.0`、`2.0 * v`、`v +% w`、`v << 3`、`-v`、`v += w` | 逐个分量的 `fmul` / `fadd` / `add` / `shl`……（另一边是标量时广播）；规则和标量一样：整数 `+ - *` debug 档查溢出（哪个分量溢出都停）、除以 0 都查；移位的位数是和分量一样宽的无符号数（或这样的向量） |
| `a < b`、`v == w` | 得到 `#Vector(N, bool)`（掩码，`<N x i1>`），不是 bool；要“全部 / 任一”用 `#reduce_and` / `#reduce_or`；掩码之间 `& \| ^ !` |
| `v.x`、`v.xy`、`v.zyx`、`v.x = 1` | 分量（用户 2026-12-11 同意，同 HLSL / GLSL / Odin）：按 `x y z w` 编号，一个字母是那个分量（能赋值，就是 `v[0]`），几个是 `shufflevector` 出来的新向量（只读）；超出向量的分量是 S012。常量下标写 `v[0]` 报 S114（写法总表） |
| `v[i]`、`v[i] = x` | 一个分量（按分量的大小算地址，SROA 换成 `extractelement` / `insertelement`）；常量下标编译期查，运行时的 debug 档查 |
| `v as #Vector(8, i32)`、`arr as F8`、`v as [8]f32` | 同样长的向量逐个分量转（规则同标量的 `as`）；`[N]T` 和 `#Vector(N, T)` 按内存里的样子互转；标量不能 `as` 成向量（写 `#splat`） |
| `#load(F8, xs[i..])` / `#store(ys[i..], v)` | `load <8 x float>` / `store`，按分量的对齐（不要求按向量对齐）；切片 debug 档查长度够不够，`[*]T` 不查 |
| `#load_aligned` / `#store_aligned` | 按向量的大小取 2 的幂对齐（debug 档查地址） |
| `#store(ys[i..], v, .{ .nontemporal = true })` | 非时序存储（`!nontemporal`，x86 上是 `movnt*`）：绕过缓存直接写，写了不马上读的大块用（上传到 GPU 的缓冲、大的清零）；用户 2026-12-11 同意 |
| `#assume_aligned(p, 64)` | 告诉优化器指针（或切片的 `.ptr`）按 n 字节对齐（n 是编译期的 2 的幂，最多 4096）：`llvm.assume` 的 `"align"` 绑定，debug 档查地址；用户 2026-12-11 同意 |
| `#masked_load(F8, xs, mask[, fill])` / `#masked_store(ys, v, mask)` | `llvm.masked.load` / `store`：mask（`#Vector(N, bool)`）是的分量才读写，读时不是的取 fill（不写是 0）；处理尾巴上不满一个向量的部分；切片 debug 档只查 mask 是的分量没越界（第七批） |
| `#gather(F8, xs, idx[, mask[, fill]])` / `#scatter(ys, idx, v[, mask])` | `llvm.masked.gather` / `scatter`：按下标向量（长度一样的整数向量）散着读写；切片 debug 档查 mask 是的下标没越界；这四个只收浮点和整字节的整数向量（第七批） |
| `#splat(F8, 1.0)`、`#zero(F8)` | 广播（`insertelement` + `shufflevector`；常量的是常量向量） |
| `#shuffle(v, .{ 3, 2, 1, 0 })`、`#shuffle(a, b, .{ 0, 4, 1, 5 })` | `shufflevector`：下标是编译期的常量，两个向量时 b 的分量接在 a 后面编号；结果的长度是下标的个数 |
| `#select(mask, a, b)` | 向量的 `select`；mask 是同样长的 bool 向量，a、b 是标量时广播 |
| `#where (x < z) { y = -x; } else { y = x * 2; }` | 向量掩码上的分支（用户 2026-12-11 定，同 Fortran 的 `WHERE`）：两个块都跑，块里给向量的赋值只写掩码是 true（`else` 块里是 false）的分量——就是 `y = #select(m, 新的, y)`，复合赋值一样；套着的 `#where` 和外层的掩码与起来。块里只收给向量的赋值、局部常量和套着的 `#where`（每个分量都在跑，`return` / `break` 会把一部分分量甩下，S002）。等价的 C 是一串 `select` |
| `#bitmask(m)` | bool 向量（比较的结果）→ `uN`，第 i 个分量是第 i 位（`bitcast <N x i1>`，x86 上选成 `vpmovmskb` 这类；大端的目标上 bitcast 把第 0 个分量放在最高位，先把分量倒过来；同 Zig 把 `@Vector(N, bool)` `@bitCast` 成 `uN`；第十一批移植 rope 时加的） |
| `#reduce_add` / `_mul` / `_min` / `_max` / `_and` / `_or` / `_xor` | `llvm.vector.reduce.*`；浮点的加、乘不保证顺序（reassoc，按树形合并），min / max 同 `#min`；and / or / xor 接整数和 bool |
| 整数的 `#min` / `#max` / `#abs`、`+\|` / `-\|` | `llvm.smin` / `smax` / `abs` / `sadd.sat` / `ssub.sat`（无符号的是 `u` 开头那组）；向量逐个分量，另一边是标量时广播。两边都是没定类型的常数时（`#max(16, #lanes(u8))`）编译期算出来、还是没定类型的常数，能当数组、向量的长度 |
| 浮点的 `#min` / `#max` | `llvm.minimumnum` / `maximumnum`（有 NaN 时取不是 NaN 的那个） |
| `#sqrt(v)`、`#fma(a, b, c)`、`#floor(v)`、`#ceil(v)`、`#trunc(v)`、`#round(v)` | `llvm.sqrt` / `fma` / `floor` / `ceil` / `trunc` / `round`（远离 0）；标量的第五批做了（没写类型的字面量是 `f64`，整数要先 `as`；两个参数的 `#trunc(T, x)` 是整数截断） |
| `#sin` `#cos` `#tan` `#asin` `#acos` `#atan` `#exp` `#exp2` `#log` `#log2` `#log10`（一个参数）、`#atan2(y, x)`、`#pow(x, y)` | `llvm.sin` 这些（第十三批，自己定的：同上面几个当内建，标量和向量一样写；底下是 libm，Linux 链 `-lm`、Windows 是 UCRT 的）；类型规矩同 `#sqrt`；编译期按 C++ 的 `<cmath>` 算 |
| `#cpu_supports("avx512f")` | 这台机器有没有这个特性（第十三批，同 clang 的 `__builtin_cpu_supports`）：x86 读 compiler-rt / libgcc 启动时填的 `__cpu_model` / `__cpu_features2`（位按 `X86::getCpuSupportsMask`），aarch64 问运行时（`bs_cpu_has_arm`：Linux / 安卓读 `AT_HWCAP`，macOS 问 `sysctl`；2026-12-13 加的）；名字编译期按架构查（x86 是 `X86TargetParser.def` 里的特性和 `x86-64-v4` 这些级别，aarch64 是 LLVM 函数多版本的叫法：`neon`、`dotprod`、`sve2`、`i8mm`……）；`--cpu` 的档一定有的检查时就是 `true`（判断和另一支都消掉），配 `@target` 写的那份用 |
| `#lanes(T)` | 正在查的函数的目标上一个向量寄存器装几个 `T`（编译期常量，第十五批）：默认的 x86-64-v3（AVX2）是 256 位，特性里有 `avx512f` 的是 512 位——`#lanes(f32)` 是 8 或 16；`T` 是 8 / 16 / 32 / 64 位的整数、浮点。配 `@target(.{ … })` 写一份体、每个版本按自己的宽度：`#splat(#Vector(#lanes(f32), f32), 0)` |
| `#read_mxcsr()` / `#write_mxcsr(v)` | x86 的 MXCSR（舍入、FTZ / DAZ，按线程）：`llvm.x86.sse.stmxcsr` / `ldmxcsr`；`std.core.simd.set_flush_denormals` 用 |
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
| `M4{ … }`、`.{ … }` | 按列主序写（一列一列，和内存里的样子一样） |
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
| 位运算（同 `&`） | `<\|>`、`~>` | 左 | 没有 |
| 加法（同 `+`） | `<>`、`<+>`、`⊕`、`∪` | 左 | `@flags` 的对称差、并集 |
| 乘法（同 `*`） | `<*>`、`⊗`、`⊙`、`×`、`⋅`、`∩` | 左 | `⊗ × ⋅` 向量外积、叉积、点积，`∩` 是 `@flags` 交集 |
| 幂（比乘法紧） | `**` | 右 | 整数、浮点的幂：`2 ** 10`、`x ** 0.5`（整数的指数要无符号，溢出同 `*` 的规矩；浮点照 `llvm.pow`） |
| 组合（最紧） | `∘` | 左 | 没有 |

- **定义**：写在类型里同第 6 节的 `operator`（`pub fn operator⊗(a: Mat, b: Mat) Mat`，按左边的类型找、左边是基本类型时再看右边的）；
  给基本类型、别人的类型加的写成模块里的函数（`pub fn operator∪(a: []const u32, b: []const u32) []u32`），**显式 import 了才生效**
  （`import sets.{operator∪};`），作用域就是 import 的范围。查找：内建的意思（`|>`、数的 `**`）→ 左边的类型 → 右边的类型 → import 了的模块函数 → 数学符号的默认实现；都没有报错，说找过哪些。
  第 6 节那些原有的运算符（`+`、`==`……）照旧只能写在类型里。
- **模块里的运算符**（自己定的细节）：同一个运算符按参数的类型能写几份（符号名带参数的类型，同类型里的重载）；挑的先后是普通的一模一样的 →
  普通的能不丢信息落过去的 → 泛型的（按实参推得出、收得下的，挑中了才展开）；挑中的经过哪条 import 就记那条用过（S102 照常报没用到的）。
  `pub import m.{operator∪}` 能转出；`import m.*`、`auto import` 不带运算符（要写明是哪个运算符，同“显式 import 了才生效”）；不是 `pub` 的只在自己的模块里用。
  模块里写原有的运算符（`operator+`）报 S005，`operator|>` 报 S005（内建的），参数不是两个报 S010，import 不存在的报 S012。
- **`|>` 的右边**：调用 `f(a)`、内建 `#sqrt()`、`try f()`（`x |> try parse()` 是 `try parse(x)`）、函数名或成员 `f` / `obj.m`（`x |> obj.m(a)` 就是 `obj.m(x, a)`）；
  别的报 S002。造出调用以后照普通的查（方法、泛型、贴进来的 inline fn 和尾随块都照旧），以块结尾的（`xs |> each() |x| { … }`）后面不用分号。
- **`**` 的细节**（自己定的）：整数的指数要无符号（字面量落成 `u32`、负的报 S007），平方乘的循环、乘法照 `*`（debug 档溢出时报在 `**` 这里），
  编译期求值、常量折叠一样；浮点的指数是整数（字面量、32 位以内的整数）时走 `llvm.powi`（`x ** 2` 优化成 `x * x`；编译期按 `pow` 算），是浮点时走 `llvm.pow`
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

- `switch` 必须穷尽（编译期查），没有贯穿；区间 `1...5 =>` → `case 1 ... 5:`（clang 的扩展）。IR 要点：穷尽过的 `switch` 的默认分支是 `unreachable`（debug 档 panic）。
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
  元组上 switch：分支写 `.{ p0, p1, … }`，每个位置是 `_`、`.名字`（枚举成员、联合的变体）、编译期的常量或者整数的区间 `a...b`，按顺序展开成一串 `if`；
  捕获 `|.{ x, _ }|` 按位置拿，匹配了变体的位置是它的载荷、别的是那个元素（`|*x|` 不行）。自己定的：不查组合的穷尽（组合数会爆），要有 `else` 或者全是 `_` 的分支（S021）。
  捕获里的解构可以套（`.pair => |.{ .a = .{ .x, .y }, .b }|`）。等价的 C 就是按顺序的 `if` / `switch`。
- 带标签的 `switch`（用户 2026-12-11 同意，同 Zig 0.14）：`sw: switch (state) { .a => { …; continue :sw .b; }, … }`——分支里 `continue :sw 值` 拿这个值再分派一次，分支走完就出去；状态机、词法、解释器的分派这样写。等价的 C：被 switch 的值放进一个变量，整个包在 `for (;;) { switch (v) { … } break; }` 里，`continue :sw x` 是 `v = x; continue;`（常量的 `continue` 经 LLVM 的跳转穿透直接接到那个分支）。不带标签的 `break` / `continue` 不认它（照旧是外面的循环）；`break :sw` 跳出；捕获只按值（分派的是自己的那份，S002）。
- `inline else` / `inline .a, .b`（用户 2026-12-11 同意，同 Zig）：联合的每个变体展开成一个分支，体按那个变体的载荷各查一遍、各生成一份——载荷的类型不一样也能写一个体（`inline else => |*d| d.reader()`，每个解码器都有 `reader`）。`inline else` 管的是别的分支没写的变体；没有载荷的变体带了捕获照样报错；同一个错每份都报的只留一条（同 `inline for`）；只用在联合上（S002）。等价的 C 就是每个变体一个 `case`、体抄一份。
- 被分的值编译期就知道（`switch (builtin.os)`、`switch (#type_kind(T))`、常量、联合的常量）时只查走到的那个分支，等价的 C 就是那个分支的体（第 16 节，用户 2026-12-14 要的）。
- 捕获里能解构：`.rect => |.{ .x, .y }| x * y` → `case geo_Shape_rect: { float x = s.rect.x; float y = s.rect.y; t1 = x * y; break; }`。
- `|*r|` 拿载荷的指针，改的是被 switch 的变量（`switch (s.*) { .circle => |*r| r.* *= 2, … }` → `geo_Shape *t1 = s; … float *const r = &t1->circle;`）；被 switch 的不能改（`const` 的、参数、算出来的值）时 `r` 是 `*const T`，只看不拷（用户 2026-12-11 定；`if (opt) |*v|` 同样）。
- 字面量 `.red` 按期望的类型找：`geo_Color_red`；期望 `?Color` 时落到 `Color` 再包成可选（`return .red;`，同 Zig），期望 `E!Color` 时同样落到 `Color` 再包（`return if (warm) .red else .green;`，第十三批补的）；造带载荷的：`Shape{ .circle = 2 }` → `(geo_Shape){ .tag = geo_Shape_circle, .circle = 2 }`。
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
  `Mods{}` 和 `.{}` 是全不选（`0`）；`switch` 不收位标志（值是组合，不是一个成员）；`m as u8` 拿到整数。
- 成员最多是标签类型的位数（`u8` 的 8 个；不写标签时按个数选 `u8` / `u16` / `u32` / `u64`），标签要是无符号的；成员不能写值（位置就是第几位，第 32 位起写 `1ull << i`）。
  C 头文件里的标志照旧是整数常量。

## 8. 指针、切片、数组、字符串

| basalt | C |
|---|---|
| `*T` / `*const T`（非空） | `T *` / `const T *` |
| `?*T`（可以为空） | `T *`（`null` 是 `nullptr`） |
| `*anyopaque` | `void *`：任何单个的指针不用写 `as` 就能给它（只能加 `const`），回去要写 `as`（第六批） |
| `[*]T`（多元素、没有长度） | `T *` |
| `[]T` / `[]const T` | `bs_slice_T` / `bs_slice_const_T`：`struct { T *ptr; size_t len; }` |
| `[N]T` | `bs_arr_N_T`：`struct { T items[N]; }`（按值：能整个赋值、返回） |
| `[_]T{ a, b, c }` | 长度是元素的个数（`[3]T`）；`_` 只在数组字面量里用（自己定的，同 Zig） |
| `"abc"` | `BS_STR("abc")` → `(bs_slice_const_u8){ (const uint8_t *)"abc", 3 }` |
| `[:0]const u8`（C 字符串） | `const char *` 加长度（`ptr[len]` 是 0，长度不算它） |
| `[*:0]const u8` | `const char *`（以 0 结尾、没有长度） |

编译期拼接（用户 2026-12-11 同意，同 Zig）：`a ++ b` 拼字符串、同样元素类型的数组，两边都要编译期就知道，结果是常量（只读数据）：
`const banner = greeting ++ "!";`、`const all = lows ++ [_]u32{ 3, 4, 5 };`。运行时拼要分配，写 `fmt.alloc_print` / `List`（看得出在哪里分配）。
自己定的：不做 Zig 的 `**`（重复）——和 C 互通里的 `**T`（指针的指针）抢记号，Zig 要在类型里把它拆开；重复用编译期的循环、`#zero`、`#splat`。

倒数下标（用户 2026-12-11 定，同 C#）：下标和切片的一头写 `^n` 是从末尾数，就是 `长度 - n`：`xs[^1]`（最后一个）、`xs[1..^1]`（去掉头尾）、`xs[^2..]`。
只用在数组和切片上（`[*]T` 没有长度）；`xs` 不是变量（调了函数）时先存进临时变量、只算一次；常量的 `n` 比数组长时编译期报 S007，运行时 debug 档查。
别的地方写 `^n` 是 S002（`^` 在两个值之间照旧是按位异或）。

以 0 结尾的（第五批做了；自己定的：结束符只认 0，就是 C 的字符串，`[*:1]u8` 报 P001）：`[*:0]T` / `[:0]T` 和 `[*]T` / `[]T` 表示一样，
去掉结束符、加 `const` 不用写 `as`，加上结束符要写 `as`（`p as [*:0]u8`、`s as [:0]const u8`，自己保证那里是 0）；
`[:0]T` 的 `.ptr` 是 `[*:0]T`；字符串字面量本来就以 0 结尾，能直接给 `[:0]const u8` 和 `[*:0]const u8`。

```zig
fn sum(xs: []const i32) i64 {
    var total: i64 = 0;
    for (xs) |x| total += x;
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
  和指向数组的指针当成整个数组的切片（`xs.sort()` 原地排 `[5]i32`）。同名时 `str` 的优先（`s.contains("ab")` 找一段，找一个字节写
  `s.index_of_byte('a')`：字符字面量是没定类型的整数，不靠它分）。它们由 `std.core` 的 index.bsl 转出：程序 import 了任何一个 `std.core` 的模块就在（一个都没有时报 S012 并提示 import `std.core.str`，同插值字符串要 `std.core.fmt`；
  自己定的：不为它们每个程序都多读一串模块——读 `text/str.bsl` 连带各层的 index.bsl，会把 Unicode 的表、容器都读进来）。
  `str`：`trim` / `trim_start` / `trim_end` / `trim_chars`、`starts_with` / `ends_with` / `strip_prefix` / `strip_suffix`、`index_of` /
  `index_of_byte` / `last_index_of` / `contains` / `count`、`split`（迭代器）/ `lines` / `split_once`、要分配的 `to_lower_ascii` / `to_upper_ascii` /
  `replace` / `repeat`（收分配器），正则 `s.matches(&re)` / `s.has_match(&re)` / `s.find(&re)`（`std.core.regex` 编好的）；`slice`：`contains` / `index_of` / `last_index_of` / `count` / `eql`、`reverse` / `fill` /
  `swap`、`min` / `max` / `sum`、`sort`（原地、不稳定、不分配：快排 + 太深时换堆排序，最坏 n log n）/ `sort_by(less)` / `sort_stable(a, less)`（归并，要缓冲）、
  `is_sorted` / `binary_search`，几段字符串的 `parts.join(a, sep)`（以前的 `str.join(a, sep, parts)` 分配器在前、当不了方法，挪过来了）。
  **数的方法**（2026-12-13 方法写法盘点时加的，自己定的）：整数、浮点的值（定了类型的；字面量先写 `as`）找 `std.core.math.num`：`x.clamp(lo, hi)`、`x.abs()`、`x.min(y)` / `x.max(y)`、`x.sign()`，浮点的 `a.lerp(b, t)`、`x.is_nan()`、`x.is_finite()`，无符号整数的 `x.next_multiple_of(m)`（往上取到倍数，同 Rust）。整数方法 `div_ceil` / `div_floor` / `div_trunc` 指定取整方向，`div_exact` 只在有可表示的精确商时返回值，否则为 `null`，`is_multiple_of` 检查整除。位掩码与 `@flags` 用 `has_any` / `has_all`，空掩码分别是 `false` / `true`。另有 `checked_add` / `checked_sub` / `checked_mul`、`rotate_left` / `rotate_right`、`count_ones` / `leading_zeros` / `trailing_zeros`、`reverse_bits` / `swap_bytes`。别的包里按模块写时是 `import std.core.num;`（std.core 导出的名字，不是文件夹里的 `std.core.math.num`）。可选、错误联合不加方法：`?.` / `orelse` / `.!` / `catch` 就是它们的写法。
- 原样字符串 `r"C:\dir\n.txt"`：不认转义，等价的 C 里把反斜杠写成转义：`BS_STR("C:\\dir\\n.txt")`。
- 多行字符串（Zig 的写法）：每行 `\\` 开头、不认转义，行之间是 `\n`，最后一行后面没有：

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

## 9. 普通返回值与空值

### 9.1 用 `|` 列出所有可能的类型

用户选定方案 A。所有结果都是普通返回值，包括错误和空值。函数每次只返回其中一种。调用者可以把整个结果原样返回，也可以判断类型后自己决定继续、替换或返回。没有隐式的提前返回、异常展开或错误专用的出口。

```zig
const Failure = error{bad};
const Result = u32 | bool | Failure | null;

fn read(mode: u32) Result {
    if mode == 0 {
        return 7;
    }
    if mode == 1 {
        return true;
    }
    if mode == 2 {
        return error.bad;
    }
    return null;
}

fn show(v: null | Failure | bool | u32) u32 {
    return switch v {
        u32 n => n,
        bool ok => if (ok) 8 else 0,
        Failure err => if (err == error.bad) 9 else 0,
        null => 10,
    };
}
```

- `switch` 用 `类型 名字 => …` 绑定该分支的值。无需使用时可以省略名字。遗漏分支报 S021，写了 `else` 才接收其余情况。被检查的调用只执行一次。
- `if v is T { … }` 依据运行时标签判断。空值可写 `v == null` 或 `v != null`。只对不可变的局部变量和参数缩小类型。单个判断成立时可直接使用该类型的值，提前退出后在剩余路径排除该分支。条件合流后不保留分支里的假设。对可能变化的值用 `switch` 绑定当时的值。
- `void | Failure` 中，`return;` 选择 `void`，`return error.bad;` 选择 `Failure`。空值要单独列出并写 `return null;`。在 `|` 里，错误集和普通结构体一样按类型分支。`try`、`catch`、`errdefer` 不处理这种结果。始终执行的清理写 `defer`，只在某种结果下执行的清理写在对应分支。
- 类型别名展开后各项必须不同。顺序不影响类型，字段相同的两个独立结构体仍然能区分。已定类型的值按该类型装入，整数等字面量不能在多个候选中猜选，例如返回 `u8 | u32` 时写 `return 7 as u8;`。值表达式里的 `a | b` 仍是按位或。
- 自己定用现有带标签联合表示，普通类型按类型键排序，`null` 放最后且没有载荷。内部标签不作为跨语言 ABI。迁移期间 `T | null` 和 `T | E` 各有独立类型，旧的 `?T`、`E!T` 保留各自表示和控制流，不自动互转。

下面的 `forward` 写出每一步决定。若只需要原样交给调用方，函数体可以简化为 `return lookup(ok, count);`。

```zig
const Failure = error{bad};

fn lookup(ok: bool, count: *u32) u32 | Failure | null {
    defer count.* += 1;
    if !ok {
        return error.bad;
    }
    return null;
}

fn forward(ok: bool, count: *u32) u32 | Failure | null {
    const result = lookup(ok, count);
    if result is Failure {
        return result;
    }
    if result == null {
        return null;
    }
    return result;
}
```

### 9.2 兼容语法 `?T`

```zig
fn find(xs: []const i32, want: i32) ?usize {
    for (xs, 0..) |x, i| {
        if (x == want) return i;
    }
    return null;
}

fn use(xs: []const i32) usize {
    if (find(xs, 7)) |at| return at;
    const k = find(xs, 9) orelse 0;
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

- `?T`（不是指针的）→ `bs_opt_T { bool has; T value; }`；`?*T` 就是可以为空的指针。
- `x == null` / `x != null` 问有没有值；`?*T`、`?[*]T` 还能和同样的可选指针、`*T` 用 `==` / `!=` 比地址（就是 C 里比两个指针，没有值的是空指针；2026-12-11 自己定的，同 Zig：通用分配器比“这页是不是我的”要用）。别的可选值不能直接比，先解开。
- `x.?` → 取值（debug 档没有就停）。
- 一支是 `null` 的 `if` 当值、又没有期望的类型时，类型是另一支的类型包成可选（用户 2026-12-11 定，同 Zig）：`const r = if (c) p else null;` 里 `r` 是 `?*T`。
- `x orelse y` / `x catch y` 的类型是 `x` 的值的类型；`x` 的是 `[]T`、`y` 是 `[]const T`（字符串字面量）时合成 `[]const T`（同 Zig：`const name = lookup(k) orelse "unknown";`）。
- 可选链 `?.`：左边没有值时整条链就是没有值（结果是可选的），每一段只算一次：

```zig
const city = user?.address?.city orelse "未知";    // user: ?*User，address: ?*Address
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

## 10. 错误集和兼容语法 `E!T`

新接口按第 9.1 节把错误集列为一个普通返回类型。以下保留旧接口和自举源码所用的专用错误联合规则。

旧接口返回 `E!T` 时，`const x = try read();` 成功就取出 `T` 继续执行，失败就从当前函数返回错误。新接口返回 `T | E` 时，写 `const x = read();` 后显式判断 `if x is E { return x; }`，也可以在这一分支换用默认值或做其他处理。

错误是全程序一张表里的编号（`uint16_t`，0 是没错）；错误不带载荷，要细节写进调用方给的诊断结构体。

```zig
const ParseError = error { empty, bad_digit };

fn parse(s: []const u8) ParseError!u32 {
    if (s.len == 0) return error.empty;
    var n: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return error.bad_digit;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn total(a: []const u8, b: []const u8) !u32 {
    const x = try parse(a);
    const y = parse(b) catch 0;
    return x + y;
}

fn save(path: []const u8) !void {
    var f = try fs.create(path);
    errdefer fs.delete(path);          // 只在出错离开时
    defer f.close();                   // 一定跑
    try f.write("hello");
}
```

```c
/* basalt_rt.h 里（生成的错误表）：BS_ERR_empty = 1, BS_ERR_bad_digit = 2, … */

static bs_res_u32 geo_parse(bs_slice_const_u8 s) {
    if (s.len == 0) return (bs_res_u32){ .err = BS_ERR_empty };
    uint32_t n = 0;
    for (size_t i = 0; i < s.len; i++) {
        uint8_t c = s.ptr[i];
        if (c < '0' || c > '9') return (bs_res_u32){ .err = BS_ERR_bad_digit };
        n = n * 10 + (c - '0');
    }
    return (bs_res_u32){ .value = n };
}

static bs_res_u32 geo_total(bs_slice_const_u8 a, bs_slice_const_u8 b) {
    bs_res_u32 t1 = geo_parse(a);
    if (t1.err) return (bs_res_u32){ .err = t1.err };   /* try：原样往上交 */
    const uint32_t x = t1.value;
    bs_res_u32 t2 = geo_parse(b);
    const uint32_t y = t2.err ? 0 : t2.value;           /* catch 0 */
    return (bs_res_u32){ .value = x + y };
}

static bs_err geo_save(bs_slice_const_u8 path) {        /* !void 就是错误码 */
    bs_res_std_fs_File t1 = std_fs_create(path);
    if (t1.err) return t1.err;
    std_fs_File f = t1.value;
    bs_err t2 = std_fs_File_write(&f, BS_STR("hello"));
    if (t2) {                                           /* try：出错离开——倒序跑 defer、errdefer */
        std_fs_File_close(&f);
        std_fs_delete(path);
        return t2;
    }
    std_fs_File_close(&f);                              /* 正常离开：只跑 defer */
    return 0;
}
```

- `E!T` → `bs_res_T { T value; bs_err err; }`；`!void` → `bs_err`。错误名全程序编号（按名字排，从 1 起），生成在 `bs_errors.h`，名字表在根模块的 `.c` 里。
- `main` 可以返回 `!void`：返回了错误时打出错误名和错误返回追踪（第 10.2 节），退出码 1。
- `x.!`：取 `E!T` 的值，出错就停（用户 2026-12-11 定，同 Swift 的 `try!`、Kotlin 的 `!!`；和 `.?` 对称）：所有档都查，先打错误返回追踪（错误是从哪里一路交上来的），再打 `'.!' got error.名字`、位置和调用栈，退出码 101。分配失败这种在这里处理不了、也不该往上交的用它（以前要自己写一个 `noreturn` 的 `oom()` 再 `catch oom()`）。和 `catch unreachable` 不同：那是“不会出错”，release 档不查（走到就是非法行为）。
- `x catch null`（或者要的是 `?T` 的地方的 `x catch …`）：结果是 `?T`，出错时是 `null`、没出错时包成可选（同 Zig；第十三批补的）。
- 错误联合的结果必须显式处理。`parse(s);` 和 `_ = parse(s);` 都报 S002。用 `try` 传播、`catch` 处理或 `if … else |e|` 分支。只丢成功值写 `_ = try parse(s);`，明确忽略 `!void` 的错误写 `f() catch {};`。`E!?T` 先处理错误，剩下的 `?T` 用 `orelse` 或捕获；`return null` 走成功路径，只跑 `defer`。
- **`defer` / `errdefer` 在每个出口前按倒序抄一遍**（不用 `goto`，看 C 就知道哪里跑了什么）；出口多、defer 长时也照抄。
- `catch |e| …`、`if (f()) |v| … else |e| …` → 判 `t.err`；`#error_name(e)` 查运行时的名字表；`#error_code(e)` 是错误在全程序里的编号（`u16`，同 C 那边生成的 `BS_ERR_名字`，给 C 的钩子、日志用；自己定的）。
- `errdefer |e| { … }`：`e` 是这次离开时的错误，抄过去的 errdefer 里先写 `bs_err e = BS_ERR_bad;`（返回 `error.x` 时就是那个常量，`try` 往上交的是 `t.err`）。

### 10.1 资源：`var` + `defer` / `errdefer`（照 Zig）

**用户 2026-12-11 定：照 Zig 写**，编译器不跟踪谁拥有资源；静态的所有权（不可复制的类型、参数的借用 / 拿走）不做（用户 2026-12-13 定，[safety.md](safety.md)）。
类型有 `deinit` 就是**资源**；新拿到的资源（调用的返回值、字面量、按值传进来的参数）由这个函数放：紧跟着声明写 `defer x.deinit(…)`，
造好要交给调用方的写 `errdefer`（只在返回错误时放）：

```zig
fn copy_file(src: [:0]const u8, dst: [:0]const u8) !void {
    var r = try fs.open(src);
    defer r.deinit();
    var w = try fs.create(dst);
    defer w.deinit();
    try io.copy(&w, &r);
}

fn unique_count(a: mem.Allocator, words: []const []const u8) !usize {
    var seen: HashMap([]const u8, void) = .{};
    defer seen.deinit(a);
    for (words) |w| try seen.put(a, w, {});
    return seen.count();
}

fn load(a: mem.Allocator, path: []const u8) !Model {
    var m = try Model.init(a);
    errdefer m.deinit(a);          // 出错时放；没出错交给调用方
    try m.read(path);
    return m;
}
```

```c
static bs_err app_copy_file(bs_slice_const_u8 src, bs_slice_const_u8 dst) {
    bs_res_std_fs_File t1 = std_fs_open(src);
    if (t1.err) return t1.err;
    std_fs_File r = t1.value;
    bs_res_std_fs_File t2 = std_fs_create(dst);
    if (t2.err) { std_fs_File_deinit(&r); return t2.err; }   /* 第二个打开失败：只释放第一个 */
    std_fs_File w = t2.value;
    bs_err t3 = std_io_copy(&w, &r);
    std_fs_File_deinit(&w);                                  /* 倒序 */
    std_fs_File_deinit(&r);
    return t3;
}

static bs_res_usize app_unique_count(bs_Allocator a, bs_slice_const_bs_slice_const_u8 words) {
    std_HashMap_bs_slice_const_u8_void seen = { 0 };
    for (size_t i = 0; i < words.len; i++) {
        bs_slice_const_u8 w = words.ptr[i];
        bs_err t1 = std_HashMap_bs_slice_const_u8_void_put(&seen, a, w);
        if (t1) { std_HashMap_bs_slice_const_u8_void_deinit(&seen, a); return (bs_res_usize){ .err = t1 }; }
    }
    const size_t t2 = std_HashMap_bs_slice_const_u8_void_count(&seen);   /* 返回值先算好，再释放 */
    std_HashMap_bs_slice_const_u8_void_deinit(&seen, a);
    return (bs_res_usize){ .value = t2 };
}
```

- `defer` / `errdefer` 每个出口前倒序抄一遍，等价的 C 就是上面这样；释放时的错误没地方交，要处理的显式调（`try grp.wait();`）。
- 交出去就是按值给出去（返回、当实参、放进容器、`var b = a;`），之后由拿到的那边放，编译器不跟踪（同 Zig）；只交出一个字段也一样，剩下的字段自己放：
  `defer conn.sock.deinit(); return conn.buf;`。
- 想早点释放就套一个普通的块：`{ var f = try fs.open(p); defer f.deinit(); … }`。
- 协程里的 `defer`：挂起的协程被销毁（取消）时，跑它已经登记的 `defer`（LLVM 协程的销毁路径带着这些清理块，第 19.1 节）。
- 编译器帮着查的几条（safety.md 第 3 节；都不改生成的代码）：

  | 编号 | 级别 | 什么时候报 |
  |---|---|---|
  | S022 | 错误 | `defer x.deinit(…)` 还活着就 `return x`：调用方拿到放掉了的（Zig 的老毛病）；能返回错误的函数一键改成 `errdefer` |
  | S106 | 警告 | 新拿到的资源没放也没交出去 |
  | S110 | 警告 | 声明和释放（隔着几句的 `defer`、手动的 `x.deinit(…)`）之间有会跳过它的 `return` / `try`：漏放；中间没别的 `defer` 时一键把 `defer` 挪到声明后面 |
  | S111 | 弱警告 | `defer` 隔着几句才写（还没漏，以后加个 `return` 就漏）；同样一键挪上去 |
  | S112 | 警告 | 从字段、元素、`*p`、联合的载荷、全局变量里按值复制出资源（还归原处管，放了就放两次）：用指针，或者 `clone`；要拿走用 `mem.replace(&x.field, .{})` |
  | S113 | 警告 | `_ = f();` 或者不接返回值，丢掉了新拿到的资源 |

- std 跟着这几条做：容器的 `get` 遇到有 `deinit` 的元素是编译错误（拷出来的还归容器管，用 `get_ptr`）；锁有不要守卫的 `lock_raw` / `read_raw` / `write_raw`
  （和 `unlock` 配对，给 C 的钩子这类自己配对的地方用）。
- 弱警告在编辑器里显示（LSP 的 Hint），命令行加 `--hints` 才显示，不算警告的个数，`--deny-warnings` 不管它。

### 10.2 错误返回追踪

debug 档里 `try` 往上交错误时记下位置（同 Zig 的 error return trace）。`main` 返回错误、测试报告未处理的错误或者 `.!` 解包失败时打印路径。

```zig
fn load(a: mem.Allocator, path: []const u8) !Config {
    const text = try fs.read_all(a, path);
    return try parse(text);
}
```

```c
bs_res_app_Config t2 = app_parse(text);
if (t2.err) { BS_ERR_TRACE(); return (bs_res_app_Config){ .err = t2.err }; }
/* BS_ERR_TRACE：把 .bsl 的文件和行（编译器直接填）记进线程局部的环形缓冲；release 档是空的 */
```

```
error.bad_digit
  config.bsl:31  parse
  config.bsl:12  load
  main.bsl:8     main
```

- 宿主端的 `std/diag/runtime/trace.bsl` 每个线程保留最近 32 处，超过时报告省略数量。`return error.x` 从头记录，`try` 往上追加。`catch` 自身不修改记录。每个测试、每次模糊测试输入前重置。输出回调中嵌套的错误报告不会覆盖正在打印的路径。

## 11. 控制流

条件后面直接跟块时写 `if ready { … } else { … }`、`while i < n { … }`、`switch value { … }`。循环把变量放在数据源前，例如 `for item in items { … }` 和 `for item, i in items, [0..) { … }`。

`for i in`、成员测试（`in` / `not in`、`∈` / `∉`）和 `switch` 的区间模式都按两端各自的括号读。方括号包含端点，圆括号排除端点。

| 区间 | 逐个遍历的整数 |
|---|---|
| `(1..5)` | 2、3、4 |
| `[1..5)` | 1、2、3、4 |
| `(1..5]` | 2、3、4、5 |
| `[1..5]` | 1、2、3、4、5 |

`temperature in (..0)` 等价于 `temperature < 0`。缺失端必须开着，至少给一端。遍历必须有起点，省略终点时要由并排的数据源确定长度。升序遍历空区间执行零次，包含整数上界时在最后一次迭代后停止，不回绕。切片 `xs[1..5]` 的方括号属于下标，仍取下标 1 到 4。下面兼容的 `for (1..5) |i|` 的圆括号属于循环头，也仍取 1 到 4。

```zig
const sign: i32 = if (x < 0) -1 else 1;      // if 是表达式（两支都是字面量：要写类型）

var i: usize = 0;
while (i < n) : (i += 1) { … }               // 带继续表达式

for (0..n) |k| { … }                          // 区间（不包括 n）
for (1..=n) |k| { … }                         // 闭区间（包括 n；用户 2026-12-09 按建议加）
for (xs, ys) |x, y| { … }                     // 几个切片一起（等长）
for (xs, 0..) |x, k| { … }                    // 带下标
for (set) |k| { … }                           // 迭代器：有 next() ?T 的值、有 iter() 的容器、生成器（第 19.1 节）

outer: for (rows) |row| {
    for (row) |cell| {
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
- 块的值 `const v = blk: { …; break :blk x; };` → 一个临时变量加 `goto`。不带标签、走不到末尾的块（每条路都 `return` / `break` / `continue`）也能当值，类型是 `noreturn`：`const n = parse(s) catch { log(s); return 0; };`（同 Zig）。

字符串 `switch`（必须有 `else`，按写的顺序比，重复的分支是编译错误）和带捕获的 `while`：

```zig
switch (cmd) {
    "build" => try build(args),
    "run", "r" => try run(args),
    else => return error.unknown_command,
}

while (lex.next()) |tok| { … }       // next 返回 ?Token，没有值就停
while (it) |c| : (it = c.next) { … } // 继续表达式看得见捕获（走链表，同 Zig）
```

- 以块结尾的语句（`for` / `while` / `if` / `switch` / `{ … }`）后面换了行，下一行是新的语句，不接成二元运算（第十一批：`for` 块后面另起一行的 `in.x = 1` 以前被当成 `for … in …`）。

- `for (it) |x|`（第七批）：只有一个操作数、它的类型有 `next(self: *Self) ?T`（或者有 `iter()` 给出这样的迭代器）时，就是不停地 `next()` 到 `null`；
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
- 块上的 `#branch_hint(.likely / .unlikely / .cold / .unpredictable)` 只能是 if / else、switch 的分支、`catch`、`orelse` 的块的**第一句**（别处 S002）；
  if / else、`catch`、`orelse` 的检查时换算到条件上（likely / unlikely 是 `llvm.expect`，cold 是 `expect.with.probability`、走到的概率 1 / 2^20，同检查失败的分支；
  两边说反了——都 likely、都 unlikely——S002），switch 的分支生成时给 switch 指令出 `!prof` 权重（照 clang：likely 2000、不标的 1、unlikely / cold 0）。
- `try` 出错往上交的那一路自动当 unlikely（同 Zig）；panic、`.?` / `.!` 失败、越界这些走 `unreachable` 和 `cold` 的运行时函数，LLVM 本来就当冷路径；函数整个冷热用 `@cold` / `@hot`。
- 按实际跑出来的计数排冷热（PGO：`--pgo-gen` / `--pgo-use=`）见 [build.md](build.md) 第 4.6 节。

```c
case app_Kind_none: BS_UNREACHABLE();      /* debug 档 panic 打位置；release 档是 IR 的 unreachable，LLVM 据此删分支 */
if (__builtin_expect(err_count > 0, 0)) app_report();   /* IR：llvm.expect + 分支权重 */
/* #src() → (builtin_Src){ "main.bsl", 3, "main" }：编译器直接填 .bsl 的位置和 basalt 的函数名 */
```

别的内建（自己定的，std 要用；名字同 Zig 的 `@ctz` 这些）：

| basalt | 意思 | C |
|---|---|---|
| `#panic(msg)` | 打消息和调用栈、结束（测试里这个测试算失败）；类型是 `noreturn` | `bs_panic_bytes(msg.ptr, msg.len, BS_HERE)` |
| `#eval_quota(n)` | 这次编译期求值（`comptime` 表达式、块）最多走 n 步，默认 500 万（防死循环），真要算很多的函数里写（同 Zig 的 `@setEvalBranchQuota`；2026-12-11 自己定的，`regex.compile_static` 编 `\p{L}` 这种大字符类用）；n 要编译期就知道 | 不生成 |
| `#ctz(x)` / `#clz(x)` / `#pop_count(x)` | 末尾 / 开头的 0 有几个（`x` 是 0 时是位宽）、1 有几个；结果是 `u32` | `(uint32_t)__builtin_ctzg((uint32_t)(x), 32)` 这类（有符号的先当无符号） |
| `#min(a, b)` / `#max(a, b)` | 两个数落到同一个类型上取小 / 大；浮点有 NaN 时取不是 NaN 的那个 | `__builtin_elementwise_min((int32_t)a, (int32_t)b)`；浮点是 `minimumnum` / `maximumnum` |
| `#tag_name(v)` | 枚举成员、联合标签的名字（`[]const u8`） | `bs_tag_name_app_Color(v)`（用到的文件里生成的 `switch`） |
| `#fields(T)` / `#field(v, 名字)` / `#has_field(T, 名字)` / `#has_method(T, 名字)` / `#type_name(T)` | 编译期的反射（第 16 节） | 不留下调用：`#field` 就是 `v.名字`，别的是常量 |
| `#union_init(T, 名字, 载荷)` / `#union_init(T, 名字)` | 按编译期的名字造带标签的联合的一个变体（同 Zig 的 `@unionInit`；没有载荷的不写第三个；第十三批加的，json 读联合用） | 就是 `.{ .名字 = 载荷 }` |
| `#call(f, args)` | 拿元组里的字段按顺序当实参调 `f`（`Fn` / `*fn` 的值，同 Zig 的 `@call`；`thread.spawn`、`tasks` 的“函数 + 参数元组”靠它） | 元组放进一个局部变量、各字段当实参的一次调用（第六批） |
| `#return_type(F)` | 函数类型（`Fn(…) R`、`*fn (…) R`）的 `R` | 编译期的类型（第六批） |
| `#zero(T)` | 全 0 的值：整数 / 浮点的 0、`false`、`null`、有 0 这个成员的枚举、它们组成的结构体 / 数组，`void` 就是它唯一的值（泛型的字段默认值用；非空的指针、切片、联合、函数报错） | 常量（第六批）；`void` 的字段不占地方（IR 里是空结构体，导出 C 时不写）：按编译档选成 `void` 的字段（`std.thread.sync` 的锁的持有者）release 档不占内存 |
| `#atomic_load(p, 序)` / `#atomic_store(p, v, 序)` / `#atomic_rmw(p, .add, v, 序)` / `#atomic_cmpxchg(p, 期望, 新, 成功的序, 失败的序)`（和 `_weak`）/ `#fence(序)` / `#spin_hint()` | 原子操作（第 19 节） | `load atomic` / `store atomic` / `atomicrmw` / `cmpxchg` / `fence` / `pause` |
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
| `return #tail f(x);` | 保证尾调用，debug 档也不长栈；解释器的分派、状态机用。要求（对不上是编译错误 S011）：直接调 basalt 的函数、参数和返回类型和调用方的一样、不按地址传（结构体、数组传指针）、这时没有要跑的 defer；实参里不要传局部变量的地址（被调的跑时调用方的栈帧已经没了）。也能经 `*fn`（分派表 `return #tail ops[op](vm, pc)`，第十批）：参数和返回值只能是 32 / 64 位的整数、浮点、指针、底下是这些的枚举——C 和 basalt 传法一样，普通函数当 `*fn` 时不套转接函数；`Fn` 不行（调它先传上下文，原型对不上）。powerpc64le 上只能直接调同一个模块里的函数（经 `*fn` 的、调别的模块里的报 S033：ELFv2 调完要恢复 TOC） | `musttail`（C 保证不了） |
| `#return_address()` / `#frame_address()` | 返回地址 / 帧地址 | `llvm.returnaddress` / `frameaddress` |
| `#trap()` / `#breakpoint()` | 立刻终止 / 停在调试器里 | `llvm.trap` / `llvm.debugtrap` |
| `#bit_reverse(x)` / `#byte_swap(x)` / `#rotl(x, n)` / `#rotr(x, n)` | 位操作 | `llvm.bitreverse` / `bswap` / `fshl` / `fshr` |
| `#deposit_bits(x, mask)` / `#extract_bits(x, mask)` | x 的低位依次放进 mask 置位的地方 / 反过来把 mask 置位处的位收到低位（u32、u64；“第 n 个置位在哪”是 `#ctz(#deposit_bits(1 << n, m))`；第十一批移植 rope 时加的） | LLVM 通用的 `llvm.pdep` / `llvm.pext`（x86-64-v3 上选成 BMI2 的 `pdep` / `pext`） |
| `#clmul(a, b)` | 无进位乘（GF(2) 上的多项式乘法）的低位，无符号整数、两边同类型；要 64 × 64 的全部乘积先扩成 `u128`（`#clmul(a as u128, b as u128)`）；编译期也能算（第十三批 `std.crypto` 的 GHASH 加的，自己定的：同 `#deposit_bits` 对着 LLVM 通用的内建） | `llvm.clmul`；128 位的用到它的函数自动带上 `+pclmul`，选成 `pclmulqdq` |
| `#aes_round(s, k)` / `#aes_last_round` / `#aes_inv_round` / `#aes_inv_last_round`、`#aes_inv_mix(k)`、`#aes_keygen_assist(k, rcon)` | x86 的 AES-NI：一轮加密 / 最后一轮 / 解密的两种、逆 MixColumns、密钥扩展的辅助（`rcon` 是常量）；都是 `#Vector(2, u64)`（16 个字节按内存的顺序装）；只在运行时（第十三批 `std.crypto` 的 AES-GCM 加的，自己定的：LLVM 没有通用的 AES 内建，`immintrin.h` 的包装按 x86-64-v3 编、没有 AES；用的地方先 `#cpu_supports("aes")`） | `llvm.x86.aesni.aesenc` / `aesenclast` / `aesdec` / `aesdeclast` / `aesimc` / `aeskeygenassist`；用到的函数自动带上 `+aes` |

## 12. 泛型

参数前写 `$` 是从实参推出来的类型，`comptime` 是调用方显式给的编译期值；类型构造器是返回类型的函数。**每个用到的组合展开一份**，名字带上类型。
约束可选：不写就像模板一样按实例检查（同 Zig），实例里出错时报在出错的那一行，后面跟着"在哪里实例化"的 note（实例套实例时一层层往上列）；
写 `where T: 接口`（第 12.1 节）时先在调用处查，报错更清楚。

```zig
pub fn max(a: $T, b: T) T {
    return if (a > b) a else b;
}

pub const List(T: type) = struct {
    items: []T,
    cap: usize,

    pub fn push(self: *Self, a: mem.Allocator, x: T) !void { … }
};

fn demo(a: mem.Allocator) !void {
    const m = max(3 as i32, 7);
    var xs: List(u32) = .{ .items = &.{}, .cap = 0 };
    try xs.push(a, 5);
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
- 推断（自己定的）：`$T` 在第一次出现的地方声明，后面的参数、返回类型、函数体里写 `T`；按位置对实参的类型（`$T`、`[]$T`、`*const $T`、`?$T`、`[N]$T`、`List($T)` 都认；`#Vector($N, $T)`、`#Matrix($R, $C, $T)` 的分量个数绑成编译期的 `usize`、元素绑成类型，2026-12-14 加的，用例 `run/generic_vectors`），
  第一个实参推不出时后面写 `T` 的实参也能推（`max(3, x)`）；参数的类型不靠推断时（`d: time.Duration`）实参照它查（`.from_ms(30)`、`.{ … }`、`null` 能落地，第七批）；只有没类型的字面量、哪个实参都推不出时报 S026（写 `3 as i32`）。`comptime` 的实参要是编译期的整数、`bool`、字符串（第 16.1 节）或者类型，可以是常量算出来的。
  类型构造器的参数（`List(T: type)`）都是编译期的；函数的参数写 `T: type`（类型只能在编译期给；以前也能写 `comptime T: type`，第十五批删了）。
  类型构造器的 `comptime` 参数（2026-12-13 放开的，自己定的：`std.core.fsm` 的转移表、`ecs.World` 的类型元组要它）同函数的：整数、`bool`、字符串，或者由它们（和类型、枚举成员）组成的结构体、元组、数组、切片；
  参数写了类型时照它查实参（`comptime edges: []const Edge(S, E)` 里 `.closed` 落到 `S`，类型里能用前面的参数），写 `comptime t: $T` 的按常量的类型绑 `T`；
  一样的值是同一个实例（按渲染出的键分），实例名里复合的写成 `.{…}` / `&.{…}`（`Machine(Door, DoorEvent, &.{…}, &.{…})`）；实参里有报过错的不造实例。用例 `run/type_ctor_values`。泛型函数的参数能有默认值（`fn bump(x: $T, by: T = 1)`，实例化以后按实例的类型查；`comptime` 参数的默认值还不支持）。
- **实例是 `linkonce_odr` + COMDAT**（用户 2026-12-09 按建议定，取代生成 C 时定的"每个文件一份 `static` + `--icf=all`"）：C++ 模板的做法，
  每个用到它的模块各生成一份、能内联，链接时只留一份；不用 `--icf=all`（它会把碰巧一样的不同函数合成一个，调用栈里显示成别的名字）。
  以前实测的"clang 不内联弱函数"说的是 `weak`（不保证各份一样），`linkonce_odr` 保证一样、能内联。调试信息指回模板的 `.bsl`。
  要省体积时，调用处写 `&x as I` 转成接口值走函数表（第 12.1 节），不再按类型展开。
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
    for (xs) |*x| s += x.area();
    return s;
}

// 运行时：接口值是胖指针，转换要显式写 as
fn draw_all(shapes: []const Shape) void {
    for (shapes) |s| io.print($"{s.name()}\n");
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
- 运行时用的接口里，方法只能收 `*Self` / `*const Self`，别处不能出现 `Self`、不能是泛型的、不能有 `comptime` 参数（转成接口值、经接口值调的时候报，指出是哪个方法）；只当约束用的接口没有这个限制（C 里它的函数表只声明不定义）。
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

  带关联类型的接口只能当约束（转成接口值时类型已经确定，`Iterator(Item = u32)` 这种写法以后用到再加）。`for` 和查询写法照旧按名字找 `next`，不要求写这个接口。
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
    pub fn rect(self: *const Widget) Rect => self.bounds;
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
| `*fn (A, B) R` | `R (*)(A, B)`：纯 C 的函数指针 | 和 C 互通；没有捕获的 lambda、普通函数能直接给 |
| `Fn(A, B) R` | `bs_fn_A_B_R { R (*call)(void *ctx, A, B); void *ctx; }`：函数 + 上下文 | basalt 里交出去的行为；`f(x)` → `f.call(f.ctx, x)` |

lambda 写成 `|x| 表达式` 或 `|x| { 语句 }`，参数类型从要它的地方推（也能写 `|x: i32|`）。它生成什么看交给谁，下面四种：尾随块和 `#fn_box` 从调用处的写法就分得出来；
括号里的 lambda 是贴进去还是生成单独的函数，要看被调的是不是 `inline fn`（两种的 `return` 都只退出 lambda，跑出来一样，只是 C 的样子不同）：

| 写法 | 交给 | 等价的 C | `return` / `try` 作用在 |
|---|---|---|---|
| 尾随块 `f(…) do \|x\| { … }` | `inline fn` 按位置给完以后的那个 `Fn` 参数（再后面的用默认值） | 块的代码贴进调用处 | 外层函数（块就是贴进来的） |
| 括号里的 lambda `f(\|x\| …)` | `inline fn` 的 `Fn` 参数 | 表达式体可以直接展开，语句块按普通回调传递 | lambda 自己 |
| 括号里的 lambda `f(\|x\| …)` | 普通函数的 `Fn` / `*fn` 参数 | 一个 `static` 函数 + 栈上的上下文结构体 | lambda 自己 |
| `#fn_box(a, [x, y] \|e\| …)` | 要存起来的地方 | 分配的上下文，按值拷进 `x`、`y` | lambda 自己 |

### 13.1 用 do 标出尾随块的返回边界

当好几个地方都要遍历同一种数据、加同一把锁或做相同的清理，可以用 `inline fn` 把这部分流程写一次。把每次变化的那段代码留在调用处，写在 `do` 后面。只想提示优化器内联普通调用时用 `@inline(.always)`。

下面用两种写法处理同一组数。`Fn(i32) void` 表示每次接收一个整数，不需要交回结果。`body(x)` 决定执行用户代码的位置，`|x|` 接收本次的参数。

```zig
inline fn each_positive(xs: []const i32, body: Fn(i32) void) void {
    for x in xs {
        if x > 0 {
            body(x);
        }
    }
}

fn find(xs: []const i32) i32 {
    each_positive(xs) do |x| {
        if x > 10 {
            return x;
        }
    }
    return 0;
}

fn last_match(xs: []const i32) i32 {
    var last: i32 = 0;
    each_positive(xs, |x| {
        if x > 10 {
            last = x;
            return;
        }
    });
    return last;
}
```

传入 `[-2, 3, 12, 20]` 时，负数被跳过，3 不满足条件。接下来两段代码的行为分开了。

- `find` 遇到 12 就返回 12，20 不会再被访问。把 `do` 的内容写回 `body(x)` 的位置，就能看出它和直接在 `find` 的循环里写 `return x;` 一样。这个值交给 `find` 的调用者，所以它可以是整数，尽管 `body` 和 `each_positive` 都声明了 `void`。
- `last_match` 遇到 12 就记下它。`return;` 只结束这一次回调。循环还会把 20 交给回调，最终返回 20。

看 `return` 写在哪里就能确定退出位置。写在 `inline fn` 自己的函数体里只退出该函数。括号里的 lambda 有独立返回边界，`do` 沿用调用处的边界。若调用点本身就在 lambda 里，`do` 退出的是那层 lambda。离开作用域时仍执行已登记的 `defer`。迁移期仍接受省略 `do` 的旧尾随块，含义相同。

`inline fn` 的最后一个参数是 `Fn` 时，调用处能在括号后面接一个块（C3 的 `@body` 宏、Kotlin 的 inline 函数同样的做法）。界面、事务、计时、加锁、测试表格这类 DSL 靠它
（块和 `)` 在同一行；带参数的 `|x| { … }` 要配对的 `|` 后面紧跟 `{`，不然 `|` 是按位或：`f() | flag` 是一个表达式）：

```zig
pub inline fn window(title: []const u8, body: Fn() void) void {
    const open = begin(title);
    defer end();
    if (open) body();
}

fn settings_panel() void {
    ui.window("设置") do {
        ui.slider("速度", &speed, 0, 10);
        if (ui.button("重置")) speed = 1;
    }
}
```

```c
static void app_settings_panel(void) {
    {   /* ui.window("设置") { … } 展开：参数先存进局部变量，局部变量的名字带上第几次贴 */
        const bs_slice_const_u8 title1 = BS_STR("设置");
        const bool open1 = ui_begin(title1);
        if (open1) {
            ui_slider(BS_STR("速度"), &app_speed, 0, 10);
            if (ui_button(BS_STR("重置"))) app_speed = 1;
        }
        ui_end();
    }
}
```

块里的 `try` / `return` / `break` 作用在外层函数；离开时先倒序跑 `inline fn` 里已经登记的 `defer` / `errdefer`，再跑外层的：

```zig
pub inline fn transaction(conn: *Conn, body: Fn(*Tx) void) !void {
    var tx = try conn.begin();
    errdefer tx.rollback();
    body(&tx);
    try tx.commit();
}

fn transfer(conn: *db.Conn, from: u32, to: u32, n: i64) !void {
    try db.transaction(conn) do |tx| {
        try tx.exec("update acct set bal = bal - {n} where id = {from}", .{ .n = n, .from = from });
        try tx.exec("update acct set bal = bal + {n} where id = {to}", .{ .n = n, .to = to });
    };
}
```

```c
static bs_err app_transfer(db_Conn *conn, uint32_t from, uint32_t to, int64_t n) {
    {   /* try db.transaction(conn) |tx| { … } 展开： */
        bs_res_db_Tx t1 = db_Conn_begin(conn);                         /* conn 是不变的参数：直接用，不另存 */
        if (t1.err) return t1.err;                                     /* inline fn 里的 try：直接从外层返回 */
        db_Tx tx1 = t1.value;
        {   /* body(&tx1)：贴上尾随块，捕获绑上实参 */
            db_Tx *const tx = &tx1;
            bs_err t2 = db_Tx_exec_s1(tx, (app_anon_1){ .n = n, .from = from }); /* exec 的 SQL 编译期拆好，第 16.1 节 */
            if (t2) { db_Tx_rollback(&tx1); return t2; }                       /* 块里的 try：先跑登记了的 errdefer */
            bs_err t3 = db_Tx_exec_s2(tx, (app_anon_2){ .n = n, .to = to });
            if (t3) { db_Tx_rollback(&tx1); return t3; }
        }
        bs_err t4 = db_Tx_commit(&tx1);
        if (t4) { db_Tx_rollback(&tx1); return t4; }
    }
    return 0;
}
```

- `inline fn` 里 `body(…)` 调几次就贴几次，所以要写得小；尾随块只能被调用，存起来或者再交给别的函数是编译错误（贴的时候报：`'body' is the pasted block`）。尾随块没有值（块里的 `return` 是外层函数的）：`Fn(…) R` 的参数要值时在括号里写 `|x| 表达式`（第 13.2 节，同样贴进来）。
- 贴进来的 `inline fn` 也能有默认参数（2026-12-13 补的：以前要全写）：没给的用默认值，`#src()` 是调用处；尾随块交给按位置给完以后的那个参数（要是 `Fn`），再后面的用默认值（`ui.memo(a, deps, || f(x))` 后面是 `at: builtin.Src = #src()`）。用例 `run/inline_defaults`。
- `inline fn` 的参数先算好存进局部变量；实参是不会变的位置（不可变的局部变量、`&w` 取局部变量或全局变量的地址）时直接用它，不另存（自己定的：C 少一个变量；别的照样存，尾随块可能改调用处的变量，按值传的参数不能跟着变）。局部变量展开时加序号（`open1`、`tx1`），和调用处的名字不撞；`inline fn` 里的 lambda 是自己的函数，它的局部变量不加。
- `inline fn` 自己的 `return`：值存进结果的临时变量、跳出贴进来的代码；有提前 `return` 时整段包在一个只转一圈的循环里（`while (true) { …; break; }`），`return` 是跳出它（先跑贴进来的 `defer`）。
- 返回错误联合的 `inline fn` 在调用处直接 `try`（`try db.transaction(conn) |tx| { … }`）：它里面出错就从外层函数返回，先跑它登记的 `errdefer`。不在 `try` 后面的（`f() { … } catch 0`、`if (f() { … }) |v| …`）：结果是整个错误联合（存在临时变量里），出错时跑着 `errdefer` 跳出贴进来的代码。尾随块的参数要是 `Fn(…) void`。
- `inline fn` 的函数体按它自己查一遍（报错报在那里），贴的时候不再重复报；它自己没错、贴到这里才出错的（实参的类型让里面的代码不对），报在调用处：`'f' can't be pasted here: …`。
  调试信息（第八批改的，自己定的）：贴进来的体记成内联到调用处——作用域是 `inline fn` 自己的 DISubprogram、位置带 `inlinedAt`（CodeView 出 S_INLINESITE、DWARF 出
  DW_TAG_inlined_subroutine），体里贴回来的尾随块回到调用方的作用域；位置和作用域不在同一个文件时套 DILexicalBlockFile。
  以前贴进来的代码直接记在调用方的函数里、换了文件，调用方的行表里同一个文件出现几段，DbgHelp 和 LLVM 的 PDB 读取跳过了后面的段
  （贴进来的 `io.print` 后面的断点、ASan 的报告都落到了前面的行上；调试信息测试 `tests/debug/inline.bsl`）。泛型的 `inline fn`（`each(xs: []const $T, f: Fn(T) void)`、泛型结构体的方法）先推出参数、查好实参，再带着绑上的参数贴。
- 每次贴时定类型的块参数（第十三批加的，`simd.each` 要的）：尾随块的 `Fn` 参数里写 `$X`、而 `X` 只出现在那里
  （`body: Fn($X, $Y) void`，不在别的参数、返回类型里）时，每个 `body(…)` 按自己的实参定块参数的类型，同一个块能按不同的类型贴几遍
  （`simd.each` 先按 `*#Vector(8, f32)` 贴、尾部按 `*#Vector(1, f32)` 贴）；实参要有类型（`body(1)` 要写 `body(1 as i32)`）。
  这样的 `inline fn` 只能带着块贴进调用处，自己不生成；不是 `inline fn` 的 `Fn` 参数是真的闭包，类型得定下来（照旧报推不出）。
  `inline fn` 带编译期参数时尾随块照样能用（`simd.each(8, xs, ys) |x, y| { … }`：实参按参数的位置对上、跳过编译期的）。
- 不带尾随块调 `inline fn` 就是调 `static inline` 的普通函数；参数有 `fmt.Interp` 的除外（贴进来，第 15 节）。
- `T(…){ .x = … }`（花括号里是 `.字段 =`）是结构体字面量，不是尾随块。
- **带接收者的尾随块**（用户 2026-12-14 定，同 Kotlin 的 `T.() -> Unit`）：`inline fn` 的 `Fn` 参数第一个参数名写 `self`（`body: Fn(self: *Html) void`），
  调用处的尾随块不写 `|x|`，块里找不到的名字按接收者的字段、方法找：`html(&out) { body() { div("a") { text("hi"); } } }` 就是一层层的 `self.body(…)`、`self.div(…)`，生成的代码同写全的一样（尾随块照旧跟在调用的括号后面：`body { … }` 和结构体字面量分不开）。
  查找：块里自己的局部 > 最里层接收者的成员 > 外面（调用处的局部、模块）；接收者的成员和外面的名字重名时报错（写全 `self.x`，免得悄悄换了意思）；
  嵌套的块只看最里层的接收者（同 Kotlin 的 `@DslMarker`）；块里能直接写 `self`。写了 `|x|` 的照旧是普通的块参数。
  实现（自己定的细节）：贴的时候接收者存进块里一个叫 `self` 的局部（盖住外面方法的 `self`），块里的名字先看块里自己的、再看接收者的字段和方法，
  找到了就当 `self.名字` 查（调用、尾随块都照旧）；接收者要是指向结构体、联合、枚举的指针（不是报 S002）；块里的 lambda 是自己的一段，不按接收者找（写 `self.x`，`self` 经上下文捕获）。用例 `run/receiver_block`。

### 13.2 括号里的 lambda：单独的函数 + 上下文

交给普通函数的 lambda 生成一个 `static` 函数（名字是"所在函数_l序号"）和一个栈上的上下文结构体；**捕获一律取地址**，所以改外面的变量看得见：

```zig
fn count_big(tree: *Node, limit: i32) usize {
    var n: usize = 0;
    tree.walk(|node| { if (node.value > limit) n += 1; });   // walk(self: *Node, f: Fn(*Node) void) 是普通函数
    return n;
}

fn adults(q: *orm.Query(User, UserCols), min_age: i32) void {
    q.where(|u| u.age >= min_age & u.name.like("张%"));       // 第 6.1 节的表达式 DSL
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
- 普通函数交给 `Fn` 参数：在用到的文件里生成一个转接函数 `__attribute__((nodebug)) static … geo_foo_fn(void *ctx, …)`，里面调 `geo_foo(…)`；`*fn` 的值不能直接当 `Fn`（没有地方放它）。
  函数当值时没有期望的类型（`f: $F` 的实参、`const g = add;`）就是 `Fn(…) R`（第六批，自己定的：空的上下文、basalt 的约定，什么类型都能传）；
  别的模块的函数（`geo.dot`）、类型上的方法（`Vec2.add`、`Box(u64).run`，self 是第一个参数）也能当值，规矩一样；泛型函数不能（要先定下实例）。
- 调 `Fn`：`f(x)` → `f.call(f.ctx, x)`（`f` 不简单时先存临时变量）；字段里的 `Fn` 照样调（`self.on_tick(n)`）。
- 交给 `inline fn` 的 `Fn` 参数的 `|x| 表达式`（体不是块）也贴进去：`count_if(xs, |x| x > limit)` 生成的就是一个循环，`f(x)` 的地方是 `{ const x = …; t = x > limit; }`，不造 `Fn` 值、不用上下文；有值的 lambda 的值存进临时变量。一次调用贴一个（第一个这样的实参）；体是块的 lambda 照普通的交（自己定的：块里的 `return` 在贴进来的代码里不好说是退出谁）。
- `Fn` 的 C 类型每种签名生成一次（用到的文件里带守卫）：`Fn(*Node) void` → `bs_fn_app_Node_ptr_void`，`Fn() void` → `bs_fn_void`；`*fn (i32, i32) i32` → `typedef int32_t (*bs_fnptr_i32_i32_i32)(int32_t, int32_t);`。光写 `fn (A) R` 不是值的类型（编译错误）。
- lambda 里的 lambda 用到最外层函数的变量：中间每层的上下文都抓它（里层的字段从外一层的上下文拿指针，`{ .k = t2->k, .x = &x }`）；`#fn_box` 里的 lambda 抓的是 box 里拷的值（`*const`，改不了）。lambda 的参数能解构（第 3 节）。
- 不查逃逸（不追求内存安全）；编译器只挡最明显的：带捕获的 lambda 直接返回出去、直接存进经指针的字段或全局变量（这一帧外面），报错要改用 `#fn_box`；存进局部变量（和它按值的字段）的、经局部变量转手的不管。
- **结果类型从 lambda 推出来**（用户 2026-12-09 按建议定）：泛型函数的参数写 `f: Fn(T) $R` 时，`R` 从传进来的 lambda 的体推（`q.select(|u| .{ u.id, u.name })` 的结果是那个编译器造的结构体）；
  ORM、查询、方法链都靠它。做法（自己定的）：别的参数先推，推出 `T` 以后在调用处按 `T` 试着查一遍 lambda 的体得到 `R`（试查报的错不留，之后按 `Fn(T) R` 再正式查）；
  只对表达式体的 lambda，块体的（`|x| { … return y; }`）不推，给变量写上 `Fn(…) R`。`#TypeOf(表达式)` 拿任意表达式的类型（不求值：查一遍只拿类型），写在类型的位置、也能当类型值（`{#TypeOf(x)}` 打类型名）。
- IR 要点：捕获的变量在调试器里照原名看得到：lambda 的入口给每个捕获一个放它地址的栈槽，调试信息的变量记成“在这个地址指着的地方”，看到、改到的是外层的变量本身。
  Linux（DWARF）是 `DW_OP_deref`；Windows（CodeView）记成引用 `T&` 放在那一格上（第十二批改的：deref 在 CodeView 里是 `S_DEFRANGE_REGISTER_REL_INDIR`，
  CLion 带的 LLDB 9 不认、把地址当成值；引用谁都认，调试器显示 `(int &) sum = 0x… (&sum = 1)`、变量窗口里顺着看到值）。
  （自己定的：不在上下文参数上直接写 deref + 偏移 + deref，CodeView 对栈上的变量只认一层 deref 或一个偏移，Windows 的 PDB 里会看不到。）

### 13.3 要存起来的：`#fn_box`

事件回调、任务队列这类要活得比当前函数长的，显式列出捕获（按值拷贝）、显式给分配器（V 的闭包也要显式写捕获列表）：

```zig
fn setup(a: mem.Allocator, button: *ui.Button, label: []const u8, id: u32) !void {
    button.on_click = try #fn_box(a, [label, id] |e| log.info($"{label} #{id} at {e.x}"));
}
// 不要了：#fn_free(a, button.on_click);
```

```c
typedef struct app_setup_l1_ctx { bs_slice_const_u8 label; uint32_t id; } app_setup_l1_ctx;
static void app_setup_l1(void *t1, ui_Event e) {
    const app_setup_l1_ctx *t2 = (const app_setup_l1_ctx *)t1;
    /* log.info($"…") 的展开同第 15 节，用 t2->label、t2->id */
}
static bs_err app_setup(bs_Allocator a, ui_Button *button, bs_slice_const_u8 label, uint32_t id) {
    app_setup_l1_ctx *t1 = (app_setup_l1_ctx *)bs_fn_box(a, sizeof(app_setup_l1_ctx), alignof(app_setup_l1_ctx));
    bs_res_bs_fn_ui_Event_void t2;
    if (t1 != nullptr) {
        *t1 = (app_setup_l1_ctx){ .label = label, .id = id };
        t2 = (bs_res_bs_fn_ui_Event_void){ .value = (bs_fn_ui_Event_void){ app_setup_l1, t1 } };
    } else {
        t2 = (bs_res_bs_fn_ui_Event_void){ .err = BS_ERR_out_of_memory };
    }
    if (t2.err) return t2.err;
    button->on_click = t2.value;
    return 0;
}
/* #fn_free(a, button.on_click) → bs_fn_free(a, button->on_click.ctx) */
```

- `#fn_box(…)` 的结果是 `mem.Error!Fn(…)`；它要知道是哪种 `Fn`（`try` 前面的赋值、变量的类型）。
- 上下文前面放 16 个字节的头（大小、对齐，运行时的 `bs_fn_box`）：`#fn_free` 只拿到 `ctx` 也知道还多少（自己定的：分配器要给回大小）。
- 拷的是值本身：`label` 是切片，拷的是指针和长度，指向的字符串谁管照 C 的规矩（要拷内容就先 `mem.dupe`）；拷进去的值在 lambda 里改不了（上下文是 `const` 的）。
- 捕获列表只写在 `#fn_box` 里；没列的外层变量在 `#fn_box` 的 lambda 里用不了（编译错误）。

## 14. 查询写法（LINQ）

14 个词（`from in where select orderby ascending descending group by into join on equals let`）是**上下文关键字**（用户 2026-12-09 定，同 C#）：只有表达式以 `from 名字 in` 开头时按查询解析，
子句里的词只在查询里面认；别的地方都是普通的名字（`tasks.group`、`io.select`、`t.join()`、参数 `from`、ORM 的 `q.where(…)`）。`where` 在泛型约束（第 12.1 节）里也是这样，只在函数签名后面认。查询**直接展开成循环**。

```zig
// 1) 接 for：一个循环，什么都不分配
for (from u in users where u.age >= 18 select u.name) |name| {
    io.print($"{name}\n");
}

// 2) 要结果：into list(a) 收进 List；orderby 先收再排
const adults = try from u in users
    where u.age >= 18
    orderby u.name
    select u
    into list(a);

// 3) group by：按键分组（运行时的哈希表）
const by_city = try from u in users group u by u.city into map(a);
```

```c
/* 1) */
for (size_t i1 = 0; i1 < users.len; i1++) {
    app_User u = users.ptr[i1];
    if (u.age >= 18) {
        const bs_slice_const_u8 name = u.name;
        /* io.print($"{name}\n")：展开同第 15 节 */
    }
}

/* 2)（orderby 还没做；不带它的样子） */
std_collections_list_List_app_User t1 = (std_collections_list_List_app_User){ 0 };
bs_err t2 = 0;
for (size_t i2 = 0; i2 < users.len; i2++) {
    app_User u = users.ptr[i2];
    if (u.age >= 18) {
        t2 = std_collections_list_List_app_User_push(&t1, a, u);
        if (t2) break;                                   /* 几层 from 时跳出最外层 */
    }
}
bs_res_std_collections_list_List_app_User t3;
if (t2) { std_collections_list_List_app_User_deinit(&t1, a); t3 = (…){ .err = t2 }; }   /* 放掉收了的，交出错误 */
else t3 = (…){ .value = t1 };
if (t3.err) return t3.err;                               /* try */
std_collections_list_List_app_User adults = t3.value;

/* 3) */
std_HashMap_bs_slice_const_u8_std_List_app_User t4 = { 0 };
for (size_t i3 = 0; i3 < users.len; i3++) {
    app_User u = users.ptr[i3];
    bs_slice_const_u8 t5 = u.city;
    bs_opt_std_List_app_User_ptr t6 = std_HashMap_…_get_ptr(&t4, t5);
    if (!t6.has) { t7 = std_HashMap_…_put(&t4, a, t5, (std_List_app_User){ 0 }); if (t7) break; t6 = std_HashMap_…_get_ptr(&t4, t5); }
    t7 = std_List_app_User_push(t6.value, a, u);
    if (t7) break;
}
/* 出错：每组的 List 和表都放掉，交出错误 */
```

- 数据源：数组、切片、`lo..hi`、`List`（它的 `items`）、写了 `next(self: *Self) ?T` 方法的迭代器、写了 `iter()` 的容器（`Set`、`HashMap`：先拿迭代器）。按名字找方法，不要 trait。
- `where` → `if`；`let v = e`、`select e into y` → 循环体里的局部变量；几个 `from` 是几层循环。范围变量在 `for` 的体里也看得见，不能和捕获同名（不许遮蔽，第 3 节）。
- `for (查询) |y|` 的 `break` 跳出整个查询（带标签的同样），`continue` 到最里层的下一个元素。
- `into list(a)` 的结果是 `mem.Error!List(T)`（`T` 是 `select` 的值的类型）：`push` 出错时跳出、放掉已经收的、交出错误。`List` 来自 `std.core.collections`（用了 std 就有）。
- `orderby k [descending], …`：当时的范围变量收成记录（没写类型的结构体，第 5.3 节）先 push 进临时的 `List`，外层的循环完了用 `std.core.sort.sort_by` 排（稳定；比较函数是编译器造的 `外层_order1`，键按 `<` 比：数、枚举、`bool`、字符串按字节、有 `operator<` 的结构体），再一个个记录接着查，最后放掉临时的。要分配器，所以只在 `into list(a)` 的查询里（`for` 的查询里写是编译错误）；键里只能用范围变量（比较函数是另一个 C 函数）。一个查询一个 `orderby`。
- `join y in ys on kx equals ky`：又一层循环，体里先比两边的键（`==` 同 `@derive(.eq)` 的规则）；现在是两层循环，以后给右边建哈希表。`join … into g`（分组的 join）还没做。
- `group e by k into map(a)`：结果是 `mem.Error!HashMap(K, List(V))`——按键找组（没有就放一个空的 `List`），`push` 进去；出错时每组的 `List` 和表都放掉。`group` 只能在查询的最后（接着 `into map(a)`）。

### 14.1 查询当值、聚合、方法链、异步序列、翻成 SQL

用户 2026-12-09 按建议定（直接出 IR 以后加的）：

```zig
// 1) 查询当值：没有 into、不在 for 里的查询是一个惰性的序列（生成器，第 19.1 节），能返回、能先存着
fn adults(users: []const User) co.Gen([]const u8) {
    return from u in users where u.age >= 18 select u.name;
}
for (adults(users)) |name| io.println($"{name}");

// 2) 聚合也用 into，不分配
const n = from u in users where u.age >= 18 select u into count;
const total = from o in orders select o.amount into sum;
const oldest = from u in users select u.age into max;           // ?T：没有元素时是 null
const any_admin = from u in users select u.is_admin into any;

// 3) 方法链（std.core.seq）：只写查询写不了的——zip、take_while、enumerate、chain……；filter / map 接 collect 这样的写查询（S114）
const pairs = try seq.items(names).zip(seq.items(ages)).take_while(|p| p.1 < 65).collect(a);

// 4) 异步序列
for await (conn.messages()) |msg| try handle(msg);

// 5) 数据源是数据库的表：编译期翻成 SQL（ORM 那批）
const rows = try from u in db.users
    where u.age >= min_age and u.name.starts_with("张")
    orderby u.id
    select .{ u.id, u.name }
    into list(a);              // 编译期就是 "select id, name from users where age >= ? and name like ? order by id"
```

- **查询当值**：编译器把展开出来的循环包成一个生成器（`co.Gen(T)`，`select` 的地方就是 `yield`）。调用方当场消费、内联得进来时，LLVM 把帧的分配消掉、和手写循环一样（llvm.md 第 2 节的验证）；
  直接接 `for` 的查询照旧展开成循环（O0 单步更直观、编译更快）。捕获的外层变量按值拷进生成器的帧（它可能活得比这一帧久）。
  第七批做了：生成器是编译器造的 `所在函数.q序号`，用到的外层变量放进一个按值传的上下文结构体（调用时拷，造好以后外层改了不影响它）；
  `group … by` 和 `orderby` 只在 `into` 的查询里。
- **聚合**：`into count` / `sum` / `min` / `max` / `first` / `last` / `any` / `all` / `avg`；`min` / `max` / `first` / `last` / `avg` 的结果是 `?T`。`into` 后面只能接这些和 `list(a)` / `map(a)` / `set(a)`。
  做法：展开成循环里的累加（不分配），`first` / `any` / `all` 知道结果就跳出；`sum` 的结果是 `select` 的类型，`avg` 是 `?f64`，`min` / `max` 按 `<` 比（同 `orderby`）；`into set(a)` 是 `mem.Error!Set(T)`。
  自己定的：聚合也要写 `select`（`select u into count`，和别的 `into` 一样）；`orderby` 不和聚合一起用（排序改不了结果，只是白分配）；`into` 后面的名字后面还有子句时是续接（`select x into count where …` 的 `count` 是名字）。
- **方法链（第七批做了，`std.core.seq`）**：`seq.items(切片)` / `seq.of(迭代器)`（生成器、容器的 `iter()`、查询当值）/ `seq.range(lo, hi)` 包成 `Seq(I)`，
  接 `filter` / `map` / `take` / `skip` / `take_while` / `skip_while` / `enumerate` / `zip` / `chain`，最后 `for`，或者 `collect(a)` / `count` / `sum` / `fold` / `any` / `all` / `find` / `first` / `last` / `min` / `max` 跑完。
  每一节是带 `next()` 的泛型结构体，lambda 是存在里面的 `Fn` 值（自己定的：不用生成器写——生成器套生成器只有最外层的帧能消掉；也贴不了 `inline fn`，lambda 要留到 `next()` 里调）；
  跑完的方法走内部迭代：每一节有 `each(f)`，循环在源头里（同 Rust 的 `try_fold`），`filter` 不再是循环套循环。同一个模块里量过：`items(xs).filter(…).map(…).sum()` 和手写的循环
  release 档生成得一样（都向量化，88 条指令）；只用 `next()`（不走 `each`）时是 30 条、不向量化。跨模块（用户的代码 → std）内联要等 release 档的 ThinLTO。
  边界：`Seq` 拿走它包的迭代器（生成器归链管，跑完、`for` 结束或 `break`、`deinit` 时放掉）；带捕获的 lambda 的上下文在写它的函数的栈上，链要在这个函数里用完。
- **异步序列（第七批做了，第 19.1 节）**：`for await (s) |x|`，`s` 是 `co.Stream(T)`（里面既 `yield` 又 `await` 的 `async fn`），只能写在任务 / 流里；
  不在 async fn 里用 `s.next()` / `for`。还没做：查询写法的数据源是流。
- **翻成 SQL**：数据源的类型提供一个编译期的翻译函数 `pub fn translate(comptime q: #QueryExpr) #QueryPlan`（名字和形状做时再定）时，查询不展开成循环，
  而是把整个查询的表达式树在编译期交给它（像 C# 的 IQueryable，但在编译期）：库用 `comptime` 翻成 SQL 和绑定参数，`select` 推出结果的类型，写错列名是编译错误。放到 ORM 那批做。

## 15. 插值字符串

```zig
io.print($"共 {n} 项，平均 {avg:.2}，{name}\n");
```

```c
{   /* io.print 是 inline fn，贴进来：#write(&stdout_state, s) 写进 io 模块里的 Stdout（直接调它的 write） */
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

- `$"…"` 的类型是 `std.core.fmt.Interp`（编译器认，只在编译期有）：只能交给参数是这个类型的 `inline fn`（`io.print`、`io.println`、`w.print`），调用时贴进来（第 13.1 节），在那里 `#write(w, s)` 展开成一串写入；这种 `inline fn` 自己不生成 C。普通的字符串也能交给它（当成只有一段）。
  它把自己的 `fmt.Interp` 参数原样交给别的收 `fmt.Interp` 的 `inline fn` 也行（`inline fn note(s: fmt.Interp) void { io.print("[note] "); io.println(s); }`；
  洞照旧在最初的调用处算，每展开一次算一次；用例 `run/interp`）。（自己定的：编译期求值做好以前，格式字符串由编译器拆，不用库里的 `comptime` 解析。）
- 富文本插值（第十六批，用户 2026-12-12 定做、不加语法；2026-12-13 做的，记录的样子自己定的）：同一个 `fmt.Interp` 参数，`#parts(s)` 是它编译期的段——`#Part` 的数组
  `.{ .text, .hole, .spec }`（字面的一段 `.hole` 是 `false`；洞的 `.text` 是它的源码、`.spec` 是冒号后面的格式；空的字面段不算），`#hole(s, i)` 是第 `i` 段那个洞的值（`i` 编译期就知道，`inline for` 的下标）。
  库按段排成行内元素：`$"按 {Kbd("Ctrl K")} 搜索"` 交给界面库收 `fmt.Interp` 的 `inline fn`，`inline for (#parts(s), 0..) |p, i|` 里文字一段、按洞的类型（`#TypeOf(#hole(s, i)) == Kbd`，只查不算）排组件。
  `#hole(s, i)` 在写插值字符串的那一处算，每写一次算一次（同 `#write` 每展开一次算一次），要用几次先存进 `const`；交来的是算好的字符串时：常量是一段文字，运行时的是一个洞。
  错误（第 `i` 段是文字、没有第 `i` 段、下标不是编译期的）贴进来时报，报在调用处；用例 `run/interp_parts`、`sema/interp_parts`。
- `#write(w, s)` 的 `w`：接口值（字面的一段调它的槽 `w.vt->write(w.ctx, …)`），或者指向有 `write(self, bytes: []const u8) E!void` 方法的类型的指针（直接调方法）；洞交给 `std.core.fmt` 的函数，它们收 `io.Writer`，`w` 不是的话转一下（`&x as Writer`，洞多于一个时先存临时变量）。
- 每句写入出错就不再写后面的，`#write` 的结果是第一个错误（`E!void`）。洞在写它的时候才算（自己定的，同 C# 的插值字符串处理器）：按顺序、各算一次，前面的写出错了后面的洞就不算了；洞里的 `try`、`orelse` 这类要的前置语句也跟着它放在那一句的前面。
- 洞的类型决定怎么写：有符号整数 `write_int`（转成 `i64`）、无符号 `write_uint`、超过 64 位的 `write_int128` / `write_uint128`、超过 128 位的 `write_int_wide` / `write_uint_wide`（泛型，按值自己的类型展开）、浮点 `write_f32` / `write_f64`（没写精度时是最短的、读回来一样的写法，`f32` 按 `f32` 的精度找）、`bool` `write_bool`、带格式的 `[]const u8` `write_str`、枚举写成员名（`#tag_name`）、错误写错误名（`#error_name`）、写了 `format(self, w: io.Writer, spec: fmt.Spec) !void` 方法的结构体就调它；不带格式的字符串（成员名、错误名也是）直接 `w.write`。别的是编译错误，报在那个洞上。
- 格式在编译期拆成 `fmt.Spec`：`[[填充]对齐][+][0][宽度][.精度][x X b o]`（自己定的，同 Rust / Python 的写法）：`{n:>8}`、`{n:08}`、`{n:x}`、`{avg:.2}`、`{s:.3}`（字符串最多写几个字节）。
  `x` / `X` 也接字节：`[]const u8` 和 `[N]u8`（要是变量这样的位置）每个字节写两位十六进制（`{digest:x}`，自己定的，同 Zig 的 `{x}`）；`b` / `o` 只接整数。没写格式的是 `(std_fmt_Spec){ 0 }`，写了的只列不是 0 的字段。
- `io.print` 写标准输出出错时不往上交（同 Zig 的 `std.debug.print`）；要处理错误的写 `try w.print($"…")`。
- 当值用（存进变量、交给普通的函数）：洞都是编译期就知道的时候就是一个字符串常量；有运行时的洞的不能当值——要一块内存放结果，不偷偷分配（自己定的，显式的行为），
  写 `try fmt.alloc_print(a, $"…")`（从分配器要）或者 `try fmt.buf_print(&buf, $"…")`（写进调用方的缓冲），它们也是收 `fmt.Interp` 的 `inline fn`。
## 16. 编译期

```zig
const crc_table = comptime make_table();     // 编译期跑函数，结果是常量

fn make_table() [256]u32 { … }

fn print_fields(p: Point) void {
    inline for (#fields(Point)) |f| {         // 编译期展开
        io.print($"{f.name} = {#field(p, f.name)}\n");
    }
}
```

```c
static const bs_arr_256_u32 geo_crc_table = { { 0, 1996959894, 3993919788u, /* … 256 个，编译期算好 */ } };

static void geo_print_fields(geo_Point p) {
    /* inline for 展开：每个字段一段；f.name 编译期就知道，和字面的字合成一段（io.print 的展开同第 15 节） */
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

- `comptime 表达式`：检查时就算（编译器直接解释检查好的 HIR，`compiler/sema/comptime.cpp`），结果做成常量写进 C；函数里、全局常量的初值里都能写。能用的：字面量、全局常量、`comptime` 参数、`inline for` 的捕获，和它们调的任何不碰外部的函数（循环、`defer`、`switch`、错误联合、可选、结构体、方法、泛型函数、递归都行）。读局部变量、`var`、调 `extern` 函数、经接口值或 `Fn` 调用是编译错误（S028，note 指出在哪、经过哪些调用）。运行时的规则照旧：整数回绕、除以 0 是错、`as` 装不下是错、越界是错。
- 全局常量的初值是别的常量算出来的（`const m: usize = n * 2;`）编译期直接算；要调函数的得写 `comptime`（自己定的：显式，看代码就知道哪里在编译时跑）。数组的长度可以是常量（`[m]u8`）。
- 上限（自己定的）：一次求值最多 500 万步、调用最多套 200 层；结果里不能有指针和切片（字符串除外，C 里是字面量）。
- `inline for (xs) |x|`、`inline for (xs, 0..) |x, i|`：序列编译期就知道（数组、位置元组、字符串、`#fields(T)`、`lo..hi`），每个元素把体查一遍、按顺序排开；常量的元素捕获是编译期的常量（用到的地方直接是它），长度知道的数组 / 元组的变量也能走，捕获是取那个元素。同一个错每遍都报的只留一条。`break` 跳出整个、`continue` 到下一个元素（用到时才包一个只转一圈的循环）。
- `if` 的条件、`switch` 的被分的值编译期就知道时（`f.type == i32`、`#type_kind(T)`、`builtin.os`、常量）只查走得到的那支 / 那个分支，别的不查也不生成
  （同 Zig；`if` 的自己定的，`inline for` 里按字段的类型分开写要它；`switch` 的用户 2026-12-14 要的，分支的项照常查重复、穷尽，带标签的、有守卫的、按元组分的照常在运行时分派）。
  走到的那支走不下去（`return`、`break`、`continue`、`unreachable`、调 `noreturn` 的）时，同一块里后面的语句在这个实例 / 平台上也不查、不生成
  （用户 2026-12-14 要的，同 Zig）：`if (#type_kind(T) != .int) return 1;` 后面直接写只对整数成立的代码，和写成 `if` / `else` 链一样；
  别的实例、平台上它们走得到，所以不报走不到（S104），里面用到的参数、import 算用过。只有这种 `if` / `switch` 和 `return` 的小 `inline fn`
  （`if (#type_kind(T) == .int) return true; return false;`）实例是常量时，调用处在检查时就是那个常量（第 6.2 节的 `simd.has` 一样）。
- 反射：`#fields(T)`（结构体的字段、联合的变体、元组的元素，每项 `.{ .name, .type, .default, .attrs, .doc }`，类型是 `#StructField`；枚举的成员是 `#EnumField .{ .name, .value, .attrs, .doc }`；只在编译期有，不能存进变量）、`#attr(x, T)` / `#attrs(x, T)`（库定义的属性，第 4.2 节）、`#decls(T)` / `#decls(模块)`（类型里、模块里的声明按写的次序，每项 `#Decl .{ .name, .kind, .is_pub, .attrs, .doc }`，`.kind` 是 `#DeclKind` 的 `.function` / `.constant` / `.variable` / `.type`；模块的只给别的模块看得见的 `pub`；值用 `#field(T, d.name)` 取）、`#params(f)`（函数的参数，每项 `#Param .{ .name, .type, .default, .doc }`，`.doc` 是文档注释里 `@param` 那条，没有默认值的 `.default` 是 `undef`）、`#doc(x)`（类型、函数的文档注释：第一段和正文，不带 `@param` 这些标签；`#fields` / `#decls` / `#params` 的项给它的 `.doc`）（第十六批 ②，2026-12-13 做的；记录的样子自己定的）、`#parts(s)` / `#hole(s, i)`（插值字符串的段和洞，第 15 节）、`#field(v, 名字)`（`v.名字`，名字要编译期就知道，能读能写；`v` 是类型、模块时是里面的常量、函数、类型、枚举成员）、`#has_field(T, 名字)`、`#type_name(T)`。
  `#has_method(T, 名字)`（第七批）：类型上有没有这个函数（泛型的也算），不是具名类型就是 `false`（泛型代码里按有没有 `deinit` / `each` 分开写，`std.core.seq` 用它）。
  类型自省（自己定的，第五批：按类型分开写的泛型代码要它们，`std.core.json`、`schema.of(T)`）：`#type_kind(T)` 是 `#TypeKind` 的成员（`.int`、`.float`、`.bool`、`.pointer`、`.slice`、`.array`、
  `.struct_`、`.enum_`、`.union_`、`.optional`、`.error_set`、`.error_union`、`.function`、`.closure`……，和关键字同名的后面加 `_`），`#elem(T)` 是指针 / 切片 / 数组 / 向量 / 矩阵 / 可选的元素、错误联合的值的类型，
  `#bits(T)` 是整数 / 浮点 / 枚举的位宽，`#is_signed(T)`；都是检查时就知道的常量（`if (#type_kind(T) == .int)` 只查走得到的那支）。
  反过来按位宽造整数类型写 `#Int(.unsigned, n)` / `#Int(.signed, n)`（自己定的，同 Zig 的 `@Int`；泛型里要两倍宽的中间值时 `#Int(.unsigned, 2 * #bits(T))`，十进制的实现要它）。插值字符串里编译期就知道的洞（`{f.name}`、常量）直接写成字面的字。
- 初值是常量的 `const` 局部变量（`const n = 4`、`const plan = comptime …`，以及由这些不调函数算出来的：`inline for` 里的 `const b = 1 << k`）编译期也能读：`[n]u8`、`comptime f(n)`、`if (n > 2)` 编译期就知道。`var` 和别的局部变量读到是错。
- `#offset_of(T, "字段")`：字段在结构体里的字节偏移（`usize` 常量，检查时照生成时的布局算，同 `offsetof`）；`#embed_file("路径")`：文件的内容当 `[]const u8` 常量（路径相对这个 `.bsl` 所在的文件夹，同 Zig 的 `@embedFile`；增量缓存做了以后文件的内容进缓存的键，文件改了跟着重编）。
- `comptime { … }` 块和类型函数以外的 `comptime var`（用户 2026-12-09 按建议要做）：块里的代码全在编译期跑，`comptime var` 只在编译期有（循环里算表、拼字段列表用）。
  块也能当值：`const t = comptime blk: { var s = 0; for (…) s += …; break :blk s; };`（整块在编译期跑，值是常量）。
  - `comptime var x: T = …;`（`comptime const` 同理）：不进 IR，读到的地方直接是它当时的值（常量）；类型、`#fields` 的项这些只在编译期有的值也能放。
    改它（`x = …`、`x += …`、`x.f = …`、`x[i] = …`）在检查时就算：只能在编译期跑的代码里改——`inline for` 的体、条件编译期就知道的 `if`、`comptime { … }`；
    声明它的地方以外套了运行时的循环、分支、`switch`、`catch` / `orelse`、`defer`、lambda、贴进 inline fn 的块时改它是错（S028：跑几次、走不走运行时才知道）。
  - 函数里的 `comptime { … }`：块里的循环、分支也在编译期跑；看得见的 `comptime var` 在块里是普通的变量，跑完把新值记回去；读运行时的局部变量是错（S028）；
    `return`、跳到块外面的 `break` / `continue` 不行。不生成代码。
  - 顶层的 `comptime { … }`：模块的函数体都查完以后在编译期跑一次（断言布局、查编译期算的表用，`if (#size_of(T) != 16) #compile_error("…")`）。
  - 类型里的 `comptime { … }`（2026-12-13 加的，自己定的，同 Zig 容器里的 comptime 块）：类型解析完时排上，函数体都查完以后在类型里跑——能直接写类型的成员和泛型的参数；
    泛型的每个实例跑一次，`#compile_error` 跑到才报、附注指到造实例的地方（库查自己的编译期实参用：`fsm.Machine` 查转移表、`ecs.World` 查组件有没有写两遍）。不收 `pub`、属性；用例 `sema/type_comptime`。
  - 块里的 `#compile_error(消息)` 跑到才报（同 Zig；块外照旧是查到就报），消息可以是块里算的字符串。
- 不能做的：在类型函数以外造类型（第 16.2 节）、库定义的注解。
- **并行**（第十五批原定给查询写法加 `.par()`，**改了做法**，2026-12-13 自己定的）：查询的子句要交给别的线程跑，检查器得把 `where` / `let` / `select` 改写成闭包、替它们造上下文，看代码猜不出会开几个线程、在哪里合并；改成 std 的 `tasks.parallel_reduce(pool, n, opts, init, |r, acc| { … }, |acc, part| { … })`：照 `parallel_for` 切块，每块从 `init`（单位元）起各自聚合，块里照常写查询（`acc.* += from x in xs[r.start..r.end] where … select x into sum;`），做完按块的先后合并——结果确定、收集的保序，并行在哪、怎么合并都写在调用处（std.md 第 3.1 节，用例 `run/parallel_reduce`）。

### 16.1 编译期解析字符串 DSL

参数写 `comptime s: []const u8` 的函数在编译期拿到字面量，可以拆它、查它、按它展开代码——格式字符串就是这么做的，库也能用同一套写 SQL、正则、路径模板
（Zig 的 `std.core.fmt` 同样的做法）：

```zig
pub fn exec(tx: *Tx, comptime sql: []const u8, args: $A) !void {
    const plan = comptime parse_sql(sql);        // 编译期拆成文本和 {名字} 占位符（写错的返回出错的位置）
    if (plan.bad_at != none) #compile_error_at(sql, plan.bad_at, plan.message);
    inline for (plan.params) |p| {
        if (!#has_field(A, p.name)) #compile_error_at(sql, p.offset, $"参数 {p.name} 没给");
    }
    var stmt = try tx.prepare(plan.text);         // "update acct set bal = bal - ? where id = ?"
    defer stmt.finish();
    inline for (plan.params, 0..) |p, i| try stmt.bind(i, #field(args, p.name));
    try stmt.run();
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
- 解析的函数是普通的函数，在编译期跑（第 16 节）；结果里的切片做成常量数组再切（C 里是复合字面量）。`const plan = comptime …` 这种初值是常量的 `const` 局部变量编译期也能读：`plan.params` 能交给 `inline for`、`if (plan.bad_at != none)` 编译期就知道，只查走得到的那支。
- 写错了编译时报：`#compile_error(消息)`、`#compile_error_at(字符串参数, 偏移, 消息)` 查到就报错（S029；`comptime { }` 块里和类型函数里的 `#compile_error` 是编译期跑到才报，
  条件要调函数才知道的 `if (a.starts_with(b)) #compile_error(…)` 也能写），`_at` 指到调用处那个字面量的第几个字节（中间有转义时会偏）；消息是字符串，或者洞都是编译期就知道的插值字符串。报了以后这个函数后面连带的错不再报（同 Zig 的 `@compileError`）。（自己定的：解析的函数先查过一遍、在编译期是解释着跑，里面写 `#compile_error` 不管走不走得到都会报，所以写错的地方由解析的函数当值返回，调它的泛型函数用编译期就知道的 `if` 报。）
- 只产生值和展开的调用，不造类型。

### 16.2 类型函数里造类型：`#Struct` / `#Union` / `#Enum`

只能在返回 `type` 的函数里用（用户 2026-12-09 定）：生成的类型名就是类型函数的实例名，每个造出来的类型在 C 里都有确定、好猜的名字。

```zig
pub fn Partial(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    inline for (#fields(T), 0..) |f, i| fs[i] = .{ .name = f.name, .type = ?f.type, .default = null };
    return #Struct(&fs);
}

pub fn apply(base: $T, patch: Partial(T)) T {                  // 只覆盖写了的字段
    var out = base;
    inline for (#fields(T)) |f| {
        if (#field(patch, f.name)) |v| #field(out, f.name) = v;
    }
    return out;
}

const hover = apply(style, .{ .bg = .ACCENT });
const merged = apply(apply(base, theme_patch), user_patch);     // 层层合并（vue-tsx-pro 那种）
```

```c
typedef struct ui_Partial_ui_Style { bs_opt_ui_Token bg; bs_opt_ui_Token fg; bs_opt_f32 radius; } ui_Partial_ui_Style;

/* apply(style, …) 的实例：inline for 展开成每个字段一句 */
static ui_Style ui_apply_ui_Style(ui_Style base, ui_Partial_ui_Style patch) {
    ui_Style out = base;
    if (patch.bg.has) out.bg = patch.bg.value;
    if (patch.fg.has) out.fg = patch.fg.value;
    if (patch.radius.has) out.radius = patch.radius.value;
    return out;
}
```

- 类型函数：返回 `type` 的函数（名字用 PascalCase）。调用在检查时就跑完（第 16 节的解释器），得到类型；同样的参数是同一个类型（实例算过一次就记下）；类型函数自己不生成 C。参数写 `T: type`（类型只能在编译期给）。里面的 `comptime var` / `comptime const` 就是 `var` / `const`（整个函数都在编译期跑），别处写还不支持。
- `#Struct(字段)`：字段是 `#StructField` 的切片（或者指向数组的指针），每项 `.{ .name, .type }`；字段名正好是 `"0"`…`"n-1"`、都没有默认值时造出来的是元组（照着 `#fields(元组)` 抄的就是这样；能按位置解构，元素一样就是同一个类型，`std.core.io.all` 的结果靠它；自己定的）；造出来的类型名是类型函数的实例名（`Partial(Style)`，C 里 `ui_Partial_ui_Style`，同泛型实例在用到的文件里带守卫定义）。一个类型函数的实例只造一个；字段名重名、不合法、没填是编译错误（S028）。
- `#StructField` 的 `.default`：字段的默认值（`.{ .bg = .ACCENT }` 没写的字段用它）；按同一项的 `.type` 查（`.type` 检查时就知道的话，`null`、字面量直接落到那个类型），不写是没有默认值。`#fields(T)` 给的项还不带原来的默认值。
- `#Union(变体)`：带标签的联合，变体也是 `#StructField`（自己定的：`#fields` 拿联合的变体给的就是它，不另造 `#UnionField`），`.type = void` 是没有载荷；标签枚举跟着造（`ui_OneOf_ui_Value_Tag`）。`#Enum(成员)`：成员是 `#EnumField .{ .name, .value: i64 }`，值不能重；标签是放得下这些值的最小整数。`#fields(枚举)` 给 `[N]#EnumField`。
- 只造数据（字段、变体），不造方法：要方法就让类型函数返回一个写好方法的 `struct { … }`（普通的泛型），或者写对它们通用的函数（上面的 `apply`）。
- 字段的顺序就是列表的顺序（C 的布局确定）；重名、不合法的名字是编译错误。同样的参数得到同一个类型（按"类型函数 + 参数"缓存）。
- 能做的：`Partial(T)`、`Pick(T, …)`、`Omit(T, …)`、ORM 的列代理 `Cols(User)`、`io.select` 的结果联合、从结构体推出校验和序列化。
- **std 的一套类型函数**（用户 2026-12-09 按建议定，照 TS 那套）：`Partial` / `Required` / `Pick` / `Omit` / `Readonly` / `Merge(A, B)` / `KeyOf(T)`（字段名的枚举）/
  `FieldType(T, "name")` / `ReturnType(f)` / `Params(f)`；条件类型就是类型函数里的编译期 `if`。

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
const n = user_schema.check(&u, &issues);           // 不对的字段有几个，前面的记进 issues（字段名 + 原因）
const u2 = try user_schema.parse(a, json_text, &issues); // 解析（std.core.json）+ 校验

// 已经有结构体时反过来：从类型推 schema，要加限制的字段用 with 换掉
const book_schema = comptime schema.of(Book).with(.{
    .title = schema.str().max(80),
    .tags = schema.array(schema.str().min(1)).max(8).optional(),
});
```

- `schema.object(…)` 这些是普通的函数，在编译期跑（全局常量的初值要调函数得写 `comptime`，第 16 节），结果是描述结构的常量值；
  `schema.Infer(comptime s: $S) type` 是类型函数，收编译期的结构体值，给出用 `#Struct` 造的类型。
- 做法（自己定的，`std/core/fmt/schema.bsl`）：每种 schema 是一个结构体（`Str`、`Num(T)`（整数、浮点，`int(T)` / `float(T)`）、`Bool`、`Array(S)`、`Any(T)`、`Optional(S)`、`Object(F, T)`），`Out` 是它描述的类型，`reason(v)` 给不对的原因；
  限制的方法（`min`、`range`、`email`、`optional`……）返回改过的一份。`check` 用 `inline for` 走字段，展开成一个字段一段的代码（没有运行时的反射），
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

- `strip_prefix`：basalt 里写 `sqlite.open`、`sqlite.OK`，链接的符号还是 `sqlite3_open`、`SQLITE_OK`（只是 basalt 这边的名字，C 一个字不改）。
- 第三方库优先把源码放进 `"sources"`：只要我们的工具链就能编，调试信息齐全，按内容缓存只编一次。

### 17.2 调用：名字和类型照 C

| C | basalt |
|---|---|
| `int` / `unsigned` / `long` / `size_t` | `i32` / `u32` / Windows 上 `i32`、Linux 上 `i64` / `usize` |
| `T *` | `?*T`（C 的指针可能为空） |
| `const char *` | `?[*:0]const u8` |
| `void *` | `?*anyopaque` |
| `int (*)(void *, int)` | `?*fn (?*anyopaque, i32) i32` |
| `T[N]` | `[N]T` |
| `struct` / `union` / `enum` | 同名；自然布局的结构体照字段翻；`_Alignas`、`#pragma pack`、位域、`union` 的字段经 C 包装读写（`x()` / `set_x(v)`，偏移和位布局由 clang 算） |
| 常量宏 `#define N 4` | 编译期常量 |
| 函数式宏 | 不翻（见下）；在包里写几行 C 包成函数 |
| `static inline` 函数、变参函数（`printf`） | 直接调（`static inline` 由 clang 生成定义；变参按 C 的调用约定传，都验证过） |

对不上的（不保证；读头文件时跳过，`basalt dump c-import` 列出跳过了哪些、为什么）：`va_list` 参数、`long double`、`_Complex`、
`setjmp` / `longjmp`（会跳过 basalt 的 `defer`）、语句宏和拼名字（`##`）的宏、没有原型的旧式函数。要用就在包里写几行 C，把它包成参数、结果都对得上的函数。

做法（自己定的，第五批，`compiler/cinterop/`）：
- `import sqlite;` 时进程内的 clang 读模块的头文件，把声明翻成一段 basalt 源码当一个模块（照 Zig 的 translate-c），之后和别的模块一样检查、生成；
  只翻模块写的那几个头文件里的声明，它们用到的别处的结构体跟着翻，`size_t` / `int32_t` 这类常见的 typedef 直接对上。生成的模块的警告不报。
- 函数是 `extern fn`，`strip_prefix` 去掉的名字用 `@link_name("sqlite3_open")` 记着链接用的名字；全局变量是 `extern var`；
  `static inline` 函数生成一个 C 包装（`__bs_w_名字`，和包里的 C 源文件一起编），basalt 调包装；变参函数写 `...`。
- `void *` 是 `?*anyopaque`（新加的内建类型：没有字段的一块内存，只经指针用、`as` 转成别的指针）；`const char *` 是 `?[*:0]const u8`（C 的字符串），
  不带 `const` 的 `char *` 和 `signed` / `unsigned char *` 是 `?[*]u8`（多半是缓冲区；自己定的）；
  只有前置声明的结构体是空结构体（只当指针用）。
- 结构体的布局和按顺序排的自然布局一样时照字段翻；不一样的（`#pragma pack`、`alignas`、位域）和 C 的 `union` 翻成大小、对齐都对的一块（按值传、当指针用都对），
  字段经 C 包装读写：每个字段一对 `__bs_get_结构体_字段` / `__bs_set_…`（和 `static inline` 的包装一起编），结构体上是 `x()` / `set_x(v)` 方法（第五批做了）。
  自己定的：不给 basalt 加显式偏移的结构体——偏移、位域的布局交给 clang 算最不会错（位域在不同的 ABI 里排法不一样），多一次调用可以接受；
  数组字段、翻不了类型的字段、匿名的嵌套结构体没有方法（生成的注释里列着）。包装都是 `weak`：两个包读同一个头文件时链接只留一份。
  这样的结构体（和含着它的）按值进出 C 函数时不直接调：SysV 按字段分类（packed 里没对齐的字段让整个走栈、只有浮点的走 SSE），
  一块字节的分类不一样——生成一个按指针收的 C 包装（`__bs_v_名字`，clang 照真的声明按值转交），basalt 这边的签名照旧是按值的。
- 枚举类型是整数类型的别名，枚举常量是同名的编译期常量（C 里它们就是整数，常拿来按位或）。
- 对象式的宏让 clang 求值（另跑一趟，每个宏一个 `static const __auto_type __bs_m_X = (X);`），整数、浮点、字符串的成了常量，类型照 C 的。
  函数式的宏不翻（自己定的，取代上面表里原来的“只翻简单的”）：宏没有类型、展开是记号序列，翻成 basalt 要自己解析 C 的表达式、猜参数的类型，
  常猜错（Zig 的 translate-c 也只认一部分）；在包里写几行 C 包成有类型的函数最可靠。它们列在跳过的里。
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
- 切片给 C：`const z = try c.dupe_z(a, s); defer c.free_z(a, z);`（`z` 是 `[:0]u8`，`z.ptr` 是 `[*:0]u8`）；
- C 给回来的：`c.span(p)` 给 `[:0]const u8`（不拷贝，长度是 `strlen(p)`）。还没做：栈上缓冲的 `c.buf_z(&buf, s)`。

运行时才载的库：`var lib = try c.Library.open("x.dll"); defer lib.deinit();`，`lib.symbol(*fn (i32) i32, "abs")` 给 `?*fn (i32) i32`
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
    const each: Fn(i32, ?[*]?[*:0]u8, ?[*]?[*:0]u8) i32 = |cols, vals, names| { n += 1; return 0; };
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

直接调 C 是第一层；常用的库在 basalt 里包一层薄的（结构体 + 方法 + 错误 + 切片 + `defer`），不花运行时代价，等价的 C 也一眼看懂：

```zig
pub const Db = struct {
    raw: *sqlite.sqlite3,

    pub fn open(path: [:0]const u8) !Db { … }
    pub fn close(self: Db) void { _ = sqlite.close(self.raw); }
    pub fn exec(self: Db, comptime sql: []const u8, args: $A) !void { … }   // 第 16.1 节：编译期拆 SQL、查参数
};

fn demo(x: i64) !void {
    var db = try Db.open("app.db");
    defer db.close();
    try db.exec("insert into t values ({x})", .{ .x = x });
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
const w = phys.world_new(9.8) orelse return error.out_of_memory;
defer phys.world_free(w);
if (phys.world_step(w, 1.0 / 60.0) != 0) return error.step_failed;
```

- C++ 的异常不能穿过 basalt 的栈帧（basalt 的函数都是 `nounwind`，`defer` 不会跑）：转接文件里接住，转成返回值。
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
    JPH::AlignedAllocate = [](size_t n, size_t a) { return bs_c_aligned_alloc(n, a); };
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
@export("geo_list_push") pub fn push(l: *List, x: u32) !void { … }
```

```c
/* 生成的 geo.h（C；带 extern "C"，C++ 直接 include） */
typedef struct geo_Vec3 { float x; float y; float z; } geo_Vec3;
float geo_dist(geo_Vec3 a, geo_Vec3 b);
bs_err geo_list_push(geo_List *l, uint32_t x);          /* !void → 错误码，0 是成功；错误的编号在生成的 bs_errors.h */
```

- 导出的签名只能用对得上 C 的类型：整数（8 / 16 / 32 / 64 位）、浮点、`bool`、指针、结构体（布局本来就同 C）、带标签类型的枚举、位标志；
  切片、`?T`、`E!T`、接口值、`Fn` 导出成运行时的 C 结构体（`bs_slice_T`、`bs_opt_T`、`bs_res_T`、`{ ctx, vt }`、`{ call, ctx }`，第 17.7 节反过来的那张表）。
- 导不出去的是编译错误（指到那个参数）：泛型和 `comptime` 参数（写一个具体类型的包装再导出）、`async fn`、带标签的联合、其它位宽的整数、`packed struct`（按它的整数导出）。
- IR 要点：导出函数的调用约定也让 clang 算——先生成头文件，再照读 C 头文件的那套算出参数怎么传（和给 C 的回调是同一条路，[daemon.md](daemon.md) 第 2.2 节验证过）。
- 做法（自己定的，第五批）：签名翻成 C 原型交给进程内的 clang 算传法（`cinterop/abi.cpp`）；export 的函数体按 basalt 之间的约定叫 `名字.impl`，
  导出的名字是一个按 C 约定的转接函数（内联后就没了）；头文件生成在 `basalt-out/include/包名.h`，结构体的 C 名字是 basalt 的符号名（`.` 换 `_`，如 `cpkg_main_Vec2`），
  错误的编号写成 `#define BS_ERR_名字 编号`（和头文件在一起，不另生成 `bs_errors.h`）；包里的 C 源文件的 include 路径里自动有它。

### 17.7 头文件里的运行时类型映射回 basalt 的类型

给直接调的 C 库写的垫片（少数不得不 fork 的库也一样）可以加一组用我们运行时类型的入口（`*_bs`，用户 2026-12-09 定，[build.md](build.md) 第 5.1 节、[std.md](std.md) 第 9.4 节）。
读 C 头文件时认出这些类型，映射回 basalt 的类型，所以这些入口在 basalt 里就是原生的签名（和第 17.6 节导出时是同一张表；只认这几个名字，别的照 C 的类型）：

| C 头文件里 | basalt 看到的 |
|---|---|
| `bs_slice_T` / `bs_slice_const_T` | `[]T` / `[]const T` |
| `bs_opt_T` | `?T` |
| `bs_res_T` / `bs_err` | `!T` / `!void`（错误集是 fork 里 `errors.bsl` 声明的） |
| `bs_Allocator`、`bs_Io` | `mem.Allocator`、`io.Io` |
| `bs_fn_…` | `Fn(…)` |

```c
bs_res_usize ZSTD_bs_compress(bs_Allocator a, bs_slice_u8 dst, bs_slice_const_u8 src, int level);
```

```zig
fn compress(a: mem.Allocator, dst: []u8, src: []const u8, level: i32) !usize     // basalt 看到的（strip_prefix 去掉 ZSTD_bs_）
```

- 没有垫片的库照第 17.1～17.4 节直接调、包一层薄的。


### 17.8 调试和编译速度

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
- 模糊测试块（用户 2026-12-09 按建议加，LLVM 的 SanitizerCoverage + libFuzzer，两个平台都有）：

  ```zig
  fuzz "json：解析任意字节不崩、解出来的再写回去一样" |data| {
      const v = json.parse(testing.allocator(), data) catch return;
      try #expect(json.equal(v, try json.parse(testing.allocator(), try json.write(testing.allocator(), v))));
  }
  ```

  （第八批做了）`data` 是 `[]const u8`，体和测试块一样（`try`、`#expect`、`testing.allocator()`）。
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
    新找到的输入 libFuzzer 写进语料；出事的输入先写到 `basalt-out/fuzz/<名字>/`，跑完拷进语料（自己定的：之后 `basalt test`
    一直拿它跑，修好以前一直失败，等于自动加了回归测试）。不写 `--time` 就一直跑，到找到崩溃或者 Ctrl+C。
    Windows 上 mingw 的 clang 驱动不认 `-fsanitize=fuzzer`，直接链工具链里的 `libclang_rt.fuzzer`（按 C++ 链）。
  - `basalt fuzz <文件> --minimize [-- 名字片段]`（第十二批）：精简语料，只留增加覆盖的输入（libFuzzer 的 `-merge=1`，挑到临时目录、成功了才换掉语料，打出 N → M 个）。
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

  做法（自己定的）：一段代码一个真的计数——函数入口、每个分支（if / switch / 条件表达式 / and or 的右边）、循环体、贴回来的尾随块、defer 的体、
  跳出（return / break / continue / yield）以后块里剩下的语句——不用映射里的计数表达式（clang 用表达式省计数；我们多几次加法，换来跟着生成走）。
  一行跑了几次按这行上各区域的最大值算（同 llvm-cov），空行、注释、只有括号的行不算。贴进来的 inline fn 的代码记在它自己的文件里，
  同一段代码在几个函数里（贴了几次、泛型的几个实例）的次数加起来。没实例化过的泛型函数不在报告里。
  按分支（第十二批）：`if`（语句和表达式）、`while` 的条件、`and` / `or` 的左边，真、假两条边各放一个小块插计数，映射里写分支区域（branch region，
  同 clang 的 `-fcoverage-mapping`；也是真计数、不用表达式）；报告里每个文件加“分支 X / Y、有一边没走过的行”，lcov 写 `BRDA` / `BRF` / `BRH`
  （VS Code 插件把它们挂到行上，覆盖率视图里有分支的比例）。编译期就定了的条件（两边都折掉的）不算。
  用例写 `// #coverage`，报告接在输出后面（`run/coverage`）。
- 消毒器（第八批做了）：`basalt build / run / test --sanitize=address`（两个平台）/ `--sanitize=thread`（Linux；Windows 上报错）。
  定义的函数标 `sanitize_address` / `sanitize_thread`、优化管线最后加 LLVM 的插桩 pass（同 clang），运行时和包里的 C 也带 `-fsanitize` 编，链接交给 clang 驱动；
  Windows 的 ASan 是动态库，连同它用的 libc++ / libunwind 拷到 exe 旁边。`builtin.sanitize`（`.none` / `.address` / `.thread`）让 std 换做法：
  改了做法（自己定的）：`heap.Gpa` 在消毒时不自己切页、全都找系统（消毒器拦 malloc 这一族，每块的边界都准），不再手工给 ASan 标空闲的块；
  运行时让出自己的崩溃处理、标准输出不缓冲（消毒器报了错直接中止进程）。用例写 `// #sanitize: address`（`run/asan`、`run/tsan`）。
  还没做：有栈协程切栈时告诉 ASan（`__sanitizer_start_switch_fiber`，现在可能误报）、UBSan（basalt 自己的 debug 档检查已经盖了大半）。

- `#expect(比较)` 失败时打印原文和两边的值：`geo.bsl:43: dot(…) == 0 不成立：左边 0.5，右边 0`；两边各算一次。参数不是一个比较（`== != < <= > >=`）时只打印原文。
- power assert（第十五批，自己定的做法）：测试构建里，条件中能打出来的子表达式（数、`bool`、字符串、枚举、错误、十进制、定点；常量不算）按算的先后
  存进隐藏变量，失败时在那一行前面一个个打出 `  price * qty = 37.5`（运行器的 `expect_note`，按值的类型插值）——值还是只算一次、先后不变；
  `and` / `or` 的右边不提前存（只在左边成立 / 不成立时才算），所以只打左边的；一个 `#expect` 至多记 16 个。

## 19. 并发（库）

语言只给 `threadlocal`（第 3 节）、`#Atomic` 和 `#Vector`（第 6.2 节）；线程、锁、任务、协程、IO 都是库，完整的设计、各种锁、边界情况见 [std.md](std.md) 第 2、3 节。

```zig
var hits: #Atomic(u64) = 0;               // 平时用 std.core.atomic.Atomic(u64)，它包着这个
_ = #atomic_rmw(&hits, .add, 1, .relaxed);

fn load_level(pool: *tasks.Pool, a: mem.Allocator, lv: *Level) !void {
    try tasks.group(pool) |g| {           // 结构化：块结束时全部做完；一个出错就取消其余的、返回第一个错误
        const mesh = g.spawn(load_mesh, .{ a, "level.mesh" });     // 函数 + 参数元组，参数拷进组里
        lv.mesh = try mesh.await();
    };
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
    if (t1.err) { std_tasks_Group_cancel(&g1); return t1.err; }   /* 块里 try 出错：先取消、等其余的退出 */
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
- `spawn` 收"函数 + 参数元组"（第 5.3 节），参数按值拷：循环里 spawn 也安全；不拷的场景（`parallel_for`）照常用 lambda。
- 等 IO 的函数照样显式收一个 `Io`（同 Zig 0.17 的 `std.Io`），同一段代码能跑在事件版（自己写的 IOCP / io_uring 事件循环 + 协程）和阻塞版上；要很多个轻量的、生成器、按帧推进的脚本时用无栈协程（第 19.1 节）。

### 19.1 无栈协程：`async` / `await` / `yield`

`async` / `yield` 是用户 2026-12-09 定加回来的，`await` 跟着加是自己定的；同一天用户又定**用 LLVM 的协程 pass**，不在前端自己做状态机（[llvm.md](llvm.md) 第 2 节验证过）。
和 `std.core.co` 的有栈协程放同一批（第七批，[plan.md](plan.md)）做。

```zig
async fn count(n: u32) co.Gen(u32) {           // 生成器：yield 出 u32
    for (0..n) |i| yield i as u32;
}

fn total() u64 {
    var sum: u64 = 0;
    for (count(10)) |x| sum += x;              // 生成器能直接接 for（就是不停 next() 到 null）
    return sum;
}

async fn fetch(io: Io, s: io.TcpStream, buf: []u8) co.Task(!usize) {  // 任务：await 时让出
    return try await s.read_op(io, buf);       // 等的时候挂起（只占帧），Io 的事件循环好了再接着跑它
}

async fn both(io: Io, a: io.TcpStream, b: io.TcpStream) co.Task(!usize) {
    var x: [64]u8 = undefined;
    var y: [64]u8 = undefined;
    const .{ m, n } = await io.all(io, .{ fetch(io, a, &x), fetch(io, b, &y) });  // 同时等几个，结果是元组；一个出错就取消其余的
    return try m + try n;
}

async fn serve(io: Io, gpa: mem.Allocator, l: io.TcpListener) co.Task(void) {
    var g = io.Group.init(io, gpa);            // 任务组：spawn 收 async fn，一个连接一个任务（只占帧）
    while (true) {
        const c = await l.accept_op(io) catch break;
        g.spawn(handle, .{ io, c }) catch break;
    }
    await g.wait_op();                         // 等组里的都做完；这个任务被取消时组里起的一起取消（结构化的取消）
}
```

- **三种**：返回类型决定——`co.Gen(T)` 生成器（`yield`）、`co.Task(T)` 任务（`await`）、`co.Stream(T)` 异步序列（两样都有，`for await` 消费，第 14.1 节）。都写 `async fn`，看得出哪里会挂起。
- **流（第七批做了）**：编译器认的约定是 `pub const Item = T` 加和任务一样的 `Promise`（字段 0 放最近 yield 的值、字段 1 是等它的协程）；
  体里 `yield x` 写进 promise 再对称转移回等它的（没人等就回到 resume 它的），`await` 同任务，`return;` 走唯一的 final。
  `for await (s) |x| body` 在检查时展开：流存进隐藏变量、`defer` 里放帧；每圈“只恢复的 await”（把自己记进流的 promise、转去跑它，不取结果、不放帧），
  做完了就跳出，不然从 promise 取值。`break` / `return` 提前离开时流的帧放掉、它登记的 `defer` 照跑。
- **生成器（第七批做了）**：调用不跑体（先挂起），`next()` 跑到下一个 `yield`；`return;`（不带值）或者体走完就结束；接 `for` 时循环结束就放掉帧，
  提前 `break` / `deinit` 挂起着的生成器会跑它里面已经登记的 `defer`。编译器不认 `co.Gen` 这个名字，认约定（自己定的）：
  返回类型的第一个字段放协程的句柄、有 `pub const Yield = T`；`co.Gen` 的 `next` / `deinit` 用底层内建 `#coro_resume` / `#coro_done` / `#coro_promise(h, T)` / `#coro_destroy`。
  `yield` 不在 `defer`、`comptime`、lambda、inline fn 的体里；`async` 不和 `inline` / `extern` / `export` / `=>` 一起；结构体的方法也能是 `async fn`（self 按值传时拷进帧里）。
  帧的内存从 `std.core.co` 的 `frame_alloc` / `frame_free` 来（第七批，自己定的）：直接调 `heap.Gpa` 的方法（每个线程自己的堆、按大小分档、同一个线程不加锁），
  还的时候带着帧的大小（常量，同 clang 的 `operator delete(p, size)`）；检查时第一次碰到协程就找到这两个函数。量过（Windows、release）：帧逃出调用方、消不掉分配时，
  一个生成器从建到放 88 ns → 25 ns（以前直接走系统分配）。
- **任务（第七批做了）**：`co.Task(T)` 一开始挂起；`await t` 用对称转移去跑它、做完转回来，取结果、放掉它的帧；不在 async fn 里用 `t.run()` 跑完。
  编译器认的约定：第一个字段是句柄、有 `pub const Output = T` 和 `pub const Promise`（字段 0 是结果、字段 1 是等它的协程）；
  整个协程只有一个 final 让出点（各处的 `return` 跳过去）。类型实参里能写 `E!T`（`co.Task(Error!u32)`）。
  交给 `io.Group` / `io.future` / `Evented.run` 的任务在事件循环里跑（只占帧，等 IO 时挂起，[std.md](std.md) 第 3.3 节）；`run()` 就地跑完（里面 await 的操作在有栈协程里停协程、别处阻塞，不挂起帧）。`co.Task(!T)`（任何错误）也行：类型实参里的 `!T` 解析成逻辑非，按类型解析时当 `!T`。
- **await 的约定（awaiter）**：用户 2026-12-10 定 IO 操作也能 await（任务里等 IO 只占帧，[std.md](std.md) 第 3.3 节）；约定照 C++20 的 awaiter 是自己定的。
  任务以外，值的类型（或者它指着的）有 `await_suspend(self: *Self, h: *anyopaque) bool` 和 `await_resume(self: *Self) R` 就能 `await`：
  `await x` 把 x 放进帧（`await &x` 用 x 本身），存下恢复点，调 `x.await_suspend(自己的句柄)`——返回 true 就挂起（拿到句柄的一方之后 `#coro_resume(h)` 叫醒它），
  false 不挂起、接着跑；`await` 的值是 `x.await_resume()`。编译器只认这两个方法名（不认类型名，同任务的约定）；std 的 IO 操作的 `_op` 版本、计时器、futex、
  `io.all` / `any` 都是这样的值。生成时：先记下状态号，再调 `await_suspend(awaiter, 自己的帧)`，为真才挂起（同 clang 的顺序：别的线程拿到句柄马上恢复也对得上）。
- **`await` 的写法**：`await t`、`try await t`、`await t catch …`；`await io.all(io, .{ … })` 等全部（结果是元组，一个出错就取消其余的）、`await io.any(io, .{ … })` 等先做完的（结果类型一样的几个，给出第几个和它的结果，其余的取消）。只能写在 `async fn` 里。原来写成 `co.all` / `co.any`：要真正同时跑得交给 Io 的循环，改成显式收 `io`（自己定的，同“要等 IO 的显式收 Io”，std 没有全局的调度器）；`co.any` 原来打算给带标签的联合，元组的元素没有名字、造不出变体名，先做结果类型一样的。
- **任务句柄只有一个主人**（不能复制）：`var t = start(job()); defer t.deinit();` 块结束时还没 `await` 就取消并销毁；`await` 以后句柄就用完了。
- **取消**：销毁挂起的帧会跑它已经登记的 `defer`（第 10.1 节）；`Io` 的操作支持超时和取消令牌，被取消的 `await` 返回 `error.canceled`。
- **热重载**：挂起的帧指着旧代码的恢复函数；旧代码不卸载（第 20 节），它们回旧代码跑完。
- 有栈协程（`std.core.co` 的，自己写、切栈在运行时）照留：要在 C 回调里、会阻塞的 C 库里挂起时用；无栈的每个只占一个帧（几十到几百字节），适合几十万个轻量任务、生成器、按帧推进的脚本。

IR 要点（[llvm.md](llvm.md) 第 2 节；用户 2026-12-13 定前端自己降级，取代 LLVM 的协程 pass）：
- 一个协程生成两个函数：恢复函数 `f.resume(帧, 模式)`（体照常生成，生成完拆：跨块的值和 phi 降成栈槽、栈槽挪进帧、让出点换成“记下状态号、返回”、
  入口按 状态号 × 2 + 模式 分派）和入口 `f(参数)`（按常量大小要帧、填头和参数、句柄写进返回值，不跑体）。`-O0` / `-O2` 拆的样子一样。
- 帧的头：恢复函数（做完了是 null）、销毁函数、状态号，promise 在 `align_up(24, 对齐)`，后面是参数和局部变量；帧的大小编译时就定了（入口按常量分配）。
- `await` 用对称转移：挂起以后 `musttail` 调子任务的恢复函数，子任务做完同样转回来，一个接一个恢复时栈不会越来越深（powerpc64le 上是蹦床：恢复函数返回下一个、`#coro_resume` 循环着跑，llvm.md 第 2 节）。
- 调试器里协程体照常按 `.bsl` 的行断点，局部变量的调试信息跟着挪进帧（`#dbg_declare` 指着帧上的地址）。
- 跨让出访问 `threadlocal` 经 `llvm.threadlocal.address`（第 3 节）。

### 19.2 GPU 的计算核（SPIR-V，用户 2026-12-14 定）

用户 2026-12-14 定：没有系统的目标先做 GPU；先做 **SPIR-V 计算核**（basalt 写的计算核编成 Vulkan 的 SPIR-V，引擎的计算 pass 用；AMDGPU 暂时不管）；
GPU 的代码写在**单独的模块**里、`--target=` 编，宿主经 std 加载；`@kernel` 标入口、std 给线程号、屏障、共享内存（自己定的：放在包 `std.gpu`——拆包以后的一个 std 包，`import std.gpu` 不用写 deps；计算核那边只用 `std.core`，宿主那边要 `std.sys`）；Windows 上的 SPIR-V 后端
由 CI 编带全部目标的 libLLVM（`.github/workflows/llvm-libs.yml`）。12-11 定的“图形着色器用 Slang、basalt 用 `@layout` 对齐布局”照旧。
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
| 32 / 64 位的数参数 | 一个 push constant 块：addrspace(13) 的全局变量 `名字.push`（`external hidden externally_initialized`，同 clang 的 `[[vk::push_constant]]`），字段按数参数的先后、各按自己的大小对齐（宿主排字节的规矩一样），后端出 Offset、Block；一共不过 128 字节（Vulkan 保证的最小值），别的类型、超了都是检查时报（S025）。向量、结构体的 push constant 还没有 |
| `b[i]`、`b[i] = v` | `llvm.spv.resource.getpointer`（StorageBuffer，addrspace(11)）+ load / store；不能取地址（`&b[i]` 报错：Vulkan 的 SPIR-V 是逻辑寻址，指针不能存、不能乱指） |
| `b.len` | 还没有：LLVM 23.1.7 的 SPIR-V 后端只定义了 `OpArrayLength`、不生成它（`getdimensions` 是给图像的，2026-12-14 试过选不出指令），个数当 push constant 传；检查时报清楚 |
| 元素是 `@layout(.std430)` 的结构体 | 字段在算好的偏移上（宿主那边一样），GPU 的模块里补空用 `[n x i32]`、不放撑对齐的 `[0 x …]`（SPIR-V 里写不出零长数组、8 位的存储要额外的能力），偏移由后端按字段出 |
| `#atomic_rmw(&b[i], .add, 1, .relaxed)` 这些 | `&b[i]` 直接交给原子内建；指令标 `syncscope("device")`（不写是系统范围、SPIR-V 里的 CrossDevice，Vulkan 不认）。**临时的**：LLVM 23 的后端给 relaxed 的原子也带存储类的语义位，Vulkan 不认，GPU 上 relaxed 按 acquire / release / acq_rel 出（顺序更强，结果照样对），后端修了就撤 |
| 浮点 `as` 整数（饱和） | 不用 `llvm.fpto[su]i.sat`（后端出成带 SaturatedConversion 的，那是 OpenCL 的）：直接转，再用 select 处理低于下界、不低于上界、NaN（NaN 经 `llvm.spv.isnan`：`fcmp uno` 在 SPIR-V 里是 OpUnordered，也只有 OpenCL 有） |
| `@shared var x: T = undefined;`（模块里，只在 GPU 的模块） | addrspace(3)（Workgroup）的全局变量；下标照常，同样不能取地址 |
| `gpu.global_id()` / `local_id()` / `group_id()` / `num_groups()` | `#Vector(3, u32)`：`llvm.spv.thread.id` / `thread.id.in.group` / `group.id` / `num.workgroups` |
| `gpu.barrier()` | `llvm.spv.group.memory.barrier.with.group.sync`（执行和工作组内存一起） |
| `#sqrt`、`#sin` 这些 | LLVM 照 GLSL.std.450 出 |
| 出完的 `.spv` | 每个入口的接口只留它的调用树里用到的全局变量（`selfhost/codegen/spirv.bsl`，同 spirv-opt 的 `--remove-unused-interface-variables`）：LLVM 23 的后端把所有全局变量列进每个入口，几个计算核各有 push constant 时每个入口都“有几个”，Vulkan 不许 |

- GPU 的模块里不能用的（检查时报，只查走得到的代码）：分配、IO、线程、`Fn` 值和函数指针、递归、取存储缓冲 / 共享内存的地址、`[*]T`、`threadlocal`、协程；
  运行时检查（越界、溢出）在 GPU 上不做——没地方报（同 release 档）。std 里能用的：`std.core` 的基本类型和数学、编译期的东西、`std.gpu`。
- 缓冲的元素：数、向量、`@layout(.std430)` / `.scalar` 的结构体（和宿主那边一个定义，布局一样）。
- 计算核的模块**构建时自动编、嵌进程序**（用户 2026-12-14 定）：宿主的代码里 `const kernels = #gpu_module("kernels/k.bsl");`（路径相对这个文件），
  构建宿主时编译器另把那个模块按 `spirv-vulkan` 编成 `.spv`、把字节嵌进程序（同 `#embed_file`：改了它宿主跟着重编，进构建的指纹），
  值是 `[]const u8`；不用另跑一遍 `--target=spirv-vulkan`、不用在运行时找文件。`basalt check` 宿主时它按 `spirv-vulkan` 查那个模块（不编）。
  计算核放在自己的目录、自己一个包，`package.jsonc` 写 `"target": "spirv-vulkan"`（自己定的，build.md 第 2 节）：宿主的包 check / test 时不把它当宿主的代码查，
  LSP 打开计算核的文件按 GPU 的目标查（`@kernel`、`@shared` 不报错）。
- 宿主那边的 `std.gpu`（`std/gpu/host.bsl`：Vulkan 1.3 的计算——选设备、缓冲、按 `.spv` 建管线、描述符集、下发、等完）经 `vulkan-1.dll` / `libvulkan.so.1` 调
  （`sys.Library` 运行时载，载不到时 `Device.init` 报 `error.no_vulkan`；绑定在 `std/gpu/vulkan.bsl`，照 Khronos 的 `vulkan_core.h` 手写计算用到的四十几个函数）：

  ```basalt
  var dev = try gpu.Device.init(a);                       // 第一个有计算队列的 GPU
  defer dev.deinit();
  var out = try dev.buffer(f32, n);                       // gpu.DeviceBuffer(f32)：宿主看得见的显存，out.items 直接读写
  defer out.deinit();
  var k = try dev.kernel(#gpu_module("kernels.bsl"), "reverse_scale");
  defer k.deinit();
  try k.dispatch(.{ out, src, 2.0 as f32 }, .{ n / 64, 1, 1 });  // 缓冲（或者它的指针）按先后绑定、数按先后排进 push constant；下发、等完
  ```

  自己定的：缓冲先只做宿主看得见、不用刷新的（`HOST_VISIBLE | HOST_COHERENT`），宿主直接读写、不另拷；管线在第一次下发时按缓冲的个数建、以后照用
  （管线布局都声明 128 字节的 push constant 范围，计算核用的是前面一段）；元组里的元素编译期按类型分（缓冲 / 数），和计算核的参数对上靠先后；
  下发一次等一次（录命令、交给队列、等栅栏）。设备上的缓冲叫 `DeviceBuffer`，免得和计算核参数的 `gpu.Buffer` 撞名。
- 测试：用例标 `// #tags: gpu`（`run/gpu_dispatch`：几个入口、共享内存、再下发一次、push constant、结构体元素、原子加），载不到 Vulkan 的机器上跳过；
  出的 `.spv` 过 `spirv-val --target-env vulkan1.3`；参数的检查在 `sema/gpu_kernel`（`sema/` 的用例也照包里写的 `"target"` 查）；本机的 Radeon 经 Vulkan 跑，
  Linux 上（WSL、GitHub CI 装 `mesa-vulkan-drivers`）用 Mesa 的 lavapipe（CPU 实现的 Vulkan）跑。
- 分几步做：① 目标、入口、缓冲、线程号、屏障、共享内存、出 `.spv`（做了；Windows 上编译器载的是 `tools/toolchain.ps1` 下的带全部目标的 libLLVM）；
  ② `#gpu_module`、宿主的 `std.gpu`、在 lavapipe / Radeon 上跑用例（做了）；③ push constant（数）、结构体元素、原子操作（做了，2026-12-14）；
  以后再说的：subgroup、向量和结构体的 push constant、④ 检查时报不能用的写法、⑤ LSP、调试信息。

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
  LTO 看得见这个引用、不会把它删掉。没有参数（汇编自己读寄存器）、返回 `void` 或 `noreturn`，走到末尾是 `unreachable`。
- LLVM 在 Cortex-M 上要调的运行时函数（compiler-rt 的 builtins 那一份）用 basalt 写在 `std/cortex_m/builtins.bsl`（自己定的，同 Zig 的 compiler_rt），
  和 `rt.bsl` 一起总读进来、没用到的链接时删掉：`memcpy` 这几个、M0 的 32 位除法和 clz、64 位的除法（`@naked` 的 `__aeabi_uldivmod`）、M0 上 64 位的乘和移位、
  M0 / M3 的 f32 和除了 M33 的 f64（`std.core.math.soft_float` 的 `Soft(F)`、`soft_int`）。`__aeabi_*` 在硬浮点的 eabihf 上也按基本的约定调
  （浮点放在整数寄存器里），签名都写成位模式的整数（`fn __aeabi_dadd(a: u64, b: u64) u64`），两种浮点 ABI 都对得上；实现里不用它们自己实现的那种运算（会调回自己）。
- 分几步做：① `*volatile`、`#asm`（做了）；② 目标、链接脚本、`std.cortex_m`、qemu 上的用例（做了）；
  ③ `@naked`、编译器要的内建（做了，`bare/builtins` 在三档上跑）、外设中断（IRQ）的那段向量表（做了，`"interrupts"`）；④ GitHub 的 CI 装 qemu 跑 bare/；
  之后 rv32imac、AVR、MSP430。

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
- IR 要点：开发档函数入口留补丁位（`patchable-function-prefix` 16 字节 + `patchable-function-entry` 2 字节）、不跨函数内联（O0 只内联 `alwaysinline`，
  指纹按优化完的 IR 算，内联进来的体改了调用方也算改了）、不导出的函数也有外部可见的名字（先按内部链接生成、GlobalDCE 删过再改，
  只在别的平台的分支里用到的函数先删掉）；release 档没有这些（整个程序一起优化）。
- 做法（第八批，`compiler/build/hot.cpp`、运行时的 `bs_hot_*`）：常驻进程还没做，现在是命令行自己看文件（每 0.2 秒看一次修改时间）、
  重新检查和生成整个程序，按优化完的 IR 给每个函数算指纹（指令、行列、引用的常量的内容），和起的那版不一样的编成一个补丁
  （补丁总是对着起的那版算，改回原样的函数入口还原）；没改的函数和可变的全局变量引用程序里原来的、常量抄一份。
  改了做法（自己定的）：
  - **补丁由程序里的一个线程装**，不从外面注入（存档里 Windows 用远程线程、Linux 用 ptrace）：`--hot` 编的程序运行时里带这个线程，
    等编译器在 `BASALT_HOT` 文件夹里写的请求，`LoadLibrary` / `dlopen` 装补丁、自己改入口（入口前写绝对跳转、入口的 2 字节原子地换成短跳转），
    两个平台一样、代码少；`on_reload` 在这个线程上调（和别的线程一样要自己同步）。
  - **补丁用 lld 链**（不用存档的自写补丁链接器和 PDB 写入）：exe 导出全部符号（Windows `--export-all-symbols` 加导入库、Linux `-rdynamic`），
    补丁链成 DLL / .so（Linux 加 `-Bsymbolic`），Windows 上 lld 照常出 PDB、调试器里看得到补丁的源码。一个补丁从存盘到换好约 1 秒
    （大头是重新生成整个程序和起 lld；用户说过热重载几秒到几十秒都能接受），要更快时再接常驻进程的增量生成和存档的 `patchlink_*`。
  - 打不了补丁、提示重起的：改了可变全局变量的类型、加了可变全局变量、改了结构体的布局、错误表变了（错误码会重新编号）、改了包里的 C；
    正在跑的 `main` 本身换不了（它不再被调用）。补丁里的函数读写线程局部变量照常（Windows 的补丁 DLL 拿不到 exe 的 TLS：
    每个线程局部变量有个取地址的函数“名字.tls_addr”，起的那版和补丁里都生成、exe 导出，补丁里取地址的地方换成调 exe 的那个；第十三批，用例 `run/hot_tls`）。
  - 用例写 `// #hot: 旧 => 新`（`run/hot`：起 `basalt run --hot` 子进程、程序打出一行改一处）。
- LLVM 的 JITLink 查过（ORC 的调试器登记没有 COFF），不用（[llvm.md](llvm.md) 第 5 节）。

## 21. 运行时

运行时由 Basalt 标准库和 `runtime/` 下的 C 适配代码共同提供。生成的代码经固定 ABI 调用，下列声明节选自 `runtime/basalt_rt.h`。

```c
[[noreturn]] void bs_panic(const char *msg, const char *file, int line);          /* 打消息和栈回溯（Windows 读 PDB、Linux 读 DWARF，libbacktrace） */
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
| **求值顺序** | 从左到右（实参、运算符两边、结构体字面量的字段） |
| **名字** | 符号是 basalt 的写法（第 1 节）；局部变量、参数在调试信息里照原名；编译器自己的临时值不进调试信息 |
| **序言不带调试位置** | 同 clang：`prologue_end` 落在第一条语句上，step-in 停在参数存好以后（daemon.md 第 2.2 节踩过） |
| **编译器生成的转接代码单步跳过** | 接口的转接函数、普通函数交给 `Fn` 的转接函数不带调试位置；检查内联，调用栈里没有它们这一层 |
| **lambda 的捕获照原名看得到** | 调试信息的变量直接指到上下文里的那个字段 |
| **生成出来的代码的位置** | 抄到出口的 `defer` 指回 `defer` 那行（单步时出口处会跳回去看到它，同 Zig、Go）；贴进来的块指回块里的行；`@derive` 生成的指回 `@derive` 那行；多行的查询每个子句一行 |
| **泛型实例、函数表去重** | `linkonce_odr` + COMDAT（第 12 节） |
| **生成的 IR 必须过校验** | 每个模块先过 `verifyModule`（不过是编译器的 bug，报一条错、不进后端）；对生成器做模糊测试 |
| **输出确定** | 同样的输入产物一字不差（并行编也一样） |

## 22. 去掉的（和 2026-12-08 以前的语法比）

trait / `impl` / `dyn`（改成按结构满足的 `interface`，第 12.1 节）、`OwnedFn`（改成 `#fn_box`）、`scope` 块和 `scope` 声明（用户 2026-12-11 定照 Zig 写 `var` + `defer`，第 10.1 节）、界面写法（`ctx` / `state` / `memo` / 组件调用；界面改用尾随块）、
带载荷的错误、字面量协议、`operator.` / `operator()`、
`distinct` 的 `@niche` / `@check` / `@inherit`（`distinct` 本身留着，第 2 节）、字段平铺、带 `..rest` 的解构、多个类型的展开（解构和同类型更新留着，第 3、5.1 节）、在类型函数以外造类型（类型函数里的 `#Struct` 留着，第 16.2 节）、库定义的注解。

2026-12-09 改成直接出 IR 时去掉的：`#line` 和 `--debug-c`（调试信息直接指向 `.bsl`）、cr.h 整个 DLL 换（改成按函数打补丁，第 20 节）、`@bits` 位域（改成任意位宽整数 + `packed struct`，第 5 节）、
整数回绕（改成溢出是非法行为、`+%` 回绕，第 2.2 节）、泛型实例每个文件一份 `static` + `--icf=all`（改成 `linkonce_odr`，第 12 节）。以前去掉的"任意位宽整数"加回来了。

## 23. 定下来的几个取舍（用户 2026-12-08 都同意）

1. **名字**：符号带上模块的路径，一眼知道来自哪个模块；12-09 改成直接用 basalt 的写法 `geo.dot`、`std.List(u32).push`（第 1 节），等价的 C 里写成 `geo_dot`。
2. **`defer` 在每个出口前抄一遍**（不用 `goto`）——C 长一点，但读的时候不用跳。
3. **数组按值**：能整个赋值、传、返回；IR 里就是 LLVM 的数组，等价的 C 里写成包一层结构体 `bs_arr_4_i32 { items[4] }`。
4. **方法自动取地址**（`v.scale(2)` → `geo_Vec2_scale(&v, 2)`）——唯一的自动取址。
5. **没有类型可落的字面量要写类型**（`var n: i32 = 1;`）；用户 2026-12-11 改了 `const`：不写类型的是没定类型的常量（第 3 节）。
6. **等价的 C 按 C23 写**（`enum : uint8_t`、`nullptr`、`bool` 关键字、`[[noreturn]]`、`_BitInt`）——只是讲语义用的写法。
7. **函数类型两种**：`*fn (…) T` 是 C 的函数指针，`Fn(…) T` 是函数 + 上下文（用户 2026-12-08 先定了 `*fn` / `fn` 分开，同天改成 lambda 全套加回，见第 13 节）。
8. **lambda 和 DSL 全加**（用户 2026-12-08）：尾随块（贴进去）、括号里的 lambda（单独的函数 + 栈上的上下文）、`#fn_box`（显式捕获、显式分配）、
   运算符返回任意类型（第 6.1 节）、编译期解析字符串 DSL（第 16.1 节）。
9. **释放照 Zig**（用户 2026-12-11，取代 12-09 的 `scope` 声明）：`var f = try fs.open(p); defer f.deinit();`，造好交出去的用 `errdefer`；不做块式的、不用 `try (…)`（`try` 已经是"出错往上交"）。
10. **语法糖按推荐加**（用户 2026-12-09）：数字字面量、原样和多行字符串、带捕获的 `while`、选择性导入；参数默认值（调用处补）、解构（第 3 节）、同类型更新（第 5.1 节）、可选链 `?.`、字符串 `switch`、`@derive`（第 5.2 节）、位标志（第 7.1 节）、`distinct`、`#expect` 打印两边的值。不加：扩展方法（第 17.4 节的薄封装够用）、按参数类型的函数重载（C 的名字猜不出）、属性 getter / setter（看不出调了函数）、隐式的 `it`、隐式转换、宏。
11. **import 的规则**（用户 2026-12-09）：同一个文件夹里别的文件 `pub` 的声明直接用；`index.bsl` 里导出（`pub`）和这个文件夹的自动导入（`auto import`）分开写，父目录的自动导入对子文件夹也生效；别的都写 import。规则和冲突怎么办在 [build.md](build.md) 第 1 节。
12. **标准库要的语言特性按 [std.md](std.md) 定**（用户 2026-12-09）：`interface` + `where`（第 12.1 节）、类型函数里的 `#Struct` / `#Union` / `#Enum`（第 16.2 节）、位置元组（第 5.3 节）、`threadlocal`（第 3 节）、`#Atomic`（第 19 节）、SIMD 的内建（第 6.2 节）、声明字面量（第 5.4 节）、尾随块前的默认值（第 4 节）、错误返回追踪（第 10.2 节）、编译器认的属性和位域（第 4.1 节）、`unreachable` / `noreturn` / `#likely` / `#src`（第 4、11 节）、`switch` 捕获解构（第 7 节）、文档注释（第 1 节）；类型转换的规则在第 2.1 节。
13. **报错和警告、整数运算、命名按推荐定**（用户 2026-12-09）：报错带编号、一次报完、带改法、`--format=json`，警告不挡本地运行、CI 当错误（[build.md](build.md) 第 4.5 节）；整数运算的规则（第 2.2 节：窄整数截断、混符号比较报错、移位取模、除以 0 所有档都查）；命名约定（第 1.1 节）和标准库的动词（[std.md](std.md) 第 0.2 节）。
14. **无栈协程用关键字**（用户 2026-12-09）：`async` / `yield` 加回来（`await` 跟着加是自己定的），和有栈协程同一批（第七批，plan.md）做；同一天又定**用 LLVM 的协程 pass**，不在前端自己做状态机（第 19.1 节）。
15. **审计划时改的几处**（用户 2026-12-09）：查询写法的 14 个词和 `where` 是上下文关键字（第 14 节）；位标志写成 `@flags` 加枚举（第 7.1 节）；
    泛型实例当时定的"每个文件一份 `static` + `--icf=all`"直接出 IR 以后改成 `linkonce_odr`（第 16 条）。
16. **直接出 IR 以后按建议定的**（用户 2026-12-09，原话"其他大概按照建议""按照建议改"，[llvm.md](llvm.md) 第 0 节）：溢出是非法行为、`+%` 回绕（第 2.2 节）；
    不做 TBAA、显式 `noalias`、参数不能改、basalt 之间不守 C 的调用约定（第 4 节）；泛型实例 `linkonce_odr`（第 12 节）；符号名用 basalt 的写法（第 1 节）；
    任意位宽整数 + `packed struct`（第 2、5 节）；热重载按函数打补丁（第 20 节）；`#Matrix`（第 6.3 节）和新的内建（第 11 节）；`@float_mode`（第 4.1 节）；
    `@derive(.deinit)`（第 5.2 节）；查询当值、`into` 聚合、方法链、`for await`、翻成 SQL（第 14.1 节）；
    协程的写法（`co.Gen` / `Task` / `Stream`、`io.all` / `any`、结构化并发、取消，第 19.1 节）；接口的关联类型、默认类型参数（第 12 节）；
    std 的类型函数、从值推类型（第 16.2、16.3 节）；lambda 的结果类型推导（第 13.2 节）；`switch` 的守卫、嵌套模式、元组（第 7 节）；闭区间 `..=`（第 11 节）；
    `comptime` 块（第 16 节）；模糊测试块、覆盖率、消毒器（第 18 节）。仍不加：UFCS、管道运算符、具名参数、契约、函数重载、隐式转换、高阶类型。
17. **运算符重载和语法糖**（用户 2026-12-09 让"适当考虑"，自己提的这几条用户同意："都按你加的"）：左边是标量（`2 * v`）、复合赋值单独重载、多个下标 `g[x, y]`、切片 `operator[..]`、成员判断 `in`（第 6 节）；
    只有一个表达式的函数写 `=>`（第 4 节）；解构赋给已有的变量 `.{ a, b } = .{ b, a };`（第 3 节）。不加 `operator()`、`operator.`、`<=>`、赋值重载。
18. **组合代替继承的两处补充**（用户 2026-12-09）：字段上写 `@delegate` 生成转发方法（第 12.2 节）；接口的默认实现能被类型覆盖（第 12.1 节）。仍不做继承、抽象类、字段平铺。

## 24. 写法总表：一个概念一个正写法

用户 2026-12-11 问“一致性、新写法上来以后的冲突、多种范式怎么收束”，按建议定的做法（规矩、工具、弃用流程是自己提的）。

**加写法之前的清单**（每条新写法在这一节登记，和实现同一个提交）：

1. 一个概念一个正写法：新写法要么取代旧的（旧的走下面的弃用流程），要么写明是谁的糖、什么时候用哪个；不收“两种都行、看喜好”。
2. 能放进 std 的不进语言；进语言的要说得清生成什么（本文每一节都有等价的 C）。
3. 同一个记号在不同地方意思不同的，单靠位置或期望的类型就能分开，记进下面的歧义表，各有一组用例（语法、检查两层）。
4. 改语法时仓库里全部 `.bsl` 当语料：C++ 和自举的语法层逐个节点对照（第十三批的对照测试），不能有一个文件变了解析结果而没人发现。

**工具兜底**：不是正写法的报风格警告 S114（种类 `.style`，`@allow(.style)` 能就地留着），带改法（LSP 的灯泡、`basalt fix` 一次改完）；
CI 数弃用写法的个数，要是 0。

**弃用流程**（1.0 以前没有外部用户，所以短）：加上新的正写法 → 旧写法报 S114 带改法 → 同一批里 `basalt fix` 把仓库全改掉、CI 量到 0 →
下一批删掉旧写法（解析器留一个版本的“已删，改成……”的报错）。1.0 以后按 edition 走（同 Rust）。

| 概念 | 正写法 | 别的写法 |
|---|---|---|
| 遍历 | `for`、查询写法（第 14 节） | `seq` 的方法链只留查询写不了的（`zip`、`take_while`、`enumerate`、`chain`……）；只有 `filter` / `map`、收尾是查询的 `into` 也有的（`collect`、`count`、`sum`……）报 S114（第十五批做了；自己定的：查询当值照旧是生成器——当场消费时 LLVM 把帧消掉、和手写循环一样，只有生成器套生成器才多一层，等量出问题再改成按 seq 的适配器展开） |
| 类型参数 | `T: type` | `comptime T: type`（同一个意思）第十五批删了（S115，改法去掉 `comptime`） |
| 整个模块的名字 | index.bsl 里的 `pub import x.*`（转出） | 普通文件里的 `import x.*` 第十五批删了（S115），写 `import x.{a, b}` |
| 字符串、切片的操作 | 方法：`s.trim()`、`xs.contains(x)`（std 给内建类型挂的） | `str.trim(s)` 是同一个函数，报 S114 |
| 从末尾数的下标 | `xs[^1]`、`xs[a..^2]`（第十五批） | `xs[xs.len - 1]`、`xs[a..xs.len - 2]`（两边写得一样的名字、字段）报 S114，`basalt fix --only=S114` 改（2026-12-13 加的；名字、字段上的 `[^k]` 能赋值、能取地址） |
| 出错就停 | `x.!` | 自己写的 `catch oom()` 这类辅助报 S114；`catch unreachable` 留着，意思不同（“不会出错”，release 档不查） |
| 同名字段 | `.{ .x, .y }` | `.x = x` 报 S114 |
| 结构体字面量 | 有期望的类型写 `.{ … }`，没有才写 `T{ … }` | `var x: T = T{ … }` 报 S114 |
| 向量的分量 | 常量下标写 `v.x` / `v.xyz`，运行时的写 `v[i]` | `v[0]`（四个分量以内）报 S114 |
| 常量 | `const n = 4`（编译期常量，没有地址）、`const n: u32 = 4`（有类型、有地址） | 意思不同，都留 |
| 切片字面量 | `&.{ … }`（常量的放只读数据，别的放栈上，第 2.1 节） | — |
| 函数当值 | 尾随块（贴进去）、括号里的 lambda（栈上的上下文）、`#fn_box`（存起来）、`*fn`（C 的函数指针） | 语义不同、看位置分得出，都留（第 13 节） |
| 可选、错误 | `orelse` / `catch`、`if (x) \|v\|`、`?.`、`.?`、`try` | 各管一件事，都留 |

**歧义表**：

| 记号 | 意思怎么分 |
|---|---|
| `.{ .x, .y }` | 要的是结构体（或者没有期望的类型）：同名字段的简写；要的是元组、数组：枚举字面量（第 5 节） |
| `^` | 两个值之间：按位异或；下标、切片的一头的前缀：从末尾数（第 8 节）；别处的前缀：S002 |
| `\|` | 两个值之间：按位或；`)` / `for` / `while` / `switch` 的分支后面紧跟 `{` 或体：捕获（第 13.1 节） |
| `where` | 泛型后面：约束；`switch` 分支的捕获后面：守卫；查询里：筛选（上下文关键字） |
| `const x = …` | 值是数字常量、不写类型：编译期常量；别的：普通的常量（第 3 节） |
