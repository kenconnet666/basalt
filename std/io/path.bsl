//*
路径 io.path（docs/std.md 第 5 节；2026-12-13 从编译器里抽出来的：selfhost 的 load / toolchain / emit / build 各写过一份）。
只按文字处理，不碰文件系统（absolute 要当前目录）。Windows 上 / 和 \\ 都是分隔符，拼出来、规整出来的一律用 /。

    io.path.join(a, "src", "main.bsl")        // "src/main.bsl"；第二个是绝对路径时就是它
    io.path.parent("a/b/c.bsl")               // "a/b"（根留着分隔符："/x" → "/"、"C:/x" → "C:/"）
    io.path.file_name("a/b/c.bsl")            // "c.bsl"；stem 是 "c"，extension 是 ".bsl"
    io.path.normalize(a, "a/./b/../c")        // "a/c"（相对的开头的 .. 留着）
    io.path.absolute(a, "x/../y.bsl")         // 当前目录拼上、规整好的绝对路径
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};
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

// 最后一个分隔符前面的（同 C++ 的 path::parent_path；根留着分隔符）；没有分隔符是空的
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

// 最后一个分隔符后面的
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

// 接起来（同 Python 的 os.path.join：y 是绝对路径时就是 y）
pub fn join(a: mem.Allocator, x: []const u8, y: []const u8) mem.Error![]u8 {
    if (is_absolute(y) or x.len == 0) return mem.dupe(a, u8, y);
    if (is_sep(x[^1])) return fmt.alloc_print(a, $"{x}{y}");
    return fmt.alloc_print(a, $"{x}/{y}");
}

// 和 file 在同一个文件夹里的 name（file 没有文件夹时就是 name）
pub fn sibling(a: mem.Allocator, file: []const u8, name: []const u8) mem.Error![]u8 {
    return join(a, parent(file), name);
}

// 去掉 . 和 ..、分隔符换成 /、去掉重复的 /（只按文字：相对路径开头的 .. 留着，“C:” 后面的 .. 不往上）；空的是 "."
pub fn normalize(a: mem.Allocator, p: []const u8) mem.Error![]u8 {
    var root: []const u8 = "";
    var rest = p;
    if (windows and p.len >= 2 and p[1] == ':') {
        root = p[0..2];
        rest = p[2..];
    }
    const abs = rest.len > 0 and is_sep(rest[0]);
    var parts: List([]const u8) = .{};
    var start: usize = 0;
    for (0 .. rest.len + 1) |i| {
        if (i < rest.len and !is_sep(rest[i])) continue;
        const seg = rest[start..i];
        start = i + 1;
        if (seg.len == 0 or seg == ".") continue;
        if (seg == "..") {
            if (parts.items.len != 0 and parts.items[^1] != "..") {
                _ = parts.pop();
                continue;
            }
            if (abs) continue; // 根上的 .. 就是根
        }
        parts.push(a, seg) catch |err| { parts.deinit(a); return err; };
    }
    var out: List(u8) = .{};
    const outcome: mem.Error![]u8 = finish: {
        // 盘符写成大写：c:/x 和 C:/x 是同一个文件（编辑器有的写小写：VS Code 的 file:///c%3A/…）；不统一的话编译器当成两个文件，
        // std 的文件认不出是 std 的（2026-12-14：CLion 里 std 的文件整个没有语义着色、悬停）
        if (root.len == 2) {
            out.push(a, if (root[0] >= 'a' and root[0] <= 'z') root[0] - 32 else root[0]) catch |err| break :finish err;
            out.push(a, ':') catch |err| break :finish err;
        }
        if (abs) (out.push(a, '/') catch |err| break :finish err);
        for (parts.items, 0..) |seg, i| {
            if (i != 0) (out.push(a, '/') catch |err| break :finish err);
            out.append_slice(a, seg) catch |err| break :finish err;
        }
        if (out.items.len == 0) (out.push(a, '.') catch |err| break :finish err);
        break :finish out.to_owned_slice(a);
    };
    if (outcome) |_| {} else |_| { out.deinit(a); }
    parts.deinit(a);
    return outcome;
}

// 绝对路径：相对的拼上当前目录，再 normalize（编译器拿它当文件的键：同一个文件不管怎么写都一样）
pub fn absolute(a: mem.Allocator, p: []const u8) mem.Error![]u8 {
    if (is_absolute(p)) return normalize(a, p);
    const here = process.cwd(a) catch |err| return err;
    const whole = join(a, here, p) catch |err| { mem.free(a, here); return err; };
    const exit_value: mem.Error![]u8 = normalize(a, whole);
    mem.free(a, whole);
    mem.free(a, here);
    return exit_value;
}

// key 在不在文件夹 dir 里（两个都是 absolute / normalize 规整过的）
pub fn inside(key: []const u8, dir: []const u8) bool {
    if (!key.starts_with(dir)) return false;
    if (key.len == dir.len) return true;
    return is_sep(key[dir.len]) or (dir.len > 0 and is_sep(dir[^1]));
}

// 能当文件名的一份：控制字符和 Windows 不许的字符（/ \ : * ? " < > |）换成 _，去掉末尾的点和空格（Windows 不许），空的是 "_"；
// 中文这些照原样。测试名、用例的路径当文件夹名用（快照、模糊测试的产物、各用例的输出目录）
pub fn safe_name(a: mem.Allocator, name: []const u8) mem.Error![]u8 {
    var n = name.len;
    while (n > 0 and (name[n - 1] == '.' or name[n - 1] == ' ')) n -= 1;
    if (n == 0) return mem.dupe(a, u8, "_");
    const out = mem.alloc(a, u8, n) catch |err| return err;
    for (name[0..n], 0..) |ch, i| {
        const bad = ch < 0x20 or ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|';
        out[i] = if (bad) '_' else ch;
    }
    return out;
}

