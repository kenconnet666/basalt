//*
整个构建没变（build.md 第 4.3 节最外面的一层，2026-12-24）：一次构建编成了，把读过的每个文件、列过的每个文件夹、包的配置、
嵌进来的文件现在的样子各记一行（load.Stamps.record），连同产物写在 <缓存>/fresh/<键>；下次同样的构建先比这些——都没变、产物也还是
那一个，直接交回上次的产物：不装模块、不检查、不载 LLVM。

量过（界面库带语言服务的演示窗口，约 450 个模块，不带常驻进程）：没改再编 6 秒——“用上次的目标文件”的快路（cache.bsl 的清单）走上了，
但那之前装模块 0.9 秒、检查 4.4 秒每次都要做。常驻进程里查好的程序留着（live.bsl），不走这里。

保守的地方（自己定的：宁可多编一遍，不交回过时的产物）：
- 要过程的（钩子、备注、转储、计时）、插桩的、热重载的、只做一半的构建不记（usable）；
- 打过诊断的把打出来的字也记着，走快路时原样再打一遍（警告每次编都该看到）；--quiet 的没写成字，不记；
- 包里的 C / C++：每个目标文件读过的文件（clang 列的，连系统头文件）缓存里本来就有清单（cache.bsl 的 .deps），记一行指过去、按内容比
  （C 清单 哈希：构建每次重写的生成的头文件内容一样就不算变）；C 头文件的模块读过的头文件（cinterop 的 Reader.read）各记一行；
- 有文件是刚改的（修改时间离开始读的时刻太近，分不出读完以后又改没改）这次不记：改完马上编的那一次不留记录，再编一次才留；
- 键里有：在哪跑的、编什么、每个选项、找 std 和工具链的环境变量（live.key_of）、-o、编译器自己（路径、大小、修改时间）、工具链；
- #gpu_module 的计算核是另一次构建：它自己留记录，宿主的记录里写一行指过去（S 路径），比的时候连它一起比；
- 入口往上每一层的 package.jsonc、basalt.workspace.jsonc 也记（没有的记成没有）：多出来一个，根包、工作区就换了。
没盖住的（和链接的戳一样）：-l 链进来的系统库换了内容。BASALT_FRESH=0 不走这条快路；BASALT_FRESH=why 把“为什么没留记录、记录里哪一行
对不上”打在标准错误（"fresh: …"）。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.hash;
import std.core.json;
import std.core.collections.{List};
import std.io;
import std.io.process;
import basalt.front.load;
import ..colors;

const version = "basalt fresh 3";

/// 这种构建记不记
pub fn usable(o: *const Options) bool {
    return !o.check_only
        and o.on_checked == null
        and o.on_module == null
        and o.fuzz == null
        and o.cancel == null
        and !o.emit_llvm
        and !o.comptime_profile
        and !o.coverage
        and !o.pgo_gen
        and o.pgo_use.len == 0
        and !o.hot
        and o.patch.len == 0
        and o.again.len == 0
        and !o.remarks
        and !o.compile_only
        and o.objects_to.len == 0
        and !o.time_trace
        and !o.dump_ir
        and !o.o2_again
        and o.target.os != .webgpu;
}

/// 记录放在哪（名字是同样的构建的键）；null：这种构建不记
pub fn place(al: mem.Allocator, input: []const u8, o: *const Options) ?[]const u8 {
    if (!usable(o)) return null;
    if (process.env_var(al, "BASALT_FRESH") catch null) |v| { if (v == "0") return null; }
    var h = hash.Blake3.init();
    const parts = [_][]const u8{
        version, live.key_of(al, input, o), o.output, if (o.hints) "hints" else "",
        if (o.json_diags) "json" else "", if (colors.on()) "colors" else "", // 记着的诊断是照这两样写的
        (process.exe_path(al) catch null) ?? "?", compiler_stamp(al), toolchain_stamp(al)
    };
    for x in parts {
        h.update(x);
        h.update("\x00");
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    var name = List(u8).init(al);
    for byte in d { name.append_slice(fmt.alloc_print(al, $"{byte:02x}")); }
    const root = if (o.cache_dir.len != 0) o.cache_dir else fmt.alloc_print(al, $"{o.out_dir}/cache");
    return fmt.alloc_print(al, $"{root}/fresh/{name.to_owned_slice()}");
}

// BASALT_FRESH=why：说出为什么
fn why(al: mem.Allocator, what: []const u8, detail: []const u8) void {
    const v = (process.env_var(al, "BASALT_FRESH") catch null) ?? return;
    if (v == "why") io.eprintln($"fresh: {what}{detail}");
}

/// 上次编成的：产物在哪、那时打出来的诊断
pub const Old = struct { exe: []const u8, told: []const Told = &.{} };

/// 记录还对得上（每一行的文件、文件夹都没变，产物还是那一个）
pub fn still(al: mem.Allocator, record: []const u8) ?Old {
    return still_within(al, record, 0);
}

fn still_within(al: mem.Allocator, record: []const u8, depth: u32) ?Old {
    if (depth > 4) return null; // 计算核里不再套计算核：只会有一层
    const text = io.read_file(io.blocking(), al, record) catch {
        why(al, "no record ", record);
        return null;
    };
    var it = text.lines();
    if ((it.next() ?? return null) != version) return null;
    var out = Old{ .exe = it.next() ?? return null };
    if (out.exe.len == 0) return null;
    var seen = SeenFiles.init(); // 包里的 C / C++ 读过的头文件大多是同一批
    defer seen.deinit();
    var whole = false; // 最后一行是 end：写到一半断电留下的不认
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line == "end") {
            whole = true;
            continue;
        }
        if (whole) return null;
        if (line.starts_with("W ")) { // 那时打出来的诊断；计算核自己的在它那次构建里打，不留记录
            if (depth != 0) return null;
            out.told = json.parse([]const Told, al, line[2..]) catch return null;
            continue;
        }
        var same = false;
        if (line.starts_with("S ")) {
            same = still_within(al, line[2..], depth + 1) != null;
        } else if (line.starts_with("C ")) { // C 清单 那时读过的文件合起来的哈希
            const cut = line.last_index_of(" ") ?? return null;
            if (cut < 2) return null;
            if (old_deps(al, line[2..cut], &seen)) |now| same = now == line[cut + 1 ..];
        } else {
            same = load.line_same(al, line);
        }
        if (!same) {
            why(al, "changed: ", line);
            return null;
        }
    }
    return if (whole) out else null;
}

