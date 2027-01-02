# basalt 入门

从一个能跑的文件讲到带测试、并发和 C 库的项目，按顺序看一遍大约半小时。每个例子都是完整的程序，CI 会编出来跑、核对打出来的字
（`tools/check/snippets.py`），照抄就能用。想查某个写法的细节看 [syntax.md](syntax.md)，标准库看 [std.md](std.md)。

会 Zig 的人大半都认得；从 C、Rust、TypeScript 来的，写成了那边的样子时编译器多半会直接说这里怎么写，带着能一键套用的改法。

## 1. 跑起来

```zig run
import std.io;

pub fn main() void {
    const name = "basalt";
    var n: u32 = 0;
    while (n < 3) { n += 1; }
    io.println($"hello from {name}, n = {n}");
}
```

```text
hello from basalt, n = 3
```

存成 `main.bsl`，`basalt run main.bsl`。不用建项目，也不用装别的编译器。

- `const` 不能改，`var` 能改；没改过的 `var`、没用到的名字都会提示。
- 字符串前面有 `$` 时，`{…}` 里是值，冒号后面是格式：`$"{x:.2}"`、`$"{n:04x}"`。
- 占几行的文字一行一个 `\\`，到行尾都是字、不用转义；有值的行写 `$\\`，两种能混着写（HTML、SQL 的模板就这么写）：
  ```zig
  const page =
      \\<style>body { margin: 0 }</style>
      $\\<h1>{title}</h1>
  ;
  ```
- 一个文件就是一个模块，`import std.io;` 以后用 `io.println`。同一个文件夹里别的文件的 `pub` 名字直接能用，不用 import。

## 2. 类型和数

整数有位数和符号：`u8`、`i32`、`u64`、`usize`……不同的类型不会悄悄互相转，丢精度的转换要写出来。

```zig run
import std.io;

pub fn main() void {
    const wide: i64 = 300;
    const small = #trunc(u8, wide); // 只留低 8 位
    const half = wide as f64 / 7; // as：值装得下的转换
    io.println($"{small} {half:.3}");
    const xs = [_]i32{ 4, 8, 15, 16, 23, 42 };
    var sum: i32 = 0;
    for x in xs { sum += x; }
    for x, i in xs, [0..) { if (x > 20) io.println($"xs[{i}] = {x}"); }
    io.println($"{xs.len} numbers, sum {sum}, middle {xs[2..4].len}");
}
```

```text
44 42.857
xs[4] = 23
xs[5] = 42
6 numbers, sum 108, middle 2
```

`[_]i32{…}` 是数组，长度是类型的一部分；`xs[2..4]` 是切片（指针加长度，类型 `[]const i32`），不拷贝。
越界、整数溢出在 debug 档停在那一行，并打出调用栈。

## 3. 结构体、枚举、联合

```zig run
import std.io;

const Shape = union(enum) {
    circle: f32,
    rect: struct { w: f32, h: f32 },
    empty,

    pub fn area(self: Shape) f32 {
        return switch (self) {
            .circle => |r| 3.14159 * r * r,
            .rect => |r| r.w * r.h,
            .empty => 0,
        };
    }
};

const Body = struct {
    shape: Shape,
    name: []const u8 = "unnamed", // 默认值

    pub fn grow(self: *Body, by: f32) void {
        switch (self.shape) {
            .circle => |*r| r.* *= by, // *r：改原来那份
            .rect => |*r| { r.w *= by; r.h *= by; },
            .empty => {},
        }
    }
};

pub fn main() void {
    var b = Body{ .shape = .{ .rect = .{ .w = 2, .h = 3 } } };
    b.grow(2);
    io.println($"{b.name}: {b.shape.area()}");
    const all = [_]Shape{ .{ .circle = 1 }, .empty, b.shape };
    var total: f32 = 0;
    for s in all { total += s.area(); }
    io.println($"total {total:.2}");
}
```

```text
unnamed: 24
total 27.14
```

`switch` 要把每一种都写到，少了一种是编译错误。类型从上下文看得出来时，名字可以省：`.empty`、`.{ .circle = 1 }`。

一串东西也能 `switch`：有几个、每个位置是什么一起配，`..` 是剩下的几个，拿出来的名字写在 `|.{ … }|` 里。

