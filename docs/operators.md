# 关键字与运算符的语义

2026-12-15 用户定：**可选值和提前返回保留当前显式行为。写得长可以接受，优先保证语义清晰。** 同日确认增加 `not in`，其余优先完善原有语义与 std。后面的取舍说明哪些候选没有采用。
现有规则看 [syntax.md 第 6、8、9、10、24 节](syntax.md)，实现入口为 [词法](../selfhost/syntax/lexer.bsl)、[优先级](../selfhost/syntax/parser.bsl)、[类型运算符](../selfhost/sema/resolve.bsl) 和 [成员判断](../selfhost/sema/ops.bsl)。

## 1. 当前语法

[词法表](../selfhost/syntax/lexer.bsl)共 43 个固定关键字。下表按主要用途归类，每个只列一次。

| 用途 | 固定关键字 |
|---|---|
| 声明与模块 | `const var fn import pub export extern inline threadlocal volatile` |
| 类型与值 | `struct union enum interface distinct opaque Self error true false null undefined` |
| 控制流 | `if else switch for while break continue return unreachable` |
| 条件、转换、失败处理和清理 | `and or as try catch orelse defer errdefer` |
| 编译期与异步 | `comptime async await yield` |

还有按语法位置识别的词，如 `in`、`where`、`from`、`select`、`operator`、`test`、`bench`、`fuzz`。`not` 只在 `not in` 组合中有特殊含义，不占用全局名称。

二元运算从松到紧如下。除 `<|` 和 `**` 右结合外，一般按左结合处理；比较不支持连写。`in` 由解析器在表达式位置单独识别。下表最后一列必须有类型定义或显式导入才有语义。

| 层级 | 内建或有全局默认含义 | 可定义的额外符号 |
|---|---|---|
| 管道 | `\|>` | `<\|` |
| 逻辑或 | `or` | — |
| 逻辑与 | `and` | — |
| 比较和成员 | `== != < <= > >= in`、`not in`、`≈ ∈ ∉` | `≡ ⊂ ⊆ ⊃ ⊇` |
| 位运算、缺省、错误处理 | `& ^ \| orelse catch` | `<\|> ~>` |
| 移位 | `<< >> <<\|` | — |
| 加减和拼接 | `+ - +% -% +\| -\| ++ ⊕ ∪` | `<> <+>` |
| 乘除余 | `* / % *% *\| ⊗ × ⋅ ∩` | `<*> ⊙` |
| 幂 | `**`（也可为其他类型定义） | — |
| 组合 | — | `∘` |

- **前后缀**。`- -% ! ~ &`、`try await comptime`；`as T` 转换；`x.*` 解引用，`x.?` 取可选载荷，`x.!` 在错误时停，`x?.field` 做可选链。`?T` 和 `E!T` 属于类型语法。`||` 用于空参数捕获，布尔短路写 `and` / `or`。
- **下标与区间**。`a[i]`、`g[x,y]`、`a[lo..hi]`、`a[^1]`、`a[lo..^2]`。`..` 不含上界，`..=` 含上界，用于循环和成员判断；切片不收闭区间。`p ± n` 只允许多元素指针按元素偏移。
- **赋值语句**。`=`、`+= -= *= /= %=`、`+%= -%= *%=`、`+|= -|= *|=`、`&= |= ^= <<= >>= <<|=`。没有自增、自减或幂赋值。`++` 只拼编译期已知的字符串或数组。
- **修饰语义**。算术后的 `%` 指回绕，`|` 指饱和；检查失败返回可选值的写法已有 `#checked_add`、`#checked_sub`、`#checked_mul`。`x &~ y` 今天就能解析成 `x & (~y)`，不需要专门的记号。
- **重载边界**。类型内可定义普通算术、比较、位运算、普通移位及其普通复合赋值、一元负号与位反、`[]`、`[..]`。`|>`、短路逻辑和普通赋值不可重载。不能把任意英文方法自动当中缀函数。数学符号先尊重类型和显式导入的重载，再按操作数类型选择默认行为。

| 数学符号 | 全局含义与边界 |
|---|---|
| `∈ ∉` | 成员判断和否定，支持区间。容器只定义了 `∈` 时，`∉` 取反 |
| `∩ ∪ ⊕` | 同类型 `@flags` 的交集、并集、对称差，直接按位计算，无额外分配 |
| `⋅ × ⊗` | 向量点积、三分量叉积和外积 |
| `≈` | 浮点数或浮点向量按相对容差比较。接近零要给绝对容差时仍用具名方法 |
| `∘` | 仅在库或类型明确给出组合方式时可用，避免隐式捕获、分配和生命周期变化 |

## 2. 读代码时需要看见哪些行为

### 退出和清理

```zig
const item = read_item() orelse return null;
const count = read_count() orelse 0;
const file = try open_file();
defer file.close();
```

- `orelse return null` 写出退出点和返回值。需要退出无返回值的函数就写 `orelse return;`。需要后备值就写 `orelse value`，右侧只在空值时执行。
- `try` 只传播错误。函数返回 `E!?T` 时，`try` 之后仍是 `?T`。需要两步控制流时可以分成两句，分别写 `const maybe = try lookup();` 和 `const item = maybe orelse return null;`。空值返回会执行 `defer`，不会触发只在错误时运行的 `errdefer`。
- `if (node == null) node = find();` 保留条件、调用和写入位置。复杂的可写位置需要只求值一次时，先显式绑定地址。维持现有 `.?` 和 `.!` 的失败行为，不把它们改为提前返回。

