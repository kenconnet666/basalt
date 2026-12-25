//*
basalt init [folder] [--lib] [--name=name]：新建一个包（同 cargo init、zig init）——package.jsonc、入口 main.bsl（--lib 是 index.bsl）带一条测试、
.gitignore。已经有的文件不动（说一声）；已经是包的不做。名字默认从文件夹的名字来，改成代码里能用的写法。
*//

import std.core.fmt;
import std.diag.log;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;
import std.core.collections.{RawList};
import std.io;
import basalt.front.load;
import ..build;

const app =
    \\import std.io;
    \\
    \\pub fn main() void {
    \\    io.println($"hello, {twice(21)}");
    \\}
    \\
    \\fn twice(n: i32) i32 {
    \\    return n * 2;
    \\}
    \\
    \\test "twice" {
    \\    try #expect(twice(21) == 42);
    \\}
    \\
;

const library =
    \\/// n doubled
    \\pub fn twice(n: i32) i32 {
    \\    return n * 2;
    \\}
    \\
    \\test "twice" {
    \\    try #expect(twice(21) == 42);
    \\}
    \\
;

pub fn init_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var dir: []const u8 = ".";
    var given = false;
    var lib = false;
    var name: []const u8 = "";
    for x in args {
        if (x == "--lib") lib = true
        else if (x.starts_with("--name=")) name = x["--name=".len..]
        else if (x.starts_with("-") or given) {
            log.err("usage: basalt init [folder] [--lib] [--name=name]");
            return 2;
        } else {
            dir = x;
            given = true;
        }
    }
    const fs = io.blocking();
    const full = io.path.absolute(al, dir) catch dir;
    if (name.len == 0) name = name_of(al, io.path.file_name(full));
    if (!load.good_package_name(name)) {
        log.err($"'{name}' can't be a package's name: letters, digits and '_', not starting with a digit (a.b is fine too)");
        return 2;
    }
    if (io.exists(fs, io.path.join(al, dir, "package.jsonc"))) {
        log.err($"{io.path.display(al, full)} already is a package (it has a package.jsonc)");
        return 1;
    }
    fs.make_path(dir) catch |e| {
        log.err($"can't make {dir}: {#error_name(e)}");
        return 1;
    };
    const files = [_][2][]const u8{
        .{
            "package.jsonc",
            fmt.alloc_print(al, $"{{\n  \"name\": \"{name}\",\n  \"version\": \"0.1.0\",\n  \"deps\": {{}},\n}}\n")
        },
        .{ if (lib) "index.bsl" else "main.bsl", if (lib) library else app }, .{ ".gitignore", "basalt-out/\n" }
    };
    for f in files {
        const path = io.path.join(al, dir, f[0]);
        if (io.exists(fs, path)) {
            io.println($"kept     {io.path.display(al, path)}");
            continue;
        }
        io.write_file(fs, path, f[1]) catch |e| {
            log.err($"can't write {path}: {#error_name(e)}");
            return 1;
        };
        io.println($"created  {io.path.display(al, path)}");
    }
    const there = if (given) fmt.alloc_print(al, $"cd {dir}, then ") else "";
    io.println($"{there}{if (lib) "" else "basalt run, "}basalt test");
    return 0;
}

// 文件夹的名字 → 代码里能用的：别的字符换成 _，数字开头的前面加 _，大写变小写；一个能用的字也没有是 app
fn name_of(a: mem.Allocator, folder: []const u8) []const u8 {
    @allow(.deinit) // 在区里
    var out: RawList(u8) = .{};
    var some = false;
    for ch in folder {
        const good = ascii.is_alpha(ch) or ascii.is_digit(ch);
        some = some or good;
        if (out.items.len == 0 and ascii.is_digit(ch)) out.push(a, '_');
        out.push(a, if (good) ascii.to_lower(ch) else '_');
    }
    return if (some) out.items else "app";
}

test "init：建出来的包查得过、有一条测试；名字从文件夹来；已经有的文件不动，已经是包的不做" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    try #expect(name_of(al, "My-App 2") == "my_app_2" and name_of(al, "3d") == "_3d" and name_of(al, "中文") == "app");
    var tmp = try io.TempDir.create(a, "basalt-init-test");
    defer tmp.deinit();
    const fs = io.blocking();
    const one = tmp.file(al, "hello-app");
    try fs.make_path(one);
    try io.write_file(fs, io.path.join(al, one, ".gitignore"), "mine\n");
    try #expect(init_cmd(a, &.{one}) == 0);
    try #expect((try io.read_file(fs, al, io.path.join(al, one, "package.jsonc"))).contains("\"name\": \"hello_app\""));
    try #expect((try io.read_file(fs, al, io.path.join(al, one, ".gitignore"))) == "mine\n");
    try #expect(init_cmd(a, &.{one}) == 1);
    const two = tmp.file(al, "lib");
    try #expect(init_cmd(a, &.{ two, "--lib", "--name=my.lib" }) == 0);
    try #expect(init_cmd(a, &.{ tmp.file(al, "x"), "--name=2x" }) == 2 and !io.exists(fs, tmp.file(al, "x")));
    for dir in [_][]const u8{ one, two } {
        const r = build.build(a, dir, .{
            .tests = true, .check_only = true, .quiet = true, .package_target = true, .out_dir = tmp.file(al, "out")
        });
        defer build.free_result(a, r);
        try #expect(r.ok);
    }
}