```zig run
import std.io;

fn say(words: []const []const u8) void {
    switch (words) {
        .{} => io.println("..."),
        .{ "add", _ } => |.{ _, what }| io.println($"adding {what}"),
        .{ "move", _, "to", _ } => |.{ _, what, _, place }| io.println($"{what} -> {place}"),
        .{ "say", .. } => |.{ _, rest }| io.println($"{rest.len} words"),
        else => io.println($"what is '{words[0]}'?"),
    }
}

pub fn main() void {
    say(&.{ "add", "milk" });
    say(&.{ "move", "chair", "to", "kitchen" });
    say(&.{ "say", "good", "morning" });
    say(&.{"dance"});
}
```

```text
adding milk
chair -> kitchen
2 words
what is 'dance'?
```

## 4. 没有值和出错

`?T` 是“可能没有”，`!T` 是“可能出错”。两样都不能忘了处理：不拆开就用不了里面的值。

```zig run
import std.io;
import std.core.fmt;

fn find(names: []const []const u8, want: []const u8) ?usize {
    for n, i in names, [0..) { if (n == want) return i; }
    return null;
}

fn port(text: []const u8) !u16 {
    const n = try fmt.parse_int(u32, text, 10); // 出错就交给调用方
    if (n > 65535) return error.too_big; // 错误不用声明，写了就有
    return n as u16;
}

pub fn main() void {
    const names = [_][]const u8{ "ada", "bob" };
    if (find(names[0..], "bob")) |i| io.println($"bob is {i}");
    const at = find(names[0..], "eve") ?? 99; // 没有就用后面的
    io.println($"eve is {at}");
    io.println($"{port("8080") catch 0}");
    for text in [_][]const u8{ "70000", "http" } {
        const p = port(text) catch |err| {
            io.println($"'{text}': {err}");
            continue;
        };
        io.println($"{p}");
    }
}
```

```text
bob is 1
eve is 99
8080
'70000': too_big
'http': invalid_number
```

判过空的变量后面直接当有值用。`main` 也可以写 `!void`：错误到了最外面会打出名字和一路是从哪几行交出来的。

## 5. 内存

没有垃圾回收，也没有藏起来的分配：要分配的函数收一个分配器，谁要的谁放，用 `defer` 写在旁边。

```zig run
import std.io;
import std.core.mem;
import std.core.collections.{List, HashMap};

pub fn main() !void {
    const a = mem.c_allocator();
    var words = List([]const u8).init(a);
    defer words.deinit(); // 离开这个块时做
    var it = "the quick fox and the lazy dog and the cat".split(" ");
    while (it.next()) |w| { words.push(w); }

    var count: HashMap([]const u8, u32) = .{};
    defer count.deinit(a);
    for w in words.items { count.get_or_put(a, w, 0).* += 1; }
    io.println($"{words.items.len} words, {count.len()} different, 'the' {count.get("the") ?? 0} times");

    // 一批一起放的：放进一个区里，最后整个放掉
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const upper = "basalt".to_upper_ascii(arena.allocator());
    io.println(upper);
}
```

```text
10 words, 7 different, 'the' 3 times
BASALT
```

`HashMap` 按键找最快，走一遍的次序不定；要按次序走、要“最近的那个”、要一段区间的用 `SortedMap`（`for e in m.range(from, to)`、`m.at_or_before(k)`）。

漏放了、把局部变量的地址交了出去，能看出来的在编译期就报；测试里漏放会让测试失败。

## 6. 泛型和接口

类型就是编译期的值，返回类型的函数就是泛型类型；`$T` 从实参推。接口按“有没有这些方法”算满足，不用声明。

```zig run
import std.io;

pub fn Pair(A: type, B: type) type {
    return struct {
        first: A,
        second: B,

        pub fn swap(self: *const Self) Pair(B, A) {
            return .{ .first = self.second, .second = self.first };
        }
    };
}

fn largest(xs: []const $T) T {
    var best = xs[0];
    for x in xs { if (x > best) best = x; }
    return best;
}

const Speaker = interface {
    fn say(self: *const Self) []const u8;
};

const Dog = struct {
    pub fn say(_: *const Dog) []const u8 { return "woof"; }
};

const Robot = struct {
    id: u32,

    pub fn say(self: *const Robot) []const u8 { return if (self.id == 0) "boot" else "beep"; }
};

pub fn main() void {
    const p = Pair(i32, bool){ .first = 7, .second = true };
    io.println($"{p.swap().first} {largest(&[_]f64{ 1.5, 9.25, 3 })}");
    const dog = Dog{};
    const robot = Robot{ .id = 3 };
    const all = [_]Speaker{ &dog as Speaker, &robot as Speaker }; // 接口的值：指针加一张方法表
    for s in all { io.println(s.say()); }
}
```

