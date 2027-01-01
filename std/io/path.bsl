//*
路径 io.path（docs/std.md 第 5 节；2026-12-13 从编译器里抽出来的：selfhost 的 load / toolchain / emit / build 各写过一份）。
只按文字处理，不碰文件系统（absolute 要当前目录）。Windows 上 / 和 \\ 都是分隔符，拼出来、规整出来的一律用 /。

    io.path.join(a, "src", "main.bsl")        // "src/main.bsl"；第二个是绝对路径时就是它；能接到四段
    io.path.parent("a/b/c.bsl")               // "a/b"（根留着分隔符："/x" → "/"、"C:/x" → "C:/"）
    io.path.file_name("a/b/c.bsl")            // "c.bsl"；stem 是 "c"，extension 是 ".bsl"
    io.path.normalize(a, "a/./b/../c")        // "a/c"（相对的开头的 .. 留着）
    io.path.absolute(a, "x/../y.bsl")         // 当前目录拼上、规整好的绝对路径
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
import std.core.text.ascii;
import std.io.process;

const windows = builtin.os == .windows;

// 可执行文件、动态库的后缀，PATH 这类路径列表的分隔符（按 builtin.os，编译期定）：
// $"{dir}/clang{path.exe_suffix}"、$"patch{path.dll_suffix}"、env.split(path.list_sep)
pub const exe_suffix: []const u8 = if (windows) ".exe" else "";
pub const dll_suffix: []const u8 = if (windows) ".dll" else if (builtin.os == .macos) ".dylib" else ".so";
pub const list_sep: []const u8 = if (windows) ";" else ":";
// 路径的语义：文件系统按不分大小写比（Windows；macOS 的 APFS 默认也不分，但可以建分大小写的卷，按字节比更稳——自己定的）、
// 绝对路径开头有盘符（C:/…）
pub const case_insensitive = windows;
pub const drive_letters = windows;

pub fn is_sep(c: u8) bool {
    return c == '/' or (windows and c == '\\');
}

pub fn is_absolute(p: []const u8) bool {
    if (p.len > 0 and is_sep(p[0])) return true;
    return windows and p.len >= 3 and p[1] == ':' and is_sep(p[2]);
}

// 最后一个分隔符前面的（根留着分隔符）；没有分隔符是空的
pub fn parent(p: []const u8) []const u8 {
    var i = p.len;
    while (i > 0 and !is_sep(p[i - 1])) i -= 1;
    if (i == 0) return "";
    var e = i - 1;
    while (e > 0 and is_sep(p[e - 1])) e -= 1;
    if (e == 0) return p[0..1]; // /x → /
    if (windows and e == 2 and p[1] == ':') return p[0..3]; // C:/x → C:/
    return p[0..e];
}

/// 最后一个分隔符后面的
@also_called("base", "basename", "filename", "leaf", "last")
pub fn file_name(p: []const u8) []const u8 {
    var i = p.len;
    while (i > 0 and !is_sep(p[i - 1])) i -= 1;
    return p[i..];
}

// 文件名去掉最后一个扩展名（同 path::stem：.bsl 这样只有扩展名的整个就是名字）
pub fn stem(p: []const u8) []const u8 {
    const f = file_name(p);
    var i = f.len;
    while (i > 0 and f[i - 1] != '.') i -= 1;
    if (i <= 1) return f;
    return f[0 .. i - 1];
}

// 最后一个扩展名，带点（".bsl"）；没有是空的
pub fn extension(p: []const u8) []const u8 {
    const f = file_name(p);
    return f[stem(p).len..];
}

/// 接起来，两段到四段：join(a, home, ".config", app)；更多段、段在一个列表里的用 join_all。
/// 后面的一段是绝对路径时从它重新算起（同 Python 的 os.path.join）
pub fn join(
    a: mem.Allocator, x: []const u8, y: []const u8, third: ?[]const u8 = null, fourth: ?[]const u8 = null
) []u8 {
    if (third != null and fourth != null) return join_all(a, &.{ x, y, third, fourth });
    if (third ?? fourth) |z| return join_all(a, &.{ x, y, z });
    if (is_absolute(y) or x.len == 0) return mem.dupe(a, u8, y);
    if (is_sep(x[^1])) return fmt.alloc_print(a, $"{x}{y}");
    return fmt.alloc_print(a, $"{x}/{y}");
}

