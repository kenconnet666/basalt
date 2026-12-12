//*
外部包的仓库（同 C++ 版 package.cpp 的那部分）：链接 + 哈希就是钉死的版本，下载一次解进全机器一份的 pkgs/<哈希>/，之后离线也能编（用户定的）。
自己定的（同 C++ 版）：
- 哈希算解开后的文件（相对路径 + 内容），不算压缩包；只有一个顶层目录时去掉它（GitHub 的源码包是 仓库-版本/ 一层）；
- 下载用 curl、解压用 tar（Windows 用 System32 里自带的；Linux 上 .zip 用 unzip），下载和构建都不执行包里的代码；
- 镜像 BASALT_PACKAGE_MIRROR 换掉 https://github.com/ 这个前缀，私有仓库的令牌 BASALT_GITHUB_TOKEN 只发给 github 的地址。

装模块（load.bsl）读依赖时缺的就下载（fetch）；basalt add <链接> [名字] [--dir=子目录] 下载、算哈希，写进当前包的 package.jsonc 的
"deps"（别的文字、注释照原样）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.io;
import std.core.io.process;
import std.core.time;
import std.core.collections.{List};
import std.core.json;
import std.crypto;
import ..load;

const hash_prefix = "sha256-";

// 外部包的仓库：BASALT_PKGS_DIR，不然 Windows 是 %LOCALAPPDATA%\basalt\pkgs、Linux 是 ~/.local/share/basalt/pkgs
pub fn store_dir(a: mem.Allocator) []const u8 {
    if (process.env_var(a, "BASALT_PKGS_DIR") catch null) |v| {
        if (v.len > 0) return v;
    }
    if (builtin.os == .windows) {
        if (process.env_var(a, "LOCALAPPDATA") catch null) |v| return load.path_join(a, load.path_join(a, v, "basalt"), "pkgs");
    } else {
        if (process.env_var(a, "HOME") catch null) |v| return load.path_join(a, load.path_join(a, v, ".local/share/basalt"), "pkgs");
    }
    return "basalt-pkgs";
}

// 哈希 → 仓库里的目录；哈希的样子不对是空串
pub fn hash_dir(a: mem.Allocator, store: []const u8, hash: []const u8) []const u8 {
    if (!hash.starts_with(hash_prefix) or hash.len != hash_prefix.len + 64) return "";
    for (hash[hash_prefix.len..]) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return "";
    }
    return load.path_join(a, store, hash[hash_prefix.len..]);
}

// 目录树的内容哈希：文件按相对路径（/ 分隔）的字节序排，每个依次喂 路径、0、8 字节小端的长度、内容；空目录不算
pub fn tree_hash(al: mem.Allocator, dir: []const u8) []const u8 {
    var rel: List([]const u8) = .{};
    defer rel.deinit(al);
    files_under(al, dir, "", &rel);
    rel.items.sort_by(|x, y| mem.less(x.*, y.*));
    var h = crypto.Sha256.init();
    for (rel.items) |r| {
        const text = io.read_file(io.blocking(), al, load.path_join(al, dir, r)) catch "";
        var head: [9]u8 = #zero([9]u8);
        for (0..8) |k| head[1 + k] = #trunc(u8, (text.len as u64) >> (8 * k as u6));
        h.update(r);
        h.update(&head);
        h.update(text);
    }
    const digest = h.final();
    var out: List(u8) = .{};
    out.append_slice(al, hash_prefix).!;
    for (digest) |b| out.append_slice(al, fmt.alloc_print(al, $"{b:02x}").!).!;
    return out.to_owned_slice(al).!;
}

fn files_under(al: mem.Allocator, root: []const u8, rel: []const u8, out: *List([]const u8)) void {
    const here = if (rel.len == 0) root else load.path_join(al, root, rel);
    for (io.blocking().read_dir(al, here) catch return) |e| {
        const r = if (rel.len == 0) mem.dupe(al, u8, e.name).! else fmt.alloc_print(al, $"{rel}/{e.name}").!;
        if (e.is_dir) files_under(al, root, r, out) else out.push(al, r).!;
    }
}

