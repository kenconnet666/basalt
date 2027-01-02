//*
链接的外围：交给 lld（经 clang 的驱动问出命令、进程里跑）、wasm-ld；给自己的链接器找系统的库（glibc、mingw、系统 DLL）。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.mem.leb128;
import std.core.text.ascii;
import std.core.fmt;
import std.core.time;
import std.core.testing;
import std.io;
import std.io.process;
import std.thread;
import std.thread.sync;
import std.core.collections.{List, RawList};
import basalt.front.load;
import basalt.platform.target as platform;
import basalt.llvm.emit;
import basalt.platform.toolchain;
import basalt.link.elf as elf_link;
import std.core.hash;
import basalt.link.pe as pe_link;

// 用哪个链接器。自己的（selfhost/link，toolchain.md 第 3 节的 ⑥）只链 x86_64 的、参数它都认得的；C 的目标文件里有它不认的
//（重定位、节）时退回 lld；--linker=lld 只用 lld
pub const Linker = union(enum) {
    lld, // 经 clang 的驱动（macOS 的 ld64.lld、消毒器、ThinLTO、C++ 的运行时……）
    wasm, // wasm-ld，不经 clang 的驱动：llvm-mingw 的 clang 没编进 WebAssembly
    elf, // 不链 C 库的 Linux 程序
    glibc: Libs, // 动态链这台机器上的 libc.so.6、libm.so.6（不要开发包），包的 "libs"（-l）找得到共享库的一起链
    pe, // 不链 C 运行时的 Windows 程序，连 PDB
    mingw: Mingw, // 链 mingw 的 C 运行时：crt2.o 这些、静态库照 clang 的驱动给 lld 的

    pub fn own(self: *const Linker) bool {
        return self.* != .lld and self.* != .wasm;
    }
};

pub fn pick_linker(
    al: mem.Allocator, tc: toolchain.Toolchain, opts: Options, nocrt: bool, args: []const []const u8
) Linker {
    const t = opts.target;
    if (t.is_wasm()) return .wasm;
    if (opts.lld_only or t.arch != .x86_64 or opts.preload.len != 0 or opts.hot) return .lld;
    if (nocrt) {
        if (args.len != 0) return .lld; // C 的库、ThinLTO、消毒器这些都会加参数
        if (t.is_windows()) return .pe;
        return if (t.os == .linux and !t.is_musl()) .elf else .lld;
    }
    if (t.is_windows()) return if (mingw_libs(al, tc, args)) |m| .{ .mingw = m } else .lld;
    if (t.os == .linux and !t.is_musl() and builtin.os == .linux) {
        if (glibc_dynamic(al, args)) |g| return .{ .glibc = g };
    }
    return .lld;
}

pub const OwnLink = enum { linked, failed, fallback }; // fallback：它链不了，交给 lld

// 自己的链接器链一次。链 C 运行时、带 C 源码和库的是试着链：库找得不全、C 的目标文件认不了都退回 lld（真有错 lld 也会报）；
// 不链 C 库的只有“还不会”（error.unsupported）才退回
pub fn own_link(
    al: mem.Allocator, tc: toolchain.Toolchain, how: Linker, objs: []const []const u8, exe: []const u8,
    inputs: ?*pe_link.Inputs
) OwnLink {
    if (!how.own()) return .fallback;
    var why: []const u8 = "";
    if (run_own(al, tc, how, objs, exe, inputs, &why)) |_| {
        return .linked;
    } else |e| {
        // 只看系统 DLL 的导出表：printf 这些在 UCRT 里没有导出，是导入库旁边的静态目标文件（libucrt.a、libmingwex.a）。
        // 有工具链时交给 lld 去那里找；真没有的由它报
        const elsewhere = how == .pe and why.starts_with("undefined symbol") and tc.clang.len != 0;
        if (e != error.unsupported and !elsewhere and (how == .elf or how == .pe)) {
            io.eprintln($"error: linking failed: {why}");
            return .failed;
        }
        if (process.env_var(al, "BASALT_LINK_VERBOSE") catch null != null)
            io.eprintln($"note: the self-hosted linker can't link this yet ({why}); using lld");
        return .fallback;
    }
}

fn run_own(
    al: mem.Allocator, tc: toolchain.Toolchain, how: Linker, objs: []const []const u8, exe: []const u8,
    inputs: ?*pe_link.Inputs, why: *[]const u8
) !void {
    const pe_exe = if (exe.ends_with(".exe")) exe else fmt.alloc_print(al, $"{exe}.exe"); // 同 lld 那条路：-o 没带后缀的补上
    const pdb_name = fmt.alloc_print(al, $"{pe_exe[0 .. pe_exe.len - 4]}.pdb");
    const pdb = io.path.absolute(al, pdb_name) catch pdb_name; // RSDS 里写全路径（同 lld）
    switch (how) {
        .elf => return elf_link.link(al, objs, exe, .{}, why),
        .glibc => |g| return elf_link.link(
            al,
            objs,
            exe,
            .{ .libs = g.libs, .archives = g.archives, .libc_start = true },
            why
        ),
        .pe => {
            const dlls = system_dlls(al);
            return pe_link.link(
                al,
                objs,
                pe_exe,
                .{ .libs = if (dlls.len == 0) windows_import_libs(al, tc) else &.{}, .dlls, .pdb, .inputs },
                why
            );
        },
        .mingw => |m| return pe_link.link(
            al,
            m.objects(al, objs),
            pe_exe,
            .{ .libs = m.libs, .pdb, .mingw = true, .inputs },
            why
        ),
        .lld, .wasm => return error.unsupported,
    }
}

