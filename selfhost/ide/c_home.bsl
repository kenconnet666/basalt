//*
C 头文件里的名字在哪（跳到定义）：C 模块是翻出来的一段源码，没有文件；跳的时候才去读过的那些头文件里找它的声明，
平时不记（windows.h 两万三千个名字，多半一个也不跳）。

照词找，挑最像声明的那一处：#define 它、它后面是括号又以分号或花括号收尾的（函数）、struct 它 {、收在分号前面的（typedef、字段、变量）、
枚举里的一行；都不像的给头一处。
*//

import std.core.mem;
import std.core.text.ascii;
import std.io;

pub const Spot = struct { path: []const u8, line: u32, column: u32 }; // 从 0 数，字节

/// names：它在 C 里可能叫什么（去掉过前缀的，把前缀补回来再找），先写的先认
pub fn find(@arena a: mem.Allocator, headers: []const []const u8, names: []const []const u8) ?Spot {
    for name in names {
        var best: ?Spot = null;
        var score: u32 = 0;
        for path in headers {
            const text = io.read_file(io.blocking(), a, path) catch continue;
            var at: usize = 0;
            while (text[at..].index_of(name)) |k| {
                const from = at + k;
                at = from + name.len;
                if (from != 0 and is_word(text[from - 1]) or at < text.len and is_word(text[at])) continue;
                const s = looks(text, from, at);
                if (s <= score) continue;
                score = s;
                const line = text[0..from].count("\n");
                const start = if (text[0..from].last_index_of("\n")) |x| x + 1 else 0;
                best = .{ .path, .line = line as u32, .column = (from - start) as u32 };
            }
            if (score >= certain) return best;
        }
        if (best != null) return best;
    }
    return null;
}

const certain: u32 = 5;

// 多像声明：5 是定义它的，1 是只提到了它
fn looks(text: []const u8, from: usize, to: usize) u32 {
    const start = if (text[0..from].last_index_of("\n")) |x| x + 1 else 0;
    const before = text[start..from].trim();
    if (before.starts_with("//") or before.starts_with("*") or before.starts_with("/*")) return 0;
    if (before.starts_with("#")) return if (before.starts_with("#") and before.ends_with("define")) certain else 0;
    const after = text[to..].trim_start();
    if (after.starts_with("(")) { // 函数的声明：前面有返回类型，不是别的函数体里的一次调用
        const end = after.index_of_any(";{}") ?? return 1;
        const alone = before.len == 0 and text[0..start].trim_end().last_index_of("\n") != null; // 返回类型写在上一行
        const typed = before.len != 0
            and !before.contains("=")
            and !before.contains("(")
            and !before.starts_with("return");
        return if (end < 4000 and (typed or alone)) 4 else 1;
    }
    for tag in [_][]const u8{ "struct", "union", "enum" } {
        if (before.ends_with(tag) and after.starts_with("{")) return certain;
    }
    if (after.starts_with(";") or after.starts_with("["))
        return if (before.len != 0 and !before.contains("(")) 4 else 2;
    if (after.starts_with("=") or after.starts_with(",")) return 3;
    return 1;
}

fn is_word(c: u8) bool { return ascii.is_alnum(c) or c == '_'; }

test "C 的名字在头文件的哪一行：宏、函数、typedef、结构体、字段、枚举；注释里提到的不算" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(testing.allocator(), "basalt-c-home");
    defer tmp.deinit();
    const one = tmp.file(a, "one.h");
    const two = tmp.file(a, "two.h");
    try io.write_file(io.blocking(), one,
        \\// open_it opens; see LIMIT
        \\#include "two.h"
        \\static int use(void) { return open_it(LIMIT); }
        \\typedef struct pair { int left; long right; } pair_t;
        \\enum color { RED, GREEN = 4 };
        \\
    );
    try io.write_file(io.blocking(), two,
        \\#define LIMIT 8
        \\int
        \\open_it(int n);
        \\
    );
    const at = |name: []const u8| => find(a, &.{ one, two }, &.{ name, "nothing" });
    const limit = at("LIMIT").!;
    try #expect(limit.path == two and limit.line == 0 and limit.column == 8);
    const fun = at("open_it").!;
    try #expect(fun.path == two and fun.line == 2 and fun.column == 0);
    try #expect(at("pair").!.line == 3 and at("pair_t").!.line == 3 and at("right").!.column == 37);
    try #expect(at("GREEN").!.line == 4 and at("absent") == null);
}

import std.core.testing;
