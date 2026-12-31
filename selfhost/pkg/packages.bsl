//*
外部包的仓库：链接 + 哈希就是钉死的版本，下载一次解进全机器一份的 pkgs/<哈希>/，之后离线也能编（用户定的）。
自己定的：
- 哈希算解开后的文件（相对路径 + 内容），不算压缩包；只有一个顶层目录时去掉它（GitHub 的源码包是 仓库-版本/ 一层）；
- 下载经 std.http（https 经 std.tls、系统的根证书，跟着跳转），解开经 std.compress（.tar.gz / .tar / .zip，按内容的魔数认），
  不调系统的 curl / tar（2026-12-17 起：只剩机器码和系统接口的目标）；包里的路径要是相对的、不带 ..；下载和构建都不执行包里的代码；
- 镜像 BASALT_PACKAGE_MIRROR 换掉 https://github.com/ 这个前缀，私有仓库的令牌 BASALT_GITHUB_TOKEN 只发给 github 的地址。

装模块（basalt.front.load）读依赖时缺的就经 Program.fetcher 下载（这里的 fetch：驱动、编辑器给）；basalt add <链接> [名字] [--dir=子目录] 下载、算哈希，写进当前包的 package.jsonc 的
"deps"（别的文字、注释照原样）；basalt pack [文件夹] 把包打成发布用的 .tar.gz（GitHub release 的产物），打出内容哈希和贴进别人 deps 的一段；
basalt update [名字] 把 GitHub release 的依赖换成最新的 release；basalt deps 打依赖树；basalt pkgs [list | gc] 看、清全机器的仓库。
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
import std.compress;
import std.compress.tar;
import std.http;
import basalt.front.load;
import basalt.front.load.{hash_prefix, store_dir, hash_dir};

// 给装模块的（Program.fetcher）：缺的依赖经这里下载
pub fn fetcher() load.Fetch {
    return .{ .ctx = undefined, .fetch = fetch_hook };
}

fn fetch_hook(
    ctx: *anyopaque, al: mem.Allocator, store: []const u8, url: []const u8, want: []const u8, why: *[]const u8
) ?[]const u8 {
    _ = ctx;
    return fetch(al, store, url, want, why);
}

// 目录树的内容哈希：文件按相对路径（/ 分隔）的字节序排，每个依次喂 路径、0、8 字节小端的长度、内容；空目录不算
pub fn tree_hash(al: mem.Allocator, dir: []const u8) []const u8 {
    const rel = io.walk(io.blocking(), al, dir, null) catch &.{}; // 相对路径、按字节排好
    const texts = mem.alloc(al, []const u8, rel.len);
    for r, i in rel, [0..) { texts[i] = io.read_file(io.blocking(), al, io.path.join(al, dir, r)) catch ""; }
    return files_hash(al, rel, texts);
}

