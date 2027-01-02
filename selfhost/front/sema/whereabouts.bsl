//*
名字在哪个模块里：忘了 import 的、写错了路径的、在子模块 / 外层 / 同一个包别处的——说出在哪，给出补上那条 import 的改法。
import 该插在文件的哪一行、花括号里加在哪（import_line、import_place、list_end）也在这里，编辑器的补全用同一份。
*//

import std.core.mem;
import std.io;
import std.core.fmt;
import std.core.collections.{RawList};
import std.core.text.{Nearest, ascii};
import basalt.syntax.ast;
import ..load;
import .checker;
import .checker.{Edit, Span, Checker, Symbol};
import .lookup;
import .from_zig;
import .phrasebook;

/// 模块 m 里没有、它下面的一个模块里有：在哪个里（thread.Mutex 在 std.thread.sync）；没有是 null。from 是在哪个模块里问的：
/// 别的包只看得见 m 转出的那几个（kit 的 shared/color.bsl 转出来叫 kit.color），照转出的名字说，没转出的不提
pub fn in_submodule(m: *Checker, name: []const u8, from: u32) ?Whereabouts {
    const units = m.w.prog.units.items;
    const top = m.src().prefix;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or units[i].is_c) continue;
        const path = units[i].prefix;
        if (path.len <= top.len + 1 or !path.starts_with(top) or path[top.len] != '.') continue;
        const s = lookup.exports(x, name) ?? continue;
        if (!s.is_pub or s.kind == .alias or s.kind == .module or s.kind == .builtin_module) continue;
        var shown = path;
        for *e in m.symbols.items {
            if (e.is_pub and e.kind == .module and e.unit == i) shown = fmt.alloc_print(m.al(), $"{top}.{e.name}");
        }
        if (shown == path and units[i].package != units[from].package) { // 上面哪一级转出的（std.core 的 pub import .math.random;）
            var parts: RawList([]const u8) = .{};
            for part in path.split(".") { parts.push(m.al(), part); }
            shown = given_out_as(m, parts.items) ?? (return in_outer(m, name) ?? continue); // 模块没转出、名字转出了的（io.fs.Watcher 是 io.Watcher）
        }
        const last = shown[(shown.last_index_of(".").! + 1) ..];
        return .{
            .how = fmt.alloc_print(m.al(), $"it's in '{shown}': 'import {shown};', then '{last}.{name}'"),
            .path = fmt.alloc_print(m.al(), $"{shown}.{name}")
        };
    }
    return null;
}

/// 模块 m（一个文件夹的 index.bsl）底下的文件里有这个 pub 的名字、没转出来：是哪个文件；没有是 null
pub fn kept_inside(m: *Checker, name: []const u8) ?[]const u8 {
    const units = m.w.prog.units.items;
    const top = m.src().prefix;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or units[i].is_c or units[i].package != m.src().package) continue;
        const path = units[i].prefix;
        if (path.len <= top.len + 1 or !path.starts_with(top) or path[top.len] != '.') continue;
        const s = lookup.exports(x, name) ?? continue;
        if (s.is_pub and s.kind not in .{ .alias, .module, .builtin_module }) return path;
    }
    return null;
}

/// 模块 m 没有 name，它那个包自己是从别处 import 来用的：说从哪（compress 的选项里收 Pool，它是 std.thread.tasks 的）。
/// below：底下的文件也看；不然只看它自己那个文件
pub fn used_by(m: *Checker, name: []const u8, below: bool = true) ?Whereabouts {
    const own = m.src();
    for u in m.w.prog.units.items {
        if (u.package != own.package) continue;
        if (!u.prefix.starts_with(own.prefix) or u.prefix.len > own.prefix.len and u.prefix[own.prefix.len] != '.')
            continue; // 它自己和它底下的文件
        if (!below and u.prefix.len != own.prefix.len) continue;
        for d in u.module.decls {
            const im = if (d.data is .import_decl x) x else continue;
            if (im.is_pub or im.dots != 0 or !im.items.any(|it| => it.name == name)) continue;
            const path = im.path.join(m.al(), ".");
            if (path == own.prefix) continue; // 底下的文件从它这里拿的：它自己就该有
            if (below and path.starts_with("std.core.")) continue; // 底下的：多半有个平常用的包转出了它（Writer 是 std.io 的），往下找
            const last = own.prefix[(own.prefix.last_index_of(".") ?? 0) ..].trim(".");
            return .{
                .how = fmt.alloc_print(
                    m.al(), $"it's in '{path}', where {last} takes it from: 'import {path}.{{{name}}};'"
                ),
                .path = fmt.alloc_print(m.al(), $"{path}.{name}")
            };
        }
    }
    return null;
}

/// 标准库里有名的那些（std_names）：mem.List 是 std.core.collections 的，没 import 过也认得；没有是 null
pub fn in_std(m: *Checker, name: []const u8) ?Whereabouts {
    for x in std_names {
        if (x[0] != name) continue;
        return .{
            .how = fmt.alloc_print(m.al(), $"it's in '{x[1]}': 'import {x[1]}.{{{name}}};'"),
            .path = fmt.alloc_print(m.al(), $"{x[1]}.{name}")
        };
    }
    return null;
}

/// 一个名字其实在哪：怎么说、全名（std.thread.sync.Mutex）
pub const Whereabouts = struct { how: []const u8, path: []const u8 };

