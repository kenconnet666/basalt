//*
往 package.jsonc 里加一项依赖，别的文字（注释、空白、次序）照原样：basalt add 写文件用，没写依赖的报错带的改法也用。
*//
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import basalt.syntax.lexer.{Fix};

/// 加了 entry（"名字": { "path": "…" }）以后的整份文字：有 deps 就放在它的 { 后面，没有就在最外层的 } 前面加一个
pub fn with_dep(@arena al: mem.Allocator, text: []const u8, entry: []const u8) []const u8 {
    if (top_key_object(text, "deps")) |at| return into_object(al, text, at, entry);
    // 最外层的最后一个值后面补逗号（注释里的不算：// 名字 后面补就补进注释里了），"deps" 接在那一行的末尾（行尾的注释跟着原来的值）
    const last = last_value_end(text);
    const comma = last > 0 and text[last - 1] != ',' and text[last - 1] != '{';
    var eol = last;
    while (eol < text.len and text[eol] != '\n' and text[eol] != '\r') eol += 1;
    if (text[last..eol].index_of("}") != null) eol = last; // 同一行就是收尾的 }：接在值后面
    const line = text[if (text[0..last].last_index_of("\n")) |i| i + 1 else 0..last]; // 缩进同上面那一行
    const pad = line[0 .. line.len - line.trim_start().len];
    return fmt.alloc_print(
        al,
        $"{text[0..last]}{if (comma) "," else ""}{text[last..eol]}\n{if (pad.len == 0) "    " else pad}\"deps\": {{ {entry} }}{text[eol..]}"
    );
}

/// 同样的事写成一处改动：file 的 text 里换掉哪一段
pub fn dep_fix(@arena al: mem.Allocator, file: []const u8, text: []const u8, name: []const u8, path: []const u8) Fix {
    const new = with_dep(al, text, fmt.alloc_print(al, $"\"{name}\": {{ \"path\": \"{path}\" }}"));
    var same: usize = 0; // 头上、尾上一样的那些不动
    while (same < text.len and text[same] == new[same]) same += 1;
    var tail: usize = 0;
    while (tail < text.len - same and text[text.len - 1 - tail] == new[new.len - 1 - tail]) tail += 1;
    return .{
        .title = fmt.alloc_print(al, $"add '{name}' to the deps of package.jsonc"), .file,
        .begin = same as u32, .end = (text.len - tail) as u32, .text = new[same .. new.len - tail]
    };
}

// 往 at 处的 { 后面加一项。照那一行的缩进另起一行；里面本来就写在一行上的（{ "a": … }）接在同一行
fn into_object(@arena al: mem.Allocator, text: []const u8, at: usize, entry: []const u8) []u8 {
    const head = text[0 .. at + 1];
    const rest = text[at + 1 ..];
    const line = head[(if (head.last_index_of("\n")) |i| i + 1 else 0)..];
    const pad = line[0 .. line.len - line.trim_start().len];
    const inner = if (pad.len == 0) "    " else fmt.alloc_print(al, $"{pad}{pad}");
    const next = rest.trim_start();
    if (next.starts_with("}")) return fmt.alloc_print(al, $"{head}\n{inner}{entry},\n{pad}{next}");
    const same_line = !rest[0 .. rest.len - next.len].contains("\n") and !next.starts_with("//");
    if (same_line) return fmt.alloc_print(al, $"{head} {entry}, {next}");
    return fmt.alloc_print(al, $"{head}\n{inner}{entry},{rest}");
}

// package.jsonc 的文字按有意义的记号走（保留注释、只插一段的改写用）：跳过空白和注释，字符串整个是一个记号
const Token = struct { ch: u8, begin: usize, end: usize }; // ch：字符串是 '"'（[begin, end) 含引号），别的是那个字符

const Jsonc = struct {
    text: []const u8,
    i: usize = 0,

    fn next(self: *Jsonc) ?Token {
        const t = self.text;
        while (self.i < t.len) {
            const ch = t[self.i];
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                self.i += 1;
            } else if (ch == '/' and self.i + 1 < t.len and t[self.i + 1] == '/') {
                self.i = t.line_end(self.i);
            } else if (ch == '/' and self.i + 1 < t.len and t[self.i + 1] == '*') {
                self.i += 2;
                while (self.i + 1 < t.len and !(t[self.i] == '*' and t[self.i + 1] == '/')) self.i += 1;
                self.i = #min(self.i + 2, t.len);
            } else if (ch == '"') {
                const begin = self.i;
                self.i += 1;
                while (self.i < t.len and t[self.i] != '"') self.i += if (t[self.i] == '\\') 2 else 1;
                self.i = #min(self.i + 1, t.len);
                return .{ .ch, .begin, .end = self.i };
            } else {
                self.i += 1;
                return .{ .ch, .begin = self.i - 1, .end = self.i };
            }
        }
        return null;
    }
};

