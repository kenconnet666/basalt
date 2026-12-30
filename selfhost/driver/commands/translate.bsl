//*
basalt translate-c：把一个 C 文件机械地翻成 basalt（用户 2026-12-17 定要做的；翻译本身在 cinterop/translate/）。
这里管找 clang、叫它读、把翻出来的排好版写出去。clang 读一到两遍：给语法树；有宏常量时再问一遍各是多少。
只能翻给本机的（类型的大小、va_list 照这台机器的 clang 说的）。
*//
import basalt.cinterop.translate as c2bsl;
import basalt.platform.toolchain;
import basalt.syntax.format;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.diag.log;
import std.io;
import std.io.process;
import ..build.tools;

const usage = "usage: basalt translate-c <file.c> [-o out.bsl] [-Idir] [-DNAME=value] [other clang options]";

pub fn translate_cmd(a: mem.Allocator, args: []const []const u8) u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var path: []const u8 = "";
    var out: []const u8 = "";
    var flags = List([]const u8).init(al);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (x == "--") continue; // 后面的都是给 clang 的：本来就照给
        if (x == "-o" and i + 1 < args.len) { i += 1; out = args[i]; }
        else if (x in .{ "-I", "-D", "-include", "-isystem" } and i + 1 < args.len) {
            flags.append_slice(&.{ x, args[i + 1] });
            i += 1;
        } else if (x.starts_with("-")) flags.push(x)
        else if (path.len == 0) path = x
        else { log.err(usage); return 2; }
    }
    if (path.len == 0) { log.err(usage); return 2; }
    const clang = toolchain.binary(al, toolchain.install_dir(al), "clang") ?? {
        log.err("translate-c needs the clang of the toolchain, and it isn't installed");
        return 1;
    };
    var run = Run{ .a = al, .clang = clang.path, .path, .flags = flags.items };
    defer run.clean();
    const tree = run.tree(path, "") ?? return 1;
    const got = c2bsl.translate(al, tree, .{
        .path,
        .read = |p| => io.read_file(io.blocking(), al, p) catch null,
        .macros = |names| => run.macros(names),
        .system = &.{ io.path.parent(io.path.parent(clang.path)), "/usr/include", "/usr/lib", "/usr/local/include" }
    }) catch |e| {
        log.err($"can't read what clang says about {path}: {e}");
        return 1;
    };
    const text = format.format(al, got.text) ?? got.text;
    const to = if (out.len != 0) out else fmt.alloc_print(al, $"{path.strip_suffix(".c") ?? path}.bsl");
    if (out.len == 0 and io.exists(io.blocking(), to)) {
        log.err($"{to} is already there; say where to write it with '-o'");
        return 1;
    }
    io.write_file(io.blocking(), to, text) catch |e| {
        log.err($"can't write {to}: {e}");
        return 1;
    };
    for p in got.problems { io.eprintln($"{path}:{p.line}: not translated: {p.why}"); }
    io.println($"{to}: {got.functions} functions{if (got.problems.len == 0) "" else $", {got.problems.len} places left as '#panic'"}");
    return 0;
}

const Run = struct {
    @arena a: mem.Allocator,
    clang: []const u8,
    path: []const u8,
    flags: []const []const u8,
    scratch: []const u8 = "",

    // 这个 C 文件的语法树：进程内的 clang 给紧凑的；没有时叫 clang 吐 JSON（大得多，慢得多）。
    // only 不是空的时只要名字这样开头的声明，也不管 clang 满不满意；是空的有错就打出来、不接着做
    fn tree(self: *Run, path: []const u8, only: []const u8) ?[]const u8 {
        var argv = List([]const u8).init(self.a);
        argv.append_slice(&.{ self.clang, "-w", "-fsyntax-only" });
        if (only.len != 0) argv.push("-ferror-limit=0");
        argv.append_slice(self.flags);
        argv.push(path);
        if (tools.clang_tree(self.a, argv.items, only)) |got| {
            if (got.code == 0 or only.len != 0) return got.tree;
            io.eprint($"{got.says}");
            return null;
        }
        argv.append_slice(&.{ "-Xclang", "-ast-dump=json" });
        if (only.len != 0) argv.append_slice(&.{ "-Xclang", fmt.alloc_print(self.a, $"-ast-dump-filter={only}") });
        const got = process.run(io.blocking(), self.a, .{ .argv = argv.items }, .{}) catch |e| {
            log.err($"can't run {self.clang}: {e}");
            return null;
        };
        if (got.code == 0 or only.len != 0) return got.stdout;
        io.eprint($"{got.stderr}");
        return null;
    }

    // 这几个宏各是多少：包着原来的文件另写一个，每个宏一个常量，叫 clang 读这几个声明
    fn macros(self: *Run, names: []const []const u8) []const u8 {
        const tmp = process.temp_dir(self.a) catch return "";
        self.scratch = fmt.alloc_print(self.a, $"{tmp}/basalt-translate-{process.id()}.c");
        var w = List(u8).init(self.a);
        w.print($"#include \"{io.path.absolute(self.a, self.path) catch self.path}\"\n");
        for n in names { w.print($"static const __auto_type tc_{n} = ({n});\n"); }
        io.write_file(io.blocking(), self.scratch, w.items) catch return "";
        return self.tree(self.scratch, "tc_") ?? "";
    }

    fn clean(self: *Run) void {
        if (self.scratch.len != 0) io.blocking().delete(self.scratch) catch {};
    }
};