/// 模块 m 里没有、同一个包别的文件夹有一字不差的：说是哪个；两三个都有的全说（path 是空的，换成哪个说不准）
pub fn in_package(m: *Checker, name: []const u8) ?Whereabouts {
    const units = m.w.prog.units.items;
    const a = m.al();
    var places: []const u8 = "";
    var one: []const u8 = "";
    var n: u32 = 0;
    for *x, i in m.w.mods, [0..) {
        if (i >= units.len or i == m.unit as usize or units[i].is_c or !units[i].is_index) continue;
        if (units[i].package != m.src().package) continue;
        const s = lookup.exports(x, name) ?? continue;
        if (s.kind == .module or s.kind == .builtin_module) continue;
        if (s.kind == .alias and taken_from(&units[i], name, m)) continue; // 正是没指到的那条转出自己
        n += 1;
        if (n > 3) return null; // 到处都有的（init）说了也没用
        one = units[i].prefix;
        places = fmt.alloc_print(a, $"{places}{if (n > 1) " and " else ""}'{one}'");
    }
    if (n == 0) return null;
    return .{
        .how = if (n == 1) fmt.alloc_print(a, $"it's in {places}: 'import {one}.{{{name}}};'")
            else fmt.alloc_print(a, $"it's in {places}"),
        .path = if (n == 1) fmt.alloc_print(a, $"{one}.{name}") else ""
    };
}

// 文件夹 u 的 index.bsl 转出的 name 是从 m 来的（pub import .session.{Together};，m 是 session）
fn taken_from(u: *const load.Unit, name: []const u8, m: *Checker) bool {
    for d in u.module.decls {
        const im = if (d.data is .import_decl x) x else continue;
        if (!im.is_pub or im.dots != 1 or !im.items.any(|it| => it.name == name)) continue;
        if (fmt.alloc_print(m.al(), $"{u.prefix}.{im.path.join(m.al(), ".")}") == m.src().prefix) return true;
    }
    return false;
}

/// 模块 m 里没有、它外面的一层对外有：io.fs.Watcher 是 io.Watcher
pub fn in_outer(m: *Checker, name: []const u8) ?Whereabouts {
    const units = m.w.prog.units.items;
    var top = m.src().prefix;
    while (top.last_index_of(".")) |k| {
        top = top[0..k];
        for *x, i in m.w.mods, [0..) {
            if (i >= units.len or !units[i].is_index or units[i].prefix != top) continue;
            const s = lookup.exports(x, name) ?? continue;
            const last = if (top.last_index_of(".")) |j| top[j + 1 ..] else top;
            if (s.kind == .module) return .{ // io.fs.path：path 是旁边的模块
                .how = fmt.alloc_print(
                    m.al(), $"it's the module '{top}.{name}', written '{last}.{name}' (import {top})"
                ),
                .path = fmt.alloc_print(m.al(), $"{top}.{name}")
            };
            if (s.kind == .builtin_module or s.kind == .alias and taken_from(&units[i], name, m)) continue;
            return .{
                .how = fmt.alloc_print(m.al(), $"it's '{last}.{name}' (import {top})"),
                .path = fmt.alloc_print(m.al(), $"{top}.{name}")
            };
        }
    }
    return null;
}

/// heap.Arena 换成 mem.Arena，那个模块没 import 的一起补上。at 的末尾是 name
pub fn move_fix(from: *Checker, at: Span, name: []const u8, path: []const u8) void {
    const c = &from.w.mods[at.unit]; // from 是 heap 那个模块，要改的是写它的文件
    const whole = with_module(c, at, name) ?? return;
    const module = path[0..path.last_index_of(".").!];
    const last = module[(if (module.last_index_of(".")) |i| i + 1 else 0)..]; // 自己的包只有一段：geo.Vec
    const write = fmt.alloc_print(c.al(), $"{last}.{path[module.len + 1 ..]}");
    const title = fmt.alloc_print(c.al(), $"change to '{write}'");
    const here = &c.w.prog.units.items[c.unit];
    for *s in c.symbols.items { if (s.kind == .module and s.name == last) return c.fix(title, whole, write); }
    const put = import_line(c.al(), here.text, fmt.alloc_print(c.al(), $"import {module};"));
    c.w.fix(title, &.{
        .{ .span = whole, .text = write },
        .{ .span = .{ .unit = c.unit, .begin = put.begin, .end = put.end }, .text = put.text }
    });
}

/// at 的末尾是 模块.name 的 name：连模块名一起的那一段（math.max 换成 #max 用）；前面不是单独一个名字的是 null
pub fn with_module(c: *Checker, at: Span, name: []const u8) ?Span {
    const text = c.w.prog.units.items[at.unit].text;
    const dot = at.end as usize - name.len;
    if (dot == 0 or text[dot - 1] != '.') return null;
    var i = dot - 1;
    while (i > 0 and (ascii.is_alnum(text[i - 1]) or text[i - 1] == '_')) i -= 1;
    if (i == dot - 1 or (i > 0 and text[i - 1] in .{ '.', ')', ']' })) return null;
    return .{ .unit = at.unit, .begin = i as u32, .end = at.end };
}

/// 同 with_module，前面几段都算上：io.fs.stat 的整个
pub fn with_path(c: *Checker, at: Span) ?Span {
    const text = c.w.prog.units.items[at.unit].text;
    var i = at.begin as usize;
    while (i > 0 and (ascii.is_alnum(text[i - 1]) or text[i - 1] in .{ '_', '.' })) i -= 1;
    if (i > 0 and text[i - 1] in .{ ')', ']', '"' }) return null;
    return .{ .unit = at.unit, .begin = i as u32, .end = at.end };
}

/// 标准库里平常叫 name 的模块的路径
pub fn std_module_path(name: []const u8) ?[]const u8 {
    for x in std_modules { if (x[0] == name) return x[1]; }
    for x in std_deeper { if (x[0] == name) return x[1]; }
    return null;
}