// 一组文件的内容哈希（rel 按字节序排好、/ 分隔，texts 和它一一对应）：同 tree_hash，basalt pack 对要打进去的文件直接算
pub fn files_hash(al: mem.Allocator, rel: []const $S, texts: []const []const u8) []const u8 {
    var h = crypto.Sha256.init();
    for r, text in rel, texts {
        var head: [9]u8 = #zero([9]u8);
        for k in [0..8) { head[1 + k] = #trunc(u8, (text.len as u64) >> (8 * k as u6)); }
        h.update(r);
        h.update(&head);
        h.update(text);
    }
    const digest = h.final();
    var out = List(u8).init(al);
    out.append_slice(hash_prefix);
    for b in digest { out.append_slice(fmt.alloc_print(al, $"{b:02x}")); }
    return out.to_owned_slice();
}

// 下载 url、解开、算哈希、放进仓库（want 非空时要对得上；已经在仓库里就不下载）；给解开后的内容哈希，出错时 why 是说明
pub fn fetch(al: mem.Allocator, store: []const u8, url: []const u8, want: []const u8, why: *[]const u8) ?[]const u8 {
    var blk = io.blocking();
    if (want.len != 0) {
        const dest = hash_dir(al, store, want);
        if (dest.len == 0) {
            why.* = fmt.alloc_print(al, $"'{want}' is not a package hash (sha256- and 64 hex digits)");
            return null;
        }
        if (io.is_dir(io.blocking(), dest)) {
            mark_used(al, store, want);
            return want;
        }
    }
    const tmp = io.path.join(al, store, fmt.alloc_print(al, $"tmp-{time.Instant.now().ns}"));
    const unpacked = io.path.join(al, tmp, "x");
    io.blocking().make_path(unpacked) catch {};
    const bytes = download(al, url, why) ?? {
        io.blocking().delete_tree(al, tmp) catch {};
        return null;
    };
    if (!unpack(al, bytes, unpacked, why)) {
        why.* = fmt.alloc_print(al, $"unpacking {url}: {why.*}");
        io.blocking().delete_tree(al, tmp) catch {};
        return null;
    }
    // 只有一个顶层目录（没有文件）时去掉它
    var root: []const u8 = unpacked;
    var dirs: usize = 0;
    var files: usize = 0;
    var only: []const u8 = "";
    for e in (blk.read_dir(al, unpacked) catch &.{}) {
        if (e.is_dir) {
            dirs += 1;
            only = io.path.join(al, unpacked, e.name);
        } else {
            files += 1;
        }
    }
    if (dirs == 1 and files == 0) root = only;
    const got = tree_hash(al, root);
    if (want.len != 0 and got != want) {
        why.* = fmt.alloc_print(
            al,
            $"the content hash of {url} is {got}, but package.jsonc says {want} (the package changed: check it, then update the hash)"
        );
        io.blocking().delete_tree(al, tmp) catch {};
        return null;
    }
    // 同时跑的另一个构建可能已经放好了同样的内容：在了就用它的
    const dest = hash_dir(al, store, got);
    blk.rename(root, dest) catch {};
    if (!io.is_dir(io.blocking(), dest)) {
        why.* = fmt.alloc_print(al, $"can't move the package into {dest}");
        io.blocking().delete_tree(al, tmp) catch {};
        return null;
    }
    const outcome: ?[]const u8 = got;
    io.blocking().delete_tree(al, tmp) catch {};
    mark_used(al, store, got);
    return outcome;
}

// 下载（file:// 直接读本地文件：测试、离线的镜像）；镜像 BASALT_PACKAGE_MIRROR 换掉 https://github.com/，令牌 BASALT_GITHUB_TOKEN 只发给 github 的地址
fn download(al: mem.Allocator, url0: []const u8, why: *[]const u8) ?[]const u8 {
    var url = url0;
    const gh = "https://github.com/";
    if (process.env_var(al, "BASALT_PACKAGE_MIRROR") catch null) |m| {
        var mirror = m;
        while (mirror.len != 0 and mirror[^1] == '/') mirror = mirror[0..^1];
        if (mirror.len != 0 and url.starts_with(gh)) url = fmt.alloc_print(al, $"{mirror}/{url[gh.len..]}");
    }
    if (url.starts_with("file://")) {
        var path = url["file://".len..];
        if (builtin.os == .windows and path.len > 2 and path[0] == '/' and path[2] == ':') path = path[1..]; // file:///C:/…
        return io.read_file(io.blocking(), al, path) catch |e| {
            why.* = fmt.alloc_print(al, $"downloading {url0}: can't read {path}: {#error_name(e)}");
            return null;
        };
    }
    if (url.index_of("://") == null) { // basalt add foo
        why.* = fmt.alloc_print(
            al,
            $"'{url0}' is neither a url nor a folder with a package.jsonc: a package is added by its archive, 'basalt add https://github.com/owner/name/archive/refs/tags/v1.0.0.tar.gz', or by where it is, 'basalt add ../name'"
        );
        return null;
    }
    var headers = List(http.Header).init(al);
    defer headers.deinit();
    if (process.env_var(al, "BASALT_GITHUB_TOKEN") catch null) |t| {
        if (t.len != 0 and url.index_of("github") != null)
            headers.push(.{ .name = "Authorization", .value = fmt.alloc_print(al, $"Bearer {t}") });
    }
    const client = http.Client{ .io = io.blocking(), .a = al };
    const res = client.fetch(url, .{ .headers = headers.items, .decompress = false, .max_redirects = 10 }) catch |e| {
        why.* = fmt.alloc_print(al, $"downloading {url}: {#error_name(e)}");
        return null;
    };
    defer res.deinit();
    if (res.head.status != 200) {
        why.* = fmt.alloc_print(al, $"downloading {url}: the server answered {res.head.status} {res.head.reason}");
        return null;
    }
    return res.read_all(al, 1 << 31) catch |e| {
        why.* = fmt.alloc_print(al, $"downloading {url}: {#error_name(e)}");
        return null;
    };
}

// 解开进 dir：按内容的魔数认 zip（PK\x03\x04）、gzip（1f 8b，里面是 tar）、tar（257 处的 ustar）；路径要是相对的、不带 ..
fn unpack(al: mem.Allocator, bytes: []const u8, dir: []const u8, why: *[]const u8) bool {
    const entries = compress.read_archive(al, bytes) catch |e| {
        why.* = if (e == error.unknown_format) "it isn't a .tar.gz, .tar.zst, .tar or .zip archive" else #error_name(e);
        return false;
    };
    var blk = io.blocking();
    for e in entries {
        if (!load.good_subdir(e.path)) {
            why.* = fmt.alloc_print(al, $"the archive has an unsafe path '{e.path}' (absolute, or with ..)");
            return false;
        }
        const p = io.path.join(al, dir, e.path);
        if (e.kind == .dir) {
            blk.make_path(p) catch {};
            continue;
        }
        blk.make_path(io.path.parent(p)) catch {};
        const wrote = if (e.executable) io.write_executable(blk, al, p, e.data) else io.write_file(blk, p, e.data);
        wrote catch |err| {
            why.* = fmt.alloc_print(al, $"can't write {p}: {#error_name(err)}");
            return false;
        };
    }
    return true;
}

// ---------------------------------------------------------------- basalt pack

// 包里要发布的文件（相对包的目录、/ 分隔、按字节序排好）：不含 basalt-out、. 开头的（.git 这些）、里面另有 package.jsonc 的子包
pub fn publish_files(al: mem.Allocator, dir: []const u8) [][]const u8 {
    const all = io.walk(io.blocking(), al, dir, skip_unpublished) catch &.{};
    var out = List([]const u8).init(al);
    for r in all {
        if (in_sub_package(al, dir, r)) continue;
        out.push(r);
    }
    return out.to_owned_slice();
}

fn skip_unpublished(e: io.WalkEntry) bool {
    return e.name.starts_with(".") or (e.is_dir and e.name == "basalt-out");
}

fn in_sub_package(al: mem.Allocator, dir: []const u8, rel: []const u8) bool {
    var p = io.path.parent(rel);
    while (p.len != 0) : (p = io.path.parent(p)) {
        if (io.is_file(io.blocking(), io.path.join(al, io.path.join(al, dir, p), "package.jsonc"))) return true;
    }
    return false;
}

// 打成 .tar.gz：一层顶层目录（包名），下面是要发布的文件；时间、属主都是 0，同样的内容打出同样的字节。给内容哈希（解开、去掉顶层目录以后算的就是它）
pub const Packed = struct { archive: []const u8, hash: []const u8, files: usize };

pub fn pack(al: mem.Allocator, dir: []const u8, name: []const u8) !Packed {
    const rel = publish_files(al, dir);
    const texts = mem.alloc(al, []const u8, rel.len);
    const entries = mem.alloc(al, tar.Entry, rel.len);
    for r, i in rel, [0..) {
        texts[i] = try io.read_file(io.blocking(), al, io.path.join(al, dir, r));
        entries[i] = .{ .path = fmt.alloc_print(al, $"{name}/{r}"), .data = texts[i] };
    }
    const archive = try compress.compress(al, tar.write(al, entries), .{ .level = 9, .container = .gzip });
    return .{ .archive, .hash = files_hash(al, rel, texts), .files = rel.len };
}

pub fn pack_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const usage = "usage: basalt pack [folder] [--out=folder] [--url=https://github.com/<owner>/<repo>/releases/download/<tag>]";
    var start: []const u8 = ".";
    var out_dir: []const u8 = "";
    var url_prefix: []const u8 = "";
    var named = false;
    for x in args {
        if (x.starts_with("--out=")) {
            out_dir = x[6..];
        } else if (x.starts_with("--url=")) {
            url_prefix = x[6..];
        } else if (!named and !x.starts_with("-")) {
            start = x;
            named = true;
        } else {
            io.eprintln(usage);
            return 2;
        }
    }
    const dir = load.package_dir_of(al, start);
    if (dir.len == 0) {
        io.eprintln("error: basalt pack runs in a package (a folder with package.jsonc, or below one)");
        return 1;
    }
    const file = io.path.join(al, dir, "package.jsonc");
    const shown = io.path.display(al, file);
    const text = io.read_file(io.blocking(), al, file) catch {
        io.eprintln($"error: {shown}: can't read it");
        return 1;
    };
    const top = json.parse(json.Value, al, text, .{ .jsonc = true }) catch {
        io.eprintln($"error: {shown}: it isn't valid JSONC");
        return 1;
    };
    const name_v: json.Value = (if (top == .object) top.get("name") else null) ?? .nil;
    if (!(name_v == .string) or name_v.string.len == 0) {
        io.eprintln($"error: {shown}: a published package needs a \"name\"");
        return 1;
    }
    const name = name_v.string;
    const p = pack(al, dir, name) catch |e| {
        io.eprintln($"error: packing {io.path.display(al, dir)} failed: {#error_name(e)}");
        return 1;
    };
    if (out_dir.len == 0) out_dir = io.path.join(al, dir, "basalt-out/pack");
    io.blocking().make_path(out_dir) catch {};
    const file_name = fmt.alloc_print(al, $"{name}.tar.gz");
    const dest = io.path.join(al, out_dir, file_name);
    io.write_file(io.blocking(), dest, p.archive) catch {
        io.eprintln($"error: can't write {io.path.display(al, dest)}");
        return 1;
    };
    var prefix = url_prefix;
    while (prefix.len != 0 and prefix[^1] == '/') prefix = prefix[0..^1];
    if (prefix.len == 0) prefix = "https://github.com/<owner>/<repo>/releases/download/<tag>";
    io.println($"{io.path.display(al, dest)}  ({p.files} files, {p.archive.len} bytes)");
    io.println($"hash: {p.hash}");
    io.println("upload it as a release asset; others add it to their package.jsonc's \"deps\":");
    io.println($"    \"{name}\": {{ \"url\": \"{prefix}/{file_name}\", \"hash\": \"{p.hash}\" }}");
    return 0;
}

