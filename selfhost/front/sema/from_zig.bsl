//*
照 Zig 写进来的标准库名字、函数和转换，在这里怎么写：说清楚，带上能直接套用的改法（basalt fix 一遍遍套，直到没有能改的）。
- 名字（std.ArrayList、std.heap.page_allocator）：names，whereabouts.std_path 报
- 模块里的函数（std.mem.eql(u8, a, b)）：calls，实参搬到这里的写法里（模板见 syntax/zig.bsl 的 fill）
- 转换（@intCast(x)、@as(T, x)）：目标的类型从用它的地方来
- 顶层的别名（const Allocator = std.mem.Allocator;）：换成 import
解析时就说得清的内建（@sizeOf、@memset、@import）在 syntax/zig.bsl。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text.{ascii, same_loosely};
import basalt.syntax.ast;
import basalt.syntax.zig;
import .types.{Type};
import .checker.{Checker, Edit, Span};
import .hir;
import .phrasebook;
import .whereabouts;
import .body.{Body, is_err, rep, tname};
import .exprs.{convert, expr as check, n_text};

// Zig 标准库里的叫法 → 这里怎么写、在哪个模块。StringHashMap(V) 少一个类型参数：连着它的左括号一起换
const names = [_][3][]const u8{
    .{ "std.ArrayListUnmanaged", "RawList", "std.core.collections" },
    .{ "std.ArrayList", "List", "std.core.collections" },
    .{ "std.AutoHashMapUnmanaged", "HashMap", "std.core.collections" },
    .{ "std.AutoHashMap", "HashMap", "std.core.collections" },
    .{ "std.StringHashMapUnmanaged(", "HashMap([]const u8, ", "std.core.collections" },
    .{ "std.StringHashMap(", "HashMap([]const u8, ", "std.core.collections" },
    .{ "std.AutoArrayHashMap", "ArrayHashMap", "std.core.collections" },
    .{ "std.heap.page_allocator", "mem.c_allocator()", "std.core.mem" },
    .{ "std.heap.c_allocator", "mem.c_allocator()", "std.core.mem" },
    .{ "std.heap.smp_allocator", "mem.c_allocator()", "std.core.mem" },
    .{ "std.heap.ArenaAllocator", "mem.Arena", "std.core.mem" },
    .{ "std.heap.FixedBufferAllocator", "mem.FixedBuffer", "std.core.mem" },
    .{ "std.debug.print", "io.eprint", "std.io" },
    .{ "std.testing.allocator", "testing.allocator()", "std.core.testing" },
    .{ "std.fmt.allocPrint", "fmt.alloc_print", "std.core.fmt" },
    .{ "std.fmt.bufPrint", "fmt.buf_print", "std.core.fmt" },
    .{ "std.Thread.Mutex", "sync.Mutex", "std.thread.sync" },
    .{ "std.Thread.Condition", "sync.Condition", "std.thread.sync" },
    .{ "std.Thread.RwLock", "sync.RwLock", "std.thread.sync" }, .{ "std.Thread.spawn", "thread.spawn", "std.thread" },
    .{ "std.time.milliTimestamp", "time.Instant.now", "std.core.time" },
    .{ "std.time.microTimestamp", "time.Instant.now", "std.core.time" },
    .{ "std.time.nanoTimestamp", "time.Instant.now", "std.core.time" },
    .{ "std.time.Timer.start", "time.Instant.now", "std.core.time" },
    .{ "std.time.timestamp", "time.DateTime.now_utc().to_unix", "std.core.time" },
    .{ "std.time.sleep", "thread.sleep", "std.thread" },
    .{ "std.rand.DefaultPrng", "random.Random", "std.core.random" },
    .{ "std.Random.DefaultPrng", "random.Random", "std.core.random" },
    .{ "std.Thread.sleep", "thread.sleep", "std.thread" }, .{ "std.Thread", "thread.Thread(void)", "std.thread" },
    .{ "std.atomic.Value", "atomic.Atomic", "std.core.atomic" }
};