// 写在 import 里才认的：名字太平常（path、url），没认出来的 path.x 多半是局部变量写错了，不往这儿指
const std_deeper = [_][2][]const u8{
    .{ "html", "std.core.text.html" }, .{ "url", "std.core.text.url" }, .{ "glob", "std.core.text.glob" },
    .{ "diff", "std.core.text.diff" },
    .{ "path", "std.io.path" },
    .{ "log", "std.diag.log" },
    .{ "logging", "std.diag.log" },
    .{ "terminal", "std.io.terminal" }, .{ "websocket", "std.http.websocket" }, .{ "markdown", "std.markdown" },
    .{ "system", "std.io.system" },
    .{ "tls", "std.tls" }, .{ "jsonrpc", "std.jsonrpc" }, .{ "lsp", "std.lsp" }, .{ "mcp", "std.mcp" },
    .{ "jwt", "std.crypto.jwt" },
    .{ "jose", "std.crypto.jwt" },
    .{ "totp", "std.crypto.totp" },
    .{ "otp", "std.crypto.totp" },
    .{ "base32", "std.core.base32" },
    .{ "email", "std.mail" },
    .{ "excel", "std.xlsx" },
    .{ "smtp", "std.mail" },
    .{ "mime", "std.mail" },
    .{ "charset", "std.core.text.charset" },
    .{ "encoding", "std.core.text.charset" },
    .{ "iconv", "std.core.text.charset" },
    .{ "codecs", "std.core.text.charset" },
};

/// 标准库里没有、常有人找的模块：说用什么。不认识是空的
pub fn no_such_std(name: []const u8) []const u8 {
    if (name in .{ "ini", "config" })
        return "the standard library reads JSON ('std.core.json'; with comments and trailing commas too: 'json.parse(T, a, text, .{ .jsonc = true })') TOML ('std.core.toml'), YAML ('std.core.yaml') and XML ('std.core.xml'), not this";
    if (name in .{ "sql", "orm", "database", "db", "sqlite", "postgres", "mysql" })
        return "databases are packages of their own: 'basalt add https://github.com/kenconnet666/basalt-query'";
    return "";
}

// 没 import 就用了的标准库模块：平常叫的名字 → 路径（io.println 报 unknown name 'io' 时说 import 哪个、带改法）。
// 只收名字不容易和局部变量撞的；路径都在不在由下面的测试核对
const std_modules = [_][2][]const u8{
    .{ "io", "std.io" }, .{ "fmt", "std.core.fmt" }, .{ "mem", "std.core.mem" }, .{ "math", "std.core.math" },
    .{ "time", "std.core.time" }, .{ "testing", "std.core.testing" }, .{ "thread", "std.thread" },
    .{ "process", "std.io.process" }, .{ "net", "std.io.net" }, .{ "fs", "std.io.fs" }, .{ "sync", "std.thread.sync" },
    .{ "text", "std.core.text" }, .{ "ascii", "std.core.text.ascii" }, .{ "str", "std.core.str" },
    .{ "regex", "std.core.regex" },
    .{ "base64", "std.core.base64" }, .{ "base32", "std.core.base32" },
    .{ "hex", "std.core.hex" },
    .{ "hash", "std.core.hash" },
    .{ "json", "std.core.json" },
    .{ "toml", "std.core.toml" },
    .{ "yaml", "std.core.yaml" },
    .{ "yml", "std.core.yaml" },
    .{ "xml", "std.core.xml" },
    .{ "csv", "std.core.csv" },
    .{ "schema", "std.core.schema" },
    .{ "bytes", "std.core.bytes" },
    .{ "num", "std.core.num" },
    .{ "random", "std.core.random" },
    .{ "rand", "std.core.random" },
    .{ "rng", "std.core.random" },
    .{ "simd", "std.core.simd" },
    .{ "decimal", "std.core.decimal" },
    .{ "fft", "std.core.fft" },
    .{ "fixed", "std.core.fixed" },
    .{ "atomic", "std.core.atomic" },
    .{ "collections", "std.core.collections" }, .{ "sort", "std.core.sort" }, .{ "slice", "std.core.slice" },
    .{ "seq", "std.core.seq" },
    .{ "types", "std.core.types" },
    .{ "fsm", "std.core.fsm" },
    .{ "ecs", "std.core.ecs" },
    .{ "c", "std.core.c" },
    .{ "co", "std.core.co" }, .{ "context", "std.core.context" }, .{ "prof", "std.core.prof" }, .{ "heap", "std.heap" },
    .{ "builtin", "builtin" }, .{ "tasks", "std.thread.tasks" }, .{ "channel", "std.thread.channel" },
    .{ "cli", "std.io.process.cli" },
    .{ "zstd", "std.compress.zstd" },
    .{ "zip", "std.compress.zip" },
    .{ "tar", "std.compress.tar" },
    .{ "crypto", "std.crypto" }, .{ "http", "std.http" }, .{ "compress", "std.compress" }, .{ "gpu", "std.gpu" },
    .{ "html", "std.core.text.html" }, .{ "url", "std.core.text.url" }, .{ "glob", "std.core.text.glob" },
    .{ "diff", "std.core.text.diff" }, .{ "path", "std.io.path" }, .{ "terminal", "std.io.terminal" },
    .{ "markdown", "std.markdown" },
    .{ "websocket", "std.http.websocket" },
    .{ "tls", "std.tls" },
    .{ "mcp", "std.mcp" },
    .{ "mail", "std.mail" },
    .{ "xlsx", "std.xlsx" },
    .{ "image", "std.image" },
    .{ "png", "std.image.png" },
    .{ "charset", "std.core.text.charset" },
    .{ "jwt", "std.crypto.jwt" }, .{ "totp", "std.crypto.totp" },
    .{ "lsp", "std.lsp" }, .{ "leb128", "std.core.mem.leb128" },
};