// 程序自己的文件放哪（自己定的：Windows 都在 %LOCALAPPDATA%\<app> 下、缓存再放进 cache；别的系统照 XDG——macOS 也是，
// 同 git、npm 这些命令行工具，工具链脚本也装在那里）：
//   .data     %LOCALAPPDATA%\<app>          $XDG_DATA_HOME/<app>，没设时 ~/.local/share/<app>
//   .cache    %LOCALAPPDATA%\<app>\cache    $XDG_CACHE_HOME/<app>，没设时 ~/.cache/<app>
//   .runtime  %LOCALAPPDATA%\<app>          $XDG_RUNTIME_DIR/<app>（只有自己进得去、登出就清），没设时同 .cache
// 没有 LOCALAPPDATA / HOME 时是 null。不建目录；分隔符是 /，从 a 分配
pub const AppDir = enum { data, cache, runtime };

pub fn app_dir(a: mem.Allocator, kind: AppDir, app: []const u8) mem.Error!?[]u8 {
    if (builtin.os == .windows) {
        const local = (process.env_var(a, "LOCALAPPDATA") catch null) orelse return null;
        const exit_value: mem.Error!?[]u8 = if (kind == .cache) (fmt.alloc_print(a, $"{local}/{app}/cache") catch |err| { mem.free(a, local); return err; }) else fmt.alloc_print(a, $"{local}/{app}") catch |err| { mem.free(a, local); return err; };
        mem.free(a, local);
        return exit_value;
    }
    const xdg: []const u8 = switch (kind) {
        .data => "XDG_DATA_HOME",
        .cache => "XDG_CACHE_HOME",
        .runtime => "XDG_RUNTIME_DIR",
    };
    if (process.env_var(a, xdg) catch null) |d| {
        if (d.len != 0) { const exit_value: mem.Error!?[]u8 = fmt.alloc_print(a, $"{d}/{app}") catch |err| { mem.free(a, d); return err; }; mem.free(a, d); return exit_value; };
        mem.free(a, d);
    }
    if (kind == .runtime) return app_dir(a, .cache, app);
    const home = (process.env_var(a, "HOME") catch null) orelse return null;
    const outcome: mem.Error!?[]u8 = finish: {
        const sub: []const u8 = if (kind == .data) ".local/share" else ".cache";
        break :finish fmt.alloc_print(a, $"{home}/{sub}/{app}") catch |err| break :finish err;
    };
    mem.free(a, home);
    return outcome;
}

// 显示用：分隔符统一成 /、去掉开头的 ./
pub fn display(a: mem.Allocator, p: []const u8) mem.Error![]u8 {
    const out = mem.dupe(a, u8, if (p.len >= 2 and p[0] == '.' and is_sep(p[1])) p[2..] else p) catch |err| return err;
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

import std.core.testing;

test "io.path：拆、接、规整" {
    const a = testing.allocator();
    #expect(parent("a/b/c.bsl") == "a/b" and parent("/x") == "/" and parent("c.bsl") == "") catch |err| return err;
    #expect(file_name("a/b/c.bsl") == "c.bsl" and stem("a/b/c.bsl") == "c" and extension("a/b/c.bsl") == ".bsl") catch |err| return err;
    #expect(stem(".bsl") == ".bsl" and extension(".bsl") == "") catch |err| return err;
    const j = join(a, "src", "main.bsl") catch |err| return err;
    #expect(j == "src/main.bsl") catch |err| { mem.free(a, j); return err; };
    const j2 = join(a, "src/", "/abs") catch |err| { mem.free(a, j); return err; };
    #expect(j2 == "/abs") catch |err| { mem.free(a, j2); mem.free(a, j); return err; };
    const n = normalize(a, "a/./b/../c//d") catch |err| { mem.free(a, j2); mem.free(a, j); return err; };
    #expect(n == "a/c/d") catch |err| { mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    if (windows) { // 盘符统一成大写
        const d = normalize(a, "c:\\x\\..\\y") catch |err| { mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
        #expect(d == "C:/y") catch |err| { mem.free(a, d); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
        mem.free(a, d);
    }
    const n2 = normalize(a, "../x/../../y") catch |err| { mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(n2 == "../../y") catch |err| { mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    const n3 = normalize(a, "/a/../../b") catch |err| { mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(n3 == "/b") catch |err| { mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    const s = sibling(a, "pkg/main.bsl", "util.bsl") catch |err| { mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(s == "pkg/util.bsl") catch |err| { mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(inside("/p/src/a.bsl", "/p/src") and !inside("/p/srcx", "/p/src")) catch |err| { mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    const d = display(a, "./a\\b") catch |err| { mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(d == "a/b") catch |err| { mem.free(a, d); mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    const abs = absolute(a, "x/../y.bsl") catch |err| { mem.free(a, d); mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    #expect(is_absolute(abs) and abs.ends_with("/y.bsl")) catch |err| { mem.free(a, abs); mem.free(a, d); mem.free(a, s); mem.free(a, n3); mem.free(a, n2); mem.free(a, n); mem.free(a, j2); mem.free(a, j); return err; };
    mem.free(a, abs);
    mem.free(a, d);
    mem.free(a, s);
    mem.free(a, n3);
    mem.free(a, n2);
    mem.free(a, n);
    mem.free(a, j2);
    mem.free(a, j);
}