// 好几段依次接起来：join_all(a, &.{ home, ".config", app })；中间有绝对路径的，从它重新算起
@also_called("join_many", "join_paths", "combine")
pub fn join_all(a: mem.Allocator, parts: []const []const u8) []u8 {
    var out = mem.alloc(a, u8, 0);
    for p in parts {
        const longer = join(a, out, p); // 只给两段：不会绕回来
        mem.free(a, out);
        out = longer;
    }
    return out;
}

// 和 file 在同一个文件夹里的 name（file 没有文件夹时就是 name）
pub fn sibling(a: mem.Allocator, file: []const u8, name: []const u8) []u8 {
    return join(a, parent(file), name);
}

// 去掉 . 和 ..、分隔符换成 /、去掉重复的 /（只按文字：相对路径开头的 .. 留着，“C:” 后面的 .. 不往上）；空的是 "."
pub fn normalize(a: mem.Allocator, p: []const u8) ![]u8 {
    var root: []const u8 = "";
    var rest = p;
    if (windows and p.len >= 2 and p[1] == ':') {
        root = p[0..2];
        rest = p[2..];
    }
    const abs = rest.len > 0 and is_sep(rest[0]);
    var parts = List([]const u8).init(a);
    defer parts.deinit();
    var start: usize = 0;
    for i in [0 .. rest.len + 1) {
        if (i < rest.len and !is_sep(rest[i])) continue;
        const seg = rest[start..i];
        start = i + 1;
        if (seg.len == 0 or seg == ".") continue;
        if (seg == "..") {
            if (parts.items.len != 0 and parts.items[^1] != "..") {
                parts.pop();
                continue;
            }
            if (abs) continue; // 根上的 .. 就是根
        }
        parts.push(seg);
    }
    var out = List(u8).init(a);
    errdefer out.deinit();
    // 盘符写成大写：c:/x 和 C:/x 是同一个文件（编辑器有的写小写：VS Code 的 file:///c%3A/…）；不统一的话编译器当成两个文件，
    // std 的文件认不出是 std 的（2026-12-14：CLion 里 std 的文件整个没有语义着色、悬停）
    if (root.len == 2) {
        out.push(if (root[0] >= 'a' and root[0] <= 'z') root[0] - 32 else root[0]);
        out.push(':');
    }
    if (abs) (out.push('/'));
    for seg, i in parts.items, [0..) {
        if (i != 0) (out.push('/'));
        out.append_slice(seg);
    }
    if (out.items.len == 0) (out.push('.'));
    return out.to_owned_slice();
}

// 绝对路径：相对的拼上当前目录，再 normalize（编译器拿它当文件的键：同一个文件不管怎么写都一样）
pub fn absolute(a: mem.Allocator, p: []const u8) ![]u8 {
    if (is_absolute(p)) return normalize(a, p);
    const here = try process.cwd(a);
    defer mem.free(a, here);
    const whole = join(a, here, p);
    defer mem.free(a, whole);
    return normalize(a, whole);
}

// 从文件夹 from 走到 to 的相对路径（两个都是 absolute / normalize 规整过的），同一处是 "."；不在一个盘上没有相对路径，给 to 本身
pub fn relative(a: mem.Allocator, from: []const u8, to: []const u8) []u8 {
    // 一样的开头有多长：只在整段（分隔符、结尾）上断
    var same: usize = 0;
    for i in [0 .. #min(from.len, to.len) + 1) {
        const at_from = i == from.len or is_sep(from[i]);
        const at_to = i == to.len or is_sep(to[i]);
        if (at_from and at_to) same = i;
        if (i == from.len or i == to.len or from[i] != to[i]) break;
    }
    if (same == 0 and !(is_absolute(from) and is_absolute(to) and is_sep(from[0]) and is_sep(to[0]))) {
        if (is_absolute(to)) return mem.dupe(a, u8, to);
    }
    var out = List(u8).init(a);
    var parts = from[same..].split("/");
    while (parts.next()) |seg| { if (seg.len != 0 and seg != ".") out.append_slice("../"); }
    var down = to[same..];
    while (down.len != 0 and is_sep(down[0])) down = down[1..];
    if (down != ".") out.append_slice(down);
    if (out.items.len == 0) (out.push('.'));
    if (out.items.len > 1 and out.items[^1] == '/') _ = out.pop();
    return out.to_owned_slice();
}