### 条件和分类

```zig
if (offset not in start..end) return null;

return switch (kind) {
    .half, .b_float, .float, .double => true,
    else => false,
};
```

- 区间包含关系用 `in`，右开写 `start..end`，含上界写 `start..=end`。否定时用 `not in`。优先写正向条件，避免双重否定。
- 多个分支共享一个结果时用 `switch`。新增枚举成员必须逐个审查的场景，写全分支并省略 `else`。需要联合载荷时沿用分支捕获和 `where` 守卫。
- 少数简单条件保留 `and` / `or`。带副作用的调用不能从多次比较自动改成只求值一次的 `switch`。需要只读一次时先绑定 `const`。

### 查找和算术

| 想表达的意思 | 建议写法 | 读者能看出的区别 |
|---|---|---|
| 在一组数中查一个值 | `xs.contains(x)` | 查一个元素 |
| 在文本中找连续片段 | `text.contains(needle)` | 查子串，参数是字节切片 |
| 在源码里找独立的词 | `text.contains_word(word)` | 还要检查单词边界 |
| 运算可能溢出 | `#checked_add(a, b)`，显式处理返回值 | 溢出返回空值，调用者决定怎么办 |
| 明确需要回绕或饱和 | `a +% b`、`a +\| b` | 两种溢出策略保持可区分 |

对应实现见 [切片](../std/core/collections/slice.bsl) 和 [文本](../std/core/text/str.bsl)。`[]const u8` 既能装文本也能装原始字节，查单个字节时优先用明确以字节为单位的接口，不把它解释成 Unicode 字符。

## 3. 成员判断的语义

```zig
if (offset not in start..end) return null;
if (id not in allowed_ids) return error.denied;
if ("name" in text) use(text);
```

- `x not in xs` 和 `!(x in xs)` 一样。先取一次左操作数的值，再计算容器。区间先算下界，满足下界后才算上界。例如 `x` 是 5，`lower()` 把它改成 20 并返回 0，`x in lower()..10` 仍用 5 比较，得到 `true`。
- `x in xs` 沿用 `xs.contains(x)` 的方法选择和参数检查。普通切片查元素，字节切片优先查子串。不要把查找子串写成查单个字节。
- 不连写比较和成员判断。要表达两个条件就写 `a < b and b in 0..5`。有副作用的中间项先绑定。查询里的 `from … in` 保持原有语法。

### 与 Zig 0.17.1 的对照

对照本机 Zig 0.17.1 的 `doc/langref.html.in` 和[官方语言参考](https://ziglang.org/documentation/master/#Errors)。两门语言都可用 `E!?T` 表达三种结果。成功且有值、成功但为空都不会触发 `errdefer`。出现错误时，`try` 传播它，`catch` 允许就地处理。两门语言都拒绝对单独的 `?T` 使用 `try`，也拒绝 `_ = fallible();` 直接丢弃错误联合。只丢成功值写 `_ = try fallible();`。

```zig
const maybe = try find_user(id);
const user = maybe orelse return error.user_not_found;
```

这里把空值变成错误是调用者明确选择的策略，换成 `orelse return null` 就表示正常返回空值。Zig 的 `.?` 相当于 `orelse unreachable`。对错误联合可以写 `catch unreachable`，关闭安全检查时不能依赖它诊断失败。Basalt 保留可选链 `?.` 和各档都检查的 `.!`，不把强制解包和错误传播混为一谈。

## 4. 新语法的取舍

| 候选 | 本轮建议 | 理由 |
|---|---|---|
| `try ?T`、`or_return`、后缀 `?` 传播 | 排除 | 空值时的返回点和返回值应直接写出来 |
| `orelse=`、`??=` | 排除 | 保留 `if`，把条件、延迟调用与写入放在一起 |
| `x in .{ ... }` | 暂缓 | `.{ ... }` 已有上下文推导，常量组、容器和匹配分支的边界需要额外规则。优先用 `switch` |
| `is` 兼做匹配和捕获、链式比较 | 暂缓 | 现有分支已经能表达绑定范围和求值顺序 |
| `+? -? *?`、任意名字作中缀 | 排除 | 保留具名的检查运算，避免 `*?T` 指针类型冲突和不明确的优先级 |

整数除法的 `div_ceil`、`div_floor`、`div_trunc` 显式表明取整方向，`div_exact` 在无法精确表示商时返回 `null`，其他除法和 `is_multiple_of` 沿用除零检查。`has_any` 与 `has_all` 分别检查至少一位和全部位，空掩码前者为假、后者为真。整数的旋转、位计数和检查算术沿用内建语义，方法列表见 [syntax.md 第 8 节](syntax.md)。

## 5. 验收

先写独立的正反例，检查同一输入在编译期、Debug 和 Release 下的结果与调用次数。覆盖左侧变量被右侧修改、下界失败跳过上界、容器求值一次、普通方法与 `in` 的一致性、查询里的 `from … in` 和混合比较的错误位置。保留可选值、错误传播和清理测试。语言手册只登记已确定的行为。