// 命令行里 exe 的替身换回真的路径（拼在别的参数里的也换：--pdb=、--out-implib=、-pdb:）
fn restore(
    al: mem.Allocator, args: []const []const u8, stand_in: []const u8, real_stem: []const u8
) []const []const u8 {
    var out = List([]const u8).init(al);
    for x in args { out.push(if (x.contains(stand_in)) x.replace(al, stand_in, real_stem) else x); }
    return out.to_owned_slice();
}

// clang 驱动会起的 lld 命令（第一个是 lld 自己）：缓存里有就用，没有就跑一次 clang -### 算出来、存下；键是驱动的命令行（目标文件是占位的）
// 和 clang 自己（大小、修改时间）。算不出来（驱动不起 lld、输出看不懂）给 null
fn lld_command(
    al: mem.Allocator, driver: []const []const u8, cmd_dir: []const u8, placeholder: []const u8
) ?[]const []const u8 {
    var blk = io.blocking();
    var h = hash.Blake3.init();
    for x in driver {
        h.update(x);
        h.update("\x00");
    }
    const cst = blk.stat(driver[0]) catch return null;
    h.update(fmt.alloc_print(al, $"{cst.size}:{cst.modified_ns}"));
    var d: [16]u8 = undefined;
    h.final(&d);
    var key = List(u8).init(al);
    defer key.deinit();
    for byte in d { key.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    const saved = fmt.alloc_print(al, $"{cmd_dir}/{key.items}.args");
    if (io.read_file(blk, al, saved)) |text| {
        var out = List([]const u8).init(al);
        var it = text.lines();
        while (it.next()) |l| out.push(l);
        if (out.items.len > 1) return out.to_owned_slice();
    } else |_| {}
    blk.make_path(cmd_dir) catch {};
    if (!io.exists(blk, placeholder)) io.write_file(blk, placeholder, "") catch return null; // -### 也查输入在不在
    var probe = List([]const u8).init(al);
    defer probe.deinit();
    probe.append_slice(driver);
    probe.push("-###");
    var res = process.run(blk, al, .{ .argv = probe.items, .stdout = .pipe, .stderr = .pipe }) catch return null;
    defer res.deinit(al);
    if (res.code != 0) return null;
    // 一行一条命令，参数都在引号里（" 和 \ 前面加 \）：要的是起 lld 的那一行
    var cmd: []const []const u8 = &.{};
    var lines = res.stderr.lines();
    while (lines.next()) |l| {
        const line = l.trim();
        if (!line.starts_with("\"")) continue;
        const args = split_quoted(al, line);
        if (args.len > 1 and io.path.file_name(args[0]).contains("lld")) cmd = args;
    }
    if (cmd.len == 0 or !cmd.contains(placeholder)) return null;
    var text = List(u8).init(al);
    defer text.deinit();
    for x in cmd {
        text.append_slice(x);
        text.push('\n');
    }
    io.write_atomic(blk, al, saved, text.items) catch {};
    // 每种命令行一份，攒不多；以前热重载的补丁每个会话多一份（键里带着会话的输出目录），一台机器上攒了一千多份：新存的时候顺手清
    prune_cache(al, cmd_dir);
    return cmd;
}

// clang -### 打的一行切成参数：空格隔开，引号里的是一个，引号里 \ 后面那个字符照原样
fn split_quoted(al: mem.Allocator, line: []const u8) [][]const u8 {
    var out = List([]const u8).init(al);
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i >= line.len) break;
        var cur = List(u8).init(al);
        if (line[i] == '"') {
            i += 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] == '\\' and i + 1 < line.len) i += 1;
                cur.push(line[i]);
            }
            i += 1;
        } else {
            while (i < line.len and line[i] != ' ') : (i += 1) cur.push(line[i]);
        }
        out.push(cur.to_owned_slice());
    }
    return out.to_owned_slice();
}

// 起 lld：占位的换成目标文件，参数写进响应文件（大程序一百多个目标文件，Windows 的命令行最长 32767）。
// Windows 上 lld 按 Windows 的切法读响应文件（反斜杠只在引号前算数）：路径里的 \ 一律换成 /；别的系统按 GNU 的切法，\ 和 " 前面加 \
fn run_lld(
    al: mem.Allocator, cmd: []const []const u8, placeholder: []const u8, objs: []const []const u8, rsp_file: []const u8,
    ext: ?*const emit.Ext
) bool {
    if (ext != null) {
        if (lld_in_process(al, ext, cmd, placeholder, objs)) |ok| return ok;
    }
    var args = List([]const u8).init(al);
    defer args.deinit();
    for x in cmd[1..] { if (x == placeholder) args.append_slice(objs) else args.push(x); }
    const rsp = write_rsp(al, rsp_file, args.items) ?? return false;
    return run_tool(al, &.{ cmd[0], rsp }, "linking");
}

// 参数写进 file，给命令上写的 @路径
fn write_rsp(al: mem.Allocator, file: []const u8, args: []const []const u8) ?[]const u8 {
    var text: RawList(u8) = .{};
    defer text.deinit(al);
    for x in args { rsp_arg(al, &text, x); }
    const path = fmt.alloc_print(al, $"@{file}");
    io.write_file(io.blocking(), path[1..], text.items) catch {
        io.eprintln($"error: can't write {path[1..]}");
        return null;
    };
    return path;
}

// 进程内的 lld（薄层的 bs_lld_link）：这个进程已经载着 LLVM 时省掉起 lld 进程、再载一遍 LLVM（约 0.19 s）。
// lld 有全局状态：同时只链一个（锁）；崩过一次（can_run_again 是 0）以后这个进程不再用。库里没有 lld、或者
// BASALT_LLD_PROCESS 设了（对比着量、进程内的 lld 出问题时的退路）给 null（调的人起进程）
var lld_lock: sync.Mutex = .{};

var lld_broken: bool = false;

