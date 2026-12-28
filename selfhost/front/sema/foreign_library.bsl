//*
照别的语言的标准库写的调用：strconv.Atoi(s)、strings.Split(s, ",")、os.path.join(a, b)、JSON.parse(text)。
这里没有那个模块，做同一件事的写法不一样：说整句怎么写，实参够的话带改法。一条一行，加一条只加一行。
*//

import std.core.fmt;
import std.core.collections.{List};
import std.core.text.ascii;
import basalt.syntax.ast;
import .body.{Body, rep, fix};
import .exprs.{n_text};
import .resolve.{module_named};
import .calls.{mem_allocator};
import .foreign_calls.{visible_allocator};

/// ours 里 $0、$1 是照写的第几个实参，$a 是手边的分配器（没有的写 a），会失败的带着 try（前面已经写了 try 的不再添）；from 是要 import 的，空的是不用
const Call = struct { names: []const []const u8, ours: []const u8, from: []const u8 = "" };
const calls = [_]Call{
    // 数字和文字
    .{ .names = &.{"strconv.Atoi"}, .ours = "try fmt.parse_int(i32, $0)", .from = "std.core.fmt" },
    .{
        .names = &.{ "strconv.ParseInt", "strconv.ParseUint" },
        .ours = "try fmt.parse_int(i64, $0, $1)",
        .from = "std.core.fmt"
    },
    .{ .names = &.{"strconv.ParseFloat"}, .ours = "try fmt.parse_float(f64, $0)", .from = "std.core.fmt" },
    .{
        .names = &.{ "strconv.Itoa", "strconv.FormatInt", "Integer.toString" },
        .ours = "fmt.alloc_print($a, $\"{$0}\")",
        .from = "std.core.fmt"
    },
    .{ .names = &.{"strings.Split"}, .ours = "$0.split($1)" },
    .{ .names = &.{"strings.Fields"}, .ours = "$0.split_whitespace()" },
    .{ .names = &.{"strings.Contains"}, .ours = "$0.contains($1)" },
    .{ .names = &.{"strings.HasPrefix"}, .ours = "$0.starts_with($1)" },
    .{ .names = &.{"strings.HasSuffix"}, .ours = "$0.ends_with($1)" },
    .{ .names = &.{"strings.TrimPrefix"}, .ours = "$0.strip_prefix($1) ?? $0" },
    .{ .names = &.{"strings.TrimSuffix"}, .ours = "$0.strip_suffix($1) ?? $0" },
    .{ .names = &.{"strings.TrimSpace"}, .ours = "$0.trim()" },
    .{ .names = &.{"strings.Trim"}, .ours = "$0.trim_chars($1)" },
    .{ .names = &.{"strings.Index"}, .ours = "$0.index_of($1)" },
    .{ .names = &.{"strings.LastIndex"}, .ours = "$0.last_index_of($1)" },
    .{ .names = &.{"strings.Count"}, .ours = "$0.count($1)" },
    .{ .names = &.{"strings.ReplaceAll"}, .ours = "$0.replace($a, $1, $2)" },
    .{ .names = &.{"strings.Repeat"}, .ours = "$0.repeat($a, $1)" },
    .{ .names = &.{"strings.ToLower"}, .ours = "try text.to_lower($a, $0)", .from = "std.core.text" },
    .{ .names = &.{"strings.ToUpper"}, .ours = "try text.to_upper($a, $0)", .from = "std.core.text" },
    .{
        .names = &.{ "JSON.parse", "json.loads", "json.load" },
        .ours = "try json.parse(T, $a, $0)",
        .from = "std.core.json"
    },
    .{
        .names = &.{ "JSON.stringify", "json.dumps", "json.Marshal" },
        .ours = "try json.to_text($a, $0)",
        .from = "std.core.json"
    },
    // 文件、路径、进程
    .{
        .names = &.{ "os.ReadFile", "ioutil.ReadFile", "fs.readFileSync" },
        .ours = "try io.read_file(io.blocking(), $a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.WriteFile", "ioutil.WriteFile", "fs.writeFileSync" },
        .ours = "try io.write_file(io.blocking(), $0, $1)",
        .from = "std.io"
    },
    .{ .names = &.{ "os.Open", "os.open" }, .ours = "try io.blocking().open($0, .{})", .from = "std.io" },
    .{ .names = &.{"os.Create"}, .ours = "try io.blocking().create($0)", .from = "std.io" },
    .{
        .names = &.{ "os.Remove", "os.remove", "os.unlink", "fs.unlinkSync" },
        .ours = "try io.blocking().delete($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.MkdirAll", "os.makedirs", "os.Mkdir", "os.mkdir", "fs.mkdirSync" },
        .ours = "try io.blocking().make_path($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.ReadDir", "os.listdir", "os.scandir", "fs.readdirSync" },
        .ours = "try io.blocking().read_dir($a, $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.exists", "os.path.isfile", "fs.existsSync" },
        .ours = "io.exists(io.blocking(), $0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.join", "filepath.Join", "path.Join", "path.join" },
        .ours = "io.path.join($a, $0, $1)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.dirname", "filepath.Dir", "path.dirname" },
        .ours = "io.path.parent($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.path.basename", "filepath.Base", "path.basename" },
        .ours = "io.path.file_name($0)",
        .from = "std.io"
    },
    .{
        .names = &.{ "os.Getenv", "os.getenv", "os.environ.get", "std.getenv" },
        .ours = "try process.env_var($a, $0)",
        .from = "std.io.process"
    },
    .{ .names = &.{ "os.Exit", "sys.exit", "System.exit" }, .ours = "process.exit($0)", .from = "std.io.process" },
    // 时间、线程、排序
    .{
        .names = &.{ "time.Now", "time.time", "time.perf_counter", "performance.now", "Date.now" },
        .ours = "time.Instant.now()",
        .from = "std.core.time"
    },
    .{ .names = &.{"time.Since"}, .ours = "$0.elapsed()" },
    .{
        .names = &.{ "time.Sleep", "Thread.sleep", "time.sleep" },
        .ours = "thread.sleep(.from_ms(100))",
        .from = "std.thread"
    },
    .{ .names = &.{ "sort.Ints", "sort.Strings", "sort.Float64s", "Arrays.sort", "slices.Sort" }, .ours = "$0.sort()" },
    .{
        .names = &.{ "sort.Slice", "Collections.sort", "slices.SortFunc" },
        .ours = "$0.sort_by(|x, y| => x.name < y.name)"
    }
};

