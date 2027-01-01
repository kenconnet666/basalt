//*
自己读 C 头文件的预处理（toolchain.md 第 4 节“常用声明子集”的前一半；后一半是 cdecl.bsl）：切词、#include（"…" 按包含它的文件的目录、
-I 找；<…> 只认 stddef.h、stdint.h、stdbool.h，里面的类型名由 cdecl 直接认）、#define / #undef（对象式、函数式的宏，展开时不再展开
自己）、#if / #ifdef / #ifndef / #elif / #else / #endif（defined、整数运算）、#pragma once；预定义的宏按目标给（同 clang 的那几个常用的）。
认不了的（# 和 ## 运算、行尾的续行、别的系统头文件、#if 里没定义的编译器内部名字……）报 error.unsupported：读 C 头文件退回 libclang。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{ArenaList, ArenaMap, RawList};
import std.io;

pub const Kind = enum { ident, number, string, character, punct };

// 一个词；file 是它来自 Pre.files 的第几个（宏展开出来的算展开它的那个词所在的文件）
pub const Tok = struct { kind: Kind, text: []const u8, file: u32 };

pub const Macro = struct {
    name: []const u8,
    params: ?[]const []const u8 = null, // 函数式的宏的参数；对象式的是 null
    variadic: bool = false,
    body: []const Tok,
    file: u32, // 在哪个文件里定义的（模块的头文件里的对象式宏翻成常量）
    pos: usize = 0, // 定义时展开好的词有多少（和声明排先后）
};

pub const Options = struct {
    triple: []const u8,
    headers: []const []const u8, // 模块写的头文件（#include "…" 的写法）
    flags: []const []const u8 = &.{}, // -I、-D、-U；别的不认（error.unsupported）
};

