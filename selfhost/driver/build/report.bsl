//*
诊断怎么打：命令行的（位置、源码片段、附注）和 --format=json 的（一条一行）。
*//

import std.core.mem;
import std.core.text.{LineIndex};
import std.core.fmt;
import std.io;
import std.core.collections.{List, RawList};
import basalt.syntax.lexer;
import basalt.front.load;
import basalt.front.checker.{Span, Severity, Diag, World};
import ..colors;
import std.core.json;

// ---------------------------------------------------------------- 诊断

// 每个模块的行表（按需建）
pub const Lines = struct {
    al: mem.Allocator,
    p: *load.Program,
    tables: RawList(?LineIndex) = .{},

    pub fn init(al: mem.Allocator, p: *load.Program) Lines {
        var l = Lines{ .al, .p };
        for _ in p.units.items { l.tables.push(al, null); }
        return l;
    }

    pub fn get(self: *Lines, unit: u32) *LineIndex {
        if (self.tables.items[unit] == null)
            self.tables.items[unit] = LineIndex.init(self.al, self.p.units.items[unit].text);
        return &self.tables.items[unit].!;
    }
};

// --comptime-profile：编译期求值花在哪（步数是解释器数的，大致和时间成正比）。两张表：函数按自己的步数（不算它调的），
// 求值的地方（comptime 表达式、常量的初值、编译期的实参）按总步数；各列前 25 个
pub fn print_comptime_profile(al: mem.Allocator, p: *load.Program, w: *World) void {
    const st = &w.ct_stats;
    const all: u64 = if (st.steps == 0) 1 else st.steps;
    io.eprintln($"compile-time evaluation: {st.steps} steps in {st.runs} evaluations");
    const Row = struct { name: []const u8, calls: u64, own: u64, total: u64 };
    var fns = List(Row).init(al);
    defer fns.deinit();
    var fi = st.fns.iter();
    while (fi.next()) |e| {
        fns.push(.{ .name = e.key.display, .calls = e.value.calls, .own = e.value.own, .total = e.value.total });
    }
    fns.items.sort_by(|x, y| => x.own > y.own);
    io.eprintln($"   self        steps   with callees      calls  function");
    for f in fns.items[0..#min(fns.items.len, 25)] {
        const name = if (f.name.len > 100) f.name[0..100] else f.name;
        io.eprintln($"{f.own * 1000 / all / 10:>5}.{f.own * 1000 / all % 10}% {f.own:>12} {f.total:>14} {f.calls:>10}  {name}");
    }
    const Site = struct { at: Span, runs: u64, steps: u64 };
    var sites = List(Site).init(al);
    defer sites.deinit();
    var si = st.sites.iter();
    while (si.next()) |e| { sites.push(.{ .at = e.value.at, .runs = e.value.runs, .steps = e.value.steps }); }
    sites.items.sort_by(|x, y| => x.steps > y.steps);
    var lines = Lines.init(al, p);
    io.eprintln($"  total        steps       runs  evaluated at");
    for s in sites.items[0..#min(sites.items.len, 25)] {
        const place = if (s.at.unit >= p.units.items.len) "(no place)"
            else fmt.alloc_print(
                al, $"{io.path.display(al, p.units.items[s.at.unit].path)}:{lines.get(s.at.unit).line_of(s.at.begin)}"
            );
        io.eprintln($"{s.steps * 1000 / all / 10:>5}.{s.steps * 1000 / all % 10}% {s.steps:>12} {s.runs:>10}  {place}");
    }
}
// 文件:行:列: error[S002]: 说明（附注缩进两格），接在 out 后面
pub fn write_diag(
    out: *RawList(u8), @arena al: mem.Allocator, lines: *Lines, sev: Severity, code: []const u8, s: Span,
    message: []const u8
) void {
    const kind = switch (sev) {
        .error_ => "error",
        .warning => "warning",
        .note => "note",
        .hint => "hint",
    };
    const tag = if (code.len != 0) fmt.alloc_print(al, $"{kind}[{code}]") else kind;
    const indent = if (sev == .note) "  " else "";
    const ink = Ink.of(sev);
    if (s.unit >= lines.p.units.items.len) {
        out.print(al, $"{indent}{ink.tag}{tag}:{ink.end} {ink.say}{message}{ink.end}\n");
        return;
    }
    const ls = lines.get(s.unit);
    const path = io.path.display(al, lines.p.units.items[s.unit].path);
    out.print(
        al,
        $"{indent}{ink.place}{path}:{ls.line_of(s.begin)}:{ls.col_of(s.begin)}:{ink.end} {ink.tag}{tag}:{ink.end} {ink.say}{message}{ink.end}\n"
    );
    snippet(out, al, ls, indent, s.begin, s.end, &ink);
}