/// text 开头是不是上面的哪个名字：写成的那段、这里怎么写、在哪个模块
pub fn name_at(a: mem.Allocator, text: []const u8) ?[3][]const u8 {
    for z in names {
        const n = z[0].len;
        if (!text.starts_with(z[0])) continue;
        if (!z[0].ends_with("(") and n < text.len and ascii.is_ident(text[n])) continue;
        // 只记有没有的表（AutoHashMap(u32, void)、StringHashMap(void)）：这里是 Set
        const from = if (z[0].ends_with("(")) n else n + 1;
        const close = if (z[1].starts_with("HashMap") and from <= text.len) text[from..].index_of_byte(')') else null;
        if (close) |k| {
            const inner = text[from .. from + k];
            const key = if (inner == "void") "[]const u8" else inner.strip_suffix(", void") ?? "";
            if (key.len != 0) return .{ text[0 .. from + k + 1], fmt.alloc_print(a, $"Set({key})"), z[2] };
        }
        return z;
    }
    return null;
}

/// std.math、std.process 这样的路径在这里是哪个模块（多半在 std.core 底下）；没有是 null
pub fn std_module(c: *Checker, path: []const u8) ?[]const u8 {
    if (c.w.prog.std_has(path)) return path;
    if (path.count(".") != 1) return null;
    for pkg in [_][]const u8{ "core", "io", "diag", "core.text" } { // std.math、std.process、std.log、std.ascii
        const deeper = fmt.alloc_print(c.al(), $"std.{pkg}.{path["std.".len..]}");
        if (c.w.prog.std_has(deeper)) return deeper;
    }
    return null;
}

/// 顶层的 const Allocator = std.mem.Allocator;、const mem = std.mem;：给标准库里的名字、模块起的别名，这里是 import。
/// 报了（带改法）是 true
pub fn zig_alias(c: *Checker, n: *const ast.Node, v: *const ast.VarDecl) bool {
    const value = v.value ?? return false;
    if (value.data != .field) return false;
    const path = c.span_text(c.at(value.span));
    if (!path.starts_with("std.")) return false;
    const al = c.al();
    var line: []const u8 = "";
    if (path == "std.debug.assert") { // 去掉这一行：assert(x) 用的地方另外改
        c.err(
            "S001", c.at(n.span),
            "there's no assert to import: write 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')"
        );
        c.fix("remove it", c.at(n.span), "");
        return true;
    }
    if (name_at(al, path)) |z| {
        if (z[0].len != path.len or z[1].contains("(")) return false;
        const item = z[1][(if (z[1].last_index_of(".")) |i| i + 1 else 0)..];
        line = item_import(al, z[2], item, v.name);
    } else if (std_module(c, path)) |module| {
        const last = module[module.last_index_of(".").! + 1 ..];
        line = if (last == v.name) fmt.alloc_print(al, $"import {module};")
            else fmt.alloc_print(al, $"import {module} as {v.name};");
    } else {
        const dot = path.last_index_of(".").!;
        const module = std_module(c, path[0..dot]) ?? return false;
        line = item_import(al, module, path[dot + 1 ..], v.name);
    }
    c.err(
        "S001", c.at(n.span), fmt.alloc_print(al, $"a name from another module is brought in with 'import': '{line}'")
    );
    c.fix(fmt.alloc_print(al, $"write '{line}'"), c.at(n.span), line);
    return true;
}

fn item_import(a: mem.Allocator, module: []const u8, item: []const u8, name: []const u8) []const u8 {
    if (item == name) return fmt.alloc_print(a, $"import {module}.{{{name}}};");
    return fmt.alloc_print(a, $"import {module}.{{{item} as {name}}};");
}