// key 在不在文件夹 dir 里（两个都是 absolute / normalize 规整过的）
pub fn inside(key: []const u8, dir: []const u8) bool {
    if (!key.starts_with(dir)) return false;
    if (key.len == dir.len) return true;
    return is_sep(key[dir.len]) or (dir.len > 0 and is_sep(dir[^1]));
}

/// 外面来的名字（网页里图的地址、压缩包里的路径、上传的文件名）放在一个文件夹底下跑不跑得出去：相对的、没有 ..、没有盘符，
/// 才是 true。只看文字，几个系统一个规矩（反斜杠当分隔符、冒号不许：Windows 上 "//别的机器/x" 会去连那台机器，"a:b" 是别的数据流）；
/// Windows 的设备名（nul、con.txt）也不行。直接要拼好的用 join_inside
@also_called("is_local", "is_safe", "is_relative_safe", "is_subpath")
pub fn stays_inside(p: []const u8) bool {
    if (p.len == 0 or p[0] in .{ '/', '\\' } or p.index_of_any(":\0") != null) return false;
    for part in p.split_any("/\\") { if (part == ".." or (windows and is_device(part))) return false; }
    return true;
}

fn is_device(part: []const u8) bool {
    const name = part.before(".").trim_end(" ");
    if (name.len == 4)
        return name[3] in ['1'..'9']
            and (ascii.eql_ignore_case(name[0..3], "com") or ascii.eql_ignore_case(name[0..3], "lpt"));
    for x in [_][]const u8{ "con", "prn", "aux", "nul" } { if (ascii.eql_ignore_case(name, x)) return true; }
    return false;
}

/// 外面来的名字拼在 dir 底下；会跑出去的（见 stays_inside）是 null，不会去碰别的地方。从 a 分配
@also_called("safe_join", "secure_join", "join_safe", "confine")
pub fn join_inside(a: mem.Allocator, dir: []const u8, name: []const u8) ?[]u8 {
    return if (stays_inside(name)) join(a, dir, name) else null;
}

// 能当文件名的一份：控制字符和 Windows 不许的字符（/ \ : * ? " < > |）换成 _，去掉末尾的点和空格（Windows 不许），空的是 "_"；
// 中文这些照原样。测试名、用例的路径当文件夹名用（快照、模糊测试的产物、各用例的输出目录）
pub fn safe_name(a: mem.Allocator, name: []const u8) []u8 {
    var n = name.len;
    while (n > 0 and (name[n - 1] == '.' or name[n - 1] == ' ')) n -= 1;
    if (n == 0) return mem.dupe(a, u8, "_");
    const out = mem.alloc(a, u8, n);
    for ch, i in name[0..n], [0..) {
        const bad = ch < 0x20
            or ch == '/'
            or ch == '\\'
            or ch == ':'
            or ch == '*'
            or ch == '?'
            or ch == '"'
            or ch == '<'
            or ch == '>'
            or ch == '|';
        out[i] = if (bad) '_' else ch;
    }
    return out;
}

