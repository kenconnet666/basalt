//*
basalt translate-c：把一个 C 文件机械地翻成 basalt（用户 2026-12-17 定要做的；翻译本身在 cinterop/translate/）。
这里管找 clang、跑它、把翻出来的排好版写出去。clang 跑一到三遍：吐语法树；有 offsetof 时再印一遍代码（树里没写取的是哪个字段）；
有宏常量时再问一遍各是多少。只能翻给本机的（类型的大小、va_list 照这台机器的 clang 说的）。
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
    const tree = run.clang_says(&.{ "-fsyntax-only", "-Xclang", "-ast-dump=json", path }, true) ?? return 1;
    const got = c2bsl.translate(al, tree, .{
        .path,
        .read = |p| => io.read_file(io.blocking(), al, p) catch null,
        .printed = || => run.clang_says(&.{ "-w", "-fsyntax-only", "-Xclang", "-ast-print", path }, false) ?? "",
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

    // 叫 clang 说一样东西，给它标准输出；show：它不满意就把它说的打出来、不接着做
    fn clang_says(self: *Run, what: []const []const u8, show: bool) ?[]const u8 {
        var argv = List([]const u8).init(self.a);
        argv.push(self.clang);
        argv.append_slice(what);
        argv.append_slice(self.flags);
        const got = process.run(io.blocking(), self.a, .{ .argv = argv.items }, .{}) catch |e| {
            log.err($"can't run {self.clang}: {e}");
            return null;
        };
        if (show and got.code != 0) {
            io.eprint($"{got.stderr}");
            return null;
        }
        return got.stdout;
    }

    // 这几个宏各是多少：包着原来的文件另写一个，每个宏一个常量，叫 clang 吐这几个声明的树
    fn macros(self: *Run, names: []const []const u8) []const u8 {
        const tmp = process.temp_dir(self.a) catch return "";
        self.scratch = fmt.alloc_print(self.a, $"{tmp}/basalt-translate-{process.id()}.c");
        var w = List(u8).init(self.a);
        w.print($"#include \"{io.path.absolute(self.a, self.path) catch self.path}\"\n");
        for n in names { w.print($"static const __auto_type tc_{n} = ({n});\n"); }
        io.write_file(io.blocking(), self.scratch, w.items) catch return "";
        return self.clang_says(&.{
            "-w", "-ferror-limit=0", "-fsyntax-only", "-Xclang", "-ast-dump=json", "-Xclang", "-ast-dump-filter=tc_",
            self.scratch
        }, false) ?? "";
    }

    fn clean(self: *Run) void {
        if (self.scratch.len != 0) io.blocking().delete(self.scratch) catch {};
    }
};