/// at 处是 var gpa = std.heap.GeneralPurposeAllocator(.{}){}; 的初值：这里平常用的分配器不用建。
/// 改法：去掉这一句和 gpa.deinit() 的那句，gpa.allocator() 换成 mem.c_allocator()
pub fn general_allocator(c: *Checker, at: Span) ?whereabouts.StdPath {
    const text = c.w.prog.units.items[at.unit].text;
    const from = at.begin as usize;
    const open = text[from..].index_of("(") ?? return null;
    if (text[from .. from + open] not in .{
        "std.heap.GeneralPurposeAllocator", "std.heap.DebugAllocator", "heap.GeneralPurposeAllocator",
        "heap.DebugAllocator",
        "mem.GeneralPurposeAllocator", "mem.DebugAllocator"
    }) return null;
    const line = (text[0..from].last_index_of("\n") ?? return null) + 1;
    const decl = text[line..from].trim().split_once("=") ?? return null; // var gpa
    const name = decl.head.trim().strip_prefix("var ") ?? return null;
    const al = c.al();
    var edits = List(Edit).init(al);
    defer edits.deinit();
    const end = text[from..].index_of("\n") ?? return null;
    edits.push(.{ .span = .{ .unit = at.unit, .begin = line as u32, .end = (from + end + 1) as u32 }, .text = "" });
    const made = fmt.alloc_print(al, $"{name}.allocator()");
    const freed = fmt.alloc_print(al, $"{name}.deinit()");
    var i = from + end + 1;
    while (i < text.len) { // 到这个函数的末尾：顶格的 }
        const stop = i + (text[i..].index_of("\n") ?? text.len - i);
        const row = text[i..stop];
        if (row.starts_with("}")) break;
        if (row.contains(freed)) {
            edits.push(.{
                .span = .{ .unit = at.unit, .begin = i as u32, .end = #min(stop + 1, text.len) as u32 },
                .text = ""
            });
        } else if (row.index_of(made)) |k| {
            const begin = (i + k) as u32;
            edits.push(.{
                .span = .{ .unit = at.unit, .begin, .end = begin + made.len as u32 }, .text = "mem.c_allocator()"
            });
        }
        i = stop + 1;
    }
    return .{
        .how = "the general allocator needs no setting up: it's 'mem.c_allocator()' ('import std.core.mem;'); leaks are found by tests, with 'testing.allocator()'",
        .at, .write = "use 'mem.c_allocator()'", .edits = edits.to_owned_slice()
    };
}

/// 模块里没有的 name，要连后面跟着的一起换：io.getStdOut().writer()、io.getStdErr()、mem.GeneralPurposeAllocator(.{}){}
pub fn outer_call(m: *Checker, at: Span, name: []const u8) ?whereabouts.StdPath {
    const c = &m.w.mods[at.unit];
    const whole = whereabouts.with_module(c, at, name) ?? return null;
    if (general_allocator(c, whole)) |x| return x;
    const own = if (same_loosely(name, "get_std_out")) "io.stdout()"
        else if (same_loosely(name, "get_std_err")) "io.stderr()"
        else if (same_loosely(name, "get_std_in")) "io.stdin()"
        else return null;
    const text = m.w.prog.units.items[at.unit].text;
    var end = at.end as usize;
    for part in [_][]const u8{ "()", ".writer()", ".reader()" } { if (text[end..].starts_with(part)) end += part.len; }
    return .{
        .how = fmt.alloc_print(m.al(), $"it's '{own}' here, and it's written to and read from as it is"),
        .at = .{ .unit = at.unit, .begin = whole.begin, .end = end as u32 }, .write = own
    };
}

// 模块里的函数 → 这里怎么写（模板）。write 空的只说 how；other：元素不是 u8 时的写法（第一个实参是元素的类型）
// named：唯一的实参是 .{ .字段 = 值 }，按这几个名字取出来当 $0、$1……
const Call = struct {
    name: []const u8, args: usize, write: []const u8, other: []const u8 = "", how: []const u8 = "",
    named: []const []const u8 = &.{},
};
const calls = [_]Call{
    .{ .name = "mem.eql", .args = 3, .write = "$e1 == $e2", .other = "$r1.eql($2)" },
    .{ .name = "mem.indexOfPos", .args = 4, .write = "$r1.index_of_from($3, $2)" },
    .{ .name = "mem.swap", .args = 3, .write = ".{ $r1, $r2 } = .{ $r2, $r1 }" },
    .{ .name = "mem.readInt", .args = 3, .write = "mem.int_at($0, $1, 0, $2)" },
    .{ .name = "mem.startsWith", .args = 3, .write = "$r1.starts_with($2)" },
    .{ .name = "mem.endsWith", .args = 3, .write = "$r1.ends_with($2)" },
    .{ .name = "mem.indexOf", .args = 3, .write = "$r1.index_of($2)" },
    .{ .name = "mem.indexOfScalar", .args = 3, .write = "$r1.index_of_byte($2)", .other = "$r1.index_of($2)" },
    .{ .name = "mem.lastIndexOf", .args = 3, .write = "$r1.last_index_of($2)" },
    .{
        .name = "mem.lastIndexOfScalar",
        .args = 3,
        .write = "$r1.last_index_of($s2)",
        .other = "$r1.last_index_of($2)"
    },
    .{ .name = "mem.containsAtLeast", .args = 4, .write = "($r1.count($3) >= $2)" },
    .{ .name = "mem.count", .args = 3, .write = "$r1.count($2)" },
    .{ .name = "mem.trim", .args = 3, .write = "$r1.trim($2)" },
    .{ .name = "mem.splitScalar", .args = 3, .write = "$r1.split($s2)" },
    .{ .name = "mem.splitSequence", .args = 3, .write = "$r1.split($2)" },
    .{ .name = "mem.split", .args = 3, .write = "$r1.split($2)" },
    .{
        .name = "mem.tokenizeScalar", .args = 3, .write = "",
        .how = "pieces between spaces are 's.split_whitespace()', between something else 's.split(sep)' (this one gives the empty pieces too)"
    },
    .{
        .name = "mem.tokenizeAny", .args = 3, .write = "",
        .how = "pieces between spaces are 's.split_whitespace()', between something else 's.split(sep)' (this one gives the empty pieces too)"
    },
    .{ .name = "mem.join", .args = 3, .write = "$r2.join($0, $1)" },
    .{ .name = "mem.concat", .args = 3, .write = "$r2.concat($0)" },
    .{ .name = "mem.copyForwards", .args = 3, .write = "mem.copy_forwards($1, $2)" },
    .{ .name = "mem.copyBackwards", .args = 3, .write = "mem.copy_backwards($1, $2)" },
    .{ .name = "mem.zeroes", .args = 1, .write = "#zero($0)" },
    .{ .name = "mem.reverse", .args = 2, .write = "$r1.reverse()" },
    .{ .name = "mem.sort", .args = 4, .write = "$r1.sort_by(|a, b| => $3(a.*, b.*))" },
    .{ .name = "sort.sort", .args = 2, .write = "$r0.sort_by($1)" }, // 不是 Zig 的：照模块名猜的
    .{ .name = "sort.block", .args = 4, .write = "$r1.sort_by(|a, b| => $3(a.*, b.*))" },
    .{ .name = "sort.pdq", .args = 4, .write = "$r1.sort_by(|a, b| => $3(a.*, b.*))" },
    .{ .name = "sort.heap", .args = 4, .write = "$r1.sort_by(|a, b| => $3(a.*, b.*))" },
    .{ .name = "mem.len", .args = 1, .write = "c.span($0).len" },
    .{ .name = "mem.span", .args = 1, .write = "c.span($0)" },
    .{ .name = "ascii.allocUpperString", .args = 2, .write = "$r1.to_upper_ascii($0)" },
    .{ .name = "ascii.allocLowerString", .args = 2, .write = "$r1.to_lower_ascii($0)" },
    .{ .name = "math.pow", .args = 3, .write = "#pow($1, $2)" },
    .{ .name = "math.powi", .args = 3, .write = "#pow($1, $2)" },
    .{ .name = "math.clamp", .args = 3, .write = "num.clamp($0, $1, $2)" },
    .{ .name = "fmt.parseUnsigned", .args = 3, .write = "fmt.parse_int($0, $1, $2)" },
    .{ .name = "json.stringify", .args = 3, .write = "json.write($2, $0)" }, // 值、选项、写到哪
    .{ .name = "json.stringifyAlloc", .args = 3, .write = "json.to_text($0, $1)" },
    .{ .name = "json.parseFromSlice", .args = 4, .write = "json.parse($0, $1, $2)" },
    .{ .name = "json.parseFromSliceLeaky", .args = 4, .write = "json.parse($0, $1, $2)" },
    .{ .name = "meta.stringToEnum", .args = 2, .write = "fmt.parse_enum($0, $1)" },
    .{ .name = "meta.fields", .args = 1, .write = "#fields($0)" },
    .{
        .name = "meta.fieldNames",
        .args = 1,
        .write = "",
        .how = "the names come from '#fields(T)': 'for f in #fields(T) { … f.name … }'"
    },
    .{ .name = "hash.Wyhash.hash", .args = 2, .write = "hash.rapidhash($1, $0)" },
    .{ .name = "hash.Crc32.hash", .args = 1, .write = "hash.crc32($0)" },
    .{ .name = "process.argsAlloc", .args = 1, .write = "process.args($0)" },
    .{ .name = "process.getEnvVarOwned", .args = 2, .write = "process.env_var($0, $1)" },
    .{ .name = "fs.cwd().readFileAlloc", .args = 3, .write = "io.read_file(io.blocking(), $0, $1)" },
    .{
        .name = "fs.cwd().writeFile", .args = 1, .write = "io.write_file(io.blocking(), $0, $1)",
        .named = &.{ "sub_path", "data" }
    },
    .{ .name = "fs.cwd().openFile", .args = 2, .write = "io.blocking().open($0, .{})" },
    .{
        .name = "fs.cwd().createFile", .args = 2,
        .write = "io.blocking().create($0)"
    },
    .{ .name = "fs.cwd().makePath", .args = 1, .write = "io.blocking().make_path($0)" },
    .{ .name = "fs.cwd().makeDir", .args = 1, .write = "io.blocking().make_path($0)" },
    .{ .name = "fs.cwd().deleteFile", .args = 1, .write = "io.blocking().delete($0)" },
    .{ .name = "fs.cwd().statFile", .args = 1, .write = "io.blocking().stat($0)" },
    .{ .name = "debug.assert", .args = 1, .write = "if (!$o0) #panic(\"assertion failed\")" },
    .{ .name = "testing.expect", .args = 1, .write = "#expect($0)" },
    .{ .name = "testing.expectEqual", .args = 2, .write = "#expect($e1 == $e0)" },
    .{ .name = "testing.expectEqualStrings", .args = 2, .write = "#expect($e1 == $e0)" },
    .{
        .name = "testing.expectEqualSlices",
        .args = 3,
        .write = "#expect($e2 == $e1)",
        .other = "#expect($r2.eql($1))"
    },
    .{ .name = "testing.expectApproxEqAbs", .args = 3, .write = "#expect(math.approx_eq($1, $0, $2))" },
    .{ .name = "testing.expectError", .args = 2, .write = "#expect_error($0, $1)" }
};

// readInt(u32, data[4..8], .little)：从那一段的头上读，偏移写成单独的一项
fn int_there(a: mem.Allocator, x: []const []const u8) []const u8 {
    const from = x[1].strip_prefix("&") ?? x[1];
    if (from.ends_with("]")) if (from.last_index_of("[")) |open| {
        const inside = from[open + 1 .. from.len - 1];
        if (inside.index_of("..")) |dots|
            return fmt.alloc_print(
                a, $"mem.int_at({x[0]}, {from[0..open]}, {if (dots == 0) "0" else inside[0..dots].trim()}, {x[2]})"
            );
    };
    return fmt.alloc_print(a, $"mem.int_at({x[0]}, {from}, 0, {x[2]})");
}

/// 调的是 Zig 标准库里的函数（callee 是整条路径 std.mem.eql，或者 import 了的模块里的 mem.eql，这里的模块里没有它）：
/// 说这里怎么写、带改法。报了是 true
pub fn zig_call(b: *Body, n: *ast.Node, c: ast.Call) bool {
    const path = n_text(b, c.callee.span);
    const name = path[(if (path.starts_with("std.")) "std.".len else 0)..];
    for *x in &calls {
        if (!same_loosely(x.name, name)) continue;
        const bytes = c.args.len != 0 and n_text(b, c.args[0].span) == "u8";
        var write = if (bytes or x.other.len == 0) x.write else x.other;
        // expectEqual(要的, 得到的)：换过来写成“得到的 == 要的”；本来就反着写的（后面才是字面量）照原来的先后
        if (write == "#expect($e1 == $e0)" and c.args.len == 2 and plain_value(c.args[1]) and !plain_value(c.args[0]))
            write = "#expect($e0 == $e1)";
        var texts: [4][]const u8 = undefined;
        for a, i in c.args, [0..) { if (i < texts.len) texts[i] = n_text(b, a.span); }
        const al = b.al();
        var count = x.args;
        if (x.named.len != 0 and c.args.len == 1 and c.args[0].data is .anon_init items) {
            count = 0;
            for field in x.named {
                for it in items { if (it.name == field) { texts[count] = n_text(b, it.value.span); count += 1; } }
            }
            if (count != x.named.len) count = 0;
        }
        // 头一个是类型、这里用不着的（math.pow(f64, x, y)）：没写也认（别的语言的 math.pow(x, y)）
        const typeless = c.args.len + 1 == x.args and write.index_of("0") == null;
        if (typeless) {
            for i in [0..c.args.len) { texts[c.args.len - i] = texts[c.args.len - i - 1]; }
            count = x.args;
        }
        var new = if (c.args.len == x.args or typeless) zig.fill(al, write, texts[0..count]) else "";
        if (x.args == 4 and new.len != 0) new = ordered(al, texts[1], texts[3]) ?? new;
        if (x.name == "sort.sort" and new.len != 0 and !texts[1].contains("|")) { // 先给分配器的：sort.sort(a, xs)
            const memory = texts[0] in .{ "a", "al", "ally", "alloc", "allocator", "gpa" }
                or texts[0].ends_with("allocator()");
            if (memory) new = zig.fill(al, "$r0.sort()", &.{texts[1]});
        }
        if (x.name == "mem.readInt" and new.len != 0) new = int_there(al, texts[0..3]);
        if (x.name == "mem.concat" and new.len != 0) if (texts[2].strip_prefix("&.{")) |rest| // 元素是什么照写着的，不都是文字
            new = fmt.alloc_print(al, $"[_][]const {texts[1]}{{{rest}.concat({texts[0]})");
        if (x.name == "mem.concat" and new.len != 0 and !type_like(b, texts[1])) // mem.concat(a, x, y)：没写元素类型，接两段文字
            new = fmt.alloc_print(
                al, $"fmt.alloc_print({texts[0]}, $\"{in_print(al, texts[1])}{in_print(al, texts[2])}\")"
            );
        var whole = b.at(n.span);
        const text = b.x.c.w.prog.units.items[whole.unit].text;
        if (write.contains(" == ") and new.len != 0 and whole.begin > 0 and text[whole.begin as usize - 1] == '!') {
            whole.begin -= 1; // !std.mem.eql(u8, a, b)
            new = new.replace(al, " == ", " != ");
        }
        const dot = name.last_index_of(".").!;
        // 个数和 Zig 的对不上、别的语言共用的那张表里有话的（JS、Python 的 json.stringify(a, x)）：不是它，交给那边
        if (new.len == 0 and c.args.len != x.args and x.how.len == 0
            and phrasebook.module_way(
                fmt.alloc_print(al, $"std.{name[0..dot]}"), name[dot + 1 ..]
            ) != null) return false;
        const known = phrasebook.module_way(fmt.alloc_print(al, $"std.{name[0..dot]}"), name[dot + 1 ..]); // 别的语言共用的那张表里有话的照它说
        const how = if (x.how.len != 0) x.how else if (known) |w| w.how
            else fmt.alloc_print(
                al,
                $"it's written '{if (new.len != 0) new else zig.fill(al, write, if (write.index_of("0") != null) &.{ "a", "b", "c", "d" } else &.{ "", "a", "b", "c" })}'"
            );
        rep(b, "S012", c.callee.span, $"there's no '{name}' here: {how}");
        if (new.len != 0) b.x.c.fix(fmt.alloc_print(al, $"write '{new}'"), whole, new);
        return true;
    }
    return false;
}

// 看着像一个类型：u8、Point、[]const u8、?*T
fn type_like(b: *Body, s: []const u8) bool {
    return s.len != 0 and (s[0] in .{ '[', '*', '?' } or ascii.is_upper(s[0]) or b.tt().builtin(s) != null);
}

// 放进 $"…" 里：文字照原样（去掉引号），别的套上大括号
fn in_print(al: mem.Allocator, s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[^1] == '"') return s[1..^1].replace(al, "{", "{{").replace(al, "}", "}}");
    return fmt.alloc_print(al, $"{{{s}}}");
}