/// 程序自己的文件放哪（自己定的：Windows 都在 %LOCALAPPDATA%\<app> 下、缓存再放进 cache；别的系统照 XDG——macOS 也是，
/// 同 git、npm 这些命令行工具，工具链脚本也装在那里）：
///
///     .config   %APPDATA%\<app>               $XDG_CONFIG_HOME/<app>，没设时 ~/.config/<app>（人会去改的；macOS 是 ~/Library/Application Support/<app>，同 process.config_dir）
///     .data     %LOCALAPPDATA%\<app>          $XDG_DATA_HOME/<app>，没设时 ~/.local/share/<app>
///     .cache    %LOCALAPPDATA%\<app>\cache    $XDG_CACHE_HOME/<app>，没设时 ~/.cache/<app>
///     .runtime  %LOCALAPPDATA%\<app>          $XDG_RUNTIME_DIR/<app>（只有自己进得去、登出就清），没设时同 .cache
///
/// 没有 LOCALAPPDATA / HOME 时是 null。不建目录（用以前 fs.make_path 一下）；分隔符是 /，从 a 分配
@also_called(
    "data_dir", "cache_dir", "user_data_dir", "user_cache_dir", "app_data_dir",
    "get_app_data_dir",
    "known_folder", "known_dir", "special_folder", "project_dirs", "standard_paths"
)
pub fn app_dir(a: mem.Allocator, kind: AppDir, app: []const u8) ?[]u8 {
    if (kind == .config) {
        const all = (process.config_dir(a) catch null) ?? return null;
        defer mem.free(a, all);
        return display_of(fmt.alloc_print(a, $"{all}/{app}"));
    }
    if (builtin.os == .windows) {
        const local = (process.env_var(a, "LOCALAPPDATA") catch null) ?? return null;
        const dir = if (kind == .cache) fmt.alloc_print(a, $"{local}/{app}/cache")
            else fmt.alloc_print(a, $"{local}/{app}");
        mem.free(a, local);
        return display_of(dir);
    }
    const xdg: []const u8 = switch (kind) {
        .data => "XDG_DATA_HOME",
        .cache => "XDG_CACHE_HOME",
        else => "XDG_RUNTIME_DIR",
    };
    if (process.env_var(a, xdg) catch null) |d| {
        if (d.len != 0) { const dir = fmt.alloc_print(a, $"{d}/{app}"); mem.free(a, d); return dir; }
        mem.free(a, d);
    }
    if (kind == .runtime) return app_dir(a, .cache, app);
    const home = home_dir(a) ?? return null;
    const sub: []const u8 = if (kind == .data) ".local/share" else ".cache";
    const dir = fmt.alloc_print(a, $"{home}/{sub}/{app}");
    mem.free(a, home);
    return dir;
}

pub const AppDir = enum { config, data, cache, runtime };

/// 这个用户的主目录（Windows 是 USERPROFILE，别的是 HOME）；没设是 null。分隔符是 /，从 a 分配
@also_called("home", "user_home_dir", "user_home", "get_home_dir", "expand_user", "homedir")
pub fn home_dir(a: mem.Allocator) ?[]u8 {
    return display_of((process.env_var(
        a, if (builtin.os == .windows) "USERPROFILE" else "HOME"
    ) catch null) ?? return null);
}

fn display_of(p: []u8) []u8 {
    if (windows) for *c in p { if (c.* == '\\') c.* = '/'; }
    return p;
}