// 最外层对象收尾的 } 之前最后一个有意义的字符（跳过空白和注释）的后面
fn last_value_end(text: []const u8) usize {
    var it = Jsonc{ .text };
    var depth: u32 = 0;
    var last: usize = 0;
    while (it.next()) |tok| {
        if (tok.ch == '}' or tok.ch == ']') {
            depth -|= 1;
            if (depth == 0) return last;
        } else if (tok.ch == '{' or tok.ch == '[') {
            depth += 1;
        }
        last = tok.end;
    }
    return last;
}

// 最外层对象里 "key" 的值是对象时，它的 { 的字节位置（跳过注释和字符串）；没有是 null
fn top_key_object(text: []const u8, key: []const u8) ?usize {
    var it = Jsonc{ .text };
    var depth: u32 = 0;
    var last_string: []const u8 = "";
    var after_colon = false;
    while (it.next()) |tok| {
        switch (tok.ch) {
            '"' => if (depth == 1 and !after_colon) {
                last_string = text[tok.begin + 1 .. #max(tok.begin + 1, tok.end - 1)];
            },
            '{', '[' => {
                if (tok.ch == '{' and depth == 1 and after_colon and last_string == key) return tok.begin;
                depth += 1;
                after_colon = false;
            },
            '}', ']' => depth -|= 1,
            ':' => if (depth == 1) {
                after_colon = true;
            },
            ',' => if (depth == 1) {
                after_colon = false;
                last_string = "";
            },
            else => {},
        }
    }
    return null;
}

test "basalt add 改 package.jsonc：找最外层 deps 的 {、最后一个值的后面（注释、字符串里的括号和引号不算）" {
    const t1 = "// a { comment\n{\n  \"name\": \"x{\", /* } \" */\n  \"deps\": {\n    \"y\": { \"path\": \"../y\" },\n  },\n}\n";
    const at = top_key_object(t1, "deps").!;
    try #expect(t1[at] == '{' and t1[at - 8 .. at - 2] == "\"deps\"");
    try #expect(top_key_object(t1, "name") == null); // 值是字符串
    try #expect(top_key_object("{ \"x\": { \"deps\": {} } }", "deps") == null); // 不在最外层
    // 加一项：照文件的缩进；空的、写在一行上的、已经分了行的
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const put = |t: []const u8| => into_object(arena.allocator(), t, top_key_object(t, "deps").!, "\"z\": 1");
    try #expect(put("{\n  \"deps\": {},\n}\n") == "{\n  \"deps\": {\n    \"z\": 1,\n  },\n}\n");
    try #expect(put("{ \"deps\": { \"y\": 2 } }") == "{ \"deps\": { \"z\": 1, \"y\": 2 } }");
    try #expect(put(t1) == "// a { comment\n{\n  \"name\": \"x{\", /* } \" */\n  \"deps\": {\n    \"z\": 1,\n    \"y\": { \"path\": \"../y\" },\n  },\n}\n");
    const t2 = "{\n  \"name\": \"x\" // 收尾的 } 在注释里\n}\n";
    try #expect(t2[0..last_value_end(t2)].ends_with("\"x\""));
    const t3 = "{ \"a\": [1, 2] /* ] */ }";
    try #expect(t3[0..last_value_end(t3)].ends_with("[1, 2]"));
}

test "没写依赖的改法：一处改动，套上就是 with_dep 的样子" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for t in [_][]const u8{
        "{\n  \"deps\": {\n    \"y\": 1\n  }\n}\n", "{ \"deps\": {} }", "{\n    \"name\": \"x\" // 名字\n}\n", "{}"
    } {
        const f = dep_fix(a, "package.jsonc", t, "ui.kit", "../kit");
        const done = fmt.alloc_print(a, $"{t[0..f.begin]}{f.text}{t[f.end..]}");
        if (t.contains("名字"))
            try #expect(done == "{\n    \"name\": \"x\", // 名字\n    \"deps\": { \"ui.kit\": { \"path\": \"../kit\" } }\n}\n");
        try #expect(done == with_dep(a, t, "\"ui.kit\": { \"path\": \"../kit\" }")
            and done.contains("ui.kit")
            and f.file.len != 0);
    }
}