// 标准库里常用、要 import 才有的名字（容器）：名字 → 在哪个模块
const std_names = [_][2][]const u8{
    .{ "List", "std.core.collections" }, .{ "RawList", "std.core.collections" }, .{ "HashMap", "std.core.collections" },
    .{ "Set", "std.core.collections" }, .{ "Deque", "std.core.collections" },
    .{ "PriorityQueue", "std.core.collections" }, .{ "BitSet", "std.core.collections" },
    .{ "SmallList", "std.core.collections" }, .{ "ArrayHashMap", "std.core.collections" },
    .{ "Channel", "std.thread" }, .{ "Mutex", "std.thread.sync" }, .{ "RwLock", "std.thread.sync" },
    .{ "Atomic", "std.core.atomic" }, .{ "Writer", "std.io" }, .{ "Reader", "std.io" }, // fmt.Writer
    .{ "Condition", "std.thread.sync" }, .{ "Semaphore", "std.thread.sync" }, .{ "WaitGroup", "std.thread.sync" },
    .{ "c_int", "std.core.c" }, .{ "c_uint", "std.core.c" }, .{ "c_long", "std.core.c" }, .{ "c_ulong", "std.core.c" },
    .{ "c_char", "std.core.c" }, .{ "c_short", "std.core.c" }, .{ "c_ushort", "std.core.c" },
    .{ "c_longlong", "std.core.c" }, .{ "c_ulonglong", "std.core.c" },
};

/// 从 at 起写的是标准库的整条路径（std.core.collections.List(i32)、std.io.println）：该 import 什么、然后怎么写；不是就是 null
pub fn std_path(c: *Checker, at: Span) ?StdPath {
    if (at.unit >= c.w.prog.units.items.len) return null;
    const text = c.w.prog.units.items[at.unit].text[at.begin..];
    if (!text.starts_with("std.")) return whole_path(c, at, text);
    if (from_zig.general_allocator(c, at)) |whole| return whole;
    if (from_zig.name_at(c.al(), text)) |z| {
        const n = z[0].len;
        return .{
            .how = fmt.alloc_print(
                c.al(),
                $"in this standard library it's '{z[1].trim_end()}{if (z[1].ends_with(", ")) " V)" else ""}' ('import {z[2]};' or the name from it)"
            ),
            .at = .{ .unit = at.unit, .begin = at.begin, .end = at.begin + n as u32 }, .write = z[1]
        };
    }
    var end: usize = 0;
    var cut: usize = 0; // 最后一段从哪开始：第一个大写开头的（类型），没有就是最后一段
    while (end < text.len and (ascii.is_alnum(text[end]) or text[end] == '_' or text[end] == '.')) : (end += 1) {
        if (text[end] != '.') continue;
        if (cut > 0 and ascii.is_upper(text[cut])) break;
        cut = end + 1;
    }
    var module = text[0 .. #max(cut, 1) - 1];
    const last = text[cut..end];
    const whole = Span{ .unit = at.unit, .begin = at.begin, .end = at.begin + end as u32 };
    for kind in [_][]const u8{ "f16", "f32", "f64" } { // std.math.inf(f32)（Zig）
        const call = fmt.alloc_print(c.al(), $"({kind})");
        if (last not in .{ "inf", "nan" } or !text[end..].starts_with(call)) continue;
        return .{
            .how = fmt.alloc_print(
                c.al(), $"it's 'math.{last}' here, an f64: for an f32 write 'math.{last} as f32' (import std.core.math)"
            ),
            .at = .{ .unit = at.unit, .begin = at.begin, .end = whole.end + call.len as u32 },
            .write = if (kind == "f64") fmt.alloc_print(c.al(), $"math.{last}")
                else fmt.alloc_print(c.al(), $"(math.{last} as {kind})")
        };
    }
    if (phrasebook.limit_elsewhere(last, .module)) |how|
        return .{ .how, .at = whole, .write = phrasebook.limit_name(last) ?? "" }; // std.math.maxInt（Zig）：这里不在那个模块里
    const written = module;
    module = from_zig.std_module(c, module) ?? module;
    if (module != "std" and last.len != 0 and !c.w.prog.std_has(module)) { // 这里没有那个模块：别让人去 import 它
        var parts = RawList([]const u8){};
        for x in written.split(".") { parts.push(c.al(), x); }
        return .{
            .how = fmt.alloc_print(c.al(), $"no module '{written}': {c.w.prog.std_hint(parts.items)}"),
            .at = whole
        };
    }
    if (module == "std" or last.len == 0)
        return .{
            .how = "a module is used by the name it's imported under: after 'import std.io;' it's 'io.println(…)'",
            .at = whole
        };
    return shorter(c, whole, module, last);
}

// 别的包的整条路径（engine.render.save_png(…)）：最长的那个对得上的模块
fn whole_path(c: *Checker, at: Span, text: []const u8) ?StdPath {
    var module: []const u8 = "";
    for *u in c.w.prog.units.items {
        const p = u.prefix;
        if (p.len > module.len
                and p.contains(".")
                and text.len > p.len + 1
                and text[p.len] == '.'
                and text.starts_with(p))
            module = p;
    }
    if (module.len == 0) return null;
    const from = module.len + 1;
    var end = from;
    while (end < text.len and (ascii.is_alnum(text[end]) or text[end] == '_')) end += 1;
    if (end == from) return null;
    return shorter(c, .{ .unit = at.unit, .begin = at.begin, .end = at.begin + end as u32 }, module, text[from..end]);
}

// 整条路径 module.last 该怎么写：import 以后只写短的。该补的那条 import 是下一遍的事（“不认识的名字”带着它的改法）
fn shorter(c: *Checker, whole: Span, module: []const u8, last: []const u8) StdPath {
    if (ascii.is_upper(last[0]))
        return .{
            .how = fmt.alloc_print(
                c.al(),
                $"names aren't written with their whole path: 'import {module}.{{{last}}};' at the top, then '{last}'"
            ),
            .at = whole, .write = last
        };
    const short = module[module.last_index_of(".").! + 1 ..];
    return .{
        .how = fmt.alloc_print(
            c.al(), $"names aren't written with their whole path: 'import {module};' at the top, then '{short}.{last}'"
        ),
        .at = whole, .write = fmt.alloc_print(c.al(), $"{short}.{last}")
    };
}