// ---------------------------------------------------------------- basalt pkgs：全机器的仓库

// 仓库里的包最后一次被用到：<仓库>/used/<哈希> 的修改时间（不放进包的目录里：那里的内容就是哈希）
fn mark_used(al: mem.Allocator, store: []const u8, hash: []const u8) void {
    const used = io.path.join(al, store, "used");
    var blk = io.blocking();
    blk.make_path(used) catch return;
    const f = io.path.join(al, used, hash[hash_prefix.len..]);
    blk.touch(f) catch {
        io.write_file(blk, f, "") catch {};
    };
}

const Stored = struct { hex: []const u8, dir: []const u8, bytes: u64, idle_days: i64, name: []const u8 };

// 仓库里的包（名字是 64 位十六进制的目录）：大小、几天没用了、包名
fn stored(al: mem.Allocator, store: []const u8) []Stored {
    var blk = io.blocking();
    var out = List(Stored).init(al);
    const now = time.DateTime.now_utc().to_unix();
    for e in (blk.read_dir(al, store) catch &.{}) {
        if (!e.is_dir
                or e.name.len != 64
                or hash_dir(al, store, fmt.alloc_print(al, $"{hash_prefix}{e.name}")).len == 0)
            continue;
        const dir = io.path.join(al, store, e.name);
        var bytes: u64 = 0;
        for r in (io.walk(blk, al, dir, null) catch &.{}) {
            bytes += (blk.stat(io.path.join(al, dir, r)) catch continue).size;
        }
        const marker = io.path.join(al, io.path.join(al, store, "used"), e.name);
        const st = blk.stat(marker) catch (blk.stat(dir) catch no_stat);
        var name: []const u8 = "";
        if (io.read_file(blk, al, io.path.join(al, dir, "package.jsonc")) catch null) |text| {
            if (json.parse(json.Value, al, text, .{ .jsonc = true }) catch null) |j| {
                if (j == .object) if (j.get("name")) |n| if (n == .string) name = n.string;
            }
        }
        out.push(.{
            .hex = e.name,
            .dir,
            .bytes,
            .idle_days = #max(0, now - (st.modified_ns as i64) / 1_000_000_000) / 86400,
            .name
        });
    }
    return out.to_owned_slice();
}