pub const Pre = struct {
    arena: *mem.Arena,
    files: ArenaList([]const u8), // 读到的文件（路径，分隔符是 /）
    module: ArenaList(bool), // files 的第几个是不是模块写的头文件
    macros: ArenaMap([]const u8, Macro),
    order: ArenaList([]const u8), // 宏定义的先后（模块的宏按它翻）
    out: ArenaList(Tok),
    once: ArenaMap([]const u8, bool),
    include_dirs: ArenaList([]const u8),
    builtin_headers: ArenaList([]const u8), // 认的系统头文件（<stddef.h> 这些）读到了哪几个
    depth: u32 = 0,

    @arena
    fn al(self: *Pre) mem.Allocator {
        return self.arena.allocator();
    }

    fn file_index(self: *Pre, path: []const u8, module: bool) u32 {
        self.files.push(path);
        self.module.push(module);
        return (self.files.len() - 1) as u32;
    }

    // ------------------------------------------------------------ 一个文件

    fn run_file(self: *Pre, path: []const u8, module: bool) !void {
        if (self.once.contains(path)) return;
        if (self.depth > 64) return error.unsupported;
        const data = io.read_file(io.blocking(), self.al(), path) catch return error.unsupported;
        const fi = self.file_index(path, module);
        const lines = try lex(self.arena, data, fi);
        self.depth += 1;
        defer self.depth -= 1;
        // 条件的栈：这一层现在取不取、有没有哪个分支取过了、外层取不取
        const Cond = struct { taking: bool, done: bool, outer: bool };
        var conds = self.arena.list(Cond);
        var text = self.arena.list(Tok); // 攒着的正文（遇到指令或者文件结束时展开）
        for line in lines.items() {
            const active = conds.len() == 0 or conds.items()[conds.len() - 1].taking;
            if (line.len == 0) continue;
            if (!(line[0].kind == .punct and line[0].text == "#")) {
                if (active) {
                    for t in line { text.push(t); }
                }
                continue;
            }
            if (line.len == 1) continue; // 空的指令
            const d = line[1].text;
            const rest = line[2..];
            if (d == "if" or d == "ifdef" or d == "ifndef") {
                var take = false;
                if (active) {
                    if (d == "if") take = try self.condition(rest) else {
                        if (rest.len == 0 or rest[0].kind != .ident) return error.unsupported;
                        take = try self.is_defined(rest[0].text) == (d == "ifdef");
                    }
                }
                conds.push(.{ .taking = take, .done = take, .outer = active });
                continue;
            }
            if (d == "elif" or d == "elifdef" or d == "elifndef") {
                if (conds.len() == 0) return error.unsupported;
                const c = &conds.items()[conds.len() - 1];
                if (c.done or !c.outer) {
                    c.taking = false;
                } else {
                    c.taking = if (d == "elif") try self.condition(rest)
                        else (rest.len != 0 and try self.is_defined(rest[0].text) == (d == "elifdef"));
                    c.done = c.taking;
                }
                continue;
            }
            if (d == "else") {
                if (conds.len() == 0) return error.unsupported;
                const c = &conds.items()[conds.len() - 1];
                c.taking = c.outer and !c.done;
                c.done = true;
                continue;
            }
            if (d == "endif") {
                if (conds.len() == 0) return error.unsupported;
                conds.pop();
                continue;
            }
            if (!active) continue;
            // 正文到这里为止：先展开（宏定义在它后面的不影响前面）
            try self.expand_into(text.items(), &self.out);
            text.clear();
            if (d == "define") {
                try self.define(rest, fi);
            } else if (d == "undef") {
                if (rest.len == 0) return error.unsupported;
                self.macros.remove(rest[0].text);
            } else if (d == "include") {
                try self.include(rest, path);
            } else if (d == "pragma") {
                if (rest.len != 0 and rest[0].text == "once") self.once.put(path, true);
            } else if (d == "warning" or d == "line" or d == "ident") {
                // 不影响声明
            } else {
                return error.unsupported; // #error、#include_next、#embed……
            }
        }
        if (conds.len() != 0) return error.unsupported;
        try self.expand_into(text.items(), &self.out);
    }

    fn include(self: *Pre, rest: []const Tok, from: []const u8) !void {
        if (rest.len == 0) return error.unsupported;
        if (rest[0].kind == .string) {
            const name = rest[0].text[1 .. rest[0].text.len - 1];
            const path = self.find_quoted(name, from) ?? return error.unsupported;
            return self.run_file(path, false);
        }
        // <…>：只认几个只有类型名、常量的标准头文件（cdecl 认里面的类型名）
        if (!(rest[0].kind == .punct and rest[0].text == "<")) return error.unsupported;
        var name = self.arena.list(u8);
        for t in rest[1..] {
            if (t.kind == .punct and t.text == ">") break;
            name.append_slice(t.text);
        }
        const n = name.items();
        for known in ([_][]const u8{ "stddef.h", "stdint.h", "stdbool.h" }) {
            if (n == known) {
                self.builtin_headers.push(known);
                return;
            }
        }
        return error.unsupported;
    }

    fn find_quoted(self: *Pre, name: []const u8, from: []const u8) ?[]const u8 {
        const here = io.path.sibling(self.al(), from, name);
        if (io.exists(io.blocking(), here)) return here;
        for d in self.include_dirs.items() {
            const p = fmt.alloc_print(self.al(), $"{d}/{name}");
            if (io.exists(io.blocking(), p)) return p;
        }
        return null;
    }

    fn define(self: *Pre, rest: []const Tok, fi: u32) !void {
        if (rest.len == 0 or rest[0].kind != .ident) return error.unsupported;
        const name = rest[0].text;
        var body = rest[1..];
        var m = Macro{ .name, .body = &.{}, .file = fi, .pos = self.out.len() };
        // 函数式：名字后面紧跟着 (（lex 在词里记不了空白：按源码里的位置判断）
        if (body.len != 0
                and body[0].kind == .punct
                and body[0].text == "("
                and body[0].text.ptr == name.ptr + name.len) {
            var params = self.arena.list([]const u8);
            var i: usize = 1;
            while (i < body.len and !(body[i].kind == .punct and body[i].text == ")")) : (i += 1) {
                const t = body[i];
                if (t.kind == .ident) params.push(t.text)
                else if (t.text == "...") m.variadic = true
                else if (t.text != ",") return error.unsupported;
            }
            if (i >= body.len) return error.unsupported;
            m.params = params.items();
            body = body[i + 1 ..];
        }
        for t in body {
            if (t.kind == .punct and (t.text == "#" or t.text == "##")) return error.unsupported; // 字符串化、拼接：不做
        }
        m.body = body;
        if (!self.macros.contains(name)) self.order.push(name);
        self.macros.put(name, m);
    }

    fn is_defined(self: *Pre, name: []const u8) !bool {
        if (self.macros.contains(name)) return true;
        if (unknown_internal(name)) return error.unsupported; // 编译器内部的名字：clang 可能定义了，这边不知道
        return false;
    }

    // #if 的条件：defined 换成 0 / 1，展开宏，剩下的名字是 0（编译器内部的名字认不了）
    fn condition(self: *Pre, toks: []const Tok) !bool {
        var pre = self.arena.list(Tok);
        var i: usize = 0;
        while (i < toks.len) : (i += 1) {
            const t = toks[i];
            if (t.kind == .ident and t.text == "defined") {
                var j = i + 1;
                const paren = j < toks.len and toks[j].text == "(";
                if (paren) j += 1;
                if (j >= toks.len or toks[j].kind != .ident) return error.unsupported;
                const v = try self.is_defined(toks[j].text);
                pre.push(.{ .kind = .number, .text = if (v) "1" else "0", .file = t.file });
                i = if (paren) j + 1 else j;
                continue;
            }
            pre.push(t);
        }
        var expanded = self.arena.list(Tok);
        try self.expand_into(pre.items(), &expanded);
        for *t in expanded.items() {
            if (t.kind != .ident) continue;
            if (unknown_internal(t.text)) return error.unsupported;
            t.* = .{ .kind = .number, .text = "0", .file = t.file };
        }
        var p = Expr{ .toks = expanded.items() };
        const v = try p.eval();
        if (p.at != p.toks.len) return error.unsupported;
        return v != 0;
    }

    // ------------------------------------------------------------ 展开

    pub fn expand_into(self: *Pre, toks: []const Tok, out: *ArenaList(Tok)) !void {
        var hidden = self.arena.list([]const u8);
        try self.expand(toks, out, &hidden);
    }

    fn expand(self: *Pre, toks: []const Tok, out: *ArenaList(Tok), hidden: *ArenaList([]const u8)) !void {
        var i: usize = 0;
        while (i < toks.len) {
            const t = toks[i];
            i += 1;
            if (t.kind != .ident or hidden.items().contains(t.text)) {
                out.push(t);
                continue;
            }
            const m = self.macros.get(t.text) ?? {
                out.push(t);
                continue;
            };
            var body = m.body;
            if (m.params) |params| {
                if (i >= toks.len or toks[i].text != "(") { // 函数式的宏后面没有括号：不是调用
                    out.push(t);
                    continue;
                }
                // 收实参：按顶层的逗号分开（变参的最后一个收下剩下的全部）
                var args = self.arena.list([]const Tok);
                var depth: u32 = 0;
                var start = i + 1;
                var j = i + 1;
                while (j < toks.len) : (j += 1) {
                    const x = toks[j].text;
                    if (toks[j].kind != .punct) continue;
                    if (x == "(") depth += 1;
                    if (x == ")") {
                        if (depth == 0) break;
                        depth -= 1;
                    }
                    if (x == "," and depth == 0 and !(m.variadic and args.len() == params.len)) {
                        args.push(toks[start..j]);
                        start = j + 1;
                    }
                }
                if (j >= toks.len) return error.unsupported; // 调用跨过了这段正文
                if (j > i + 1 or params.len != 0) args.push(toks[start..j]);
                i = j + 1;
                if (args.len() != params.len + (if (m.variadic) 1 else 0) and !(params.len == 0 and m.variadic))
                    return error.unsupported;
                // 实参先展开，再代进宏体
                var sub = self.arena.list(Tok);
                for b in body {
                    if (b.kind == .ident) {
                        var hit: ?usize = null;
                        for p, k in params, [0..) {
                            if (p == b.text) hit = k;
                        }
                        if (hit == null and m.variadic and b.text == "__VA_ARGS__") hit = params.len;
                        if (hit) |k| {
                            if (k < args.len()) try self.expand(args.items()[k], &sub, hidden);
                            continue;
                        }
                    }
                    sub.push(b);
                }
                body = sub.items();
            }
            // 展开出来的词算在用它的那个文件里；宏体里再遇到自己不展开
            var placed = self.arena.list(Tok);
            for b in body { placed.push(.{ .kind = b.kind, .text = b.text, .file = t.file }); }
            hidden.push(t.text);
            try self.expand(placed.items(), out, hidden);
            hidden.pop();
        }
    }
};