// 链一次：null 是用不了进程里的 lld（库里没编进、以前崩过）
fn lld_once(ext: *const emit.Ext, args: []const [*:0]const u8, out: *?[*:0]u8) ?bool {
    var g = lld_lock.lock();
    defer g.deinit();
    if (lld_broken) return null;
    var again: i32 = 1;
    const code = ext.lld_link.!(args.len as i32, args.ptr, out, &again);
    if (code == -1 and out.* == null) return null; // 库里没编进 lld
    if (again == 0) lld_broken = true;
    return code == 0;
}

fn lld_in_process(
    al: mem.Allocator, ext: *const emit.Ext, cmd: []const []const u8, placeholder: []const u8, objs: []const []const u8
) ?bool {
    if (ext.lld_link == null) return null;
    if (process.env_var(al, "BASALT_LLD_PROCESS") catch null) |v| {
        if (v.len != 0) return null;
    }
    var args = List([*:0]const u8).init(al);
    defer args.deinit();
    for x in cmd {
        if (x == placeholder) {
            for o in objs { args.push(c.dupe_z(al, o).ptr); }
        } else {
            args.push(c.dupe_z(al, x).ptr);
        }
    }
    var out: ?[*:0]u8 = null;
    defer ext.free(out);
    if (lld_once(ext, args.items, &out) ?? return null) return true;
    io.eprintln($"error: linking failed:\n{if (out) |o| c.span(o) else ""}");
    return false;
}

// --preload 的小目标文件：只引用 sym（当数据取地址，函数、变量都行），编一次放在 <缓存>/preload/
pub fn preload_stub(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, cpu: platform.Cpu, cache_root: []const u8,
    sym: []const u8
) ?[]const u8 {
    for ch in sym {
        if (!ascii.is_ident(ch)) {
            io.eprintln($"error: --preload: '{sym}' isn't a symbol name");
            return null;
        }
    }
    const dir = fmt.alloc_print(al, $"{cache_root}/preload");
    const obj = fmt.alloc_print(al, $"{dir}/{t.name()}-{sym}.o");
    if (cache_entry_ok(obj)) return obj;
    io.blocking().make_path(dir) catch {};
    const src = fmt.alloc_print(al, $"{dir}/{t.name()}-{sym}.c");
    io.write_file(
        io.blocking(), src, fmt.alloc_print(al, $"extern char {sym};\nchar *bs_preload_{sym} = &{sym};\n")
    ) catch {
        io.eprintln($"error: can't write {src}");
        return null;
    };
    var argv: RawList([]const u8) = .{};
    defer argv.deinit(al);
    argv.append_slice(al, &.{ tc.clang, "-O0", "-w" });
    target_args(al, tc, t, cpu, &argv);
    if (!compile_into(al, &argv, src, obj, "compiling the --preload reference")) return null;
    return obj;
}

// 链接：clang 当驱动起 lld；Windows 上调试信息全在 PDB 里。
// 交叉编译到 Linux 时目标的 C 库、crt 文件 clang 照 Debian 的布局自己找（装 gcc-<三元组> 那套交叉的包，/usr/lib/gcc-cross）
// 驱动的命令行照旧拼，目标文件先用一个占位的：clang 算出的 lld 命令（crt 文件、库的绝对路径）按它缓存，
// 以后直接起 lld（2026-12-13 量过：clang 驱动光探测文件、再起 lld 就要 0.25～0.6 s）；拿不到 lld 的命令时照旧经驱动。
// 算的时候 exe 也用替身（缓存目录里的 program）、命令缓存在用户的缓存目录（io.path.app_dir 的 .cache）：不同的项目、输出目录、
// test-cases 的每个用例共用一份（以前键里有 exe 的路径，换一个输出就要再跑一遍 clang -###；2026-12-14 量的：Windows 上 0.19 s、Linux 上 0.3 s），
// 起 lld 以前替身换回真的路径
// nocrt：不链 C 库（Linux 上不加 libm、libatomic）
// 自己的链接器在 Windows 上找系统函数用的导入库（llvm-mingw 带的，同 lld 那条路链的那几个；mingwex 里是真的代码，自己的链接器还不链，
// 要它的程序退回 lld）。PDB 做好以前链出来的程序没有调试信息：删掉同名的旧 PDB，免得调试器读到对不上的
pub const lib_dirs = [_][]const u8{
    "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64", "/usr/local/lib"
};

const Libs = struct { libs: []const []const u8, archives: []const []const u8 };

// 自己的链接器链的库：glibc 的共享库（glibc_libs），加上链接参数里 -l 的——-L 的目录和系统的目录里找 lib<名字>.so（动态链），
// 没有共享库的找 lib<名字>.a（静态库，按需取成员）；glibc 自己的那几个（m、c、pthread、dl、rt、util）已经在里面。
// C++ 的（cxx_link_args：--driver-mode=g++、-static-libstdc++、-static-libgcc）链 gcc 的 libstdc++、libgcc 的静态库。
// 参数里有别的、或者有找不到的：null（照旧 lld）
pub fn glibc_dynamic(al: mem.Allocator, args: []const []const u8) ?Libs {
    const base = glibc_libs(al) ?? return null;
    var libs = List([]const u8).init(al);
    defer libs.deinit();
    libs.append_slice(base);
    var archives = List([]const u8).init(al);
    defer archives.deinit();
    var dirs = List([]const u8).init(al);
    defer dirs.deinit();
    for a in args {
        if (a.starts_with("-L") and a.len > 2) dirs.push(a[2..]);
    }
    dirs.append_slice(&lib_dirs);
    var cxx = false;
    for a in args {
        if (a.starts_with("-L")) continue;
        if (a == "--driver-mode=g++" or a == "-static-libstdc++" or a == "-static-libgcc") {
            cxx = true;
            continue;
        }
        if (!a.starts_with("-l") or a.len <= 2) return null;
        const name = a[2..];
        if (name == "m" or name == "c" or name == "pthread" or name == "dl" or name == "rt" or name == "util") continue;
        const so = find_in(al, dirs.items, fmt.alloc_print(al, $"lib{name}.so"));
        if (so) |x| {
            libs.push(x);
            continue;
        }
        archives.push(find_in(al, dirs.items, fmt.alloc_print(al, $"lib{name}.a")) ?? return null);
    }
    if (cxx) { // C++ 的运行时：clang 在 Linux 上默认用系统的 libstdc++（同 clang 的 -static-libstdc++ -static-libgcc：gcc 目录里的静态库）
        const dir = gcc_dir(al) ?? return null;
        for name in ([_][]const u8{ "libstdc++.a", "libgcc.a" }) {
            const path = fmt.alloc_print(al, $"{dir}/{name}");
            if (!io.exists(io.blocking(), path)) return null;
            archives.push(path);
        }
    }
    return .{ .libs = mem.dupe(al, []const u8, libs.items), .archives = mem.dupe(al, []const u8, archives.items) };
}