// 随机数生成器上的叫法：prng.random()、rand.uintLessThan(T, n)、rand.intRangeAtMost(T, lo, hi)
const on_random = [_]Call{
    .{ .name = "random", .args = 0, .write = "&$r0" }, // const rand = prng.random();：指着它就行
    .{ .name = "uintLessThan", .args = 2, .write = "$r0.range($1, 0, $2)" },
    .{ .name = "uintAtMost", .args = 2, .write = "$r0.range($1, 0, $o2 + 1)" },
    .{ .name = "intRangeLessThan", .args = 3, .write = "$r0.range($1, $2, $3)" },
    .{ .name = "intRangeAtMost", .args = 3, .write = "$r0.range($1, $2, $o3 + 1)" },
    .{ .name = "boolean", .args = 0, .write = "$r0.chance(0.5)" }
};

/// 生成器 t 上没有方法 f、Zig 的有：说这里怎么写、带改法。报了是 true
pub fn random_call(b: *Body, n: *ast.Node, t: *Type, f: ast.FieldExpr, args: []const *ast.Node) bool {
    const nd = t.named() ?? return false;
    if (nd.display != "Random" or b.x.c.w.prog.units.items[nd.unit].prefix != "std.core.math.random") return false;
    for *x in &on_random {
        if (!same_loosely(x.name, f.name) or args.len != x.args) continue;
        var texts: [4][]const u8 = undefined;
        texts[0] = n_text(b, f.base.span);
        for a, i in args, [0..) { texts[i + 1] = n_text(b, a.span); }
        const new = zig.fill(b.al(), x.write, texts[0 .. args.len + 1]);
        const other = if (x.name == "random") fmt.alloc_print(
            b.al(), $" (a number from 0 up to 1 is '{texts[0]}.float()')"
        )
            else "";
        rep(b, "S012", f.name_span, $"{tname(b, t)} has no method '{f.name}': it's written '{new}' here{other}");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(n.span), new);
        return true;
    }
    return false;
}

