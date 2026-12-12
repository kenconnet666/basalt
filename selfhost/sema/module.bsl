//*
模块（第十三批“自举”的 ③ 的检查器，第三块，移植中）：照 C++ 版的 compiler/sema/check/module.cpp 改写——收名字、import、
别的模块的名字、命名约定（S107）。先做了命名约定（下一步是符号表和收名字，对照 C++ 收完名字以后每个模块的符号和诊断，见 plan.md 的“自举”一行）。
*//

import std.core.mem;
import std.core.collections.{List};

fn oom() noreturn {
    #panic("out of memory");
}

fn is_upper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn is_lower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

// 名字拆成词：下划线分开，小写 / 数字后面的大写开新词（parseJson），连着的大写后面跟小写时最后一个大写开新词（HTTPServer → HTTP Server）；
// 数字跟着前面的词（Vec2、utf8）。词是 s 的切片
fn name_words(a: mem.Allocator, s: []const u8, out: *List([]const u8)) void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_') {
            if (i > start) out.push(a, s[start..i]) catch oom();
            start = i + 1;
            continue;
        }
        if (is_upper(c) and i > start and (!is_upper(s[i - 1]) or (i + 1 < s.len and is_lower(s[i + 1])))) {
            out.push(a, s[start..i]) catch oom();
            start = i;
        }
    }
    if (s.len > start) out.push(a, s[start..]) catch oom();
}

// 按约定改好的名字（开头的下划线照留：_ctx 是故意不用的）；结果从 a 分配
pub fn conventional_name(a: mem.Allocator, name: []const u8, pascal: bool) []const u8 {
    var lead: usize = 0;
    while (lead < name.len and name[lead] == '_') lead += 1;
    if (lead == name.len) return name;
    var out: List(u8) = .{};
    for (0..lead) |_| out.push(a, '_') catch oom();
    var words: List([]const u8) = .{};
    defer words.deinit(a);
    name_words(a, name[lead..], &words);
    for (words.items) |w| {
        if (!pascal and out.items.len > lead) out.push(a, '_') catch oom();
        for (w, 0..) |c, i| {
            const x = if (pascal and i == 0) (if (is_lower(c)) c - 32 else c) else (if (is_upper(c)) c + 32 else c);
            out.push(a, x) catch oom();
        }
    }
    return out.to_owned_slice(a) catch oom();
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "命名约定：改好的名字（C++ 的用例照搬）" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(conventional_name(a, "bad_type", true) == "BadType");
    try #expect(conventional_name(a, "HTTPServer", true) == "HttpServer");
    try #expect(conventional_name(a, "Vec2", true) == "Vec2");
    try #expect(conventional_name(a, "T", true) == "T");
    try #expect(conventional_name(a, "maxDepth", false) == "max_depth");
    try #expect(conventional_name(a, "parseURL", false) == "parse_url");
    try #expect(conventional_name(a, "utf8Decode", false) == "utf8_decode");
    try #expect(conventional_name(a, "value_2", false) == "value_2");
    try #expect(conventional_name(a, "_ctx", false) == "_ctx");
    try #expect(conventional_name(a, "__initValue", false) == "__init_value");
}
