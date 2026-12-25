//*
文件名的通配（同 .gitignore、shell 的写法），路径用 / 分隔，大小写算不同：

    glob("*.bsl", "main.bsl")              // *：一段里任意几个字，不跨 /
    glob("src/**/*.bsl", "src/a/b.bsl")    // **/：任意几层文件夹，一层没有也行；结尾的 /** 是里面的全部
    glob("[a-c]?.txt", "b1.txt")           // ?：一个字；[…]：其中一个，[!…] 不是其中的
    glob("\\*", "*")                       // \：后面那个字照原样

配整条路径（不是其中一段）。没合上的 [ 当平常的字。时间最坏是两个长度的乘积，不会随 * 的个数指数地涨。
*//

pub fn glob(pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    // 最近的 * 和 **/：对不上时让它多吃一点再试。前面的不用回头——后面那个能吃的只多不少
    var star: ?usize = null; // * 后面的位置
    var star_at: usize = 0;
    var deep: ?usize = null; // **/ 后面的位置
    var deep_at: usize = 0;
    while (true) {
        if (p < pattern.len and pattern[p] == '*') {
            if (doubled(pattern, p)) |after| {
                if (after == pattern.len and pattern[after - 1] == '*') return i < path.len or p == 0; // 结尾的 **：剩下的全部
                deep = after;
                deep_at = i;
                star = null;
                p = after;
                continue;
            }
            p += 1;
            star = p;
            star_at = i;
            continue;
        }
        if (i == path.len and p == pattern.len) return true;
        if (i < path.len and p < pattern.len) {
            if (one(pattern, p, path[i])) |next| {
                p = next;
                // ? 和 […] 是一个字：后面的几个字节一起过
                i += if (pattern[p - 1] == '?' or pattern[p - 1] == ']') char_len(path, i) else 1;
                continue;
            }
        }
        // 对不上：* 多吃一个字（不跨 /），再不行 **/ 多进一层
        if (star) |s| {
            if (star_at < path.len and path[star_at] != '/') {
                star_at += 1;
                i = star_at;
                p = s;
                continue;
            }
        }
        const s = deep ?? return false;
        while (deep_at < path.len and path[deep_at] != '/') deep_at += 1;
        if (deep_at == path.len) return false;
        deep_at += 1;
        i = deep_at;
        p = s;
        star = null;
    }
}

/// 用逗号隔开的几个，对上一个就行；没有 / 的只看文件名（*.bsl 是哪一层的都算）
pub fn glob_any(patterns: []const u8, path: []const u8) bool {
    const name = path[(if (path.last_index_of("/")) |i| i + 1 else 0)..];
    var each = patterns.split(",");
    while (each.next()) |raw| {
        const pattern = raw.trim();
        if (pattern.len != 0 and glob(pattern, if (pattern.contains("/")) path else name)) return true;
    }
    return false;
}

// 独占一段的 **（前面是开头或者 /，后面是 / 或者结尾）：给它后面的位置（连着后面的 /）；不是的当两个 *
fn doubled(pattern: []const u8, at: usize) ?usize {
    if (at != 0 and pattern[at - 1] != '/') return null;
    if (at + 1 >= pattern.len or pattern[at + 1] != '*') return null;
    if (at + 2 == pattern.len) return at + 2;
    return if (pattern[at + 2] == '/') at + 3 else null;
}

// 模式的第 p 个配不配 ch：配得上给下一个的位置
fn one(pattern: []const u8, p: usize, ch: u8) ?usize {
    switch (pattern[p]) {
        '?' => return if (ch != '/') p + 1 else null,
        '[' => {
            if (class_end(pattern, p)) |end|
                return if (ch != '/' and in_class(pattern[p + 1 .. end], ch)) end + 1 else null;
        },
        '\\' => {
            if (p + 1 < pattern.len) return if (pattern[p + 1] == ch) p + 2 else null;
        },
        else => {},
    }
    return if (pattern[p] == ch) p + 1 else null;
}

// [ 对着的 ]；写在最前面的 ] 是要配的字
fn class_end(pattern: []const u8, p: usize) ?usize {
    var i = p + 1;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) i += 1;
    if (i < pattern.len and pattern[i] == ']') i += 1;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') i += 1 else if (pattern[i] == ']') return i;
    }
    return null;
}