fn plain_value(n: *const ast.Node) bool {
    return n.data in .{ .int_lit, .float_lit, .char_lit, .string_lit, .bool_lit, .enum_lit, .null_lit };
}

// 排序的比较是 Zig 现成的升序、降序
fn ordered(a: mem.Allocator, xs: []const u8, less: []const u8) ?[]const u8 {
    if (less.starts_with("std.sort.asc(")) return zig.fill(a, "$r0.sort()", &.{xs});
    if (less.starts_with("std.sort.desc(")) return zig.fill(a, "$r0.sort_by(|a, b| => a.* > b.*)", &.{xs});
    return null;
}

/// @as(T, x)、@intCast(x) 这些转换（syntax/zig.bsl 里 cast 的）：在这里是 'x as T'。want：用它的地方要的类型
pub fn zig_cast(b: *Body, n: *ast.Node, bc: ast.BuiltinCall, want: ?*Type) *hir.Expr {
    if (bc.name != "@as") return cast_to(b, n.span, bc, if (want) |t| value_type(t) else null, "");
    if (bc.args.len != 2) {
        rep(b, "S001", n.span, "'@as(T, x)' is written 'x as T' here");
        return error_expr(b, n.span);
    }
    const t = resolve_type(b.ctx(), bc.args[0]);
    const inner = bc.args[1];
    if (inner.data is .builtin_call x) { // @as(u8, @intCast(x))：一次换掉
        if (x.name.starts_with("@") and x.name != "@as") return cast_to(b, n.span, x, t, n_text(b, bc.args[0].span));
    }
    offer(b, n.span, "@as(T, x)", inner, n_text(b, bc.args[0].span), "$o1 as $0");
    return convert(b, n.span, inner, t);
}