// 下载 url、解开、算哈希、放进仓库（want 非空时要对得上；已经在仓库里就不下载）；给解开后的内容哈希，出错时 why 是说明
pub fn fetch(al: mem.Allocator, store: []const u8, url: []const u8, want: []const u8, why: *[]const u8) ?[]const u8 {
    var blk = io.blocking();
    if (want.len != 0) {
        const dest = hash_dir(al, store, want);
        if (dest.len == 0) {
            why.* = fmt.alloc_print(al, $"'{want}' is not a package hash (sha256- and 64 hex digits)").!;
            return null;
        }
        if (is_dir(dest)) return want;
    }
    const tmp = load.path_join(al, store, fmt.alloc_print(al, $"tmp-{time.Instant.now().ns}").!);
    const unpacked = load.path_join(al, tmp, "x");
    io.blocking().make_path(unpacked) catch {};
    defer io.blocking().delete_tree(al, tmp) catch {};
    const base = url[0 .. url.index_of("?") orelse url.len];
    const name = load.filename(base);
    const archive = load.path_join(al, tmp, if (name.len == 0) "package.tar.gz" else name);
    if (!download(al, url, archive, why) or !extract(al, archive, unpacked, why)) return null;
    // 只有一个顶层目录（没有文件）时去掉它
    var root = unpacked;
    var dirs: usize = 0;
    var files: usize = 0;
    var only: []const u8 = "";
    for (blk.read_dir(al, unpacked) catch &.{}) |e| {
        if (e.is_dir) {
            dirs += 1;
            only = load.path_join(al, unpacked, e.name);
        } else {
            files += 1;
        }
    }
    if (dirs == 1 and files == 0) root = only;
    const got = tree_hash(al, root);
    if (want.len != 0 and got != want) {
        why.* = fmt.alloc_print(al, $"the content hash of {url} is {got}, but package.jsonc says {want} (the package changed: check it, then update the hash)").!;
        return null;
    }
    // 同时跑的另一个构建可能已经放好了同样的内容：在了就用它的
    const dest = hash_dir(al, store, got);
    blk.rename(root, dest) catch {};
    if (!is_dir(dest)) {
        why.* = fmt.alloc_print(al, $"can't move the package into {dest}").!;
        return null;
    }
    return got;
}

// Windows：系统自带的 curl / tar（System32 里的：Git 带的 GNU tar 不认盘符、不解 zip）；Linux：PATH 里的
fn tool(al: mem.Allocator, name: []const u8) []const u8 {
    if (builtin.os == .windows) {
        if (process.env_var(al, "SystemRoot") catch null) |root| return fmt.alloc_print(al, $"{root}\\System32\\{name}.exe").!;
    }
    return name;
}

// 跑一个工具（只防卡死：大包慢慢下）；失败时 why 是它的标准错误
fn run_tool(al: mem.Allocator, argv: []const []const u8, what: []const u8, why: *[]const u8) bool {
    var res = process.run_with(io.blocking(), al, .{ .argv, .stdout = .ignore }, .{ .timeout = time.Duration.from_secs(600) }) catch {
        why.* = fmt.alloc_print(al, $"{what}: can't run '{argv[0]}'").!;
        return false;
    };
    defer res.deinit(al);
    if (res.code == 0) return true;
    why.* = fmt.alloc_print(al, $"{what} failed: {res.stderr.trim()}").!;
    return false;
}