// gcc 的库目录（/usr/lib/gcc/x86_64-linux-gnu/<版本>/，有 libstdc++.a 的；几个版本取最大的）
fn gcc_dir(al: mem.Allocator) ?[]const u8 {
    const root = "/usr/lib/gcc/x86_64-linux-gnu";
    var best: ?[]const u8 = null;
    var best_v: u32 = 0;
    const entries = io.blocking().read_dir(al, root) catch return null;
    for e in entries {
        var v: u32 = 0;
        for ch in e.name {
            if (ch < '0' or ch > '9') break;
            v = v * 10 + (ch - '0');
        }
        if (v == 0 or v <= best_v) continue;
        const dir = fmt.alloc_print(al, $"{root}/{e.name}");
        if (!io.exists(io.blocking(), fmt.alloc_print(al, $"{dir}/libstdc++.a"))) continue;
        best = dir;
        best_v = v;
    }
    return best;
}

// Windows 上链 C 运行时的程序给自己的链接器的：照 llvm-mingw 的 clang 驱动给 lld 的（clang -### 看的）——crt2.o、crtbegin.o 在前，
// crtend.o 在后；库按先后：包的 -l、C++ 的 libc++（-static-libstdc++：静态的）、mingw32、compiler-rt 的内建函数、unwind（-static-libgcc 时静态的）、
// moldname、mingwex、msvcrt（ucrt 版的）、advapi32、shell32、user32、kernel32，再加 link 给 lld 的 synchronization、ws2_32、crypt32。
// 认不了的链接参数（-Wl,…、消毒器这些）、工具链里找不到的是 null：照旧 lld
const Mingw = struct {
    pre: []const []const u8,
    post: []const []const u8,
    libs: []const []const u8,

    pub fn objects(self: Mingw, al: mem.Allocator, objs: []const []const u8) []const []const u8 {
        const out = mem.alloc(al, []const u8, self.pre.len + objs.len + self.post.len);
        mem.copy_forwards(out[0..self.pre.len], self.pre);
        mem.copy_forwards(out[self.pre.len .. self.pre.len + objs.len], objs);
        mem.copy_forwards(out[self.pre.len + objs.len ..], self.post);
        return out;
    }
};

pub fn mingw_libs(al: mem.Allocator, tc: toolchain.Toolchain, args: []const []const u8) ?Mingw {
    if (tc.clang.len == 0) return null;
    const root = io.path.parent(io.path.parent(tc.clang));
    const lib = fmt.alloc_print(al, $"{root}/x86_64-w64-mingw32/lib");
    const crt = [_][]const u8{
        fmt.alloc_print(al, $"{lib}/crt2.o"), fmt.alloc_print(al, $"{lib}/crtbegin.o"),
        fmt.alloc_print(al, $"{lib}/crtend.o")
    };
    for x in crt {
        if (!load.exists(x)) return null;
    }
    // compiler-rt 的内建函数：<工具链>/lib/clang/<版本>/lib/windows/
    var builtins: ?[]const u8 = null;
    const clang_dir = fmt.alloc_print(al, $"{root}/lib/clang");
    for v in load.read_dir(al, clang_dir) {
        const path = fmt.alloc_print(al, $"{clang_dir}/{v.name}/lib/windows/libclang_rt.builtins-x86_64.a");
        if (load.exists(path)) builtins = path;
    }
    var dirs = List([]const u8).init(al);
    defer dirs.deinit();
    for a in args {
        if (a.starts_with("-L") and a.len > 2) dirs.push(a[2..]);
    }
    dirs.append_slice(&.{
        lib, fmt.alloc_print(al, $"{root}/x86_64-w64-mingw32/mingw/lib"), fmt.alloc_print(al, $"{root}/lib")
    });
    var libs = List([]const u8).init(al);
    defer libs.deinit();
    var cxx = false;
    for a in args {
        if (a.starts_with("-L")) continue;
        if (a == "--driver-mode=g++" or a == "-static-libstdc++" or a == "-static-libgcc") {
            cxx = true;
            continue;
        }
        if (!a.starts_with("-l") or a.len <= 2) return null;
        libs.push(mingw_lib(al, dirs.items, a[2..], false) ?? return null);
    }
    if (cxx) libs.push(mingw_lib(al, dirs.items, "c++", true) ?? return null);
    libs.push(mingw_lib(al, dirs.items, "mingw32", false) ?? return null);
    libs.push(builtins ?? return null);
    libs.push(mingw_lib(al, dirs.items, "unwind", cxx) ?? return null);
    for name in ([_][]const u8{
        "moldname", "mingwex", "msvcrt", "advapi32", "shell32", "user32", "kernel32", "synchronization", "ws2_32",
        "crypt32"
    }) {
        libs.push(mingw_lib(al, dirs.items, name, false) ?? return null);
    }
    return .{
        .pre = mem.dupe(al, []const u8, crt[0..2]),
        .post = mem.dupe(al, []const u8, crt[2..]),
        .libs = mem.dupe(al, []const u8, libs.items)
    };
}