fn cast_to(b: *Body, whole: ast.Span, bc: ast.BuiltinCall, want: ?*Type, shown: []const u8) *hir.Expr {
    const word = fmt.alloc_print(b.al(), $"{bc.name}(x)");
    if (bc.args.len == 2 and as_type_name(b.ctx(), bc.args[0]) != null) { // 老写法 @intFromFloat(usize, x)：类型写在前面
        const t = resolve_type(b.ctx(), bc.args[0]);
        const only = ast.BuiltinCall{ .name = bc.name, .args = bc.args[1..] };
        return cast_to(b, whole, only, t, n_text(b, bc.args[0].span));
    }
    if (bc.args.len != 1) {
        rep(b, "S001", whole, $"'{word}' is written 'x as T' here");
        return error_expr(b, whole);
    }
    var x = bc.args[0];
    while (x.data is .builtin_call wrap and wrap.name == "@alignCast" and wrap.args.len == 1) x = wrap.args[0]; // @ptrCast(@alignCast(p))：对齐不用另说
    const as_type = bc.name not in .{ "@truncate", "@bitCast", "@ptrFromInt" };
    const template = switch (bc.name) {
        "@truncate" => "#trunc($0, $1)", "@bitCast" => "#bit_cast($0, $1)", "@ptrFromInt" => "#ptr_from_int($0, $1)",
        else => "$o1 as $0"
    };
    var t = want;
    var value: ?*hir.Expr = null;
    if (t == null and bc.name == "@intFromEnum") { // 没说要什么类型的：枚举自己的
        value = check(b, x, null);
        if (value.ty.data is .enum_ e) t = e.tag;
    }
    if (t != null and is_err(t)) t = null; // 那边的类型报过错了
    if (t == null) {
        rep(
            b, "S006", whole,
            $"'{word}' is written '{zig.fill(b.al(), template, &.{ "T", "x" })}' here: say which type it turns into"
        );
        if (value == null) _ = check(b, x, null);
        return error_expr(b, whole);
    }
    offer(b, whole, word, x, if (shown.len != 0) shown else tname(b, t), template);
    if (as_type and value == null) return convert(b, whole, x, t);
    if (value == null) _ = check(b, x, null);
    return error_expr(b, whole);
}