fn in_class(set: []const u8, ch: u8) bool {
    const not = set.len != 0 and (set[0] == '!' or set[0] == '^');
    var i: usize = if (not) 1 else 0;
    while (i < set.len) {
        if (set[i] == '\\' and i + 1 < set.len) i += 1;
        const lo = set[i];
        var hi = lo;
        if (i + 2 < set.len and set[i + 1] == '-') {
            i += 2;
            if (set[i] == '\\' and i + 1 < set.len) i += 1;
            hi = set[i];
        }
        if (lo <= ch and ch <= hi) return !not;
        i += 1;
    }
    return not;
}

fn char_len(s: []const u8, at: usize) usize {
    var n: usize = 1;
    while (at + n < s.len and s[at + n] & 0xC0 == 0x80) n += 1;
    return n;
}

// ---------------------------------------------------------------- 测试

test "通配：* 不跨 /，**/ 是任意几层，结尾的 /** 是里面的全部；?、[…]、\\ 转义" {
    const Case = struct { pattern: []const u8, path: []const u8, want: bool };
    for x in [_]Case{
        .{ .pattern = "*.bsl", .path = "main.bsl", .want = true },
        .{ .pattern = "*.bsl", .path = "a/main.bsl", .want = false },
        .{ .pattern = "s*.rs", .path = "sfoo.rs", .want = true },
        .{ .pattern = "s*.rs", .path = "src/foo.rs", .want = false },
        .{ .pattern = "src/**/*.bsl", .path = "src/a.bsl", .want = true },
        .{ .pattern = "src/**/*.bsl", .path = "src/a/b/c.bsl", .want = true },
        .{ .pattern = "src/**/*.bsl", .path = "lib/a.bsl", .want = false },
        .{ .pattern = "**/foo/bar", .path = "foo/bar", .want = true },
        .{ .pattern = "**/foo/bar", .path = "foo/src/bar", .want = false },
        .{ .pattern = "**/foo/**", .path = "wat/src/foo/bar/baz", .want = true },
        .{ .pattern = "**/foo/**", .path = "wat/src/afoo/bar", .want = false },
        .{ .pattern = "a/**/b", .path = "a/b", .want = true },
        .{ .pattern = "a/**/b", .path = "a/x/y/b", .want = true },
        .{ .pattern = "abc/**", .path = "abc/x/y", .want = true },
        .{ .pattern = "abc/**", .path = "abc", .want = false },
        .{ .pattern = "**", .path = "foo.rs", .want = true },
        .{ .pattern = "**/**/*", .path = "a/foo.rs", .want = true },
        .{ .pattern = "a*b*c", .path = "aXbYbZc", .want = true },
        .{ .pattern = "a*b*c", .path = "aXbYbZ", .want = false },
        .{ .pattern = "[a-c]?.txt", .path = "b1.txt", .want = true },
        .{ .pattern = "[!a-c]?.txt", .path = "b1.txt", .want = false },
        .{ .pattern = "[]x]", .path = "]", .want = true }, .{ .pattern = "[abc", .path = "[abc", .want = true },
        .{ .pattern = "\\*", .path = "*", .want = true }, .{ .pattern = "\\*", .path = "x", .want = false },
        .{ .pattern = "第?章", .path = "第三章", .want = true }, .{ .pattern = "", .path = "", .want = true },
        .{ .pattern = "", .path = "a", .want = false }, .{ .pattern = "*", .path = "", .want = true },
        .{ .pattern = "a?c", .path = "a/c", .want = false },
        .{ .pattern = "x/*/y/**/z", .path = "x/1/y/2/3/z", .want = true }
    } {
        try #expect(glob(x.pattern, x.path) == x.want);
    }
    try #expect(glob_any("*.md, src/*.bsl", "src/a.bsl") and glob_any("*.md, src/*.bsl", "docs/x/a.md"));
    try #expect(!glob_any("*.md, src/*.bsl", "src/a/b.bsl") and !glob_any("", "a"));
    // 很多个 * 也不会慢下来
    try #expect(!glob("a*a*a*a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}