// -l<name> 找哪个文件：同 lld 的 MinGW（findLibMinGW）——动态的先找导入库 lib<name>.dll.a、<name>.dll.a，再找 lib<name>.a、<name>.lib；
// 静态的（-Bstatic）只找后两种
fn mingw_lib(al: mem.Allocator, dirs: []const []const u8, name: []const u8, static: bool) ?[]const u8 {
    if (!static) {
        if (find_in(al, dirs, fmt.alloc_print(al, $"lib{name}.dll.a"))) |p| return p;
        if (find_in(al, dirs, fmt.alloc_print(al, $"{name}.dll.a"))) |p| return p;
    }
    return find_in(al, dirs, fmt.alloc_print(al, $"lib{name}.a"))
        ?? find_in(al, dirs, fmt.alloc_print(al, $"{name}.lib"));
}

fn find_in(al: mem.Allocator, dirs: []const []const u8, file: []const u8) ?[]const u8 {
    for d in dirs {
        const path = fmt.alloc_print(al, $"{d}/{file}");
        if (load.exists(path)) return path;
    }
    return null;
}

// 这台机器上 glibc 的共享库（运行时的那份，不要开发包）：libc.so.6、libm.so.6，和 gcc 的 libgcc_s.so.1（std 的栈回溯调 _Unwind_Backtrace；
// 基本系统都带），按 Debian / Ubuntu 的多架构目录、Fedora 这些的 lib64 找
fn glibc_libs(al: mem.Allocator) ?[]const []const u8 {
    for dir in ([_][]const u8{ "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64", "/usr/lib64" }) {
        var libs: [3][]const u8 = undefined;
        var ok = true;
        for name, i in ([_][]const u8{ "libc.so.6", "libm.so.6", "libgcc_s.so.1" }), [0..) {
            libs[i] = fmt.alloc_print(al, $"{dir}/{name}");
            if (!io.exists(io.blocking(), libs[i])) ok = false;
        }
        if (ok) return mem.dupe(al, []const u8, &libs);
    }
    return null;
}

// wasm：lld 的 wasm 那一套（工具链的 ld.lld 加 -flavor wasm，同 wasm-ld），栈 1 MiB（同 Rust 的 wasm 目标）。
// wasm32-wasi 不链 C 库（nocrt）时入口是 std/crt/start/start.wasi.bsl 的 _start，WASI 的导入由 @wasm_import 标明，不要 sysroot；
// 链 C 库时链 wasi-libc（wasi-sdk 的 sysroot：crt1-command.o、libc.a）。wasm32-none（网页）、wasm64-none 是裸的：有 main 的入口是
// std.wasm 的 _start，没有的只有导出的函数；标准库要宿主给的导入列在 obj_dir 的文件里、只许它们没定义（别的没定义的照旧报错）
pub fn link_wasm(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, objs: []const []const u8, exe: []const u8,
    obj_dir: []const u8, cache_root: []const u8, nocrt: bool, has_main: bool
) bool {
    if (tc.clang.len == 0) {
        io.eprintln($"error: linking for {t.name()} needs {no_clang}");
        return false;
    }
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(objs);
    argv.append_slice(&.{ "-z", "stack-size=1048576", "-o", exe });
    if (t.os == .wasi and nocrt) {
        argv.push("--entry=_start");
    } else if (t.os == .wasi) {
        const sysroot = wasi_sysroot(al) ?? {
            io.eprintln("error: linking for wasm32-wasi needs the WASI sysroot (wasi-sdk's wasi-sysroot: set BASALT_WASI_SYSROOT, or put it at <toolchain>/wasi-sysroot)");
            return false;
        };
        const lib = fmt.alloc_print(al, $"{sysroot}/lib/wasm32-wasip1");
        argv.append_slice(&.{ fmt.alloc_print(al, $"{lib}/crt1-command.o"), fmt.alloc_print(al, $"-L{lib}"), "-lc" });
    } else {
        const imports = fmt.alloc_print(al, $"{obj_dir}/wasm-imports.txt");
        io.write_file(io.blocking(), imports, wasm_host_imports) catch {
            io.eprintln($"error: can't write {imports}");
            return false;
        };
        if (t.arch == .wasm64) argv.push("-mwasm64");
        argv.append_slice(&.{
            if (has_main) "--entry=_start" else "--no-entry", fmt.alloc_print(al, $"--allow-undefined-file={imports}")
        });
    }
    const rsp = write_rsp(al, link_note(al, cache_root, exe, "rsp"), argv.items) ?? return false;
    const lld = fmt.alloc_print(al, $"{io.path.parent(tc.clang)}/ld.lld{io.path.exe_suffix}");
    return run_tool(al, &.{ lld, "-flavor", "wasm", rsp }, "linking (wasm-ld)");
}

// 前面写上多长（LEB128）的一段：wasm 里的名字、一个段都是这样
fn with_length(out: *List(u8), bytes: []const u8) void {
    var room: leb128.Buffer = undefined;
    out.append_slice(room[0..leb128.encode_unsigned(&room, bytes.len)]);
    out.append_slice(bytes);
}