// clang 自己定义、这边不一定有的名字（__has_include、__GNUC_MINOR__ 这些）：#if 里碰到没定义的就认不了
fn unknown_internal(name: []const u8) bool {
    if (name == "__cplusplus" or name == "__OBJC__" or name == "__ASSEMBLER__") return false; // 读 C 时都没有
    for k in modelled { // 系统、架构的宏：predefine 按目标给，没给就是没有
        if (k == name) return false;
    }
    return name.starts_with("__") or (name.len >= 2 and name[0] == '_' and name[1] >= 'A' and name[1] <= 'Z');
}

// predefine 按目标定义或者不定义的系统、架构的宏
const modelled = [_][]const u8{
    "_WIN32", "_WIN64", "__MINGW32__", "__MINGW64__", "__linux__", "__linux", "__gnu_linux__", "__unix__", "__unix",
    "__APPLE__", "__MACH__",
    "__ELF__", "__LP64__", "_LP64", "__x86_64__", "__x86_64", "__amd64__", "__amd64", "__aarch64__",
    "__ARM_64BIT_STATE", "__arm64__", "__arm64", "__riscv",
    "__loongarch__", "__loongarch64",
};

// 预定义的宏（clang 读 C 时给的常用的那几个；没列的在 #if 里碰到时退回 libclang）
fn predefine(p: *Pre, triple: []const u8) !void {
    if (triple.index_of("android") != null) return error.unsupported; // __ANDROID__、Bionic 的那些没有照着给
    const windows = triple.index_of("windows") != null or triple.index_of("mingw") != null;
    const linux = triple.index_of("linux") != null;
    const apple = triple.index_of("macos") != null or triple.index_of("darwin") != null;
    var src = p.arena.list(u8);
    src.append_slice("#define __STDC__ 1\n#define __STDC_VERSION__ 202311L\n#define __STDC_HOSTED__ 1\n#define __clang__ 1\n#define __GNUC__ 4\n#define __GNUC_MINOR__ 2\n#define __CHAR_BIT__ 8\n");
    const arch_defs = [_][2][]const u8{
        .{ "x86_64", "__x86_64__ __x86_64 __amd64__ __amd64" },
        .{ "aarch64", "__aarch64__ __ARM_64BIT_STATE" },
        .{ "arm64", "__aarch64__ __ARM_64BIT_STATE __arm64__ __arm64" }, // Apple 的三元组写 arm64
        .{ "riscv64", "__riscv" },
        .{ "loongarch64", "__loongarch__ __loongarch64" },
    };
    var known_arch = false;
    for x in arch_defs {
        if (!triple.starts_with(x[0])) continue;
        known_arch = true;
        var it = x[1].split(" ");
        while (it.next()) |d| { src.append_slice(fmt.alloc_print(p.al(), $"#define {d} 1\n")); }
    }
    if (!known_arch) return error.unsupported;
    if (windows) {
        src.append_slice("#define _WIN32 1\n#define _WIN64 1\n#define __MINGW32__ 1\n#define __MINGW64__ 1\n#define __SIZEOF_LONG__ 4\n");
    } else {
        src.append_slice("#define __LP64__ 1\n#define _LP64 1\n#define __SIZEOF_LONG__ 8\n#define __unix__ 1\n#define __unix 1\n");
        if (linux)
            src.append_slice("#define __linux__ 1\n#define __linux 1\n#define __gnu_linux__ 1\n#define __ELF__ 1\n");
        if (apple) src.append_slice("#define __APPLE__ 1\n#define __MACH__ 1\n");
        if (!linux and !apple) return error.unsupported;
    }
    src.append_slice("#define __SIZEOF_POINTER__ 8\n#define __SIZEOF_INT__ 4\n#define __SIZEOF_LONG_LONG__ 8\n#define __SIZEOF_SHORT__ 2\n");
    const lines = try lex(p.arena, src.items(), 0);
    for line in lines.items() {
        if (line.len >= 2) try p.define(line[2..], 0);
    }
}