const no_stat = io.Stat{ .size = 0, .is_dir = false, .modified_ns = 0 };

pub fn pkgs_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const usage = "usage: basalt pkgs [list]  |  basalt pkgs gc [--days=30]";
    var sub_cmd: []const u8 = "list";
    var days: i64 = 30;
    for x in args {
        if (x == "list" or x == "gc") {
            sub_cmd = x;
        } else if (x.starts_with("--days=")) {
            days = fmt.parse_int(i64, x[7..], 10) catch {
                io.eprintln(usage);
                return 2;
            };
        } else {
            io.eprintln(usage);
            return 2;
        }
    }
    const store = store_dir(al);
    const list = stored(al, store);
    if (sub_cmd == "list") {
        var total: u64 = 0;
        for x in list {
            total += x.bytes;
            io.println($"{x.hex[0..12]}  {mb(al, x.bytes)}  unused {x.idle_days} d  {x.name}");
        }
        io.println($"{list.len} packages, {mb(al, total)} in {io.path.display(al, store)}");
        return 0;
    }
    var freed: u64 = 0;
    var removed: usize = 0;
    var blk = io.blocking();
    for x in list {
        if (x.idle_days < days) continue;
        blk.delete_tree(al, x.dir) catch continue;
        blk.delete(io.path.join(al, io.path.join(al, store, "used"), x.hex)) catch {};
        freed += x.bytes;
        removed += 1;
    }
    // 下载、解开到一半没了的（tmp-时间）
    for e in (blk.read_dir(al, store) catch &.{}) {
        if (e.is_dir and e.name.starts_with("tmp-")) blk.delete_tree(al, io.path.join(al, store, e.name)) catch {};
    }
    io.println($"removed {removed} packages unused for {days} days or more, {mb(al, freed)} freed");
    return 0;
}

fn mb(al: mem.Allocator, bytes: u64) []const u8 {
    const tenths = bytes * 10 / (1024 * 1024);
    return fmt.alloc_print(al, $"{tenths / 10}.{tenths % 10} MB");
}

// ---------------------------------------------------------------- basalt deps：依赖树

pub fn deps_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const dir = load.package_dir_of(al, if (args.len > 0) args[0] else ".");
    if (dir.len == 0) {
        io.eprintln("error: basalt deps runs in a package (a folder with package.jsonc, or below one)");
        return 1;
    }
    var seen = List([]const u8).init(al);
    defer seen.deinit();
    tree(al, dir, "", 0, store_dir(al), &seen);
    return 0;
}

