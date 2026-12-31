//*
GitHub 上的包：给仓库的网址就找出该用哪一版，钉成一个压缩包的链接（2026-12-31 自己定的；头一次加别人的包时最先试的就是
仓库的网址）。写进 package.jsonc 的还是“链接 + 哈希”，不记分支。

    basalt add github.com/owner/name             最新的 release：里面有打好的 .tar.gz（basalt pack 的）用它，没有用源码包；
                                                 没有 release 的用版本号最大的标签；标签也没有的钉到现在这个提交
    basalt add github.com/owner/name@v1.2.0      指明标签、分支、提交；/tree/main/packages/x 这样的网址连子目录一起认
    basalt update                                按 release 产物、标签、提交钉着的，各自换成最新的

问的是 GitHub 的 API（要 User-Agent；有 BASALT_GITHUB_TOKEN 就带上：私有仓库、限流）。
*//
import std.core.collections.{List};
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.text.ascii;
import std.http;
import std.io;
import std.io.process;

const api = "https://api.github.com";

/// 一个网址说的是哪个仓库的什么
pub const GitHub = struct {
    owner: []const u8,
    repo: []const u8,
    kind: enum { repo, asset, tag, commit } = .repo, // 仓库的页面、release 的产物、标签的源码包、一个提交的源码包
    ref: []const u8 = "", // 标签、提交；仓库的页面里还可能是分支，空的是没说
    file: []const u8 = "", // 产物的文件名
    dir: []const u8 = "", // 仓库的页面开在哪个子目录
};

/// 钉到的那一版
pub const Pin = struct { url: []const u8, what: []const u8 }; // what：标签，或者提交的前几位

/// 认不出来（别的网站、说的不是哪一版的页面）是 null
pub fn parse(url: []const u8) ?GitHub {
    var s = url;
    for lead in [_][]const u8{ "git+", "https://", "http://", "ssh://", "git@", "www." } {
        s = s.strip_prefix(lead) ?? s;
    }
    s = s.strip_prefix("github.com/") ?? s.strip_prefix("github.com:") ?? return null;
    s = s.before("?").before("#").trim_end("/");
    var p: [6][]const u8 = undefined;
    var n: usize = 0;
    var rest = s;
    while (n < p.len and rest.len != 0) : (n += 1) {
        const i = rest.index_of_byte('/') ?? rest.len;
        p[n] = if (n == p.len - 1) rest else rest[0..i]; // 最后一格收下剩的
        rest = if (n == p.len - 1 or i == rest.len) "" else rest[i + 1 ..];
    }
    if (n < 2 or p[0].len == 0) return null;
    const at = if (n == 2) p[1].index_of_byte('@') else null;
    var out = GitHub{
        .owner = p[0],
        .repo = if (at) |i| p[1][0..i] else p[1],
        .ref = if (at) |i| p[1][i + 1 ..] else ""
    };
    out.repo = out.repo.strip_suffix(".git") ?? out.repo;
    if (out.repo.len == 0) return null;
    if (n == 2) return out;
    const tail = s[out.owner.len + 1 + p[1].len + 1 ..];
    if (tail.strip_prefix("releases/download/")) |x| {
        const i = x.last_index_of("/") ?? return null;
        out.kind = .asset;
        out.ref = x[0..i];
        out.file = x[i + 1 ..];
    } else if (tail.strip_prefix("releases/tag/")) |x| out.ref = x
    else if (tail.strip_prefix("commit/")) |x| out.ref = x
    else if (tail.strip_prefix("archive/")) |x| {
        const name = x.strip_suffix(".tar.gz") ?? x.strip_suffix(".zip") ?? return null;
        out.ref = name.strip_prefix("refs/tags/") ?? name;
        out.kind = if (out.ref.len == 40 and out.ref.all(ascii.is_hex)) .commit else .tag;
    } else if (tail.strip_prefix("tree/")) |x| { // 带 / 的分支名和子目录分不开：照头一段是分支
        out.ref = x.before("/");
        out.dir = x.after("/");
    } else return null;
    return if (out.ref.len == 0) null else out;
}

/// 该用哪一版：仓库的页面挑一个，已经钉着的给同一种里最新的
pub fn newest(@arena a: mem.Allocator, r: *const GitHub) !Pin { return pick(a, api, r); }

