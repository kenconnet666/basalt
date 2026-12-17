# 空值、错误和清理

用户 2026-12-16 定的写法。**还没实现**：编译器和现有源码仍是 [syntax.md](syntax.md) 第 9、10 节那一套，实现时按这里改写那两节，这篇随之并进去。进度记在 [plan.md](plan.md)。

## 1. 用户定的

**空值**

- 可空类型写 `?T`。
- 可选链 `?.` 保留。
- `a ?? b`：`a` 没有值时取 `b`。`b` 可以是值，也可以是离开语句（`return`、`break`、`continue`）。（用户 2026-12-16 看过实际迁移后定，取代“删掉后备值”的决定。）
- 删掉 `orelse` 这个词和 `.?`（已删），改用 `??` 和 `.!`。
- 可空值的 `|v|` 捕获保留：`if (find(id)) |v|`、`while (it.next()) |x|`（用户 2026-12-16 看过对照代码后定，取代“删掉捕获”）。判空后缩小类型和 `is T name` 照样可用。
- 判空缩小对 `const`、形参和 `var` 都生效，`and`、`or` 两边也算。`var` 赋了可能为空的值以后失效；对它取过地址、闭包里给它赋值、或经闭包读外层的 `var`，不缩小。字段不缩小。

**错误**（照 Zig：错误是返回值，调用处写明怎么办）

- 错误写 `error.名字`，随写随有，不用声明；`return error.not_found;` 报错。没有 `throw`，错误不带数据（用户 2026-12-16 定，取代“普通枚举、任何类型都能抛”）。
- 返回类型写 `!T`，错误种类由编译器推断，不在签名里列。
- 又可能出错又可能没有值写 `!?T`（先 `try`，再 `??`）；`?!T` 编译报错。
- `try f()` 把错误传给上层，`catch |e|` 就地处理。漏处理编译报错。
- `catch` 不给后备值。需要成功值时分支必须离开（`return`、`break`、`continue`）；`!void` 的调用没有值要给，记下错误后可以接着往下走。要换一个值时对整个结果写 `switch`。
- 删掉 `E!T`、`T | !E`、`error{…}`。`anyerror` 保留，当“一个错误值”的类型用（字段、参数；用户 2026-12-16 定）。
- 要能指出错误层层经过的调用位置。

**清理和停止**

- `defer` / `errdefer`（照 Zig），不要 `finally`，也不要 `try (… using …)`。
- `.!` 保留，失败时结束程序（panic），不能接住；要能接住的失败返回错误。

取舍标准是语法优雅，不是字数少。

```zig
fn load(a: mem.Allocator, path: []const u8) !Model {
    var m = try Model.init(a);
    errdefer m.deinit(a);          // 出错离开才释放，成功则交给调用方
    if (path.len == 0) return error.not_found;
    try m.read(path);
    return m;
}

fn start(a: mem.Allocator, path: []const u8) !void {
    var m = load(a, path) catch |e| switch (e) {
        error.not_found => { report(path); return; },
        else => return e,
    };
    defer m.deinit(a);
    run(&m);
}
```

## 2. 自己定的做法（实现时照这个，发现不合适再提）

- `defer` 在离开所在块时执行，顺序与声明相反；里面不许 `return`、`break`。
- `.!` 用在 `?T` 上，Debug 和 Release 都检查。
- 错误返回追踪沿用现有做法（Debug 记录），跨协程和线程在 `await`、`join` 处接着记。

## 3. 推断不了和跨边界的情况（用户 2026-12-16 定）

- 函数指针、接口方法、递归函数推断不了错误种类：这些位置的 `!T` 表示任意错误，对它 `switch` 必须有 `else`；签名里没法列出种类。
- 泛型回调：按每个实例推断回调抛的种类，源码里不用写。
- 导出给 C 的函数（`export fn`）不能返回错误，编译报错；函数里自己 `catch`，转成返回码或出参。
- 任务池不在任务边界拦 panic，整个进程结束；要能接住的失败返回错误。