// 一个包和它的依赖：本地的写相对的路径，下载的写链接和哈希的前几位（还没下载的标出来），出现过的不再展开
fn tree(
    al: mem.Allocator, dir0: []const u8, how: []const u8, depth: usize, store: []const u8, seen: *List([]const u8)
) void {
    const dir: []const u8 = io.path.absolute(al, dir0) catch dir0; // 同一个包从不同的路过来写法不一样（../sys、../../std/sys）：规整了再认
    var pad = List(u8).init(al);
    defer pad.deinit();
    for _ in [0..depth) { pad.append_slice("  "); }
    const text = io.read_file(io.blocking(), al, io.path.join(al, dir, "package.jsonc")) catch {
        io.println($"{pad.items}{how}  (no package.jsonc in {io.path.display(al, dir)})");
        return;
    };
    const j: json.Value = json.parse(json.Value, al, text, .{ .jsonc = true }) catch .nil;
    const name = if (j == .object and j.get("name") != null and j.get("name").! == .string) j.get("name").!.string
        else io.path.file_name(dir);
    const again = seen.items.contains(dir);
    io.println($"{pad.items}{name}{if (how.len == 0) "" else fmt.alloc_print(al, $"  {how}")}{if (again) "  (see above)" else ""}");
    if (again or !(j == .object)) return;
    seen.push(dir);
    const deps = j.get("deps") ?? return;
    if (!(deps == .object)) return;
    for m in deps.object {
        const v = m.value;
        if (!(v == .object)) continue;
        if (v.get("path")) |p| if (p == .string) {
            tree(al, io.path.join(al, dir, p.string), fmt.alloc_print(al, $"path {p.string}"), depth + 1, store, seen);
            continue;
        };
        const url = if (v.get("url")) |u| (if (u == .string) u.string else "") else "";
        const hash = if (v.get("hash")) |h| (if (h == .string) h.string else "") else "";
        const sub = if (v.get("dir")) |d| (if (d == .string) d.string else "") else "";
        const at = hash_dir(al, store, hash);
        const short = if (hash.len > hash_prefix.len + 12) hash[0 .. hash_prefix.len + 12] else hash;
        if (at.len == 0 or !io.is_dir(io.blocking(), at)) {
            io.println($"{pad.items}  {m.key}  {url} {short}  (not downloaded yet)");
            continue;
        }
        tree(
            al, if (sub.len == 0) at else io.path.join(al, at, sub), fmt.alloc_print(al, $"{url} {short}"), depth + 1,
            store, seen
        );
    }
}

// ---------------------------------------------------------------- basalt update：GitHub release 的依赖换成最新的

// https://github.com/<主>/<仓库>/releases/download/<标签>/<文件>
const ReleaseUrl = struct { owner: []const u8, repo: []const u8, tag: []const u8, file: []const u8 };

pub fn release_url(url: []const u8) ?ReleaseUrl {
    const gh = "https://github.com/";
    if (!url.starts_with(gh)) return null;
    var parts = List([]const u8).init(mem.c_allocator());
    defer parts.deinit();
    var it = url[gh.len..].split("/");
    while (it.next()) |x| parts.push(x);
    if (parts.items.len != 6 or parts.items[2] != "releases" or parts.items[3] != "download") return null;
    return .{ .owner = parts.items[0], .repo = parts.items[1], .tag = parts.items[4], .file = parts.items[5] };
}