// 读：模块的头文件依次 #include（同 cimport 交给 libclang 的那段）
pub fn run(arena: *mem.Arena, o: Options) !*Pre {
    const al = arena.allocator();
    const p = mem.create(al, Pre);
    p.* = .{
        .arena = arena, .files = arena.list([]const u8), .module = arena.list(bool),
        .macros = arena.map([]const u8, Macro), .order = arena.list([]const u8),
        .out = arena.list(Tok), .once = arena.map([]const u8, bool), .include_dirs = arena.list([]const u8),
        .builtin_headers = arena.list([]const u8),
    };
    _ = p.file_index("<built-in>", false); // 第 0 个：预定义的、命令行的宏
    try predefine(p, o.triple);
    for f in o.flags {
        if (f.starts_with("-I") and f.len > 2) {
            p.include_dirs.push(slashes(al, f[2..]));
        } else if (f.starts_with("-D") and f.len > 2) {
            const d = f[2..];
            const eq = d.index_of("=");
            const line = if (eq) |e| fmt.alloc_print(al, $"{d[0..e]} {d[e + 1 ..]}") else fmt.alloc_print(al, $"{d} 1");
            const ls = try lex(arena, line, 0);
            if (ls.len() != 1) return error.unsupported;
            try p.define(ls.items()[0], 0);
        } else if (f.starts_with("-U") and f.len > 2) {
            p.macros.remove(f[2..]);
        } else if (f == "-w") {
            // 不影响
        } else return error.unsupported;
    }
    for h in o.headers {
        // 同 libclang：主文件在当前目录，"…" 先找当前目录再找 -I
        const path = p.find_quoted(h, "./main.c") ?? return error.unsupported;
        try p.run_file(path, true);
    }
    const own = ModuleFiles.init(al, p.files.items(), o.headers, o.flags);
    for path, i in p.files.items(), [0..) {
        if (own.has(path)) p.module.items()[i] = true;
    }
    return p;
}