/// 这个调用是不是上面的一条：报了是 true。被调的不认识（或者那个模块里没有）时问
pub fn library_call(b: *Body, n: *ast.Node, c: ast.Call) bool {
    const path = n_text(b, c.callee.span);
    for *way in &calls {
        if (!way.names.contains(path)) continue;
        const at = b.at(n.span);
        const tried = b.x.c.span_text(.{ .unit = at.unit, .begin = at.begin -| 4, .end = at.begin }) == "try ";
        var ours = if (tried) way.ours.strip_prefix("try ") ?? way.ours else way.ours;
        var needs = way.from;
        // path.dirname(p)，path 就是 import std.io.path 来的：用手上这个名字
        if (c.callee.data is .field f) if (module_named(b.ctx(), f.base)) |m| if (ours.starts_with("io.path.")) {
            if (m.unit < b.x.c.w.mods.len and b.x.c.w.mods[m.unit].src().prefix == "std.io.path") {
                ours = fmt.alloc_print(b.al(), $"{n_text(b, f.base.span)}{ours[7..]}");
                needs = "";
            }
        };
        const text = if (way.from == "std.thread") slept(b, path, c.args) else filled(b, ours, c.args);
        const from = if (needs.len == 0) "" else fmt.alloc_print(b.al(), $" (import {needs})");
        rep(b, "S001", c.callee.span, $"unknown function '{path}': write '{text ?? plain(b, ours)}'{from}");
        // 写死了例子的（睡多久、按什么排、解成什么类型）只说，不替人改
        const whole = text != null
            and !way.ours.contains("x.name")
            and !way.ours.contains("(T,");
        if (whole) fix(b, fmt.alloc_print(b.al(), $"write '{text.!}'"), n.span, text.!);
        return true;
    }
    return false;
}

// 睡多久：Go 的 time.Sleep(3 * time.Millisecond)、Java 的 Thread.sleep(100)（毫秒）、Python 的 time.sleep(0.5)（秒）。
// 数是写出来的才换得准，算出来的是 null
fn slept(b: *Body, path: []const u8, args: []const *ast.Node) ?[]const u8 {
    if (args.len != 1) return null;
    const text = n_text(b, args[0].span);
    if (path == "Thread.sleep" or path == "time.sleep") {
        if (fmt.parse_int(u64, text, 10) catch null) |n|
            return fmt.alloc_print(
                b.al(), $"thread.sleep(.{if (path == "Thread.sleep") "from_ms" else "from_secs"}({n}))"
            );
        const secs = (fmt.parse_float(f64, text) catch null) ?? return null;
        return if (path == "time.sleep") fmt.alloc_print(b.al(), $"thread.sleep(.from_ms({(secs * 1000) as u64}))")
            else null;
    }
    const cut = text.split_once(" * ");
    var count = if (cut) |x| x.head else "1";
    var unit = if (cut) |x| x.tail else text;
    if (count.starts_with("time.")) { const old = count; count = unit; unit = old; } // time.Second * 2
    const n = (fmt.parse_int(u64, count, 10) catch null) ?? return null;
    return switch (unit) {
        "time.Millisecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ms({n}))"),
        "time.Second" => fmt.alloc_print(b.al(), $"thread.sleep(.from_secs({n}))"),
        "time.Minute" => fmt.alloc_print(b.al(), $"thread.sleep(.from_secs({n * 60}))"),
        "time.Microsecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ns({n * 1000}))"),
        "time.Nanosecond" => fmt.alloc_print(b.al(), $"thread.sleep(.from_ns({n}))"),
        else => null
    };
}

// 实参填进去；不够的是 null
fn filled(b: *Body, ours: []const u8, args: []const *ast.Node) ?[]const u8 {
    var out = List(u8).init(b.al());
    var i: usize = 0;
    while (i < ours.len) : (i += 1) {
        const next = if (i + 1 < ours.len) ours[i + 1] else 0;
        if (ours[i] != '$' or !(next == 'a' or ascii.is_digit(next))) {
            out.push(ours[i]);
            continue;
        }
        i += 1;
        if (next == 'a') {
            const alloc = mem_allocator(b.x.c.w);
            out.append_slice((if (alloc) |t| visible_allocator(b, t) else null) ?? "a");
        } else {
            const k = (next - '0') as usize;
            if (k >= args.len) return null;
            out.append_slice(n_text(b, args[k].span));
        }
    }
    return out.items;
}

// 实参不够：照样子写，x、y、z
fn plain(b: *Body, ours: []const u8) []const u8 {
    const al = b.al();
    return ours.replace(al, "$0", "x").replace(al, "$1", "y").replace(al, "$2", "z").replace(al, "$a", "a");
}
