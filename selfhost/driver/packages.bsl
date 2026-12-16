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
import std.io;
import std.io.process;
import std.core.time;
import std.core.collections.{List};
import std.core.json;
import std.crypto;
import ..load;

const hash_prefix = "sha256-";

// 外部包的仓库：BASALT_PKGS_DIR，不然是用户的数据目录（io.path.app_dir）下的 pkgs
pub fn store_dir(a: mem.Allocator) []const u8 {
    if (process.env_var(a, "BASALT_PKGS_DIR") catch null) |v| {
        if (v.len > 0) return v;
    }
    const d = io.path.app_dir(a, .data, "basalt").! orelse return "basalt-pkgs";
    return io.path.join(a, d, "pkgs").!;
}

// 哈希 → 仓库里的目录；哈希的样子不对是空串
pub fn hash_dir(a: mem.Allocator, store: []const u8, hash: []const u8) []const u8 {
    if (!hash.starts_with(hash_prefix) or hash.len != hash_prefix.len + 64) return "";
    for (hash[hash_prefix.len..]) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return "";
    }
    return io.path.join(a, store, hash[hash_prefix.len..]).!;
}

// 目录树的内容哈希：文件按相对路径（/ 分隔）的字节序排，每个依次喂 路径、0、8 字节小端的长度、内容；空目录不算
pub fn tree_hash(al: mem.Allocator, dir: []const u8) []const u8 {
    const rel = io.walk(io.blocking(), al, dir, null) catch &.{}; // 相对路径、按字节排好
    var h = crypto.Sha256.init();
    for (rel) |r| {
        const text = io.read_file(io.blocking(), al, io.path.join(al, dir, r).!) catch "";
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

// 下载 url、解开、算哈希、放进仓库（want 非空时要对得上；已经在仓库里就不下载）；给解开后的内容哈希，出错时 why 是说明
pub fn fetch(al: mem.Allocator, store: []const u8, url: []const u8, want: []const u8, why: *[]const u8) ?[]const u8 {
    var blk = io.blocking();
    if (want.len != 0) {
        const dest = hash_dir(al, store, want);
        if (dest.len == 0) {
            why.* = fmt.alloc_print(al, $"'{want}' is not a package hash (sha256- and 64 hex digits)").!;
            return null;
        }
        if (io.is_dir(io.blocking(), dest)) return want;
    }
    const tmp = io.path.join(al, store, fmt.alloc_print(al, $"tmp-{time.Instant.now().ns}").!).!;
    const unpacked = io.path.join(al, tmp, "x").!;
    io.blocking().make_path(unpacked) catch {};
    const outcome: ?[]const u8 = finish: {
        const base = url[0 .. url.index_of("?") orelse url.len];
        const name = io.path.file_name(base);
        const archive = io.path.join(al, tmp, if (name.len == 0) "package.tar.gz" else name).!;
        if (!download(al, url, archive, why) or !extract(al, archive, unpacked, why)) break :finish null;
        // 只有一个顶层目录（没有文件）时去掉它
        var root: []const u8 = unpacked;
        var dirs: usize = 0;
        var files: usize = 0;
        var only: []const u8 = "";
        for (blk.read_dir(al, unpacked) catch &.{}) |e| {
            if (e.is_dir) {
                dirs += 1;
                only = io.path.join(al, unpacked, e.name).!;
            } else {
                files += 1;
            }
        }
        if (dirs == 1 and files == 0) root = only;
        const got = tree_hash(al, root);
        if (want.len != 0 and got != want) {
            why.* = fmt.alloc_print(al, $"the content hash of {url} is {got}, but package.jsonc says {want} (the package changed: check it, then update the hash)").!;
            break :finish null;
        }
        // 同时跑的另一个构建可能已经放好了同样的内容：在了就用它的
        const dest = hash_dir(al, store, got);
        blk.rename(root, dest) catch {};
        if (!io.is_dir(io.blocking(), dest)) {
            why.* = fmt.alloc_print(al, $"can't move the package into {dest}").!;
            break :finish null;
        }
        break :finish got;
    };
    io.blocking().delete_tree(al, tmp) catch {};
    return outcome;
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
    const outcome: bool = finish: {
        if (res.code == 0) break :finish true;
        why.* = fmt.alloc_print(al, $"{what} failed: {res.stderr.trim()}").!;
        break :finish false;
    };
    res.deinit(al);
    return outcome;
}

fn download(al: mem.Allocator, url0: []const u8, file: []const u8, why: *[]const u8) bool {
    var url = url0;
    const gh = "https://github.com/";
    if (process.env_var(al, "BASALT_PACKAGE_MIRROR") catch null) |m| {
        var mirror = m;
        while (mirror.len != 0 and mirror[^1] == '/') mirror = mirror[0..^1];
        if (mirror.len != 0 and url.starts_with(gh)) url = fmt.alloc_print(al, $"{mirror}/{url[gh.len..]}").!;
    }
    var argv: List([]const u8) = .{};
    argv.append_slice(al, &.{ tool(al, "curl"), "-fsSL", "-o", file }).!;
    if (process.env_var(al, "BASALT_GITHUB_TOKEN") catch null) |t| {
        if (t.len != 0 and url.index_of("github") != null) argv.append_slice(al, &.{ "-H", fmt.alloc_print(al, $"Authorization: Bearer {t}").! }).!;
    }
    argv.push(al, url).!;
    const exit_value: bool = run_tool(al, argv.items, "downloading the package", why);
    argv.deinit(al);
    return exit_value;
}

fn extract(al: mem.Allocator, archive: []const u8, dir: []const u8, why: *[]const u8) bool {
    if (builtin.os != .windows and archive.ends_with(".zip")) return run_tool(al, &.{ "unzip", "-q", archive, "-d", dir }, "unpacking the package (unzip)", why);
    return run_tool(al, &.{ tool(al, "tar"), "-xf", archive, "-C", dir }, "unpacking the package (tar)", why);
}

// ---------------------------------------------------------------- basalt add

pub fn add_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    const outcome: u8 = finish: {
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
                break :finish 2;
            }
        }
        if (url.len == 0) {
            io.eprintln("usage: basalt add <url> [name] [--dir=folder]");
            break :finish 2;
        }
        if (sub.len != 0 and !load.good_subdir(sub)) {
            io.eprintln("error: --dir names a folder inside the downloaded package (relative, no ..)");
            break :finish 1;
        }
        const dir = load.package_dir_of(al, ".");
        if (dir.len == 0) {
            io.eprintln("error: basalt add runs in a package (a folder with package.jsonc, or below one)");
            break :finish 1;
        }
        const file = io.path.join(al, dir, "package.jsonc").!;
        const shown = io.path.display(al, file).!;
        const text = io.read_file(io.blocking(), al, file) catch {
            io.eprintln($"error: {shown}: can't read it");
            break :finish 1;
        };
        const top = json.parse(json.Value, al, text, .{ .jsonc = true }) catch {
            io.eprintln($"error: {shown}: it isn't valid JSONC");
            break :finish 1;
        };
        if (!(top == .object)) {
            io.eprintln($"error: {shown}: it holds no object");
            break :finish 1;
        }
        var why: []const u8 = "";
        const store = store_dir(al);
        io.blocking().make_path(store) catch {};
        const hash = fetch(al, store, url, "", &why) orelse {
            io.eprintln($"error: {why}");
            break :finish 1;
        };
        var pkg_dir = hash_dir(al, store, hash);
        if (sub.len != 0) pkg_dir = io.path.join(al, pkg_dir, sub).!;
        const pkg_file = io.path.join(al, pkg_dir, "package.jsonc").!;
        if (!io.is_file(io.blocking(), pkg_file)) {
            io.eprintln($"error: the package at {url}{if (sub.len == 0) "" else fmt.alloc_print(al, $" in '{sub}'").!} has no package.jsonc");
            break :finish 1;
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
                break :finish 1;
            }
        }
        const deps = top.get("deps");
        if (deps) |d| {
            if (d.get(dname) != null) {
                io.eprintln($"error: {shown} already has a dependency named '{dname}' (remove it first to replace it)");
                break :finish 1;
            }
        }
        const subpart = if (sub.len == 0) "" else fmt.alloc_print(al, $", \"dir\": {json.quote(al, sub).!}").!;
        const entry = fmt.alloc_print(al, $"{json.quote(al, dname).!}: {{ \"url\": {json.quote(al, url).!}, \"hash\": {json.quote(al, hash).!}{subpart} }}").!;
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
            break :finish 1;
        };
        io.eprintln($"added '{dname}' ({hash})");
        break :finish 0;
    };
    arena.deinit();
    return outcome;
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

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "外部包：下载（file://）、解开、去掉唯一的顶层目录、算内容哈希、放进仓库；在仓库里了不下载；哈希对不上报错" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    const al = arena.allocator();
    var blk = io.blocking();
    const cwd = process.cwd(al) catch |err| { arena.deinit(); return err; };
    const tmp = io.path.join(al, cwd, fmt.alloc_print(al, $"basalt-out/pkg-test-{time.Instant.now().ns}").!).!;
    const failed_with: ?anyerror = finish: {
        const src = io.path.join(al, tmp, "src").!;
        blk.make_path(io.path.join(al, src, "geo-1.0").!) catch |err| break :finish err;
        io.write_file(blk, io.path.join(al, src, "geo-1.0/package.jsonc").!, "{ \"name\": \"geo\" }\n") catch |err| break :finish err;
        io.write_file(blk, io.path.join(al, src, "geo-1.0/index.bsl").!, "pub fn two() i32 { return 2; }\n") catch |err| break :finish err;
        var why: []const u8 = "";
        const archive = io.path.join(al, src, "geo.tar.gz").!;
        #expect(run_tool(al, &.{ tool(al, "tar"), "-czf", archive, "-C", src, "geo-1.0" }, "tar", &why)) catch |err| break :finish err;
        const store = io.path.join(al, tmp, "store").!;
        blk.make_path(store) catch |err| break :finish err;
        const url = if (archive[0] == '/') fmt.alloc_print(al, $"file://{archive}").! else fmt.alloc_print(al, $"file:///{archive}").!;
        const hash = fetch(al, store, url, "", &why) orelse break :finish error.fetch_failed;
        #expect(hash.starts_with(hash_prefix) and hash.len == hash_prefix.len + 64) catch |err| break :finish err;
        const dir = hash_dir(al, store, hash);
        #expect(io.is_file(io.blocking(), io.path.join(al, dir, "index.bsl").!)) catch |err| break :finish err; // 顶层的 geo-1.0/ 去掉了
        #expect(tree_hash(al, dir) == hash) catch |err| break :finish err;
        #expect((fetch(al, store, "file:///nowhere", hash, &why) orelse "") == hash) catch |err| break :finish err; // 已经在仓库里：不下载
        const wrong = fmt.alloc_print(al, $"{hash_prefix}{hash[hash_prefix.len + 1 ..]}0").!;
        #expect(fetch(al, store, url, wrong, &why) == null and why.index_of("but package.jsonc says") != null) catch |err| break :finish err;
        break :finish null;
    };
    blk.delete_tree(al, tmp) catch {};
    arena.deinit();
    if (failed_with) |failure| return failure;
}

test "basalt add 改 package.jsonc：找最外层 deps 的 {、最后一个值的后面（注释、字符串里的括号和引号不算）" {
    const t1 = "// a { comment\n{\n  \"name\": \"x{\", /* } \" */\n  \"deps\": {\n    \"y\": { \"path\": \"../y\" },\n  },\n}\n";
    const at = top_key_object(t1, "deps").?;
    #expect(t1[at] == '{' and t1[at - 8 .. at - 2] == "\"deps\"") catch |err| return err;
    #expect(top_key_object(t1, "name") == null) catch |err| return err; // 值是字符串
    #expect(top_key_object("{ \"x\": { \"deps\": {} } }", "deps") == null) catch |err| return err; // 不在最外层
    const t2 = "{\n  \"name\": \"x\" // 收尾的 } 在注释里\n}\n";
    #expect(t2[0..last_value_end(t2)].ends_with("\"x\"")) catch |err| return err;
    const t3 = "{ \"a\": [1, 2] /* ] */ }";
    #expect(t3[0..last_value_end(t3)].ends_with("[1, 2]")) catch |err| return err;
}