/// 发布档的网页模块：DWARF 的那几段拆到旁边的 名字.debug.wasm，模块里留一句它在哪（Chrome 的开发者工具照 external_debug_info 去找），
/// 网页不用下载它们；函数名那一段留着（调用栈里看得懂）。做不了就算了，原样能用
pub fn split_debug(@arena al: mem.Allocator, exe: []const u8) void {
    const fs = io.blocking();
    const whole = io.read_file(fs, al, exe) catch return;
    if (whole.len < 8 or !whole.starts_with("\0asm")) return;
    var small = List(u8).init(al);
    small.append_slice(whole[0..8]);
    var at: usize = 8;
    var cut: usize = 0;
    while (at < whole.len) {
        const from = at;
        const kind = whole[at];
        at += 1;
        const size = leb128.decode_unsigned(whole, &at) ?? return;
        const body = at;
        if (size > whole.len - at) return;
        at += size as usize;
        if (kind == 0) { // 自定义段：名字在最前面
            var name_at = body;
            const n = leb128.decode_unsigned(whole, &name_at) ?? return;
            if (n <= at - name_at and whole[name_at..][0 .. n as usize].starts_with(".debug_")) {
                cut += at - from;
                continue;
            }
        }
        small.append_slice(whole[from..at]);
    }
    if (cut == 0) return;
    const beside = fmt.alloc_print(al, $"{exe.strip_suffix(".wasm") ?? exe}.debug.wasm");
    const file = io.path.file_name(beside);
    var section = List(u8).init(al);
    for text in [_][]const u8{ "external_debug_info", file } { with_length(&section, text); }
    small.push(0);
    with_length(&small, section.items);
    io.write_file(fs, beside, whole) catch return;
    io.write_file(fs, exe, small.items) catch {};
}

// 裸的 wasm 里标准库从宿主导入的函数（std/wasm/host.bsl、std/sys/sys_os.none.bsl；std/wasm/page.js、tools/ci/wasm_run.mjs 给）：一行一个。
// 程序自己写的 extern fn 带着导入的模块和名字（llvm/emit.bsl 的 for_page），不用列
const wasm_host_imports = "basalt_write\nbasalt_exit\nbasalt_args\nbasalt_clock\nbasalt_offset\nbasalt_random\n";

// wasi-sdk 的 sysroot：BASALT_WASI_SYSROOT，不然工具链目录里的 wasi-sysroot
fn wasi_sysroot(al: mem.Allocator) ?[]const u8 {
    if (process.env_var(al, "BASALT_WASI_SYSROOT") catch null) |s| return s;
    const d = fmt.alloc_print(al, $"{toolchain.install_dir(al)}/wasi-sysroot");
    return if (io.exists(io.blocking(), fmt.alloc_print(al, $"{d}/lib/wasm32-wasip1/libc.a"))) d else null;
}

// 本机是 Windows 时自己的链接器直接读 System32 里这些 DLL 的导出表（干净的机器上只有系统、没有工具链带的导入库也能链；
// WaitOnAddress 这些 libsynchronization 里的在 kernelbase、C 库的在 ucrtbase）；交叉链接、找不到时是空的，照旧用导入库
pub fn system_dlls(al: mem.Allocator) []const []const u8 {
    if (builtin.os != .windows) return &.{};
    const root = (process.env_var(al, "SystemRoot") catch null) ?? return &.{};
    const names = [_][]const u8{
        "kernel32", "ntdll", "kernelbase", "advapi32", "user32", "ws2_32", "crypt32", "ucrtbase"
    };
    const out = mem.alloc(al, []const u8, names.len);
    for name, i in names, [0..) { out[i] = fmt.alloc_print(al, $"{root}/System32/{name}.dll"); }
    if (!io.exists(io.blocking(), out[0])) return &.{};
    return out;
}

pub fn windows_import_libs(al: mem.Allocator, tc: toolchain.Toolchain) []const []const u8 {
    if (tc.clang.len == 0) return &.{};
    const dir = fmt.alloc_print(al, $"{io.path.parent(io.path.parent(tc.clang))}/x86_64-w64-mingw32/lib");
    const names = [_][]const u8{
        "kernel32", "ntdll", "advapi32", "user32", "synchronization", "ws2_32", "crypt32", "ucrt"
    };
    const out = mem.alloc(al, []const u8, names.len);
    for name, i in names, [0..) { out[i] = fmt.alloc_print(al, $"{dir}/lib{name}.a"); }
    return out;
}

// 链到旁边的 next 换成 exe：旧的正被跑着就改名让开。这一会儿里又有人把旧的跑起来（换不上去）：再来，最多几秒
fn put_on(al: mem.Allocator, next: []const u8, exe: []const u8, linked: bool) bool {
    const fs = io.blocking();
    if (!linked) {
        fs.delete(next) catch {};
        return false;
    }
    // 刚写好的程序杀毒软件要拿着扫一遍，机器满载时能拿过一秒：间隔越来越长，一共试五秒（Go、LLVM 改名也这样，试两秒）
    const began = time.Instant.now();
    var wait: u64 = 5;
    while (true) {
        make_way(al, exe);
        if (fs.rename(next, exe)) |_| return true else |_| {}
        if (began.elapsed() > time.Duration.from_secs(5)) break;
        thread.sleep(time.Duration.from_ms(wait));
        wait = #min(wait * 2, 200);
    }
    io.eprintln($"error: can't replace {exe}: something keeps it open (the new program is {next})");
    return false;
}

// 要写的程序正被跑着：Windows 不让写、不让删正在跑的文件，但让改名——把它改个名让开（<程序>.old-<时刻>），跑着的进程照旧用改了名的那份，
// 新的写到原来的名字上。用户重编一个正在跑的程序、编译器编自己（编辑器开着 basalt lsp）都会遇到；以前链接报写不进去，
// build.ps1 一开头就把编译器改名让开（tools/toolchain/unlock_exe.cmake，名字的写法同它），编完以前的一两分钟没有编译器可用。
// 没人跑着的不动（链接器直接覆盖：链接没成时旧的还在）。以前让开的旧文件顺手删，还在跑的删不掉、留到下次
pub fn make_way(al: mem.Allocator, exe: []const u8) void {
    if (builtin.os != .windows) return; // 别的系统能直接换掉正在跑的文件
    const fs = io.blocking();
    const path = if (exe.ends_with(".exe") or exe.ends_with(io.path.dll_suffix)) exe
        else fmt.alloc_print(al, $"{exe}.exe"); // -o 没带后缀的：链接时补上
    const stale = fmt.alloc_print(al, $"{io.path.file_name(path)}.old-");
    if (fs.read_dir(al, io.path.parent(path))) |entries| {
        for e in entries {
            if (!e.is_dir and e.name.starts_with(stale))
                fs.delete(io.path.join(al, io.path.parent(path), e.name)) catch {};
        }
    } else |_| {}
    const f = fs.open(path, .{ .read = false, .write = true }) catch |e| {
        if (e == error.not_found) return;
        // 写不了（正被跑着）：改名让开；改不了的由链接报错
        const stamp = time.unix();
        fs.rename(path, fmt.alloc_print(al, $"{path}.old-{stamp}-{time.Instant.now().ns % 1_000_000}")) catch {};
        return;
    };
    fs.close(f);
}