// 报一条、带改法：x 换到模板的第二个位置，类型在第一个
fn offer(b: *Body, whole: ast.Span, word: []const u8, x: *const ast.Node, ty: []const u8, template: []const u8) void {
    const al = b.al();
    const at = b.at(whole);
    const text = b.x.c.w.prog.units.items[at.unit].text;
    var new = zig.fill(al, template, &.{ ty, n_text(b, x.span) });
    // 后面接着取成员、下标的，前面有 ! 或者 - 的：整个套上括号
    const after = if (at.end as usize < text.len) text[at.end as usize] else ' ';
    const before = if (at.begin > 0) text[at.begin as usize - 1] else ' ';
    if (template.contains(" as ") and (after in .{ '.', '[' } or before in .{ '!', '-', '~' }))
        new = fmt.alloc_print(al, $"({new})");
    rep(
        b, "S001", whole,
        $"'{word}' is written '{zig.fill(al, template, &.{ "T", "x" })}' here{if (template.contains(" as ")) " (debug builds check that the value fits)" else ""}"
    );
    b.x.c.fix(fmt.alloc_print(al, $"write '{new}'"), at, new);
}

// 要的是 ?T、!T：转换成里面的
fn value_type(t: *Type) *Type {
    return switch (t.data) {
        .optional => |x| x,
        .error_union => |x| x.payload,
        else => t,
    };
}