pub fn update_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const only: []const u8 = if (args.len > 0) args[0] else "";
    const dir = load.package_dir_of(al, ".");
    if (dir.len == 0) {
        io.eprintln("error: basalt update runs in a package (a folder with package.jsonc, or below one)");
        return 1;
    }
    const file = io.path.join(al, dir, "package.jsonc");
    var text = io.read_file(io.blocking(), al, file) catch {
        io.eprintln($"error: can't read {io.path.display(al, file)}");
        return 1;
    };
    const j = json.parse(json.Value, al, text, .{ .jsonc = true }) catch {
        io.eprintln($"error: {io.path.display(al, file)}: it isn't valid JSONC");
        return 1;
    };
    const deps = (if (j == .object) j.get("deps") else null) ?? {
        io.println("no deps");
        return 0;
    };
    if (!(deps == .object)) return 0;
    const store = store_dir(al);
    io.blocking().make_path(store) catch {};
    var changed = false;
    var failed = false;
    for m in deps.object {
        if (only.len != 0 and m.key != only) continue;
        const v = m.value;
        if (!(v == .object)) continue;
        const url = if (v.get("url")) |u| (if (u == .string) u.string else "") else "";
        const old_hash = if (v.get("hash")) |h| (if (h == .string) h.string else "") else "";
        if (url.len == 0) continue; // 本地的 path
        const r = release_url(url) ?? {
            io.println($"{m.key}: not a GitHub release asset, can't tell what's newer ({url})");
            continue;
        };
        const tag = latest_tag(al, r) catch |e| {
            io.eprintln($"{m.key}: asking GitHub for the latest release of {r.owner}/{r.repo} failed: {#error_name(e)}");
            failed = true;
            continue;
        };
        if (tag == r.tag) {
            io.println($"{m.key}: {tag} is the latest");
            continue;
        }
        const new_url = fmt.alloc_print(al, $"https://github.com/{r.owner}/{r.repo}/releases/download/{tag}/{r.file}");
        var why: []const u8 = "";
        const new_hash = fetch(al, store, new_url, "", &why) ?? {
            io.eprintln($"{m.key}: {why}");
            failed = true;
            continue;
        };
        // 只换这两个字符串（别的文字、注释照原样）
        text = replace_once(al, text, fmt.alloc_print(al, $"\"{url}\""), fmt.alloc_print(al, $"\"{new_url}\""));
        if (old_hash.len != 0)
            text = replace_once(
                al, text, fmt.alloc_print(al, $"\"{old_hash}\""), fmt.alloc_print(al, $"\"{new_hash}\"")
            );
        io.println($"{m.key}: {r.tag} -> {tag}");
        changed = true;
    }
    if (changed) {
        io.write_file(io.blocking(), file, text) catch {
            io.eprintln($"error: can't write {io.path.display(al, file)}");
            return 1;
        };
    }
    return if (failed) 1 else 0;
}

fn replace_once(al: mem.Allocator, text: []const u8, old: []const u8, new: []const u8) []u8 {
    const at = text.index_of(old) ?? return mem.dupe(al, u8, text);
    var out = List(u8).init(al);
    out.append_slice(text[0..at]);
    out.append_slice(new);
    out.append_slice(text[at + old.len ..]);
    return out.to_owned_slice();
}

// 最新的 release 的标签：GitHub 的 API（要 User-Agent；有 BASALT_GITHUB_TOKEN 就带上，私有仓库、限流）
fn latest_tag(al: mem.Allocator, r: ReleaseUrl) ![]const u8 {
    var headers = List(http.Header).init(al);
    defer headers.deinit();
    headers.push(.{ .name = "User-Agent", .value = "basalt" });
    headers.push(.{ .name = "Accept", .value = "application/vnd.github+json" });
    if (process.env_var(al, "BASALT_GITHUB_TOKEN") catch null) |t| {
        if (t.len != 0) headers.push(.{ .name = "Authorization", .value = fmt.alloc_print(al, $"Bearer {t}") });
    }
    const client = http.Client{ .io = io.blocking(), .a = al };
    const res = try client.fetch(
        fmt.alloc_print(al, $"https://api.github.com/repos/{r.owner}/{r.repo}/releases/latest"),
        .{ .headers = headers.items }
    );
    defer res.deinit();
    if (res.head.status != 200) return error.not_found;
    const body = try res.read_all(al, 4 << 20);
    const j = try json.parse(json.Value, al, body, .{});
    const tag = (if (j == .object) j.get("tag_name") else null) ?? return error.not_found;
    if (!(tag == .string)) return error.not_found;
    return tag.string;
}

// ---------------------------------------------------------------- basalt add