// 哪些文件里的声明算这个模块的：模块写的头文件，和它带进来的、同一个文件夹里的（hb.h、SDL.h 这种只有一串 #include 的总头文件；自己定的）。
// 写的就是系统的头文件时（windows.h、sys/stat.h），它带进来的系统头文件都算：CloseHandle 在 handleapi.h 里、struct stat 在 bits/struct_stat.h 里，
// 后者还不许单独带（2026-12-31；以前要哪个写哪个，报的又只是“没有这个名字”）。C 标准库的那些除外——标准库里有自己的。
// 包里的头文件带进来的系统头文件照旧不算
pub const ModuleFiles = struct {
    headers: [][]const u8,
    dirs: []const []const u8,
    roots: []const []const u8 = &.{}, // 包给的 -I 文件夹
    system: bool = false, // 写的头文件里有系统的

    // files：读到的全部文件
    pub fn init(
        al: mem.Allocator, files: []const []const u8, headers: []const []const u8, flags: []const []const u8
    ) ModuleFiles {
        const hs = mem.alloc(al, []const u8, headers.len);
        for h, i in headers, [0..) { hs[i] = slashes(al, h); }
        var roots: RawList([]const u8) = .{};
        for x in flags { if (x.starts_with("-I")) roots.push(al, slashes(al, x[2..])); }
        var dirs: RawList([]const u8) = .{};
        var system = false;
        for f0 in files {
            const f = slashes(al, f0);
            if (!named(hs, f)) continue;
            if (!under(roots.items, f)) { system = system or f.starts_with("/") or f.contains(":/"); continue; }
            if (!dirs.items.contains(dir_of(f))) dirs.push(al, dir_of(f));
        }
        return .{ .headers = hs, .dirs = dirs.to_owned_slice(al), .roots = roots.to_owned_slice(al), .system };
    }

    fn under(roots: []const []const u8, f: []const u8) bool {
        return roots.any(|r| => f.starts_with(r) and f.len > r.len and f[r.len] == '/');
    }

    // 不算这个模块的、在包给的 -I 文件夹里的头文件（被带进来的）：写进 "headers" 时该怎么写；系统的、算这个模块的是 null
    pub fn beside(self: *const ModuleFiles, file: []const u8) ?[]const u8 {
        if (self.has(file)) return null;
        var best: ?[]const u8 = null; // 几个 -I 套着时取最里面的
        for r in self.roots {
            if (r.len == 0 or !file.starts_with(r) or file.len <= r.len + 1 or file[r.len] != '/') continue;
            const rest = file[r.len + 1 ..];
            if (best == null or rest.len < best.len) best = rest;
        }
        return best;
    }

    // file 的斜杠是 /
    pub fn has(self: *const ModuleFiles, file: []const u8) bool {
        return named(self.headers, file) or self.dirs.contains(dir_of(file))
            or self.system and !under(self.roots, file) and !everyday(file);
    }

    // C 标准库的、编译器自己带的（指令集的内建）、mingw 垫的：谁都带着它们，不是要的
    fn everyday(file: []const u8) bool {
        if (file.contains("/lib/clang/")) return true;
        const name = if (file.last_index_of("/")) |k| file[k + 1 ..] else file;
        if (name.starts_with("_") or name.starts_with("corecrt") or name.starts_with("crt")) return true;
        return name in .{
            "assert.h", "ctype.h", "errno.h", "excpt.h", "fenv.h", "float.h", "inttypes.h", "limits.h", "locale.h",
            "malloc.h", "math.h", "setjmp.h", "signal.h", "stdarg.h", "stdbool.h", "stddef.h", "stdint.h", "stdio.h",
            "stdlib.h", "string.h", "time.h", "vadefs.h", "wchar.h", "wctype.h", "features.h", "cdefs.h"
        };
    }

    fn named(headers: []const []const u8, file: []const u8) bool {
        for h in headers {
            if (file == h) return true;
            if (file.ends_with(h) and file[file.len - h.len - 1] == '/') return true;
        }
        return false;
    }
};

