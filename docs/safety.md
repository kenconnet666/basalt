# 内存安全：资源照 Zig、明显的地址逃逸、资源的几条检查（第十四批）

## 0. 用户定的（2026-12-11、12-13）

资源（类型有 `deinit`）照 Zig 写 `var` + `defer` / `errdefer`，编译器不跟踪谁拥有它（第 1 节）；明显会悬空的地址是编译错误（第 2 节）；
几条帮着查漏放、重复放的警告（第 3 节）。静态的所有权（不可复制的类型、参数的借用 / 拿走）不做（用户 2026-12-13 定）。
不变的：没有 `unsafe`、容器照旧每次传分配器、越界和溢出照旧（debug 档查、release 档的溢出是非法行为）、调 C 照旧。
12-08 定的“显式的行为、看代码能猜出转成的 C、编译快”照旧。

## 1. 资源照 Zig

```zig
fn finish(a: mem.Allocator) anyerror!List(u8) {
    var conn = Conn.open(a) catch |err| return err;
    defer conn.sock.deinit();      // 只交出 buf：剩下的字段自己放
    conn.flush() catch |err| return err;
    return conn.buf;
}

fn load(a: mem.Allocator, path: []const u8) anyerror!Model {
    var m = Model.init(a) catch |err| return err;
    errdefer m.deinit(a);          // 造好再交出去：只在出错时放
    m.read(path) catch |err| return err;
    return m;
}
```

- 新拿到的资源（调用的返回值、字面量、按值传进来的参数）由这个函数放：紧跟着声明写 `defer x.deinit(…)`；要交给调用方的用 `errdefer`。
- 交出去就是按值给出去（返回、当实参、放进容器、`var b = a;`），之后由拿到的那边放；编译器不跟踪（没有 move 检查），只在第 3 节那几种明显的写法上提醒。
- 写法、等价的 C 在 syntax.md 第 10.1 节。

## 2. 地址逃逸检查（只报明显会悬空的）

### 2.1 报的（错误 S031）

局部的东西的地址，函数返回以后就没了。下面这些**一定**会悬空，报错：

| 写法 | 例子 |
|---|---|
| 返回局部变量 / 按值传的参数的地址 | `return &x;`、`return &x.field;`、`return &arr[i];` |
| 返回局部数组的切片 | `var buf: [64]u8 = …; return buf[0..n];` |
| 返回含这些的值 | `return .{ .p = &x };`、`return &x as I;`（接口值借了 `x`） |
| 返回捕获了局部变量的 lambda（`Fn`） | `return \|v\| v + x;`（捕获的是 `x` 的地址；要存下来用 `#fn_box`） |
| 存进全局变量（或者全局变量的字段、元素） | `cache = &x;`、`registry.items[0] = &x;` |
| 存进经指针参数能到的地方（调用方的内存，比这个函数活得久） | `out.* = &x;`、`self.last = buf[0..n];`、`p.next = &node;` |
| 上面的经过一个局部变量转一手 | `const p = &x; return p;` |

“局部的东西”：局部变量、按值传的参数、它们的字段和元素、局部数组。全局变量、字符串字面量、从分配器拿到的、经指针参数指着的都不算。

### 2.2 不报的（不算“明显”）

- 交给函数（不知道它会不会存下来）：`register(&x)`。
- 存进局部的结构体、容器以后再返回那个容器（要跟着容器走，不算明显）。
- 经过分支才可能悬空的：`var p = &heap; if (c) p = &x; … return p;` 报（有一条路一定悬空）；反过来最后一次赋值不是局部地址的不报。
- 协程、线程里借用外面的局部变量（要按生命周期推，不做）。

### 2.3 实现

检查器在 `return` 和赋值语句上看值是不是“指向局部”（`&局部`、局部数组的切片、含这些的结构体 / 元组 / 接口值、捕获局部的 lambda、
初值或最后一次赋值是这些的局部变量）、目标是不是返回值 / 全局 / 经指针参数能到的地方。只看这个函数，按语句的先后，不跨函数。

## 3. 资源的几条检查

| 编号 | 级别 | 什么时候 | 改法 |
|---|---|---|---|
| S022 | 错误 | `defer x.deinit(…)` 还活着就 `return x`：调用方拿到放掉了的 | 能返回错误的函数一键改成 `errdefer`；不能的去掉 `defer` |
| S106 | 警告 | 新拿到的资源没放也没交出去（从别处复制来的不算，归 S112） | 紧跟着声明加 `defer x.deinit(…)` |
| S110 | 警告 | 声明和释放（隔着几句的 `defer`、手动的 `x.deinit(…)`）之间有会跳过它的 `return`：漏放 | 中间没别的 `defer` 时一键把 `defer` 挪到声明后面 |
| S111 | 弱警告 | `defer x.deinit(…)` 隔着几句才写（还没漏） | 同上 |
| S112 | 警告 | 从字段、元素、`*p`、联合的载荷、全局变量里按值复制出资源：还归原处管，放了就放两次 | 用指针，或者 `clone`；要拿走用 `mem.replace(&x.field, .{})`（原处换成新的） |
| S113 | 警告 | `_ = f();`、不接返回值：丢掉了新拿到的资源 | 接住、放掉 |

- 整个交出去过（按值当实参、赋给别的、返回）的变量不提示 S110 / S111：放不放由拿到的那边管。
- 弱警告：LSP 里是 Hint（编辑器淡淡地标出来，JetBrains 的 weak warning），命令行默认不显示（`--hints` 才显示），不算警告的个数，`--deny-warnings` 不管它；
  `package.jsonc` 的 `"warnings"` 照样能按种类开关（这几条警告的种类都是 `deinit`）。
- std 跟着做的：容器的 `get` 遇到有 `deinit` 的元素是编译错误（用 `get_ptr`）；锁有不要守卫的 `lock_raw` / `read_raw` / `write_raw`，和 `unlock` 配对（C 的钩子用）。

## 4. 讨论过、不做的（2026-12-11 的结论）

| 想法 | 结论 | 理由 |
|---|---|---|
| `unsafe`、原始指针和 C 默认 `unsafe` | 不做 | 照旧无缝调 C |
| 容器存分配器 | 不做 | 照旧每次传（std 用户 2026-12-09 定稿的写法） |
| 越界、联合标签在 release 档也查 | 不做 | 照旧 debug 档查 |
| release 档的溢出回绕 / 也查 | 不做 | 照旧 `nsw`（用户 2026-12-11 选的） |
| 数据竞争的编译期检查 | 不做 | 照旧靠 `--sanitize=thread` |

## 5. 落地（第十四批）

1. 地址逃逸检查 S031；用例 `sema/escape`（第 2.1 节每一行一个，第 2.2 节的不报也有）。做了。
2. 去掉 `scope`：std 和用例里的 `scope` 换成 `var` + 紧跟着的 `defer`。做了。
3. 第 3 节的检查（含弱警告这一级：`Severity::hint`、LSP 的 Hint、命令行的 `--hints`）、`basalt explain` 的条目、std 的 `get` 和 `lock_raw`；用例 `sema/resource`。做了。