pub fn add_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var url: []const u8 = "";
    var name: []const u8 = "";
    var sub: []const u8 = "";
    for x in args {
        if (x.starts_with("--dir=")) {
            sub = x[6..];
        } else if (url.len == 0) {
            url = x;
        } else if (name.len == 0) {
            name = x;
        } else {
            io.eprintln("usage: basalt add <url or folder> [name] [--dir=folder]");
            return 2;
        }
    }
    if (url.len == 0) {
        io.eprintln("usage: basalt add <url or folder> [name] [--dir=folder]");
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
    const file = io.path.join(al, dir, "package.jsonc");
    const shown = io.path.display(al, file);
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
    // 本地的文件夹：记它从这个包走过去的相对路径，不下载、没有哈希
    const local = url.index_of("://") == null
        and io.is_file(io.blocking(), io.path.join(al, url, sub, "package.jsonc"));
    var hash: []const u8 = "";
    var pkg_dir: []const u8 = "";
    if (local) {
        pkg_dir = io.path.absolute(al, io.path.join(al, url, sub)) catch url;
        if (pkg_dir == dir) {
            io.eprintln("error: that's this package itself");
            return 1;
        }
    } else {
        var why: []const u8 = "";
        const store = store_dir(al);
        io.blocking().make_path(store) catch {};
        hash = fetch(al, store, url, "", &why) ?? {
            io.eprintln($"error: {why}");
            return 1;
        };
        pkg_dir = hash_dir(al, store, hash);
        if (sub.len != 0) pkg_dir = io.path.join(al, pkg_dir, sub);
    }
    const pkg_file = io.path.join(al, pkg_dir, "package.jsonc");
    if (!io.is_file(io.blocking(), pkg_file)) {
        io.eprintln($"error: the package at {url}{if (sub.len == 0) "" else fmt.alloc_print(al, $" in '{sub}'")} has no package.jsonc");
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
    if (deps != null) {
        if (deps.get(dname) != null) {
            io.eprintln($"error: {shown} already has a dependency named '{dname}' (remove it first to replace it)");
            return 1;
        }
    }
    const subpart = if (sub.len == 0) "" else fmt.alloc_print(al, $", \"dir\": {json.quote(al, sub).!}");
    const from = if (local)
        fmt.alloc_print(al, $"\"path\": {json.quote(al, io.path.relative(al, dir, pkg_dir)).!}")
    else
        fmt.alloc_print(al, $"\"url\": {json.quote(al, url).!}, \"hash\": {json.quote(al, hash).!}{subpart}");
    const entry = fmt.alloc_print(al, $"{json.quote(al, dname).!}: {{ {from} }}");
    // 插进去，别的文字（注释、空白）照原样：有 deps 就放在它的 { 后面，没有就在最外层的 } 前面加一个
    var updated: []const u8 = "";
    if (top_key_object(text, "deps")) |at| {
        updated = into_object(al, text, at, entry);
    } else {
        // 最外层的最后一个值后面补逗号（注释里的不算：// 名字 后面补就补进注释里了），"deps" 接在那一行的末尾（行尾的注释跟着原来的值）
        const last = last_value_end(text);
        const comma = last > 0 and text[last - 1] != ',' and text[last - 1] != '{';
        var eol = last;
        while (eol < text.len and text[eol] != '\n' and text[eol] != '\r') eol += 1;
        if (text[last..eol].index_of("}") != null) eol = last; // 同一行就是收尾的 }：接在值后面
        updated = fmt.alloc_print(
            al, $"{text[0..last]}{if (comma) "," else ""}{text[last..eol]}\n    \"deps\": {{ {entry} }}{text[eol..]}"
        );
    }
    io.write_atomic(io.blocking(), al, file, updated) catch {
        io.eprintln($"error: can't write {shown}");
        return 1;
    };
    io.eprintln($"added '{dname}' ({if (local) io.path.relative(al, dir, pkg_dir) else hash})");
    return 0;
}

// 往 at 处的 { 后面加一项。照那一行的缩进另起一行；里面本来就写在一行上的（{ "a": … }）接在同一行
fn into_object(@arena al: mem.Allocator, text: []const u8, at: usize, entry: []const u8) []u8 {
    const head = text[0 .. at + 1];
    const rest = text[at + 1 ..];
    const line = head[(if (head.last_index_of("\n")) |i| i + 1 else 0)..];
    const pad = line[0 .. line.len - line.trim_start().len];
    const next = rest.trim_start();
    if (next.starts_with("}")) return fmt.alloc_print(al, $"{head}\n{pad}{pad}{entry},\n{pad}{next}");
    const same_line = !rest[0 .. rest.len - next.len].contains("\n") and !next.starts_with("//");
    if (same_line) return fmt.alloc_print(al, $"{head} {entry}, {next}");
    return fmt.alloc_print(al, $"{head}\n{pad}{pad}{entry},{rest}");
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
    defer arena.deinit();
    const al = arena.allocator();
    var blk = io.blocking();
    const cwd = try process.cwd(al);
    const tmp = io.path.join(al, cwd, fmt.alloc_print(al, $"basalt-out/pkg-test-{time.Instant.now().ns}"));
    defer blk.delete_tree(al, tmp) catch {};
    const src = io.path.join(al, tmp, "src");
    try blk.make_path(io.path.join(al, src, "geo-1.0"));
    try io.write_file(blk, io.path.join(al, src, "geo-1.0/package.jsonc"), "{ \"name\": \"geo\" }\n");
    try io.write_file(blk, io.path.join(al, src, "geo-1.0/index.bsl"), "pub fn two() i32 { return 2; }\n");
    var why: []const u8 = "";
    const archive = io.path.join(al, src, "geo.tar.gz");
    const tarred = tar.write(al, &.{
        .{ .path = "geo-1.0/package.jsonc", .data = "{ \"name\": \"geo\" }\n" },
        .{ .path = "geo-1.0/index.bsl", .data = "pub fn two() i32 { return 2; }\n" }
    });
    try io.write_file(blk, archive, try compress.compress(al, tarred, .{ .container = .gzip }));
    const store = io.path.join(al, tmp, "store");
    try blk.make_path(store);
    const url = if (archive[0] == '/') fmt.alloc_print(al, $"file://{archive}")
        else fmt.alloc_print(al, $"file:///{archive}");
    const hash = fetch(al, store, url, "", &why) ?? return error.fetch_failed;
    try #expect(hash.starts_with(hash_prefix) and hash.len == hash_prefix.len + 64);
    const dir = hash_dir(al, store, hash);
    try #expect(io.is_file(io.blocking(), io.path.join(al, dir, "index.bsl"))); // 顶层的 geo-1.0/ 去掉了
    try #expect(tree_hash(al, dir) == hash);
    try #expect((fetch(al, store, "file:///nowhere", hash, &why) ?? "") == hash); // 已经在仓库里：不下载
    const wrong = fmt.alloc_print(al, $"{hash_prefix}{hash[hash_prefix.len + 1 ..]}0");
    try #expect(fetch(al, store, url, wrong, &why) == null and why.index_of("but package.jsonc says") != null);
}

test "basalt pack：打出来的包下载回来哈希对得上（不含 basalt-out、. 开头的、子包），同样的内容打出同样的字节" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var blk = io.blocking();
    const cwd = try process.cwd(al);
    const tmp = io.path.join(al, cwd, fmt.alloc_print(al, $"basalt-out/pack-test-{time.Instant.now().ns}"));
    defer blk.delete_tree(al, tmp) catch {};
    const src = io.path.join(al, tmp, "geo");
    const dirs = [_][]const u8{ "src", "basalt-out", ".git", "kernels" };
    for d in dirs { try blk.make_path(io.path.join(al, src, d)); }
    try io.write_file(blk, io.path.join(al, src, "package.jsonc"), "{ \"name\": \"geo\" }\n");
    try io.write_file(blk, io.path.join(al, src, "index.bsl"), "pub fn two() i32 { return 2; }\n");
    try io.write_file(blk, io.path.join(al, src, "src/vec.bsl"), "pub const zero = 0;\n");
    try io.write_file(blk, io.path.join(al, src, "basalt-out/cache.o"), "junk");
    try io.write_file(blk, io.path.join(al, src, ".git/HEAD"), "ref");
    try io.write_file(blk, io.path.join(al, src, "kernels/package.jsonc"), "{ \"name\": \"k\" }\n");
    try io.write_file(blk, io.path.join(al, src, "kernels/k.bsl"), "");
    const files = publish_files(al, src);
    try #expect(files.len == 3
        and files[0] == "index.bsl"
        and files[1] == "package.jsonc"
        and files[2] == "src/vec.bsl");
    const p = try pack(al, src, "geo");
    const again = try pack(al, src, "geo");
    try #expect(p.archive == again.archive and p.files == 3);
    const archive = io.path.join(al, tmp, "geo.tar.gz");
    try io.write_file(blk, archive, p.archive);
    const store = io.path.join(al, tmp, "store");
    try blk.make_path(store);
    var why: []const u8 = "";
    const url = if (archive[0] == '/') fmt.alloc_print(al, $"file://{archive}")
        else fmt.alloc_print(al, $"file:///{archive}");
    const got = fetch(al, store, url, p.hash, &why) ?? return error.fetch_failed;
    try #expect(got == p.hash and io.is_file(blk, io.path.join(al, hash_dir(al, store, got), "src/vec.bsl")));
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