pub fn link(
    al: mem.Allocator, tc: toolchain.Toolchain, t: platform.Target, objs: []const []const u8,
    extra_args: []const []const u8, exe: []const u8, cache_root: []const u8, ext: ?*const emit.Ext, nocrt: bool
) bool {
    if (tc.clang.len == 0) { // 自己的链接器链不了的程序退回 lld，lld 经 clang 的驱动起
        io.eprintln($"error: linking this program needs {no_clang}");
        return false;
    }
    const shared = toolchain.cache_home(al);
    const cmd_dir = if (shared != null) fmt.alloc_print(al, $"{shared}/link")
        else fmt.alloc_print(al, $"{cache_root}/link");
    const placeholder = fmt.alloc_print(al, $"{cmd_dir}/objects.o");
    const sfx = if (exe.ends_with(t.exe_suffix())) t.exe_suffix()
        else if (exe.ends_with(io.path.dll_suffix)) io.path.dll_suffix
        else ""; // -o 给的可能不带 .exe；热重载的补丁是 .dll（不带后缀给 clang 它会补 .exe：补丁装不上，装补丁报 126）
    const real_stem = exe[0 .. exe.len - sfx.len];
    const stand_in = fmt.alloc_print(al, $"{cmd_dir}/program"); // 去掉后缀的：PDB、热重载的导入库都按它起名
    var extra: RawList([]const u8) = .{};
    defer extra.deinit(al);
    for x in extra_args { extra.push(al, x.replace(al, real_stem, stand_in)); }
    var argv = List([]const u8).init(al);
    defer argv.deinit();
    argv.append_slice(&.{
        tc.clang, fmt.alloc_print(al, $"--target={c.span(t.triple())}"), "-g", "-o",
        fmt.alloc_print(al, $"{stand_in}{sfx}"), placeholder
    });
    argv.append_slice(tc.sysroot_flags);
    argv.append_slice(extra.items);
    if (t.os == .macos) { // 我们的 ld64.lld（Xcode 的 ld 经它自己的 libLTO 读 bitcode，版本比我们的 LLVM 旧）、SDK 里的 libSystem
        argv.push("-fuse-ld=lld");
        if (toolchain.darwin_sdk(t)) |sdk| argv.append_slice(&.{ "-isysroot", sdk });
    } else if (t.is_windows()) {
        argv.push(fmt.alloc_print(al, $"-Wl,--pdb={stand_in}.pdb,--stack,{pe_link.main_stack}"));
        // mingw 的 CRT 目标文件带 DWARF，留在 exe 里的话 lldb 只读它、不看 PDB；WaitOnAddress、Winsock、根证书
        argv.append_slice(&.{ "-Wl,--strip-debug", "-lsynchronization", "-lws2_32", "-lcrypt32" });
    } else if (t.is_bare()) { // 裸机：不要 C 库、启动文件（std 的嵌入式包代替），链接脚本在 extra 里（driver/bare.bsl）
        argv.append_slice(&.{ "-fuse-ld=lld", "-nostdlib" });
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
    } else if (t.is_musl()) { // musl：静态链接；C 库、编译器内建的函数（toolchain.musl）按路径给
        const m = tc.musl.!;
        argv.append_slice(&.{
            "-fuse-ld=lld", "-static", "-nodefaultlibs", fmt.alloc_print(al, $"-L{m.lib}"),
            fmt.alloc_print(al, $"-B{m.lib}")
        });
        if (m.unwind) |u| argv.push(u); // panic 的栈回溯（std.diag.runtime.frames 要 _Unwind_Backtrace）
        argv.push("-lc");
        if (m.builtins) |b| argv.push(b);
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
    } else {
        argv.push("-fuse-ld=lld");
        if (!nocrt) argv.push("-lm");
        if (tc.lld) |p| argv.push(fmt.alloc_print(al, $"--ld-path={p}"));
        // 16 字节的原子在 libatomic 里（platform.Target.needs_libatomic：riscv64、loongarch64，同 gcc 在这两个架构上自己带的 --as-needed -latomic）
        if (t.needs_libatomic() and !nocrt) argv.push("-Wl,--push-state,--as-needed,-latomic,--pop-state");
        // mips64el：glibc 的 crt 文件把栈标成可执行的（MIPS 以前做浮点模拟要它），lld 要明说才链（GNU ld 默默给出可执行的栈，结果一样）；
        // libgcc.a 里 128 位除法的 .eh_frame 用绝对地址，lld 在 PIE 里不链：链成非 PIE 的（-z notext 加文本重定位也不行：MIPS 的 glibc 加载器
        // 处理它时崩）；lld 里的 ThinLTO 默认跟着按静态模型出不走 abicalls 的代码，调按 PIC 编的 C 运行时 $t9 / $gp 对不上，明说照旧按 PIC 出
        if (t.arch == .mips64el)
            argv.append_slice(&.{ "-Wl,-z,execstack", "-no-pie", "-Wl,-mllvm,-relocation-model=pic" });
        // 目标机器另要特性的（riscv64 的 RV64GC、loongarch64 的 LA64）：clang 只给 LTO 传 mcpu，lld 里建的目标机器不带 D 扩展、
        // 报“Hard-float 'd' ABI can't be used”，这里把特性传过去（带逗号，用 -Xlinker 不用 -Wl）
        if (c.span(t.features("")).len != 0)
            argv.append_slice(&.{ "-Xlinker", fmt.alloc_print(al, $"-plugin-opt=-mattr={c.span(t.features(""))}") });
    }
    // 替身换回真的：占位的目标文件换成各个目标文件（run_lld 里），exe 的路径（含 PDB、导入库这些拼出来的）换回去。
    // Windows 的程序先链到旁边一个临时的文件夹里，链好了再换上去：带 ThinLTO 的要链一分钟，这期间旧的照样能起；没链成旧的还在。
    // 文件名不变：链接器把它写进导出表，热重载的补丁照这个名字找主程序（链成 <程序>.next 过，补丁载不进来，错误 126）
    const swap = t.is_windows() and builtin.os == .windows and sfx == t.exe_suffix();
    const aside = io.path.sibling(al, exe, fmt.alloc_print(al, $".next-{time.Instant.now().ns}"));
    const next = if (swap) io.path.join(al, aside, io.path.file_name(exe)) else exe;
    if (swap) io.blocking().make_path(aside) catch {}; // 建不了的由链接报错
    defer if (swap) io.blocking().delete_tree(al, aside) catch {}; // 没链成的半截也在里面
    if (!swap) make_way(al, exe);
    var ok: bool = undefined;
    if (lld_command(al, argv.items, cmd_dir, placeholder)) |cmd| {
        const real = restore(al, cmd, stand_in, real_stem);
        const args = mem.alloc(al, []const u8, real.len);
        for *x, i in args, [0..) { x.* = if (swap and i > 0 and real[i - 1] == "-o") next else real[i]; }
        ok = run_lld(al, args, placeholder, objs, link_note(al, cache_root, exe, "rsp"), ext);
        if (swap) ok = put_on(al, next, exe, ok);
    } else {
        make_way(al, exe);
        var whole = List([]const u8).init(al);
        defer whole.deinit();
        for x in restore(al, argv.items, stand_in, real_stem) {
            if (x == placeholder) whole.append_slice(objs) else whole.push(x);
        }
        ok = run_tool(al, whole.items, "linking");
    }
    if (!ok) return false;
    if (t.os == .macos) { // Mach-O 的链接器不拷调试信息（留在目标文件里）：dsymutil 收进旁边的 .dSYM，lldb、ASan、panic 的回溯按它找 .bsl 的行
        const dsymutil = io.path.sibling(al, tc.clang, "dsymutil");
        return run_tool(al, &.{ dsymutil, exe }, "collecting the debug info (dsymutil)");
    }
    return true;
}

