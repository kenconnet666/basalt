# 运算符盘点与简写提案

2026-12-15 用户要求研究能简化代码的运算符，冲突时可以考虑带字母的关键字。**第 2 节起为候选方案，尚未纳入语法**。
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

还有按语法位置识别的词，如 `in`、`where`、`from`、`select`、`operator`、`test`、`bench`、`fuzz`。首批建议沿用这种做法，避免影响已有的函数名、字段名和 C 导入名。

二元运算从松到紧如下。除 `<|` 和 `**` 右结合外，一般按左结合处理；比较不支持连写。`in` 由解析器在表达式位置单独识别。下表最后一列必须有类型定义或显式导入才有语义。

| 层级 | 有内建语义 | 可定义的额外符号 |
|---|---|---|
| 管道 | `\|>` | `<\|` |
| 逻辑或 | `or` | — |
| 逻辑与 | `and` | — |
| 比较和成员 | `== != < <= > >= in` | `≈ ≡ ∈ ∉ ⊂ ⊆ ⊃ ⊇` |
| 位运算、缺省、错误处理 | `& ^ \| orelse catch` | `<\|> ~>` |
| 移位 | `<< >> <<\|` | — |
| 加减和拼接 | `+ - +% -% +\| -\| ++` | `<> <+> ⊕ ∪` |
| 乘除余 | `* / % *% *\|` | `<*> ⊗ ⊙ × ⋅ ∩` |
| 幂 | `**`（也可为其他类型定义） | — |
| 组合 | — | `∘` |

- **前后缀**。`- -% ! ~ &`、`try await comptime`；`as T` 转换；`x.*` 解引用，`x.?` 取可选载荷，`x.!` 在错误时停，`x?.field` 做可选链。`?T` 和 `E!T` 属于类型语法。`||` 用于空参数捕获，布尔短路写 `and` / `or`。
- **下标与区间**。`a[i]`、`g[x,y]`、`a[lo..hi]`、`a[^1]`、`a[lo..^2]`。`..` 不含上界，`..=` 含上界，用于循环和成员判断；切片不收闭区间。`p ± n` 只允许多元素指针按元素偏移。
- **赋值语句**。`=`、`+= -= *= /= %=`、`+%= -%= *%=`、`+|= -|= *|=`、`&= |= ^= <<= >>= <<|=`。没有自增、自减或幂赋值。`++` 只拼编译期已知的字符串或数组。
- **修饰语义**。算术后的 `%` 指回绕，`|` 指饱和；检查失败返回可选值的写法已有 `#checked_add`、`#checked_sub`、`#checked_mul`。`x &~ y` 今天就能解析成 `x & (~y)`，不需要专门的记号。
- **重载边界**。类型内可定义普通算术、比较、位运算、普通移位及其普通复合赋值、一元负号与位反、`[]`、`[..]`。`|>`、短路逻辑和普通赋值不可重载。不能把任意英文方法自动当中缀函数。`∈` 和 `∉` 是扩展符号，没有内建成员语义。点积、叉积、外积和近似相等要显式导入相应的 std 运算符。

## 2. 哪些代码值得简化

在调研时的 `selfhost`、`std`、`engine` 工作区源码中初筛，排除生成的 `lang_docs.bsl` 和新增的 `rapid.bsl`。下表按正则匹配计数，包括测试片段，不是经过类型检查的可自动改写数量；一次长链也可能有多个匹配。

| 形态 | 匹配数 | 例子 |
|---|---:|---|
| 同一名字或字段连续与标签相等，`or` 连接 | 217 | `selfhost/codegen/cabi.bsl` 判断浮点类别 |
| 同一名字或字段连续与标签不等，`and` 连接 | 36 | `selfhost/ide/dap.bsl` 判断 JSON 值种类 |
| 同一值与多个字符比较 | 64 | `engine/core/svg_path.bsl` 识别空白 |
| `orelse return null;` | 227 | `engine/core/svg_path.bsl` 连读坐标 |
| `orelse return;` | 172 | `engine/text/sum_tree.bsl` 缺节点时结束 |
| `!容器.contains(值)` | 48 | `selfhost/cinterop/cimport.bsl` 去重 |
| `if (x == null) x = …` | 15 | `selfhost/ide/queries.bsl` 查找后备节点 |
| 向上整除的 `(n + d - 1) / d` 形态 | 9 | `engine/text/sum_tree.bsl` 算叶节点数 |

## 3. 建议先做成员判断

```zig
// 现写法
return k == .half or k == .b_float or k == .float or k == .double;
if (pair.value != .string and pair.value != .nil) { … }

// 候选
return k in .{ .half, .b_float, .float, .double };
if (pair.value not in .{ .string, .nil }) { … }
if (offset not in start..end) return null;
```