fn pick(@arena a: mem.Allocator, base: []const u8, r: *const GitHub) !Pin {
    if (r.kind == .repo and r.ref.len != 0) {
        if (try ask(a, base, r, fmt.alloc_print(a, $"git/ref/tags/{r.ref}")) != null) return archive(a, r, r.ref);
        return at_commit(a, base, r, r.ref);
    }
    if (r.kind == .commit) return at_commit(a, base, r, "HEAD");
    const release = try ask(a, base, r, "releases/latest");
    if (release) |x| {
        const tag = text(x, "tag_name") ?? return error.unexpected_answer;
        if (r.kind == .tag) return archive(a, r, tag);
        const file = if (r.kind == .asset) r.file else packed(x, r.repo) ?? return archive(a, r, tag);
        return .{
            .url = fmt.alloc_print(a, $"https://github.com/{r.owner}/{r.repo}/releases/download/{tag}/{file}"),
            .what = tag
        };
    }
    if (r.kind == .asset) return error.not_found;
    var best: []const u8 = "";
    if (try ask(a, base, r, "tags?per_page=100")) |tags| if (tags is .array all) for t in all {
        const name = text(t, "name") ?? continue;
        if (best.len == 0 or newer(name, best)) best = name;
    };
    return if (best.len != 0) archive(a, r, best) else at_commit(a, base, r, "HEAD");
}

fn archive(@arena a: mem.Allocator, r: *const GitHub, tag: []const u8) Pin {
    return .{
        .url = fmt.alloc_print(a, $"https://github.com/{r.owner}/{r.repo}/archive/refs/tags/{tag}.tar.gz"),
        .what = tag
    };
}

fn at_commit(@arena a: mem.Allocator, base: []const u8, r: *const GitHub, ref: []const u8) !Pin {
    const x = try ask(a, base, r, fmt.alloc_print(a, $"commits/{ref}")) ?? return error.not_found;
    const sha = text(x, "sha") ?? return error.unexpected_answer;
    return .{
        .url = fmt.alloc_print(a, $"https://github.com/{r.owner}/{r.repo}/archive/{sha}.tar.gz"),
        .what = sha[0..#min(sha.len, 10)]
    };
}

// release 里打好的那个包：叫仓库名的，或者只有一个 .tar.gz
fn packed(release: json.Value, repo: []const u8) ?[]const u8 {
    const all = if ((release.get("assets") ?? return null) is .array xs) xs else return null;
    var only: ?[]const u8 = null;
    var many = false;
    for x in all {
        const name = text(x, "name") ?? continue;
        const stem = name.strip_suffix(".tar.gz") ?? continue;
        if (stem == repo) return name;
        many = only != null;
        only = name;
    }
    return if (many) null else only;
}

fn text(x: json.Value, key: []const u8) ?[]const u8 {
    return if ((x.get(key) ?? return null) is .string s) s else null;
}

// 没有的（404）是 null
fn ask(@arena a: mem.Allocator, base: []const u8, r: *const GitHub, what: []const u8) !?json.Value {
    var headers = List(http.Header).init(a);
    headers.push(.{ .name = "User-Agent", .value = "basalt" });
    headers.push(.{ .name = "Accept", .value = "application/vnd.github+json" });
    if (try process.env_var(a, "BASALT_GITHUB_TOKEN")) |t| {
        if (t.len != 0) headers.push(.{ .name = "Authorization", .value = fmt.alloc_print(a, $"Bearer {t}") });
    }
    const client = http.Client{ .io = io.current(), .a };
    const res = try client.fetch(
        fmt.alloc_print(a, $"{base}/repos/{r.owner}/{r.repo}/{what}"),
        .{ .headers = headers.items }
    );
    defer res.deinit();
    switch (res.status()) {
        200 => return try json.parse(json.Value, a, try res.read_all(a, 16 << 20), .{}),
        404, 422 => return null, // 422：commits/ 后面写的不是哪个提交
        403, 429 => return error.rate_limited, // 没带令牌时一小时六十次
        else => return error.unexpected_answer,
    }
}

// 两个标签哪个的版本号大：数字一段段比（v1.10 比 v1.9 大）；一样时带 -rc 这种尾巴的小
fn newer(x: []const u8, y: []const u8) bool {
    var i = x;
    var j = y;
    while (true) {
        const m = number(&i);
        const n = number(&j);
        if (m == null and n == null) break;
        if ((m ?? 0) != (n ?? 0)) return (m ?? 0) > (n ?? 0);
        if (i.starts_with("-") or j.starts_with("-")) break;
    }
    return !i.starts_with("-") and j.starts_with("-");
}

// 下一段数字，s 挪到它后面
fn number(s: *[]const u8) ?u64 {
    const from = s.*.index_where(ascii.is_digit) ?? return null;
    const rest = s.*[from..];
    const n = rest.index_where(|c| => !ascii.is_digit(c)) ?? rest.len;
    s.* = rest[n..];
    return fmt.parse_int(u64, rest[0..n]) catch null;
}

import std.core.testing;

test "GitHub 的网址：仓库、标签、子目录、已经钉着的" {
    const sha = "0123456789abcdef0123456789abcdef01234567";
    for s in [_][]const u8{
        "https://github.com/o/r", "github.com/o/r/", "git@github.com:o/r.git", "https://www.github.com/o/r?tab=readme",
        "git+https://github.com/o/r.git"
    } {
        const g = parse(s).!;
        try #expect(g.owner == "o" and g.repo == "r" and g.kind == .repo and g.ref == "");
    }
    try #expect(parse("github.com/o/r@v1.2").!.ref == "v1.2"
        and parse("https://github.com/o/r/releases/tag/v2").!.ref == "v2");
    const t = parse("https://github.com/o/mono/tree/main/packages/x").!;
    try #expect(t.ref == "main" and t.dir == "packages/x" and t.kind == .repo);
    const d = parse("https://github.com/o/r/releases/download/v1/r.tar.gz").!;
    try #expect(d.kind == .asset and d.ref == "v1" and d.file == "r.tar.gz");
    try #expect(parse("https://github.com/o/r/archive/refs/tags/v1.0.tar.gz").!.kind == .tag);
    try #expect(parse($"https://github.com/o/r/archive/{sha}.tar.gz").!.kind == .commit);
    for s in [_][]const u8{
        "https://example.com/o/r", "github.com/o", "https://github.com/o/r/blob/main/x.bsl", "../lib",
        "https://github.com//r"
    } {
        try #expect(parse(s) == null);
    }
}