/// 写成整条路径的：怎么说、那条路径在哪、换成什么（空的是没有改法）
pub const StdPath = struct {
    how: []const u8, at: Span, write: []const u8 = "",
    edits: []const Edit = &.{}, // 要一起改几处的

    /// 上一条报的带上改法
    pub fn offer(self: *const StdPath, c: *Checker) void {
        if (self.edits.len != 0) c.w.fix(self.write, self.edits)
        else if (self.write.len != 0) c.fix(fmt.alloc_print(c.al(), $"write '{self.write}'"), self.at, self.write);
    }
};

// 同文件夹的别的文件里整个 import 了一个叫 name 的模块：照它的写法（自己包里的 types，不是标准库里碰巧同名的那个）
fn beside_import(c: *Checker, name: []const u8) ?[]const u8 {
    const units = c.w.prog.units.items;
    for s in c.src().siblings.items {
        if (s == checker.no_unit or s == c.unit) continue;
        for e in units[s].imports.items {
            const imp = e.decl;
            if (imp.items.len != 0 or imp.glob or imp.path.len == 0 or e.target.unit == checker.no_unit) continue;
            if ((if (imp.alias.len != 0) imp.alias else imp.path[^1]) != name) continue;
            const from = units[s].text[imp.path_span.begin..imp.path_span.end];
            return fmt.alloc_print(
                c.al(), $"import {from}{if (imp.alias.len != 0) fmt.alloc_print(c.al(), $" as {name}") else ""};"
            );
        }
    }
    return null;
}

// 这个文件点名 import 的别的模块里，还有哪个也导出一个 name（不是转出同一个）；写法照它那条 import
fn another_export(c: *Checker, first: *const ast.Import, name: []const u8, at: Span) ?[]const u8 {
    var one: ?*Symbol = null;
    const text = c.w.prog.units.items[c.unit].text;
    for e in c.src().imports.items {
        const imp = e.decl;
        if (imp.items.len == 0 or e.target.member.len != 0 or e.target.unit == checker.no_unit) continue;
        const s = lookup.export_symbol(&c.w.mods[e.target.unit], name, at, true, "") ?? continue;
        if (imp == first) { one = s; continue; }
        if (one == null or one == s) continue;
        const whole = text[imp.path_span.begin..imp.path_span.end];
        return whole[0 .. whole.index_of(".{") ?? whole.len];
    }
    return null;
}