// 诊断的颜色（同 clang、rustc：位置和说明加粗，错误红、警告紫、附注青，^ 绿）；不要颜色时都是空的
const Ink = struct {
    place: []const u8 = "",
    tag: []const u8 = "",
    say: []const u8 = "",
    caret: []const u8 = "",
    end: []const u8 = "",

    fn of(sev: Severity) Ink {
        if (!colors.on()) return .{};
        const strong = sev == .error_ or sev == .warning;
        return .{
            .place = if (strong) "\x1b[1m" else "", .say = if (strong) "\x1b[1m" else "", .caret = "\x1b[1;32m",
            .end = "\x1b[m",
            .tag = switch (sev) { .error_ => "\x1b[1;31m", .warning => "\x1b[1;35m", .note, .hint => "\x1b[1;36m" }
        };
    }
};

const widest = 240; // 诊断下面印的那一行最多这么多字节

// 诊断下面的那一行源码和 ^：^ 对齐到列（按码点数空格；制表符保留），长度按这一行里的部分
fn snippet(
    out: *RawList(u8), @arena al: mem.Allocator, ls: *const LineIndex, indent: []const u8, begin: u32, end: u32,
    ink: *const Ink
) void {
    const text = ls.text;
    const line = ls.line_of(begin);
    const first = ls.starts[line - 1] as usize;
    var stop = if (line < ls.starts.len) ls.starts[line] as usize else text.len;
    while (stop > first and (text[stop - 1] == '\n' or text[stop - 1] == '\r')) stop -= 1;
    // 很长的一行（压成一行的数据、不是源码的文件）只印出事的那一段，前后写 …
    var from = first;
    const at = #min(begin as usize, stop);
    if (stop - first > widest) {
        from = #max(first, at -| widest / 3);
        while (from > first and text[from] & 0xC0 == 0x80) from -= 1;
        var to = #min(stop, from + widest);
        while (to < stop and text[to] & 0xC0 == 0x80) to += 1;
        stop = to;
    }
    for ch in text[from..stop] { if (ch < 0x20 and ch != '\t') return; } // 不是文字（二进制的文件）：印出来是乱码
    const cut_front = from > first;
    const cut_back = stop < (if (line < ls.starts.len) ls.starts[line] as usize else text.len)
        and text[stop] != '\n' and text[stop] != '\r';
    var pad: RawList(u8) = .{};
    if (cut_front) pad.push(al, ' ');
    for ch in text[from..at] {
        if (ch & 0xC0 != 0x80) pad.push(al, if (ch == '\t') '\t' else ' ');
    }
    const last = #min(#max(end as usize, begin as usize + 1), stop);
    var width: usize = 0;
    if (begin as usize < last) {
        for ch in text[begin as usize .. last] {
            if (ch & 0xC0 != 0x80) width += 1;
        }
    }
    var carets: RawList(u8) = .{};
    for _ in [0..#max(width, 1)) { carets.push(al, '^'); }
    out.print(
        al, $"{indent}    {if (cut_front) "…" else ""}{text[from..stop]}{if (cut_back) "…" else ""}\n"
    );
    out.print(al, $"{indent}    {pad.items}{ink.caret}{carets.items}{ink.end}\n");
}

// 改法改的是哪：多半就是报错的这个文件，没写依赖的是 package.jsonc
fn fix_place(@arena al: mem.Allocator, f: *const lexer.Fix, path: []const u8, ls: *const LineIndex) ?[]const u8 {
    if (f.file.len == 0) return json_span(al, path, ls, f.begin, f.end);
    const other = LineIndex.init(al, io.read_file(io.blocking(), al, f.file) catch return null);
    return json_span(al, io.path.display(al, f.file), &other, f.begin, f.end);
}

// 装模块时报的：文件和字节位置（行列按那个文件的内容算）
pub fn print_load_diag(@arena al: mem.Allocator, d: load.Diag, json_form: bool) void {
    const path = io.path.display(al, d.file);
    const ink = Ink.of(.error_);
    const text = io.read_file(io.blocking(), al, d.file) catch {
        if (json_form) {
            io.eprintln($"{{\"severity\":\"error\",\"code\":{json.quote(al, d.code).!},\"file\":{json.quote(al, path).!},\"message\":{json.quote(al, d.message).!}}}");
        } else {
            io.eprintln($"{ink.place}{path}:{ink.end} {ink.tag}error[{d.code}]:{ink.end} {ink.say}{d.message}{ink.end}");
        }
        return;
    };
    const ls = LineIndex.init(al, text);
    if (json_form) {
        var out = List(u8).init(al);
        out.append_slice(fmt.alloc_print(
            al,
            $"{{\"severity\":\"error\",\"code\":{json.quote(al, d.code).!},{json_span(al, path, &ls, d.begin, d.end)},\"message\":{json.quote(al, d.message).!}"
        ));
        if (d.fix) |f| if (fix_place(al, &f, path, &ls)) |place|
            out.append_slice(fmt.alloc_print(
                al,
                $",\"fixes\":[{{\"title\":{json.quote(al, f.title).!},\"edits\":[{{{place},\"text\":{json.quote(al, f.text).!}}}]{if (f.guess) ",\"guess\":true" else ""}}}]"
            ));
        out.push('}');
        io.eprintln(out.items);
        out.deinit();
        return;
    }
    io.eprintln($"{ink.place}{path}:{ls.line_of(d.begin)}:{ls.col_of(d.begin)}:{ink.end} {ink.tag}error[{d.code}]:{ink.end} {ink.say}{d.message}{ink.end}");
    var below: RawList(u8) = .{};
    snippet(&below, al, &ls, "", d.begin, d.end, &ink);
    io.eprint(below.items);
}