test "外部包：解开 zip、tar（不压缩的）也认，按内容认格式；带 .. 的路径不解" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var blk = io.blocking();
    const cwd = try process.cwd(al);
    const tmp = io.path.join(al, cwd, fmt.alloc_print(al, $"basalt-out/unpack-test-{time.Instant.now().ns}"));
    defer blk.delete_tree(al, tmp) catch {};
    var why: []const u8 = "";
    const plain = tar.write(al, &.{.{ .path = "p/a.bsl", .data = "x" }});
    try #expect(unpack(al, plain, io.path.join(al, tmp, "t"), &why)
        and io.is_file(blk, io.path.join(al, tmp, "t/p/a.bsl")));
    const zipped = #embed_file("../../std/compress/testdata/sample.zip");
    try #expect(unpack(al, zipped, io.path.join(al, tmp, "z"), &why)
        and io.is_file(blk, io.path.join(al, tmp, "z/pkg/中文.txt")));
    const evil = tar.write(al, &.{.{ .path = "../escape.txt", .data = "x" }});
    try #expect(!unpack(al, evil, io.path.join(al, tmp, "e"), &why) and why.index_of("unsafe path") != null);
    try #expect(!unpack(al, "not an archive at all", io.path.join(al, tmp, "n"), &why));
}

test "basalt update：认 GitHub release 的链接（主、仓库、标签、文件），别的不认；只换一处" {
    const r = release_url("https://github.com/someone/json/releases/download/v1.2.0/json.tar.gz").!;
    try #expect(r.owner == "someone" and r.repo == "json" and r.tag == "v1.2.0" and r.file == "json.tar.gz");
    try #expect(release_url("https://github.com/someone/mono/archive/v2.0.tar.gz") == null);
    try #expect(release_url("https://example.com/x.tar.gz") == null);
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const al = arena.allocator();
    try #expect(replace_once(al, "a \"x\" b \"x\"", "\"x\"", "\"y\"") == "a \"y\" b \"x\"");
}