fn download(al: mem.Allocator, url0: []const u8, file: []const u8, why: *[]const u8) bool {
    var url = url0;
    const gh = "https://github.com/";
    if (process.env_var(al, "BASALT_PACKAGE_MIRROR") catch null) |m| {
        var mirror = m;
        while (mirror.len != 0 and mirror[mirror.len - 1] == '/') mirror = mirror[0 .. mirror.len - 1];
        if (mirror.len != 0 and url.starts_with(gh)) url = fmt.alloc_print(al, $"{mirror}/{url[gh.len..]}").!;
    }
    var argv: List([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, &.{ tool(al, "curl"), "-fsSL", "-o", file }).!;
    if (process.env_var(al, "BASALT_GITHUB_TOKEN") catch null) |t| {
        if (t.len != 0 and url.index_of("github") != null) argv.append_slice(al, &.{ "-H", fmt.alloc_print(al, $"Authorization: Bearer {t}").! }).!;
    }
    argv.push(al, url).!;
    return run_tool(al, argv.items, "downloading the package", why);
}

fn extract(al: mem.Allocator, archive: []const u8, dir: []const u8, why: *[]const u8) bool {
    if (builtin.os != .windows and archive.ends_with(".zip")) return run_tool(al, &.{ "unzip", "-q", archive, "-d", dir }, "unpacking the package (unzip)", why);
    return run_tool(al, &.{ tool(al, "tar"), "-xf", archive, "-C", dir }, "unpacking the package (tar)", why);
}

// ---------------------------------------------------------------- basalt add

pub fn add_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var url: []const u8 = "";
    var name: []const u8 = "";
    var sub: []const u8 = "";
    for (args) |x| {
        if (x.starts_with("--dir=")) {
            sub = x[6..];
        } else if (url.len == 0) {
            url = x;
        } else if (name.len == 0) {
            name = x;
        } else {
            io.eprintln("usage: basalt add <url> [name] [--dir=folder]");
            return 2;
        }
    }
    if (url.len == 0) {
        io.eprintln("usage: basalt add <url> [name] [--dir=folder]");
        return 2;
    }
    if (sub.len != 0 and !load.good_subdir(sub)) {
        io.eprintln("error: --dir names a folder inside the downloaded package (relative, no ..)");
        return 1;
    }
    const dir = load.package_dir_of(al, ".");
    if (dir.len == 0) {
        io.eprintln("error: basalt add runs in a package (a folder with package.jsonc, or below one)");
        return 1;
    }
    const file = load.path_join(al, dir, "package.jsonc");
    const shown = load.display_path(al, file);
    const text = io.read_file(io.blocking(), al, file) catch {
        io.eprintln($"error: {shown}: can't read it");
        return 1;
    };
    const top = json.parse(json.Value, al, text, .{ .jsonc = true }) catch {
        io.eprintln($"error: {shown}: it isn't valid JSONC");
        return 1;
    };
    if (!(top == .object)) {
        io.eprintln($"error: {shown}: it holds no object");
        return 1;
    }
    var why: []const u8 = "";
    const store = store_dir(al);
    io.blocking().make_path(store) catch {};
    const hash = fetch(al, store, url, "", &why) orelse {
        io.eprintln($"error: {why}");
        return 1;
    };
    var pkg_dir = hash_dir(al, store, hash);
    if (sub.len != 0) pkg_dir = load.path_join(al, pkg_dir, sub);
    const pkg_file = load.path_join(al, pkg_dir, "package.jsonc");
    if (!is_file(pkg_file)) {
        io.eprintln($"error: the package at {url}{if (sub.len == 0) "" else fmt.alloc_print(al, $" in '{sub}'").!} has no package.jsonc");
        return 1;
    }
    var dname = name;
    if (dname.len == 0) { // 名字默认是包自己 package.jsonc 的 name
        const ptext = io.read_file(io.blocking(), al, pkg_file) catch "";
        if (json.parse(json.Value, al, ptext, .{ .jsonc = true }) catch null) |pj| {
            if (pj.get("name")) |n| {
                if (n == .string) dname = n.string;
            }
        }
        if (dname.len == 0) {
            io.eprintln($"error: the package at {url} has no package.jsonc with a \"name\": give the name yourself (basalt add <url> <name>)");
            return 1;
        }
    }
    const deps = top.get("deps");
    if (deps) |d| {
        if (d.get(dname) != null) {
            io.eprintln($"error: {shown} already has a dependency named '{dname}' (remove it first to replace it)");
            return 1;
        }
    }
    const subpart = if (sub.len == 0) "" else fmt.alloc_print(al, $", \"dir\": {quote(al, sub)}").!;
    const entry = fmt.alloc_print(al, $"{quote(al, dname)}: {{ \"url\": {quote(al, url)}, \"hash\": {quote(al, hash)}{subpart} }}").!;
    // 插进去，别的文字（注释、空白）照原样：有 deps 就放在它的 { 后面，没有就在最外层的 } 前面加一个
    var updated: []const u8 = "";
    if (top_key_object(text, "deps")) |at| {
        const empty = deps == null or !(deps.? == .object) or deps.?.object.len == 0;
        updated = fmt.alloc_print(al, $"{text[0 .. at + 1]}\n        {entry}{if (empty) "" else ","}{text[at + 1 ..]}").!;
    } else {
        // 最外层的最后一个值后面补逗号（注释里的不算：// 名字 后面补就补进注释里了），"deps" 接在那一行的末尾（行尾的注释跟着原来的值）
        const last = last_value_end(text);
        const comma = last > 0 and text[last - 1] != ',' and text[last - 1] != '{';
        var eol = last;
        while (eol < text.len and text[eol] != '\n' and text[eol] != '\r') eol += 1;
        if (text[last..eol].index_of("}") != null) eol = last; // 同一行就是收尾的 }：接在值后面
        updated = fmt.alloc_print(al, $"{text[0..last]}{if (comma) "," else ""}{text[last..eol]}\n    \"deps\": {{ {entry} }}{text[eol..]}").!;
    }
    io.write_atomic(io.blocking(), al, file, updated) catch {
        io.eprintln($"error: can't write {shown}");
        return 1;
    };
    io.eprintln($"added '{dname}' ({hash})");
    return 0;
}