fn dir_of(path: []const u8) []const u8 {
    return path[0 .. path.last_index_of("/") ?? 0];
}

pub fn slashes(a: mem.Allocator, s: []const u8) []const u8 {
    const out = mem.dupe(a, u8, s);
    for *ch in out {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

// ------------------------------------------------------------ 切词

// 按行切（指令按行）：每行一串词；注释去掉（块注释跨行时算在开头那行）
fn lex(arena: *mem.Arena, src: []const u8, file: u32) !ArenaList([]const Tok) {
    var lines = arena.list([]const Tok);
    var line = arena.list(Tok);
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '\n') {
            lines.push(line.items());
            line = arena.list(Tok);
            i += 1;
            continue;
        }
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\x0c' or ch == '\x0b') {
            i += 1;
            continue;
        }
        if (ch == '\\') return error.unsupported; // 续行
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const end = src[i + 2 ..].index_of("*/") ?? return error.unsupported;
            i += 2 + end + 2;
            continue;
        }
        const start = i;
        if (is_ident_start(ch)) {
            while (i < src.len and is_ident(src[i])) i += 1;
            // 带前缀的字符串、字符（L"…"、u8"…"）：宽字符不认
            if (i < src.len and (src[i] == '"' or src[i] == '\'')) {
                if (src[start..i] != "u8") return error.unsupported;
                i = try quoted(src, i);
                line.push(.{
                    .kind = if (src[i - 1] == '"') .string else .character,
                    .text = src[start..i],
                    .file = file
                });
                continue;
            }
            line.push(.{ .kind = .ident, .text = src[start..i], .file = file });
            continue;
        }
        if ((ch >= '0' and ch <= '9') or (ch == '.' and i + 1 < src.len and src[i + 1] >= '0' and src[i + 1] <= '9')) {
            // pp-number：数字、字母、点、下划线，e+ / e- / p+ / p-
            i += 1;
            while (i < src.len) {
                const c = src[i];
                if ((c == '+' or c == '-')
                        and (src[i - 1] == 'e' or src[i - 1] == 'E' or src[i - 1] == 'p' or src[i - 1] == 'P')) {
                    i += 1;
                    continue;
                }
                if (!(is_ident(c) or c == '.' or c == '\'')) break;
                i += 1;
            }
            line.push(.{ .kind = .number, .text = src[start..i], .file = file });
            continue;
        }
        if (ch == '"' or ch == '\'') {
            i = try quoted(src, i);
            line.push(.{ .kind = if (ch == '"') .string else .character, .text = src[start..i], .file = file });
            continue;
        }
        // 标点：先认长的
        var len: usize = 1;
        for p in puncts {
            if (src[i..].starts_with(p)) {
                len = p.len;
                break;
            }
        }
        line.push(.{ .kind = .punct, .text = src[i .. i + len], .file = file });
        i += len;
    }
    lines.push(line.items());
    return lines;
}