```text
true 9.25
woof
beep
```

## 7. 回调和顺序

函数当值写成 `|x| => …`，花括号里可以写几句。抓外面的变量不分配内存。

```zig run
import std.io;
import std.core.seq;

fn times(n: u32, f: Fn(u32) void) void {
    for i in [0..n) { f(i); }
}

pub fn main() void {
    var total: u32 = 0;
    times(4, |i| => { total += i * i; });
    io.println($"{total}");
    const xs = [_]i32{ 5, 2, 8, 1 };
    const evens = seq.items(xs[0..]).filter(|x| => x % 2 == 0).map(|x| => x * 10);
    for x in evens { io.println($"{x}"); }
    io.println($"{seq.items(xs[0..]).filter(|x| => x > 1).sum()}");
}
```

```text
14
20
80
15
```

`seq` 的一节节是惰性的：不分配，release 档合成一个循环。

## 8. 测试

测试写在代码旁边，`basalt test` 跑，每条一个线程；`basalt build` 时不进产物。

```zig test
fn clamp(x: i32, lo: i32, hi: i32) i32 {
    return if (x < lo) lo else if (x > hi) hi else x;
}

fn half(x: i32) !i32 {
    if (x % 2 != 0) return error.odd;
    return x / 2;
}

test "clamp 不出两头" {
    try #expect(clamp(5, 0, 3) == 3 and clamp(-1, 0, 3) == 0);
}

test "一行一组" for .{ x, want } in [_].{ i32, i32 }{ .{ 4, 2 }, .{ 10, 5 } } {
    try #expect(half(x).! == want);
}

test "奇数是错" {
    try #expect_error(error.odd, half(3));
}
```

`#expect` 失败时把两边的值都打出来。还有基准（`bench "…"`）和模糊测试（`fuzz "…"`）。

## 9. 并发

线程、任务池和协程都在标准库里，函数不分同步和异步。

```zig run
import std.io;
import std.core.co;
import std.core.mem;
import std.thread;
import std.thread.tasks;

fn count_to(y: *co.Yielder(u32), n: u32) !void {
    for i in [0..n) { try y.put(i * i); } // 交出一个值，停在这里等下次来取
}

pub fn main() !void {
    const a = mem.c_allocator();
    var t = try thread.spawn(a, .{}, |x: u32| => x * 2, .{21 as u32});
    io.println($"thread: {t.join()}");

    var pool = try tasks.Pool.init(a, .{});
    defer pool.deinit();
    const xs = mem.alloc(a, u64, 100_000);
    defer mem.free(a, xs);
    tasks.parallel_for(pool, xs.len, .{}, |r| => { // 几个核一起，每个拿一段
        for i in [r.start..r.end) { xs[i] = i; }
    });
    var sum: u64 = 0;
    for x in xs { sum += x; }
    io.println($"pool: {sum}");

    for x in co.generator(u32, .{}, count_to, .{4 as u32}) { io.print($"{x} "); }
    io.println("");
}
```

```text
thread: 42
pool: 4999950000
0 1 4 9
```

等网络、等文件的函数显式收一个 `Io`：同一段代码在事件循环上跑就是让出协程，在普通线程上跑就是阻塞。见 [std.md](std.md) 第 3 节。

## 10. 用 C 的库

要用哪个库，在 `package.jsonc` 里给它的头文件起个名字，然后照普通的模块 import，不用写绑定：

```jsonc
"c": { "sources": ["vendor/sqlite3.c"], "modules": { "sqlite": { "headers": ["sqlite3.h"], "strip_prefix": ["sqlite3_"] } } }
```

只要一两个函数时，自己写一行声明也行：

```zig run
import std.io;

extern fn strlen(s: [*:0]const u8) usize;

pub fn main() void { io.println($"{strlen("hello")}"); }
```

```text
5
```

反过来，`export fn` 的函数 C 能直接调。`basalt build shapes.bsl --shared` 编成动态库（`--static` 是静态库），旁边放一份 `shapes.h`：