/// 编成了：留记录（不该留的——有诊断没打的、有文件刚改过的——把旧的删掉）。read_at：开始装模块以前的时刻（Unix 纳秒）
pub fn save(b: *Builder, record: []const u8, exe: []const u8, read_at: i64) void {
    const al = b.al();
    const fs = io.blocking();
    const text = recorded(b, exe, read_at) ?? {
        fs.delete(record) catch {};
        return;
    };
    fs.make_path(io.path.parent(record)) catch {};
    io.write_atomic(fs, al, record, text) catch {};
    prune_cache(al, io.path.parent(record));
}

fn too_new(al: mem.Allocator, path: []const u8) ?[]const u8 {
    why(al, "not recorded: changed just before (or during) the build: ", path);
    return null;
}

fn recorded(b: *Builder, exe: []const u8, read_at: i64) ?[]const u8 {
    const al = b.al();
    const p = &b.p;
    const untold = b.said != 0 and b.opts.quiet;
    if (untold or b.unsure or p.overlay != null) {
        why(
            al, "not recorded: ",
            if (untold) "its diagnostics weren't printed" else "a part of the build keeps no record"
        );
        return null;
    }
    var out = List(u8).init(al);
    defer out.deinit();
    out.append_slice(version);
    out.push('\n');
    out.append_slice(exe);
    out.push('\n');
    if (b.told.len != 0) out.print($"W {json.to_text(al, b.told) catch return null}\n");
    const stamps = load.Stamps.take(al, p, read_at);
    if (stamps.record(al, p, &out)) |recent| return too_new(al, recent);
    // #embed_file 读进来的、计算核的入口
    for x in b.w.embedded.items { if (!load.record_file(al, &out, x.path, read_at)) return too_new(al, x.path); }
    for file in ([_][]const u8{ p.overrides_file, p.ws_overrides_file, p.app.icon }) {
        if (file.len != 0 and !load.record_file(al, &out, file, read_at)) return too_new(al, file);
    }
    // 入口往上每一层：根包、工作区是这样往上找出来的（load/packages.bsl）
    var dir: []const u8 = io.path.absolute(al, b.input) catch return null;
    while (true) {
        const up = io.path.parent(dir);
        if (up.len == 0 or up == dir) break;
        dir = up;
        for name in ([_][]const u8{ "package.jsonc", "basalt.workspace.jsonc" }) {
            if (!load.record_file(al, &out, io.path.join(al, dir, name), read_at)) return too_new(al, dir);
        }
    }
    // C 头文件的模块读过的头文件
    for header in b.reader.read.items {
        if (!load.record_file(al, &out, header, read_at)) return too_new(al, header);
    }
    // 包里的 C / C++ 的目标文件（<键>-<读过的文件的哈希>.o）：指到它的清单；没有清单的（不是 clang 编的）不留记录
    const c_dir = c_cache_dir(al, b.cache_root);
    var asked = SeenFiles.init();
    defer asked.deinit();
    for obj in b.objs.items {
        if (!obj.starts_with(c_dir)) continue;
        const name = io.path.file_name(obj);
        const cut = name.index_of_byte('-') ?? return null;
        if (!name.ends_with(".o") or cut + 3 > name.len) return null;
        const list = fmt.alloc_print(al, $"{c_dir}/{name[0..cut]}.deps");
        const found = name[cut + 1 .. name.len - 2];
        if ((old_deps(al, list, &asked) ?? return null) != found) return null;
        out.append_slice(fmt.alloc_print(al, $"C {list} {found}\n"));
    }
    for sub in b.subs.items {
        out.append_slice("S ");
        out.append_slice(sub);
        out.push('\n');
    }
    if (!io.exists(io.blocking(), exe)) { // 记了的话，以后每次都说“没变”，产物一直没有
        why(al, "not recorded: the program isn't there: ", exe);
        return null;
    }
    _ = load.record_file(al, &out, exe, null); // 产物：被删了、被别的构建盖掉了就不算
    // 一起链出来的单删了也要补回来（2027-01-02：清掉 .pdb 再编说“没变”，分析器里全是地址）
    for path in linked_beside(al, exe) { _ = load.record_file(al, &out, path, null); }
    if (b.opts.library != .none)
        _ = load.record_file(al, &out, io.path.sibling(al, exe, fmt.alloc_print(al, $"{library_stem(exe)}.h")), null);
    out.append_slice("end\n");
    return out.to_owned_slice();
}