const puncts = [_][]const u8{
    "...", "<<=", ">>=", "->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "*=", "/=", "%=", "+=", "-=",
    "&=", "^=", "|=", "##", "::"
};

fn quoted(src: []const u8, at: usize) !usize {
    const q = src[at];
    var i = at + 1;
    while (i < src.len and src[i] != q) {
        if (src[i] == '\n') return error.unsupported;
        if (src[i] == '\\') i += 1;
        i += 1;
    }
    if (i >= src.len) return error.unsupported;
    return i + 1;
}

fn is_ident_start(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$';
}

fn is_ident(c: u8) bool {
    return is_ident_start(c) or (c >= '0' and c <= '9');
}

// ------------------------------------------------------------ #if 的整数表达式（按 intmax_t：i64）

const Expr = struct {
    toks: []const Tok,
    at: usize = 0,

    fn peek(self: *Expr) []const u8 {
        return if (self.at < self.toks.len) self.toks[self.at].text else "";
    }

    fn eval(self: *Expr) !i64 {
        const c = try self.binary(0);
        if (self.peek() == "?") {
            self.at += 1;
            const a = try self.eval();
            if (self.peek() != ":") return error.unsupported;
            self.at += 1;
            const b = try self.eval();
            return if (c != 0) a else b;
        }
        return c;
    }

    fn binary(self: *Expr, min: u8) !i64 {
        var l = try self.unary();
        while (true) {
            const op = self.peek();
            const prec = binary_prec(op);
            if (prec == 0 or prec < min) return l;
            self.at += 1;
            const r = try self.binary(prec + 1);
            l = try apply(op, l, r);
        }
    }

    fn unary(self: *Expr) !i64 {
        const t = self.peek();
        if (t == "-" or t == "+" or t == "!" or t == "~") {
            self.at += 1;
            const v = try self.unary();
            return if (t == "-") 0 -% v else if (t == "+") v else if (t == "!") (if (v == 0) 1 else 0) else ~v;
        }
        if (t == "(") {
            self.at += 1;
            const v = try self.eval();
            if (self.peek() != ")") return error.unsupported;
            self.at += 1;
            return v;
        }
        if (self.at >= self.toks.len) return error.unsupported;
        const tok = self.toks[self.at];
        self.at += 1;
        if (tok.kind == .number) {
            const n = parse_int(tok.text) ?? return error.unsupported;
            return #bit_cast(i64, n.value);
        }
        if (tok.kind == .character) return char_value(tok.text) ?? return error.unsupported;
        return error.unsupported;
    }
};

const Prec = struct { op: []const u8, prec: u8 };

pub fn binary_prec(op: []const u8) u8 {
    const table = [_]Prec{
        .{ .op = "||", .prec = 1 },
        .{ .op = "&&", .prec = 2 },
        .{ .op = "|", .prec = 3 },
        .{ .op = "^", .prec = 4 },
        .{ .op = "&", .prec = 5 },
        .{ .op = "==", .prec = 6 },
        .{ .op = "!=", .prec = 6 },
        .{ .op = "<", .prec = 7 },
        .{ .op = ">", .prec = 7 },
        .{ .op = "<=", .prec = 7 },
        .{ .op = ">=", .prec = 7 },
        .{ .op = "<<", .prec = 8 },
        .{ .op = ">>", .prec = 8 },
        .{ .op = "+", .prec = 9 },
        .{ .op = "-", .prec = 9 },
        .{ .op = "*", .prec = 10 }, .{ .op = "/", .prec = 10 }, .{ .op = "%", .prec = 10 },
    };
    for x in table {
        if (x.op == op) return x.prec;
    }
    return 0;
}