/// 不认识的名字 name（at 处）是标准库里要 import 才有的——模块（io.println(…) 的 io，后面跟着点才算）、容器（List），
/// 或者这个文件已经点名 import 的某个模块也导出它（import ui.dom.{Cx, Node}; 里漏了 button）：
/// 说 import 哪个，带补上那条 import（并进花括号）的改法。报了是 true。what：name / function / type（报错里的叫法）
pub fn missing_import(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    if (phrasebook.read_only_string(c, name)) return false;
    if (at.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[at.unit].text;
    if (at.unit == c.unit) {
        for e in c.src().imports.items {
            const imp = e.decl;
            if (imp.items.len == 0 or e.target.member.len != 0 or e.target.unit == checker.no_unit) continue;
            const m = &c.w.mods[e.target.unit];
            if (lookup.exports(m, name) == null) continue;
            for item in imp.items { // import 里那一项拼错了（cssx）：在那里报过了，照它的意思就是这个名字
                if (lookup.exports(m, item.name) != null) continue;
                var meant = Nearest.to(item.name);
                meant.offer(name);
                if (meant.found() != null) return true;
            }
            const whole = text[imp.path_span.begin..imp.path_span.end]; // 路径连着后面的花括号
            const from = whole[0 .. whole.index_of(".{") ?? whole.len];
            var as_name: []const u8 = ""; // 已经 import 了，只是起了别的名字
            for item in imp.items { if (item.name == name) as_name = item.bound(); }
            if (as_name.len != 0) {
                c.err(
                    "S001", at,
                    fmt.alloc_print(
                        c.al(),
                        $"unknown {what} '{name}': it's imported here under the name '{as_name}' ('import {from}.{{{name} as {as_name}}};')"
                    )
                );
                if (c.span_text(at) == name) c.guess(fmt.alloc_print(c.al(), $"change to '{as_name}'"), at, as_name);
                return true;
            }
            if (another_export(c, imp, name, at)) |other| { // 两个都有（ui.paint 和 ui.style 各有一个 Filter）：不替人挑
                c.err(
                    "S001", at,
                    fmt.alloc_print(
                        c.al(),
                        $"unknown {what} '{name}': '{from}' and '{other}' each export one; add it to the names imported from the one you mean ('import {from}.{{…, {name}}};')"
                    )
                );
                return true;
            }
            c.err(
                "S001", at,
                fmt.alloc_print(
                    c.al(),
                    $"unknown {what} '{name}': the module '{from}' exports it, add it to the names imported from there ('import {from}.{{…, {name}}};')"
                )
            );
            if (list_end(text, imp.items[^1].span.end)) |end| {
                c.fix(
                    fmt.alloc_print(c.al(), $"import '{name}' from '{from}'"),
                    .{ .unit = at.unit, .begin = end, .end = end },
                    fmt.alloc_print(c.al(), $", {name}")
                );
            }
            return true;
        }
    }
    var line: []const u8 = "";
    const dotted = at.end as usize < text.len and text[at.end as usize] == '.';
    if (dotted) if (beside_import(c, name)) |own| {
        line = own;
        c.err(
            "S001", at, fmt.alloc_print(c.al(), $"unknown {what} '{name}': the files next to this one write '{line}'")
        );
    };
    if (dotted and line.len == 0) for d in c.w.prog.packages.items[c.src().package].deps.items { // 依赖里写了这个包，这个文件没 import
        if (d.name.after_last(".") != name) continue;
        line = fmt.alloc_print(c.al(), $"import {d.name};");
        c.err(
            "S001", at,
            fmt.alloc_print(
                c.al(), $"unknown {what} '{name}': the package '{d.name}' isn't imported here, add '{line}'"
            )
        );
        break;
    };
    for m in std_modules {
        if (line.len != 0 or m[0] != name or !dotted) continue;
        if (name.len == 1 and !in_c_module(text[at.end as usize + 1 ..])) continue; // c.a：多半是少了变量 c，不是要这个模块
        const home = if (name == "html" and reads_pages(text[at.end as usize + 1 ..])) "std.html" else m[1];
        line = fmt.alloc_print(c.al(), $"import {home};");
        c.err(
            "S001", at,
            fmt.alloc_print(c.al(), $"unknown {what} '{name}': the module '{home}' isn't imported here, add '{line}'")
        );
    }
    var module: []const u8 = ""; // 名字是从哪个模块里点名 import 的
    for m in std_names {
        if (m[0] != name) continue;
        module = m[1];
        line = fmt.alloc_print(c.al(), $"import {m[1]}.{{{name}}};");
        c.err(
            "S001", at, fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in the module '{m[1]}', add '{line}'")
        );
    }
    if (line.len == 0) return false;
    const title = fmt.alloc_print(c.al(), $"add '{line}'");
    // 这个模块已经有一条点名的 import（import std.core.collections.{List};）：名字并进它的花括号里，不另起一行
    if (module.len != 0) {
        const head = fmt.alloc_print(c.al(), $"import {module}.{{");
        if (text.index_of(head)) |h| {
            if (list_end(text, (h + head.len) as u32)) |end| {
                c.fix(title, .{ .unit = at.unit, .begin = end, .end = end }, fmt.alloc_print(c.al(), $", {name}"));
                return true;
            }
        }
    }
    const put = import_line(c.al(), text, line);
    c.fix(title, .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

// html.parse、html.Node 是读网页的 std.html；html.text、html.escape 是放进网页的字 std.core.text.html
fn reads_pages(rest: []const u8) bool {
    const word = rest[0 .. rest.index_where(|c| => !ascii.is_alnum(c)) ?? rest.len];
    return word in .{
        "parse", "fragment", "Node", "Selector", "Tag", "Tokenizer", "problem", "write", "find", "all", "select"
    };
}

/// 上一条报的带上改法：name 的声明（名字写在 at）前面加 pub。改的是别的文件，算猜的
pub fn pub_fix(c: *Checker, name: []const u8, at: Span) void {
    if (at.unit >= c.w.prog.units.items.len or at.begin == 0) return;
    const text = c.w.prog.units.items[at.unit].text;
    if (at.begin >= text.len) return;
    const line = if (text[0..at.begin].last_index_of("\n")) |i| i + 1 else 0;
    const before = text[line..at.begin]; // “    @inline fn ”
    for word in [_][]const u8{ "extern ", "fn ", "const ", "var " } {
        const k = before.index_of(word) ?? continue;
        if (k != 0 and before[k - 1] != ' ') continue;
        const put = (line + k) as u32;
        return c.guess(
            fmt.alloc_print(c.al(), $"mark '{name}' pub"),
            .{ .unit = at.unit, .begin = put, .end = put },
            "pub "
        );
    }
}

// 同一个文件夹（同一个包）的另一个文件里有，只是没写 pub
fn hidden_nearby(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    for i in c.src().siblings.items {
        if (i == checker.no_unit) continue;
        const m = &c.w.mods[i];
        const s = &m.symbols.items[m.syms.get(name) ?? continue];
        if (s.is_pub or s.is_import or s.decl == null) continue;
        c.err("S001", at, fmt.alloc_print(
            c.al(),
            $"unknown {what} '{name}': '{io.path.file_name(m.src().path)}' has one, for itself only; mark it 'pub' there to use it here"
        ));
        pub_fix(c, name, s.span);
        return true;
    }
    return false;
}

// 名字就是同一个包、同一个文件夹里的一个文件（from_zig.general_allocator(…)，from_zig.bsl 就在旁边）：少一条 import
fn module_nearby(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    const u = c.src();
    if (what == "type" or u.is_c or c.w.prog.packages.items[u.package].implicit) return false; // 散文件的由 loose_file 说
    const here = c.w.prog.list_dir(io.path.parent(u.path));
    const file = fmt.alloc_print(c.al(), $"{name}.bsl");
    if (!here.files.items.contains(file) or io.path.file_name(u.path) == file) return false;
    const line = fmt.alloc_print(c.al(), $"import .{name};");
    c.err(
        "S001", at,
        fmt.alloc_print(c.al(), $"unknown {what} '{name}': '{file}' is the file next to this one, add '{line}'")
    );
    const put = import_line(c.al(), u.text, line);
    c.fix(fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

/// 不认识的名字 name 就在手边的另一个文件里：整个 import 了的模块导出它（import .geo; … alpha()，要写 geo.alpha()），
/// 或者没有 package.jsonc 的几个文件里旁边那个有。专门登记过的说法（missing_import、function_elsewhere）都没有了再问它
pub fn another_file(c: *Checker, at: Span, name: []const u8, what: []const u8) bool {
    if (at.unit != c.unit) return false;
    if (hidden_nearby(c, at, name, what) or module_nearby(c, at, name, what)) return true;
    const beside = loose_file(c, at.unit, name);
    for e in c.src().imports.items {
        const imp = e.decl;
        if (imp.items.len != 0 or imp.glob or imp.path.len == 0 or e.target.member.len != 0
            or e.target.unit == checker.no_unit) continue;
        const m = &c.w.mods[e.target.unit];
        const there = lookup.exports(m, name) ?? continue;
        if (m.src().is_c or there.kind == .module) continue;
        if (beside != null and m.src().package != c.src().package) continue; // 旁边的文件里也有：说的多半是它，不是 std 里碰巧同名的
        const whole = fmt.alloc_print(c.al(), $"{if (imp.alias.len != 0) imp.alias else imp.path[^1]}.{name}");
        c.err(
            "S001", at,
            fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in a module imported here, write '{whole}'")
        );
        if (c.span_text(at) == name) c.fix(fmt.alloc_print(c.al(), $"change to '{whole}'"), at, whole);
        return true;
    }
    const file = beside ?? return false;
    const line = fmt.alloc_print(c.al(), $"import .{file};");
    const then = if (file == name) "" else fmt.alloc_print(c.al(), $" and write '{file}.{name}'");
    c.err(
        "S001", at,
        fmt.alloc_print(c.al(), $"unknown {what} '{name}': it's in the file next to this one, add '{line}'{then}")
    );
    const put = import_line(c.al(), c.src().text, line);
    c.fix(fmt.alloc_print(c.al(), $"add '{line}'"), .{ .unit = at.unit, .begin = put.begin, .end = put.end }, put.text);
    return true;
}

// 没有 package.jsonc 的几个文件（basalt run main.bsl）各看各的：旁边哪个文件叫 name、或者 pub 了 name，给出它的名字。
// 只在报错时看一眼磁盘；一堆不相干的脚本放在一起的文件夹（文件多）不看
fn loose_file(c: *Checker, unit: u32, name: []const u8) ?[]const u8 {
    const prog = c.w.prog;
    const u = &prog.units.items[unit];
    if (!prog.packages.items[u.package].implicit or u.is_c) return null;
    const dir = io.path.parent(u.path);
    const files = prog.list_dir(dir).bsl.items;
    if (files.len > 32) return null;
    const own = io.path.file_name(u.path);
    for f in files { if (f != own and f[0 .. f.len - ".bsl".len] == name) return name; }
    for f in files {
        if (f == own) continue;
        const text = io.read_file(io.blocking(), c.al(), io.path.join(c.al(), dir, f)) catch continue;
        for word in [_][]const u8{ "fn", "const", "var" } {
            const from = fmt.alloc_print(c.al(), $"\npub {word} {name}");
            const at = if (text.starts_with(from[1..])) from.len - 1
                else (text.index_of(from) ?? continue) + from.len;
            if (at < text.len and (ascii.is_alnum(text[at]) or text[at] == '_')) continue;
            return f[0 .. f.len - ".bsl".len];
        }
    }
    return null;
}

// 点后面的是不是 std.core.c 里的名字
fn in_c_module(rest: []const u8) bool {
    if (rest.starts_with("c_")) return true;
    for x in [_][]const u8{ "Timespec", "span", "dupe_z", "free_z" } { if (rest.starts_with(x)) return true; }
    return false;
}

/// 一处改动：[begin, end) 换成 text
pub const Put = struct { begin: u32, end: u32, text: []const u8 };

/// 文件里加一条 import（line 是整条，带分号）怎么改
pub fn import_line(a: mem.Allocator, text: []const u8, line: []const u8) Put {
    const place = import_place(text);
    const spot = among_imports(text, place, line) ?? place;
    if (spot != place or import_words(text[place..]) != 0 or place as usize >= text.len or text[place] == '\n')
        return .{ .begin = spot, .end = spot, .text = fmt.alloc_print(a, $"{line}\n") };
    // 这个文件的第一条 import：和后面的声明隔一行。写成一处替换（后面那个字换成 这一行 + 空行 + 它），不写成同一位置的
    // 一个插入加一个替换（各个编辑器套用的先后不一样）。一次查出好几条要补的，它们互相重叠：basalt fix 这一遍只套头一条，
    // 下一遍别的插在它前面
    return .{
        .begin = place, .end = place + 1,
        .text = fmt.alloc_print(a, $"{line}\n\n{text[place .. place + 1]}")
    };
}

/// 从文件夹 dir 里的文件 import 自己包的 file 怎么写：同一个文件夹、它下面的写 .x，上一层的写 ..x，别处的写全名。
/// 文件夹的 index.bsl 就是那个文件夹；包最外层的 index.bsl 没有名字能写，是 null
pub fn module_path(
    a: mem.Allocator, pk: *const load.Package, dir: []const u8, file: []const u8, is_index: bool
) ?[]const u8 {
    const tag = load.variant_tag(io.path.file_name(file)); // sock.windows.bsl：平台的变体，import 写 .sock
    const tail = ".bsl".len + (if (tag) |t| t.len + 1 else 0);
    const whole = if (is_index) io.path.parent(file) else file[0 .. file.len - tail];
    if (whole.len <= pk.dir.len) return null;
    const up = io.path.parent(dir);
    const top = if (io.path.inside(whole, dir)) dir
        else if (dir.len > pk.dir.len and io.path.inside(whole, up)) up
        else pk.dir;
    if (whole.len <= top.len) return null; // 上一层文件夹自己
    const head = if (top.len == dir.len) "."
        else if (top.len == up.len and dir.len > pk.dir.len) ".."
        else if (pk.implicit) return null // 没有包描述的文件夹：没有全名
        else fmt.alloc_print(a, $"{pk.name}.");
    const out = fmt.alloc_print(a, $"{head}{whole[top.len + 1 ..]}");
    for *ch in out { if (ch.* == '/' or ch.* == '\\') ch.* = '.'; }
    return out;
}

// import x.{a, b} 的花括号里再加一个名字插在哪：from（花括号里面）之后那个 } 前面最后一个名字的后面
// （} 自己占一行、末尾带逗号的也接在名字后面，不落到下一行去）；没有 } 是 null
pub fn list_end(text: []const u8, from: u32) ?u32 {
    var at = from as usize + (text[from as usize ..].index_of_byte('}') ?? return null);
    while (at > from as usize and text[at - 1] <= ' ') at -= 1; // 空白、换行
    if (at > from as usize and text[at - 1] == ',') at -= 1;
    return at as u32;
}

// 开头是 import、pub import、auto import 时这几个字多长；不是是 0
fn import_words(line: []const u8) usize {
    for w in [_][]const u8{ "import ", "pub import ", "auto import " } { if (line.starts_with(w)) return w.len; }
    return 0;
}

// 从 first 起的那一段 import 里 line 该插在哪：标准库的在前、别的包的在中间、自己的（. 开头）在后，同一类照字母排；
// 插在最后一条该在它前面的后面（原来没排过序的也不乱动）。都该在它后面的是 null
fn among_imports(text: []const u8, first: u32, line: []const u8) ?u32 {
    const order: Fn([]const u8) u8 = |path| => if (path.starts_with("std.")) 0 else if (path.starts_with(".")) 2 else 1;
    const mine = line[import_words(line)..];
    var spot: ?u32 = null;
    var at = first as usize;
    while (at < text.len) {
        const rest = text[at..];
        const words = import_words(rest);
        if (words == 0) { // 隔着的空行跳过；别的就是到头了
            if (rest[0] != '\n' and rest[0] != '\r') break;
            at += 1;
            continue;
        }
        const end = at + (rest.index_of_byte(';') ?? break); // 花括号里的名字可能占几行
        const next = end + (text[end..].index_of_byte('\n') ?? break) + 1;
        const path = text[at + words .. end + 1];
        const by = order(path) as i32 - order(mine) as i32;
        if (by < 0 or (by == 0 and path.compare(mine) < 0)) spot = next as u32;
        at = next;
    }
    return spot;
}

/// 补一条 import 插在哪：第一条 import 前面；一条也没有就在开头的注释和空行后面
pub fn import_place(text: []const u8) u32 {
    var at: usize = 0;
    var first: ?usize = null; // 开头的注释、空行过去以后的第一行
    var in_block = false; // //* … *// 里
    while (at < text.len) {
        const end = at + (text[at..].index_of_byte('\n') ?? text.len - at);
        const line = text[at..end].trim();
        if (!in_block and (line.starts_with("import ") or line.starts_with("pub import "))) return at as u32;
        if (first == null) {
            if (in_block) {
                if (line.ends_with("*//")) in_block = false;
            } else if (line.starts_with("//*") and !line.ends_with("*//")) {
                in_block = true;
            } else if (line.len != 0 and !line.starts_with("//")) {
                first = at;
            }
        }
        at = end + 1;
    }
    return (first ?? 0) as u32;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "补 import 的表：每个模块的路径在标准库里都在、每个名字都是那个模块导出的" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const std_dir = io.path.join(al, io.path.parent(#src().file), "../../../std");
    for all in [_][]const [2][]const u8{ &std_modules, &std_deeper } {
        for m in all {
            if (m[1] == "builtin") continue; // 编译器给的，不在标准库里
            try #expect(m[1].starts_with("std."));
            const rel = m[1]["std.".len..].replace(al, ".", "/");
            const dir = io.path.join(al, std_dir, rel);
            const file = fmt.alloc_print(al, $"{dir}.bsl");
            if (io.exists(io.blocking(), dir) or io.exists(io.blocking(), file)) continue;
            // 不是文件夹也不是文件：上一层的 index.bsl 再导出的（std.core.seq 是 std/core/index.bsl 里的 pub import .collections.seq;）
            const up = try io.read_file(io.blocking(), al, io.path.join(al, io.path.parent(dir), "index.bsl"));
            try #expect(up.contains(fmt.alloc_print(al, $".{io.path.file_name(dir)};"))
                and up.contains("pub import ."));
        }
    }
    // 反过来：核心包转出的模块表里都有（新加了模块忘了加进来，没 import 时就不会说该 import 哪个）
    const core = try io.read_file(io.blocking(), al, io.path.join(al, std_dir, "core/index.bsl"));
    var lines = core.lines();
    while (lines.next()) |line| {
        const path = line.strip_prefix("pub import .") ?? continue;
        const one = path[0 .. path.index_of(";") ?? continue];
        if (one.contains("{")) continue;
        const name = one[(if (one.last_index_of(".")) |k| k + 1 else 0)..];
        var known = false;
        for m in std_modules { known = known or m[0] == name; }
        if (!known) io.println($"std_modules lacks '{name}'");
        try #expect(known);
    }
    for m in std_names { // 文件夹看它的 index.bsl 转出的，文件看它自己声明的
        const at = io.path.join(al, std_dir, m[1]["std.".len..].replace(al, ".", "/"));
        const folder = io.exists(io.blocking(), at);
        const text = try io.read_file(
            io.blocking(), al, fmt.alloc_print(al, $"{at}{if (folder) "/index" else ""}.bsl")
        );
        try #expect(if (folder) text.contains(fmt.alloc_print(al, $"{m[0]},"))
            or text.contains(fmt.alloc_print(al, $"{m[0]}}}"))
            else text.contains(fmt.alloc_print(al, $"pub const {m[0]} =")) // 泛型的：pub const Atomic(T: type) =
            or text.contains(fmt.alloc_print(al, $"pub const {m[0]}(")));
    }
}

test "补 import 插在哪：第一条 import 前面；没有就在开头的注释和空行后面的第一行" {
    try #expect(import_place("") == 0 and import_place("const x = 1;\n") == 0);
    try #expect(import_place("// 说明\n\nconst x = 1;\n") == "// 说明\n\n".len);
    try #expect(import_place("//*\n说明\nimport 不算\n*//\n\npub fn main() void {}\n")
        == "//*\n说明\nimport 不算\n*//\n\n".len);
    try #expect(import_place("// 说明\nimport std.io;\nconst x = 1;\n") == "// 说明\n".len);
    try #expect(import_place("const x = 1;\npub import .a;\n") == "const x = 1;\n".len);
}