1. **先补齐现有 `in`。** 实测 `[]const u32` 的 `xs.contains(x)` 可以检查，`x in xs` 报 S012。原因是 `in_expr` 只在有名字的类型上找 `contains`，普通方法还会找内建类型的 std 方法。复用同一套解析和类型检查，数组按只读切片看待。`[]const u8` 上子串与单字节查找分开验证，避免把字符串搜索意外改成逐字节比较。
2. **`x in .{…}`**。建议先只收编译期常量的整数、字符、枚举及联合标签，用左操作数的类型推导每一项。只读一次左操作数，不分配容器，按短路比较或 switch 降低。禁止空组，重复项定位到第二处；动态元素、带副作用的重载和需要绑定载荷的模式留给显式判断或 switch。`.{…}` 在其他位置仍是原来的字面量。
3. **`x not in y`**。建议 `not` 只在完整左操作数之后且下一个词为 `in` 时作为上下文关键字，不能跨语句换行。复用成员判断再取反，优先级和链式比较限制相同。现有 `!(x in y)` 继续可写。避免 `!in` 与现有 `E!T` 抢解析位置，也不抢占用户定义的 `∉`。

先把 `in` 与比较运算连写的诊断做成双向一致的测试。当前 `a < b in 0..5` 会落入类型检查才报错。还应验证左值、上下界和容器表达式各自的求值顺序，尤其是调用会修改左边变量的情形。自动改写只处理静态证明等价且没有副作用的表达式。

## 4. 第二批候选

```zig
// 候选，read() 返回 ?T，外围函数返回 ?U
const x = try read();        // 现写法为 const x = read() orelse return null;
node orelse= find();         // 现写法为 if (node == null) node = find();
const n = count.div_ceil(leaf_cap); // 建议进 std
```

- **可选值向上传递**。优先比较 `const x = try read();` 和 `const x = read() or_return;`。建议先评估复用 `try`：操作数为 `?T` 且函数返回 `?U` 时，空值等价于 `return null`，`defer` 正常执行，不能触发错误专用的 `errdefer`。已有 `try E!T` 只传播错误，`E!?T` 只解一层。暂不把空值隐式转成错误或 void。若要求读者看代码就区分两种传播，可改选后缀 `or_return`，不同时引入两种。现阶段 `try ?T` 不是可选值传播写法。
- **仅为空时赋值**。`node orelse= find();` 与 `node ??= find();` 二选一。前者和现有 `orelse` 一致，后者便于熟悉 C# 的人辨认。只允许可写的可选位置，位置只算一次，非空不执行右侧，语句无返回值。需要验证右侧是同类型可选值或载荷、下标副作用和 volatile 读写。出现量较低，先留作备选。
- **能用标准库表达的先做方法**。`count.div_ceil(leaf_cap)` 可用无符号商与余数实现，避免 `count + leaf_cap - 1` 的中间溢出；零除沿用现有规则。有符号数的向上、向下、截断语义要分开。限制范围已经有 `x.clamp(lo, hi)`，位标志已经支持 `m.ctrl`。需要比较多个标志时，`has_any` 与 `has_all` 比单独的 `has` 清楚。

## 5. 不建议现在增加

- `+? -? *?`。`*?T` 已是常见指针类型组合，初筛匹配 86 处。保留 `#checked_*`；若仍嫌长，先考虑整数方法。`//` 已用于行注释。
- `if (value is .some) |payload|`。只有同时解包时才有明显收益。先保留 `switch` 的捕获和守卫，避免为单纯的标签比较增添第二套写法。
- `a < b < c`。常见区间判断已有 `b in lo..hi`；比较重载可能返回 DSL 表达式，连写会引入额外的组合语义。
- 任意名字作中缀、动态定义优先级、隐式分配的运行时拼接、`operator()` 和 `operator=`。仍沿用 [现有决定](syntax.md)，需要改变时单独讨论。

## 6. 实现前的验收清单

用同一批正反例校验解析、类型检查、编译期求值、Debug / Release、诊断位置、格式化幂等性、LSP、VS Code 和 JetBrains 高亮。比较新旧编译器对已有源码的语法树。先让种子支持新写法，再在自举编译器和 std 里使用。获批后在语法手册登记正写法与冲突边界。

### 参考

- [Kotlin 的成员判断和区间](https://kotlinlang.org/docs/ranges.html)、[中缀调用](https://kotlinlang.org/docs/functions.html#infix-notation)用于比较关键字和优先级；Basalt 仍保持固定优先级。
- [Rust 的传播运算](https://doc.rust-lang.org/reference/expressions/operator-expr.html#the-try-propagation-operator)和 [Odin 的 or_return](https://odin-lang.org/docs/overview/#or_return-operator)用于比较空值提前返回；不照搬多返回值或隐式转换。
- [C# 的空值合并赋值](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/null-coalescing-operator)用于核对左值与延迟求值；[Python 比较语义](https://docs.python.org/3/reference/expressions.html#comparisons)用于比较连写时的求值次数。