// ---------------------------------------------------------------- 一条一行的 JSON 诊断（--format=json）

// "file":…,"line":…,"col":…,"end_line":…,"end_col":…（行列从 1 数，列按码点）
fn json_span(al: mem.Allocator, path: []const u8, ls: *const LineIndex, begin: u32, end0: u32) []const u8 {
    const end = #max(begin, end0);
    return fmt.alloc_print(
        al,
        $"\"file\":{json.quote(al, path).!},\"line\":{ls.line_of(begin)},\"col\":{ls.col_of(begin)},\"end_line\":{ls.line_of(end)},\"end_col\":{ls.col_of(end)}"
    );
}

fn json_where(al: mem.Allocator, lines: *Lines, s: Span) []const u8 {
    if (s.unit >= lines.p.units.items.len) return "\"file\":null";
    return json_span(al, io.path.display(al, lines.p.units.items[s.unit].path), lines.get(s.unit), s.begin, s.end);
}

fn severity_word(sev: Severity) []const u8 {
    return switch (sev) {
        .error_ => "error",
        .warning => "warning",
        .note => "note",
        .hint => "hint",
    };
}

pub fn json_diag(al: mem.Allocator, lines: *Lines, d: *const Diag) []const u8 {
    var out = List(u8).init(al);
    out.append_slice(fmt.alloc_print(al, $"{{\"severity\":\"{severity_word(d.severity)}\""));
    if (d.code.len != 0) out.append_slice(fmt.alloc_print(al, $",\"code\":{json.quote(al, d.code).!}"));
    out.append_slice(fmt.alloc_print(
        al, $",{json_where(al, lines, d.span)},\"message\":{json.quote(al, d.message).!}"
    ));
    if (d.notes.items.len != 0) {
        out.append_slice(",\"notes\":[");
        for n, i in d.notes.items, [0..) {
            if (i != 0) out.push(',');
            out.append_slice(fmt.alloc_print(
                al,
                $"{{\"severity\":\"note\",{json_where(al, lines, n.span)},\"message\":{json.quote(al, n.message).!}}}"
            ));
        }
        out.push(']');
    }
    if (d.fixes.items.len != 0) {
        out.append_slice(",\"fixes\":[");
        for f, i in d.fixes.items, [0..) {
            if (i != 0) out.push(',');
            out.append_slice(fmt.alloc_print(al, $"{{\"title\":{json.quote(al, f.title).!},\"edits\":["));
            for e, k in f.edits, [0..) {
                if (k != 0) out.push(',');
                out.append_slice(fmt.alloc_print(
                    al, $"{{{json_where(al, lines, e.span)},\"text\":{json.quote(al, e.text).!}}}"
                ));
            }
            out.append_slice(if (f.guess) "],\"guess\":true}" else "]}");
        }
        out.push(']');
    }
    out.push('}');
    return out.to_owned_slice();
}