test "版本号：按数比、正式的比 rc 大" {
    try #expect(newer("v1.10.0", "v1.9.9") and !newer("v1.9.9", "v1.10.0") and newer("2.0", "v1.99"));
    try #expect(newer("v1.0", "v1.0-rc1")
        and !newer("v1.0-rc1", "v1.0")
        and !newer("v1.0", "v1.0")
        and newer("v1.0.1", "v1.0"));
}

test "挑哪一版：release 里打好的、源码包、最大的标签、现在的提交" {
    const handle: Fn(*http.Request) !void = |req| => {
        const p = req.path();
        const said = if (p == "/repos/o/packed/releases/latest") "{\"tag_name\":\"v3\",\"assets\":[{\"name\":\"notes.txt\"},{\"name\":\"packed.tar.gz\"},{\"name\":\"x.tar.gz\"}]}"
            else if (p == "/repos/o/plain/releases/latest") "{\"tag_name\":\"v2\",\"assets\":[]}"
            else if (p == "/repos/o/tags/tags") "[{\"name\":\"v0.9\"},{\"name\":\"v0.10\"},{\"name\":\"v0.10-rc1\"}]"
            else if (p == "/repos/o/new/commits/HEAD") "{\"sha\":\"0123456789abcdef\"}"
            else if (p == "/repos/o/new/commits/main") "{\"sha\":\"aaaabbbbccccdddd\"}"
            else if (p == "/repos/o/new/git/ref/tags/v1") "{\"ref\":\"refs/tags/v1\"}"
            else return req.respond_text(404, "{}");
        return req.respond_text(200, said);
    };
    try http.with_server(testing.allocator(), handle, |s| => {
        const base = s.url("");
        const got: Fn([]const u8) ![]const u8 = |url| => (try pick(s.a, base, &parse(url).!)).url;
        try #expect(try got("github.com/o/packed") == "https://github.com/o/packed/releases/download/v3/packed.tar.gz");
        try #expect(try got("github.com/o/plain") == "https://github.com/o/plain/archive/refs/tags/v2.tar.gz");
        try #expect(try got("github.com/o/tags") == "https://github.com/o/tags/archive/refs/tags/v0.10.tar.gz");
        try #expect(try got("github.com/o/new") == "https://github.com/o/new/archive/0123456789abcdef.tar.gz");
        try #expect(try got("github.com/o/new@main") == "https://github.com/o/new/archive/aaaabbbbccccdddd.tar.gz");
        try #expect(try got("github.com/o/new@v1") == "https://github.com/o/new/archive/refs/tags/v1.tar.gz");
        try #expect(try got("https://github.com/o/packed/releases/download/v1/x.tar.gz")
            == "https://github.com/o/packed/releases/download/v3/x.tar.gz");
        try #expect(try got("https://github.com/o/packed/archive/refs/tags/v1.tar.gz")
            == "https://github.com/o/packed/archive/refs/tags/v3.tar.gz");
        try #expect_error(error.not_found, pick(s.a, base, &parse("github.com/o/none").!));
    });
}