/// 分隔符统一成 /、去掉开头的 ./（给人看的、当键用的）
@also_called("to_slash", "as_posix", "to_posix", "forward_slashes")
pub fn display(a: mem.Allocator, p: []const u8) []u8 {
    const out = mem.dupe(a, u8, if (p.len >= 2 and p[0] == '.' and is_sep(p[1])) p[2..] else p);
    for *c in out {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

import std.core.testing;

test "io.path.relative：往上几层再往下，一样的开头只在整段上断" {
    const a = testing.allocator();
    for q in [_][3][]const u8{
        .{ "/p/shots", "/p/engine/wire", "../engine/wire" },
        .{ "/p", "/p/a/b", "a/b" },
        .{ "/p/a", "/p", ".." },
        .{ "/p/a", "/p/a", "." },
        .{ "/p/ab", "/p/abc", "../abc" },
        .{ "/x", "/y", "../y" }
    } {
        const r = relative(a, q[0], q[1]);
        defer mem.free(a, r);
        try #expect(r == q[2]);
    }
}

test "io.path.join_all：几段接起来，绝对的那段重新算起；一段也没有是空的" {
    const a = testing.allocator();
    for .{ parts, want } in [_].{ []const []const u8, []const u8 }{
        .{ &.{ "home", ".config", "app" }, "home/.config/app" },
        .{ &.{ "x/", "y", "/etc", "hosts" }, "/etc/hosts" },
        .{ &.{}, "" }
    } {
        const s = join_all(a, parts);
        defer mem.free(a, s);
        try #expect(s == want);
    }
}

test "io.path.join_inside：外面来的名字跑不出去" {
    const a = testing.allocator();
    const got = join_inside(a, "/site", "img/a b/图.png").!;
    defer mem.free(a, got);
    try #expect(got == "/site/img/a b/图.png"
        and stays_inside("a/./b")
        and stays_inside("..a/b..")
        and stays_inside("community/com0"));
    for bad in [_][]const u8{
        "", "../x", "a/../../x", "a\\..\\x", "/etc/passwd", "//host/share/x", "\\\\host\\x", "C:/x", "a:b", "x\0.png"
    } {
        try #expect(join_inside(a, "/site", bad) == null);
    }
    if (windows) for bad in [_][]const u8{ "nul", "a/CON.txt", "Com1", "lpt9.log/x" } {
        try #expect(!stays_inside(bad));
    }
}

test "io.path：拆、接、规整" {
    const a = testing.allocator();
    try #expect(parent("a/b/c.bsl") == "a/b" and parent("/x") == "/" and parent("c.bsl") == "");
    try #expect(file_name("a/b/c.bsl") == "c.bsl" and stem("a/b/c.bsl") == "c" and extension("a/b/c.bsl") == ".bsl");
    try #expect(stem(".bsl") == ".bsl" and extension(".bsl") == "");
    const j = join(a, "src", "main.bsl");
    defer mem.free(a, j);
    try #expect(j == "src/main.bsl");
    const j3 = join(a, "home", ".config", "app");
    defer mem.free(a, j3);
    const j4 = join(a, "home", "/etc", "app", "x.toml");
    defer mem.free(a, j4);
    try #expect(j3 == "home/.config/app" and j4 == "/etc/app/x.toml");
    const j2 = join(a, "src/", "/abs");
    defer mem.free(a, j2);
    try #expect(j2 == "/abs");
    const n = try normalize(a, "a/./b/../c//d");
    defer mem.free(a, n);
    try #expect(n == "a/c/d");
    if (windows) { // 盘符统一成大写
        const d = try normalize(a, "c:\\x\\..\\y");
        defer mem.free(a, d);
        try #expect(d == "C:/y");
    }
    const n2 = try normalize(a, "../x/../../y");
    defer mem.free(a, n2);
    try #expect(n2 == "../../y");
    const n3 = try normalize(a, "/a/../../b");
    defer mem.free(a, n3);
    try #expect(n3 == "/b");
    const s = sibling(a, "pkg/main.bsl", "util.bsl");
    defer mem.free(a, s);
    try #expect(s == "pkg/util.bsl");
    try #expect(inside("/p/src/a.bsl", "/p/src") and !inside("/p/srcx", "/p/src"));
    const d = display(a, "./a\\b");
    defer mem.free(a, d);
    try #expect(d == "a/b");
    const abs = try absolute(a, "x/../y.bsl");
    defer mem.free(a, abs);
    try #expect(is_absolute(abs) and abs.ends_with("/y.bsl"));
}

test "io.path.app_dir、home_dir：都是绝对的，配置和缓存不在一处，带着程序的名字" {
    const a = testing.allocator();
    const home = home_dir(a) ?? return;
    defer mem.free(a, home);
    try #expect(is_absolute(home) and !home.contains(if (windows) "\\" else "//"));
    const config = app_dir(a, .config, "demo").!;
    defer mem.free(a, config);
    const cache = app_dir(a, .cache, "demo").!;
    defer mem.free(a, cache);
    try #expect(is_absolute(config) and config.ends_with("/demo") and cache.contains("/demo") and config != cache);
}