// ---------------------------------------------------------------- 测试

// dir 里有几个让开的旧文件（名字里带 .old-）
test fn old_files(al: mem.Allocator, dir: []const u8) usize {
    var n: usize = 0;
    const entries = io.blocking().read_dir(al, dir) catch return 0;
    for e in entries { if (e.name.contains(".old-")) n += 1; }
    return n;
}

// 刚写下的文件杀毒软件可能正扫着（这时也打不开写，make_way 会当成正被跑着、让开）：等它放开
test fn settle(path: []const u8) void {
    const fs = io.blocking();
    for _ in [0..100) {
        if (fs.open(path, .{ .read = false, .write = true })) |f| {
            fs.close(f);
            return;
        } else |_| thread.sleep(time.Duration.from_ms(50));
    }
}

test "链接前给正被跑着的程序让路（Windows）：没人跑着的不动；跑着的改名让开、原来的名字能写；不跑了的旧文件下次删掉" {
    if (builtin.os != .windows) return;
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(a, "basalt-make-way-test");
    defer tmp.deinit();
    const exe = tmp.file(al, "prog.exe");
    const dir = io.path.parent(exe);
    // 拿系统里现成的、能跑一会儿的程序当“正在跑的程序”
    const windir = (process.env_var(al, "SystemRoot") catch null) ?? "C:\\Windows";
    try io.write_file(fs, exe, try io.read_file(fs, al, fmt.alloc_print(al, $"{windir}\\System32\\ping.exe")));
    settle(exe);
    make_way(al, exe); // 没人跑着：不动
    try #expect(io.exists(fs, exe) and old_files(al, dir) == 0);
    make_way(al, tmp.file(al, "none.exe")); // 还没有这个文件：没事
    var child = try process.spawn(fs, .{
        .argv = &.{ exe, "-n", "60", "127.0.0.1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore
    });
    var reaped = false;
    defer {
        if (!reaped) {
            child.kill(fs);
            _ = child.wait(fs);
        }
    }
    for _ in [0..100) { // 跑着：改名让开（别的程序短暂占着时改不了名：再试）
        make_way(al, exe);
        if (!io.exists(fs, exe)) break;
        thread.sleep(time.Duration.from_ms(50));
    }
    try #expect(!io.exists(fs, exe) and old_files(al, dir) == 1);
    try io.write_file(fs, exe, "the new program"); // 原来的名字空出来了
    settle(exe);
    make_way(al, exe); // 旧的还在跑：删不掉，留着；新的没人跑，不动
    try #expect(io.exists(fs, exe) and old_files(al, dir) == 1);
    child.kill(fs);
    _ = child.wait(fs);
    reaped = true;
    for _ in [0..200) { // 进程刚结束，文件可能还要一会儿才放开
        make_way(al, exe);
        if (old_files(al, dir) == 0) break;
        thread.sleep(time.Duration.from_ms(50));
    }
    try #expect(old_files(al, dir) == 0 and io.exists(fs, exe));
}