```zig check
import std.core.mem;
import std.core.collections.{List};

pub const Point = struct { x: f64, y: f64 };
pub const Path = struct { points: List(Point) }; // C 那边只拿着指针：typedef struct Path Path;

/// 新的一条
export fn path_new() ?*Path {
    const p = mem.create(mem.c_allocator(), Path);
    p.* = .{ .points = .init(mem.c_allocator()) };
    return p;
}

export fn path_add(p: *Path, at: *const Point) void { p.points.push(at.*); }

export fn path_free(p: *Path) void {
    p.points.deinit();
    mem.destroy(mem.c_allocator(), p);
}
```

## 11. 编译期

同样的代码在编译期也能跑：`comptime` 的块、数组的长度、生成类型。

```zig run
import std.io;

fn table(comptime n: usize) [n]u32 {
    var out: [n]u32 = undefined;
    for *x, i in &out, [0..) { x.* = (i * i) as u32; }
    return out;
}

const squares = comptime table(6); // 编译时算好，产物里只有结果

const Point = struct { x: i32, y: i32 };

pub fn main() void {
    io.println($"{squares[5]}");
    const p = Point{ .x = 3, .y = 4 };
    for f in #fields(Point) { io.println($"{f.name} = {#field(p, f.name)}"); }
}
```

```text
25
x = 3
y = 4
```

## 12. 一个网页服务

一行开起来，一个连接一个协程，每个请求叫一次处理函数。客户端的 JSON 写错时回 400，说是哪个字段；处理函数抛出别的错误回 500、记一行：

```zig check
import std.core.mem;
import std.core.collections.{List};
import std.io;
import std.http;

const Note = struct { id: u32, text: []const u8 };

const App = struct {
    a: mem.Allocator,
    notes: List(Note),
    next: u32 = 1,
};

fn handle(app: *App, req: *http.Request) !void {
    switch (req.path()) {
        "/notes" => switch (req.method()) {
            .get => try req.respond_json(200, app.notes.items),
            .post => {
                const input = try req.read_json(struct { text: []const u8 }, app.a); // 要留下来：字放到 app.a 里
                app.notes.push(.{ .id = app.next, .text = input.text });
                app.next += 1;
                try req.respond_json(201, app.notes.items[^1]);
            },
            else => try req.respond_text(405, "method not allowed"),
        },
        else => try req.respond_text(404, "not found"),
    }
}

pub fn main() !void {
    const a = mem.c_allocator();
    var app = App{ .a, .notes = List(Note).init(a) };
    defer app.notes.deinit();
    try http.serve(.{ .port = 8080, .stop = .asked, .on_listen = |p| => io.println($"http://localhost:{p}") }, |req| => handle(&app, req));
}
```

```powershell
curl -X POST -d '{"text":"买菜"}' http://127.0.0.1:8080/notes     # {"id":1,"text":"买菜"}
curl -X POST -d '{"txt":1}' http://127.0.0.1:8080/notes           # bad JSON: missing_field at $.text (line 1, column 10)
```

只在这个请求里用的东西从 `req.arena` 要，处理完一起收回：`fmt.alloc_print(req.arena, …)`；`req.read_json(T)` 不给分配器就放在那里。
路径里带着编号的：`if (req.matches(.delete, "/notes/:id")) |p| { const id = p.int("id", u32) ?? return req.respond_text(400, "…"); … }`，
查询用 `req.query("q")`、`req.query_int("page", u32) ?? 1`，几个一起读 `try req.read_query(struct { page: u32 = 1, sort: Sort = .new })`，问号后面一整串是 `req.query_text()`。
网页的表单 `try req.read_form(struct { name: []const u8, photo: ?http.Upload })`；cookie `req.cookie("session")`、`req.set_cookie(.{ … })`，跳转 `req.redirect("/")`。

测它：`http.with_server` 真的开一个（端口系统挑）、当客户端问它，跑完就停：