fn apply(op: []const u8, l: i64, r: i64) !i64 {
    if (op == "||") return if (l != 0 or r != 0) 1 else 0;
    if (op == "&&") return if (l != 0 and r != 0) 1 else 0;
    if (op == "|") return l | r;
    if (op == "^") return l ^ r;
    if (op == "&") return l & r;
    if (op == "==") return if (l == r) 1 else 0;
    if (op == "!=") return if (l != r) 1 else 0;
    if (op == "<") return if (l < r) 1 else 0;
    if (op == ">") return if (l > r) 1 else 0;
    if (op == "<=") return if (l <= r) 1 else 0;
    if (op == ">=") return if (l >= r) 1 else 0;
    if (op == "<<" or op == ">>") {
        if (r < 0 or r >= 64) return error.unsupported;
        return if (op == "<<") l << (r as u6) else l >> (r as u6);
    }
    if (op == "+") return l +% r;
    if (op == "-") return l -% r;
    if (op == "*") return l *% r;
    if (r == 0) return error.unsupported;
    if (op == "/") return l / r;
    return l % r;
}

// 整数字面量：值和后缀（u / l / ll 的组合）；十进制、0x、0b、八进制；认不了是 null
pub const IntLit = struct { value: u64, unsigned: bool, longs: u8, decimal: bool };

pub fn parse_int(text: []const u8) ?IntLit {
    var s = text;
    var unsigned = false;
    var longs: u8 = 0;
    while (s.len != 0) {
        const c = s[s.len - 1];
        if (c == 'u' or c == 'U') {
            unsigned = true;
        } else if (c == 'l' or c == 'L') {
            longs += 1;
        } else break;
        s = s[0 .. s.len - 1];
    }
    if (s.len == 0 or longs > 2) return null;
    var base: u64 = 10;
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X')) {
        base = 16;
        s = s[2..];
    } else if (s.len > 2 and s[0] == '0' and (s[1] == 'b' or s[1] == 'B')) {
        base = 2;
        s = s[2..];
    } else if (s.len > 1 and s[0] == '0') {
        base = 8;
        s = s[1..];
    }
    var v: u64 = 0;
    for c in s {
        if (c == '\'') continue;
        const d: u64 = if (c >= '0' and c <= '9') c - '0'
            else if (c >= 'a' and c <= 'f') c - 'a' + 10
            else if (c >= 'A' and c <= 'F') c - 'A' + 10
            else return null;
        if (d >= base) return null;
        v = #checked_add(#checked_mul(v, base) ?? return null, d) ?? return null;
    }
    return .{ .value = v, .unsigned, .longs, .decimal = base == 10 };
}

// 字符字面量（'a'、'\n'、'\x41'）的值（int）；多字符的不认
pub fn char_value(text: []const u8) ?i64 {
    if (text.len < 3) return null;
    const body = text[1 .. text.len - 1];
    if (body.len == 1) return body[0] as i64;
    if (body[0] != '\\' or body.len < 2) return null;
    const e = body[1];
    if (body.len == 2) {
        return switch (e) {
            'n' => 10,
            't' => 9,
            'r' => 13,
            '0' => 0,
            '\\' => 92,
            '\'' => 39,
            '"' => 34,
            'a' => 7,
            'b' => 8,
            'f' => 12,
            'v' => 11,
            '?' => 63,
            else => null,
        };
    }
    if (e == 'x') {
        var v: i64 = 0;
        for c in body[2..] {
            const d: i64 = if (c >= '0' and c <= '9') c - '0'
                else if (c >= 'a' and c <= 'f') c - 'a' + 10
                else if (c >= 'A' and c <= 'F') c - 'A' + 10
                else return null;
            v = v * 16 + d;
        }
        return if (v > 127) null else v; // 大于 127 的按 char 有没有符号不一样（aarch64 的 Linux 上没有）：不认
    }
    return null;
}