// ---------------------------------------------------------------- 测试
import std.core.testing;
import std.core.time;
import basalt.platform.toolchain;
import .index.{build_alone};

test fn run_built(a: mem.Allocator, al: mem.Allocator, input: []const u8, opts: Options) ![]const u8 {
    // 不经 build：同一个进程里别的测试会把“留着接着用”打开（live.enabled），那条路不留记录
    const r = build_alone(a, input, opts);
    defer free_result(a, r);
    if (!r.ok) return error.build_failed;
    var res = try process.run(io.blocking(), al, .{ .argv = &.{r.exe}, .stdout = .pipe, .stderr = .pipe });
    defer res.deinit(al);
    return mem.dupe(al, u8, res.stdout);
}

test "整个构建没变：留了记录，再编不装模块、不生成，直接交回上次的产物；改了源码就照常编，刚改完的那次不留记录" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    if (toolchain.compiler_dir(al) == null) return; // 不经 basalt 跑时没有工具链
    var tmp = try io.TempDir.create(a, "basalt-fresh-test");
    defer tmp.deinit();
    var fs = io.blocking();
    const main_path = tmp.file(al, "main.bsl");
    try io.write_file(fs, main_path, "import std.io;\n\npub fn main() void {\n    io.print(\"one\");\n}\n");
    const opts = Options{ .out_dir = tmp.file(al, "out"), .quiet = true };
    // 输出目录先建好：在源码的文件夹里新建它会动那个文件夹的修改时间（真的项目里，第一次构建因此不留记录，第二次才留）
    try fs.make_path(opts.out_dir);
    const written = #max((try fs.stat(main_path)).modified_ns, (try fs.stat(tmp.path)).modified_ns);
    if (written % 1_000_000_000 == 0) return; // 时间只到秒的文件系统：要等两秒以上才留记录，这里不测
    const record = place(al, main_path, &opts).!;
    // 刚写的文件编了不留记录（stamps.bsl 的测试盯着）：等到秒数翻过去再编
    while (time.unix() * 1_000_000_000 - 100_000_000 <= written) {
        fs.sleep(.from_ms(50)) catch {};
    }
    try #expect((try run_built(a, al, main_path, opts)) == "one");
    const first = still(al, record) ?? return error.no_record;
    if (comptime builtin.os == .windows) { // 单删了调试信息：不算没变，再编补回来
        const pdb = fmt.alloc_print(al, $"{io.path.parent(first.exe)}/{io.path.stem(first.exe)}.pdb");
        try fs.delete(pdb);
        try #expect(still(al, record) == null);
        try #expect((try run_built(a, al, main_path, opts)) == "one" and io.exists(fs, pdb));
    }
    // 目标文件都删掉：走快路的话用不着它们，也不会再生成
    const objs = tmp.file(al, "out/obj");
    try fs.delete_tree(al, objs);
    try #expect((try run_built(a, al, main_path, opts)) == "one" and !io.exists(fs, objs));
    // 有警告的也留：没改再编不生成，打出来的那几条原样记着
    try io.write_file(
        fs, main_path, "import std.io;\n\nfn idle() void {}\n\npub fn main() void {\n    io.print(\"one\");\n}\n"
    );
    const again = (try fs.stat(main_path)).modified_ns;
    while (time.unix() * 1_000_000_000 - 100_000_000 <= again) {
        fs.sleep(.from_ms(50)) catch {};
    }
    var loud = opts;
    loud.quiet = false;
    var heard = Heard{};
    defer heard.deinit(a);
    loud.heard = &heard;
    _ = heard.first(
        a, main_path, 19, "S126",
        "nothing uses 'idle', and only this file can see it: delete it, or write 'pub' if other files should"
    );
    try #expect((try run_built(a, al, main_path, loud)) == "one");
    const old = still(al, record) ?? return error.no_record;
    try #expect(old.told.len == 1 and old.told[0].code == "S126" and old.told[0].text.contains("warning[S126]"));
    // 改了源码：照常编出新的（这次文件是刚改的，多半不留记录；留不留看时刻，不在这里断言）
    try io.write_file(fs, main_path, "import std.io;\n\npub fn main() void {\n    io.print(\"two!\");\n}\n");
    try #expect((try run_built(a, al, main_path, opts)) == "two!" and io.exists(fs, objs));
}