```zig test
import std.core.testing;
import std.http;

fn hello(req: *http.Request) !void {
    const p = req.matches(.get, "/hello/:name") ?? return req.respond_text(404, "not found");
    try req.respond_text(200, req.text($"hello {p["name"]}"));
}

test "问一声好，中文名字也行" {
    try http.with_server(testing.allocator(), hello, |s| => {
        try #expect(try s.get("/hello/ann") == "hello ann" and try s.get("/hello/%E5%B0%8F%E6%98%8E") == "hello 小明");
        const r = try s.ask(.get, "/nope");
        try #expect(r.status == 404 and r.text == "not found"); // 发正文：s.ask(.post, "/notes", "{…}")
    });
}
```

存进数据库用 [basalt-query](https://github.com/kenconnet666/basalt-query)（SQLite、PostgreSQL、MySQL）。

### 编到网页里

`--target=wasm32-none` 编出 `.wasm` 和旁边一份载它的 `.js`。`export fn` 是页面能调的，`extern fn` 是页面给的；有 `main` 的载入时先跑一遍，
`io.println`、panic 进控制台，`heap.gpa()`、容器、JSON、时间照常用（文件、线程、套接字没有，调了报 `unsupported`）：

```zig check
import std.core.mem;
import std.heap;

extern fn now_ms() f64;

var pixels: []u32 = &.{};

export fn setup(w: u32, h: u32) [*]u32 {
    pixels = mem.alloc(heap.gpa(), u32, (w * h) as usize);
    return pixels.ptr;
}

export fn draw() void {
    const t = now_ms() / 1000;
    for *p, i in pixels, [0..) { p.* = 0xff00_0000 | ((#sin(i as f64 * 0.001 + t) + 1) * 127) as u32; }
}
```

```js
import { load } from "./main.js";
const wave = await load({ now_ms: () => performance.now() });
const at = wave.setup(640, 480);
const frame = () => {
  wave.draw();
  canvas.putImageData(new ImageData(wave.view(Uint8ClampedArray, at, 640 * 480 * 4), 640, 480), 0, 0);
  requestAnimationFrame(frame);
};
frame();
```

`--release` 编出来的不带调试信息（在旁边的 `.debug.wasm`，Chrome 的开发者工具自己会去找），上面这个二十几 KB。

## 13. 一个项目

```powershell
basalt init hello        # package.jsonc、main.bsl、.gitignore
basalt run hello
basalt test hello
basalt add <地址>         # 下一个包，哈希记进 package.jsonc；本机的写文件夹：basalt add ../lru
basalt build hello --release -o hello.exe
```

### 读命令行

命令行读成一个结构体：字段就是选项，类型管怎么读，默认值管能不能不写，`///` 的话是 `--help` 里的。

```zig run
import std.io;
import std.io.process.cli;

const Args = struct {
    pub const about = "greet people";

    /// how many times
    times: u32 = 2,
    /// put a '!' at the end
    @cli.Short('l')
    loud: bool = false,
    /// who to greet
    names: []const []const u8,
};

pub fn main() void {
    const args = cli.parse(Args);
    const names = if (args.names.len > 0) args.names else &.{"world"};
    for _ in [0..args.times) {
        for name in names { io.println($"hello {name}{if (args.loud) "!" else ""}"); }
    }
}
```

```text
hello world
hello world
```

`hello -l --times 1 ann bob` 打出 `hello ann!`、`hello bob!`；`--help` 照结构体写出用法，写错了的选项说像哪个、退出码是 2。
没有默认值的字段按位置给（最后一个是切片的收下剩的）；子命令写成 `union(enum)`，一个变体一个命令。

平时用得上的：

| 想做的 | 命令 |
|---|---|
| 边改边看：存盘就把改了的函数换进正在跑的程序 | `basalt run main.bsl --hot` |
| 查一遍不生成 | `basalt check` |
| 排版、套用能自动改的 | `basalt fmt`、`basalt fix` |
| 断点调试（也能调 release 的、能走进 C 代码） | `basalt debug main.bsl`，或者编辑器里按 F5 |
| 时间花在哪、谁占着内存 | `basalt profile --run 程序`、`basalt heap 进程号` |
| 有什么分配了没放 | `basalt run --leaks main.bsl` |
| 卡住了看看停在哪 | `basalt stacks 进程号` |
| 给正在跑的程序下断点、单步 | `basalt debug 进程号`（退出以后它接着跑） |
| 产物里谁占多大 | `basalt size 程序` |
| 一条错误是什么意思 | `basalt explain S021` |

VS Code 和 JetBrains 的插件在 `editors/`。给代理（MCP）用的工具是 `basalt mcp`。