// 最外层对象收尾的 } 之前最后一个有意义的字符（跳过空白和注释）的后面
fn last_value_end(text: []const u8) usize {
    var depth: u32 = 0;
    var i: usize = 0;
    var last: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '*') {
            i += 2;
            while (i + 1 < text.len and !(text[i] == '*' and text[i + 1] == '/')) i += 1;
            i += 2;
            continue;
        }
        if (ch == '"') {
            i += 1;
            while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            i += 1;
            last = i;
            continue;
        }
        if (ch == '}' or ch == ']') {
            depth -|= 1;
            if (depth == 0) return last;
        } else if (ch == '{' or ch == '[') {
            depth += 1;
        }
        if (ch != ' ' and ch != '\t' and ch != '\r' and ch != '\n') last = i + 1;
        i += 1;
    }
    return last;
}

// 最外层对象里 "key" 的值是对象时，它的 { 的字节位置（跳过注释和字符串）；没有是 null
fn top_key_object(text: []const u8, key: []const u8) ?usize {
    var depth: u32 = 0;
    var i: usize = 0;
    var last_string: []const u8 = "";
    var after_colon = false;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '*') {
            i += 2;
            while (i + 1 < text.len and !(text[i] == '*' and text[i + 1] == '/')) i += 1;
            i += 2;
            continue;
        }
        if (ch == '"') {
            const start = i + 1;
            i += 1;
            while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            if (depth == 1 and !after_colon) last_string = text[start..#min(i, text.len)];
            i += 1;
            continue;
        }
        switch (ch) {
            '{', '[' => {
                if (ch == '{' and depth == 1 and after_colon and last_string == key) return i;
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
        i += 1;
    }
    return null;
}

fn quote(al: mem.Allocator, s: []const u8) []const u8 {
    var out: List(u8) = .{};
    out.push(al, '"').!;
    for (s) |ch| {
        if (ch == '"' or ch == '\\') out.push(al, '\\').!;
        out.push(al, ch).!;
    }
    out.push(al, '"').!;
    return out.to_owned_slice(al).!;
}

fn is_dir(p: []const u8) bool {
    const s = io.blocking().stat(p) catch return false;
    return s.is_dir;
}

fn is_file(p: []const u8) bool {
    const s = io.blocking().stat(p) catch return false;
    return !s.is_dir;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "外部包：下载（file://）、解开、去掉唯一的顶层目录、算内容哈希、放进仓库；在仓库里了不下载；哈希对不上报错" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var blk = io.blocking();
    const cwd = try process.cwd(al);
    const tmp = load.path_join(al, cwd, fmt.alloc_print(al, $"basalt-out/pkg-test-{time.Instant.now().ns}").!);
    defer blk.delete_tree(al, tmp) catch {};
    const src = load.path_join(al, tmp, "src");
    try blk.make_path(load.path_join(al, src, "geo-1.0"));
    try io.write_file(blk, load.path_join(al, src, "geo-1.0/package.jsonc"), "{ \"name\": \"geo\" }\n");
    try io.write_file(blk, load.path_join(al, src, "geo-1.0/index.bsl"), "pub fn two() i32 { return 2; }\n");
    var why: []const u8 = "";
    const archive = load.path_join(al, src, "geo.tar.gz");
    try #expect(run_tool(al, &.{ tool(al, "tar"), "-czf", archive, "-C", src, "geo-1.0" }, "tar", &why));
    const store = load.path_join(al, tmp, "store");
    try blk.make_path(store);
    const url = if (archive[0] == '/') fmt.alloc_print(al, $"file://{archive}").! else fmt.alloc_print(al, $"file:///{archive}").!;
    const hash = fetch(al, store, url, "", &why) orelse return error.fetch_failed;
    try #expect(hash.starts_with(hash_prefix) and hash.len == hash_prefix.len + 64);
    const dir = hash_dir(al, store, hash);
    try #expect(is_file(load.path_join(al, dir, "index.bsl"))); // 顶层的 geo-1.0/ 去掉了
    try #expect(tree_hash(al, dir) == hash);
    try #expect((fetch(al, store, "file:///nowhere", hash, &why) orelse "") == hash); // 已经在仓库里：不下载
    const wrong = fmt.alloc_print(al, $"{hash_prefix}{hash[hash_prefix.len + 1 ..]}0").!;
    try #expect(fetch(al, store, url, wrong, &why) == null and why.index_of("but package.jsonc says") != null);
}
