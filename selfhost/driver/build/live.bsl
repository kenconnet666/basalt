//*
留着接着用的构建（增量编译，用户 2026-12-21 定做；build.md 第 4.3 节）：常驻进程和热重载会话里，一次构建做完，查好的整个程序
（World）和每个模块的目标文件都不放。下一次同样的构建：

1. 看读过的文件变没变（load.Stamps）。只动了函数体的，在原来的 World 上只重查那几个函数（front/sema/update.bsl）；
   动了声明、多了少了文件、改了包的配置，放掉重来——和原来一样从头编。
2. 哪些模块要重新生成（stale_units）：改了的文件里的函数生成在哪些模块、体里贴了它的代码的函数生成在哪些模块、
   要生成的函数和全局变量和上次不一样的模块。别的直接用上次的目标文件，连 IR 都不出。
3. 链接。

留着的和从头编的只差一样：别的模块的调试信息里，改了的文件里声明的类型的行号还是上次的（函数、变量、语句的都对）。
BASALT_LIVE_VERIFY=1：没重新生成的模块也重出一遍 IR，和上次的对不上就报出来（basalt dump live 和下面的测试用）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.hash;
import std.core.time;
import std.core.collections.{RawList};
import std.io;
import std.io.process;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.parser;
import basalt.front.hir;
import basalt.front.checker.{World};
import basalt.platform.target as platform;
import std.core.c;
import basalt.front.load;
import basalt.front.update;
import std.core.testing;
import std.thread;
import std.thread.sync;

pub var enabled: bool = false; // 常驻进程、热重载会话设上：别的进程编一次就退出，留着没用

/// 调用方知道从上次构建到现在只有这几个文件可能变了（热重载的会话一直监视着）：跟上磁盘时只看它们，不把每个模块、
/// 每个文件夹都查一遍。不知道就是 null（常驻进程的构建）。只在那一次 build 的前后设上、放掉
pub var only: ?[]const []const u8 = null;

const max_kept = 2; // 每份几百 MB（selfhost）：留最近用过的两份
const max_edits = 200; // 换下来的树、HIR 都留在 arena 里：攒多了从头来一遍

const Kept = struct {
    key: []const u8,
    b: Builder,
    stamps: load.Stamps = .{},
    edits: u32 = 0,
    used: u64 = 0,

    fn destroy(self: *Kept) void {
        const a = self.b.a;
        self.b.deinit();
        mem.free(a, self.key);
        mem.destroy(a, self);
    }

    // 跟上磁盘上的改动；跟不上给 false（这份就不能再用了）
    fn follow(self: *Kept) bool {
        var tmp = mem.Arena.init(self.b.a);
        defer tmp.deinit();
        const w = &self.b.w;
        for x in w.embedded.items {
            if (x.failed) return self.stamps.lost("it couldn't be used the last time: ", x.path);
            const now: ?[]const u8 = if (x.gpu.len != 0) self.b.gpu_module(x.path, x.gpu, tmp.allocator(), false)
                else load.read_source(tmp.allocator(), x.path) catch null;
            if (now == null or now != x.data) return self.stamps.lost("changed: ", x.path);
        }
        const wide = w.wide_div_needed;
        self.stamps.only = only;
        defer self.stamps.only = null;
        return self.stamps.follow(tmp.allocator(), &self.b.p, |unit, text| => self.edit(unit, text))
            and wide == w.wide_div_needed;
    }

    fn edit(self: *Kept, unit: u32, text: []const u8) bool {
        if (self.edits >= max_edits) return false;
        self.edits += 1;
        const al = self.b.al();
        const own = mem.dupe(al, u8, text);
        var diags = Diags{ .a = al };
        defer diags.deinit();
        const fresh = parser.parse(al, own, &diags);
        if (load.needs_more(&self.b.p, unit as usize, own, &fresh)) return false;
        if (!update.edit(&self.b.w, unit, own, &fresh) or self.b.w.doubtful) return false;
        self.b.p.replace_parse_diags(unit, &diags);
        self.b.texts.changed(unit);
        return true;
    }
};

// 正编着的不在里面（take 拿走，编完 put 放回来）：几个线程各编各的，同一份不会两个人用着。动它要拿着锁——没锁的时候两个构建
// 同时放回去，同一份会被放掉两次，堆就坏了（测试是并行跑的：偶发的退出码 116 查了几天，2026-12-28 抓到）
var kept: RawList(*Kept) = .{};
var kept_lock: sync.Mutex = .{};

// 上一次各步用了多久（dump live 报）：跟上磁盘、定输出、生成、链接
var laps: [4]u64 = #zero([4]u64);
var lap_at: time.Instant = undefined;

pub fn lap(i: usize) void {
    if (!enabled) return;
    laps[i] = lap_at.elapsed().ms();
    lap_at = time.Instant.now();
}

// 要每次从头走一遍的不留：要生成过程的（备注、插桩的计数、转储）、另有目标的（GPU、只出目标文件）
pub fn fits(o: *const Options) bool {
    return enabled
        and o.on_checked == null
        and o.fuzz == null
        and !o.emit_llvm
        and !o.coverage
        and !o.pgo_gen
        and o.pgo_use.len == 0 and
        !o.remarks
        and !o.compile_only
        and o.objects_to.len == 0
        and !o.time_trace
        and !o.dump_ir
        and !o.o2_again
        and !o.target.is_gpu()
        and o.target.os != .webgpu;
}

pub fn build(a: mem.Allocator, input: []const u8, opts: Options) Result {
    const gpa = mem.c_allocator(); // 比一次请求活得长
    lap_at = time.Instant.now();
    const key = key_of(gpa, input, &opts);
    var k = take(key);
    if (k) |x| {
        x.b.opts = owned(x.b.al(), opts);
        if (!x.follow()) {
            const told = process.env_var(x.b.al(), "BASALT_LIVE") catch null;
            if (told != null and told == "why") io.eprintln($"live: from the start again: {x.stamps.why}");
            x.destroy();
            k = null;
        }
    }
    if (k == null) {
        const x = mem.create(gpa, Kept);
        x.* = .{
            .key = mem.dupe(gpa, u8, key),
            .b = .{
                .a = gpa,
                .input = "",
                .opts,
                .arena = mem.Arena.init(gpa),
                .p = load.Program.init(gpa),
                .reader = undefined,
                .live = true
            }
        };
        x.b.input = mem.dupe(x.b.al(), u8, input);
        x.b.opts = owned(x.b.al(), opts);
        const at = time.unix() * 1_000_000_000;
        if (!x.b.start()) {
            x.destroy();
            mem.free(gpa, key);
            return .{ .ok = false };
        }
        x.stamps = load.Stamps.take(x.b.al(), &x.b.p, at);
        k = x;
    }
    mem.free(gpa, key);
    const x = k;
    lap(0);
    if (!x.b.report()) { // 有错的也留着：改好了接着用
        put(x);
        return .{ .ok = false };
    }
    if (opts.check_only) {
        put(x);
        return .{ .ok = true };
    }
    const r = x.b.produce(a) ?? {
        x.destroy();
        return build(a, input, opts); // 上次的目标文件被清理掉了
    };
    put(x);
    return r;
}

fn take(key: []const u8) ?*Kept {
    var held = kept_lock.lock();
    defer held.deinit();
    for x, i in kept.items, [0..) {
        if (x.key == key) return kept.swap_remove(i);
    }
    return null;
}

fn put(x: *Kept) void {
    x.used = time.Instant.now().ns;
    if (keep(x)) |old| old.destroy(); // 几百 MB，放掉要一会儿：不拿着锁
}

// 放进去；多出来的那份（最久没用的）拿出来给调的人放掉
fn keep(x: *Kept) ?*Kept {
    var held = kept_lock.lock();
    defer held.deinit();
    kept.push(mem.c_allocator(), x);
    if (kept.items.len <= max_kept) return null;
    var oldest: usize = 0;
    for y, i in kept.items, [0..) {
        if (y.used < kept.items[oldest].used) oldest = i;
    }
    return kept.swap_remove(oldest);
}

// 同样的构建：在哪跑的、编什么、影响找 std、包和工具链的环境变量，和除了下面这些以外的每个选项（新加的选项自动算进去）。
// 整个构建没变的记录（fresh.bsl）也用它当键的一部分
pub fn key_of(a: mem.Allocator, input: []const u8, o: *const Options) []const u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var parts: RawList([]const u8) = .{};
    defer parts.deinit(al);
    parts.append_slice(al, &.{ process.cwd(al) catch "", input });
    for v in ([_][]const u8{
        "BASALT_HOME", "BASALT_STD", "BASALT_CACHE", "BASALT_TOOLCHAIN_DIR", "BASALT_PKGS_DIR", "BASALT_LIB",
        "BASALT_WASI_SYSROOT"
    }) {
        parts.push(al, (process.env_var(al, v) catch null) ?? "");
    }
    for f in #fields(Options) {
        if (comptime f.name != "quiet"
                and f.name != "json_diags"
                and f.name != "hints"
                and f.name != "deny_warnings"
                and f.name != "jobs"
                and f.name != "output"
                and f.name != "patch"
                and f.name != "base_exe"
                and f.name != "again") {
            if (comptime f.type == bool) {
                parts.push(al, if (#field(o.*, f.name)) "1" else "0");
            } else if (comptime f.type == []const u8) {
                parts.push(al, #field(o.*, f.name));
            } else if (comptime f.type == u8 or f.type == u32) {
                parts.push(al, fmt.alloc_print(al, $"{#field(o.*, f.name)}"));
            } else if (comptime f.type == platform.Target) {
                parts.push(al, c.span(#field(o.*, f.name).triple()));
            }
        }
    }
    return mem.dupe(a, u8, parts.items.join(al, "\n"));
}

// 选项里的文字归请求的 arena：拷一份
fn owned(al: mem.Allocator, o: Options) Options {
    var x = o;
    for f in #fields(Options) {
        if (comptime f.type == []const u8) #field(x, f.name) = mem.dupe(al, u8, #field(o, f.name));
    }
    return x;
}

// ---------------------------------------------------------------- 哪些模块要重新生成

// 在 b.made 里把要重新生成的清成 null。第一次（made 是空的）只记下现在的样子
pub fn stale_units(b: *Builder) void {
    const al = b.al();
    const w = &b.w;
    const shapes = shapes_of(al, w);
    const was = b.shapes;
    b.shapes = shapes;
    if (b.opts.on_module != null and b.opts.patch.len == 0) b.made = &.{}; // 热重载的启动版：每个模块都要记指纹
    if (b.made.len == 0) {
        w.moved.clear();
        return;
    }
    for *m, i in b.made, [0..) {
        if (shapes[i] != was[i]) m.* = null;
    }
    for u in b.opts.again { b.made[u as usize] = null; }
    if (w.moved.len() != 0 and b.p.tests) b.made[0] = null; // 入口模块的测试表里记着每个测试的行号
    for f in w.functions.items {
        if (w.moved.contains(f.unit)) b.made[hir.emit_unit(f) as usize] = null;
    }
    var it = w.moved.iter();
    while (it.next()) |u| {
        b.made[u as usize] = null;
        const list = w.foreign.get_ptr(u) ?? continue;
        for f in list.items { b.made[hir.emit_unit(f) as usize] = null; }
    }
    w.moved.clear();
    if (b.opts.patch.len != 0) { // 补丁里只放这次重新生成的
        for *m in b.made { if (m.* != null) m.* = ""; }
    }
}

// 每个模块要生成的东西的样子：函数（重查过的体是新的地址）、全局变量、要不要给别的模块看见；错误名全程序一起编号
fn shapes_of(al: mem.Allocator, w: *const World) []u64 {
    const out = mem.alloc(al, u64, w.prog.units.items.len);
    var names: u64 = 0;
    const list = w.numbered_errors(al);
    for n in list { names = hash.rapidhash(n, names); }
    for *x in out { x.* = names; }
    const add: Fn(u32, u64) void = |unit, v| => {
        const slot = &out[unit as usize];
        slot.* = #rotl(slot.* ^ v, 29) *% 0x9e3779b97f4a7c15;
    };
    for f in w.functions.items {
        const flags: u64 = (if (f.used_outside) 1
            else 0) as u64 | (if (f.body_pending) 2 else 0) as u64 | (if (f.comptime_only) 4
            else 0) as u64 | (if (f.made and f.used) 8 else 0) as u64;
        const unit = hir.emit_unit(f);
        add(unit, #int_from_ptr(f));
        add(unit, if (f.body) |x| #int_from_ptr(x) else 0);
        add(unit, flags | f.versions.items.len << 4);
    }
    for g in w.globals.items {
        add(g.unit, #int_from_ptr(g));
        add(g.unit, if (g.init) |x| #int_from_ptr(x) else 0);
        add(g.unit, if (g.used_outside) 1 else 0);
    }
    return out;
}

// BASALT_LIVE_VERIFY：该重新生成的一个都没漏掉吗。没清掉的模块也重出一遍（目标文件按内容起名），名字应该和上次的一样
pub fn verifying(b: *Builder) bool {
    const asked = (process.env_var(b.al(), "BASALT_LIVE_VERIFY") catch null) ?? "0"; // 0 和没设一样：dump live 拿它只看用时
    return b.live and b.plain and b.made.len != 0 and (checking or asked != "0");
}

var checking = false;
var missed: usize = 0; // 核对出来漏掉的模块（测试、dump live 看）
var made_again: usize = 0; // 上一次重新生成了几个

pub fn verify(b: *Builder, results: []const ?[]const u8) void {
    var fresh: usize = 0;
    for m, i in b.made, [0..) {
        if (m == null or results[i] == null) {
            fresh += 1;
        } else if (m != results[i].!) {
            missed += 1;
            io.eprintln($"live: {b.p.units.items[i].path} changed but was going to be reused ({m}, now {results[i].!})");
        }
    }
    made_again = fresh;
}

// 生成完：记下每个模块的目标文件
pub fn remember(b: *Builder, results: []const ?[]const u8) void {
    const al = b.al();
    if (b.made.len != results.len) {
        b.made = mem.alloc(al, ?[]const u8, results.len);
        for *m in b.made { m.* = null; }
    }
    for r, i in results, [0..) {
        if (b.made[i] == null and r != null) b.made[i] = mem.dupe(al, u8, r);
    }
}

// ---------------------------------------------------------------- 核对

// 留着的目标文件链出来的程序、PDB 和全部从头读一遍链的逐字节一样吗：放掉留着的，原处重链一次比
fn links_same(al: mem.Allocator, input: []const u8, opts: Options, exe: []const u8) bool {
    const fs = io.blocking();
    const pdb = fmt.alloc_print(al, $"{exe.strip_suffix(".exe") ?? exe}.pdb");
    const was = io.read_file(fs, al, exe) catch return false;
    const was_pdb: []const u8 = io.read_file(fs, al, pdb) catch "";
    const b = &kept.items[^1].b;
    if (b.inputs) |*x| x.deinit();
    b.inputs = null;
    // 刚跑完的程序，Windows 上杀毒软件多半还开着它看：等一会儿再删（2026-12-30 全套测试里偶尔因此算成“不一样”）
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        fs.delete(exe) catch |e| {
            if (tries == 100) { io.eprintln($"can't delete {exe} to link it again: {e}"); return false; }
            thread.sleep(time.Duration.from_ms(20));
            continue;
        };
        break;
    }
    const r = build(al, input, opts);
    if (!r.ok) return false;
    const now = io.read_file(fs, al, exe) catch return false;
    const now_pdb: []const u8 = io.read_file(fs, al, pdb) catch "";
    return was == now and was_pdb == now_pdb;
}

// basalt dump live <入口> <要改的文件> [<几处>]：在 file 的函数体里一处处加一句再编，核对该重新生成的模块一个没漏，报用时。
// 会改写 file（做完改回来）：给拷出来的一份
pub fn check(a: mem.Allocator, input: []const u8, file: []const u8, limit: usize) u8 {
    enabled = true;
    const timing = (process.env_var(a, "BASALT_LIVE_VERIFY") catch null) ?? ""; // 0：不核对，只看用时
    checking = timing != "0";
    defer checking = false;
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const fs = io.blocking();
    const original = io.read_file(fs, al, file) catch |e| {
        io.eprintln($"can't read {file}: {#error_name(e)}");
        return 1;
    };
    defer io.write_file(fs, file, original) catch io.eprintln($"can't restore {file}");
    const opts = Options{ .out_dir = "basalt-out/live-check" };
    free_result(a, build(a, input, opts));
    // 一行开头是 fn / pub fn / 方法、以 { 结尾的：体从下一行开始
    var opens = RawList(usize){};
    defer opens.deinit(al);
    var at: usize = 0;
    var lines = original.lines();
    while (lines.next()) |line| {
        at += line.len + 1;
        const t = line.trim();
        if ((t.starts_with("fn ") or t.starts_with("pub fn ")) and t.ends_with("{") and !t.contains(") type {"))
            opens.push(al, at);
    }
    const step = #max(1, opens.items.len / #max(1, limit));
    var i: usize = 0;
    var steps: usize = 0;
    var failed: usize = 0;
    var differ: usize = 0; // 链出来和从头链的不一样
    var whole: usize = 0;
    while (i < opens.items.len) : (i += step) {
        const cut = opens.items[i];
        io.write_file(
            fs, file, fmt.alloc_print(al, $"{original[0..cut]}    if (#black_box(false)) #trap();\n\n{original[cut..]}")
        ) catch return 1;
        const before = kept.items[^1].edits;
        const t0 = time.Instant.now();
        const r = build(a, input, opts);
        const ms = t0.elapsed().ms();
        defer free_result(a, r);
        steps += 1;
        if (!r.ok) failed += 1;
        const regenerated = made_again;
        if (checking and r.ok and !links_same(al, input, opts, r.exe)) differ += 1;
        const again = kept.items[^1].edits <= before;
        if (again) whole += 1;
        io.println($"edit {steps}: {ms} ms, {if (again) "built from scratch" else if (checking) fmt.alloc_print(al, $"{regenerated} modules regenerated") else fmt.alloc_print(al, $"catch up {laps[0]}, plan {laps[1]}, generate {laps[2]}, link {laps[3]}")}");
    }
    io.println($"{file}: {steps} edits, {whole} from scratch, {failed} failed to build, {missed} modules missed, {differ} linked differently");
    return if (failed == 0 and missed == 0 and differ == 0) 0 else 1;
}

@tag(.serial) // 打开全局的 enabled、数全局的 made_again、看 kept 的最后一份：别的测试同时在编就混进来了
test "留着的构建：改函数体只重新生成用到的模块，程序和从头编的一样；改声明、有错再改好都接得上" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    const was = enabled;
    enabled = true;
    checking = true;
    missed = 0;
    defer {
        enabled = was;
        checking = false;
    }
    const dir = fmt.alloc_print(a, $"basalt-out/live-test-{time.Instant.now().ns}");
    try fs.make_path(dir);
    defer fs.delete_tree(a, dir) catch {};
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{
            "area.bsl",
            "import std.io;\nimport std.core.fmt;\n\npub fn area(w: i32, h: i32) i32 {\n    return w * h;\n}\n\npub fn twice(T: type, x: T) T {\n    return x + x;\n}\n\n// 贴进调用的地方\npub fn say(text: fmt.Interp) void {\n    io.println(text);\n}\n"
        },
        .{ "names.bsl", "pub fn name() []const u8 {\n    return \"box\";\n}\n" },
        .{
            "main.bsl",
            "import .area;\nimport .names;\n\npub fn main() void {\n    area.say($\"{names.name()} {area.area(3, 4)} {area.twice(i32, 5)}\");\n}\n"
        },
    };
    for f in files { try io.write_file(fs, io.path.join(a, dir, f[0]), f[1]); }
    const main_file = io.path.join(a, dir, "main.bsl");
    const Step = struct { file: []const u8, old: []const u8, new: []const u8, want: []const u8, at_most: usize = 1000 };
    const steps = [_]Step{
        .{ .file = "area.bsl", .old = "", .new = "", .want = "box 12 10\n" },
        .{ .file = "names.bsl", .old = "\"box\"", .new = "\"crate\"", .want = "crate 12 10\n", .at_most = 1 },
        .{
            .file = "area.bsl",
            .old = "return w * h;",
            .new = "const x = w * h;\n\n    return x + 1;",
            .want = "crate 13 10\n",
            .at_most = 2
        }, // 后面的 say 平移了，main 里贴着它
        .{ .file = "area.bsl", .old = "return x + x;", .new = "return x * 3;", .want = "crate 13 15\n" }, // 泛型的实例
        .{ .file = "names.bsl", .old = "\"crate\"", .new = "missing", .want = "" }, // 编不过
        .{ .file = "names.bsl", .old = "return missing;", .new = "return \"bag\";", .want = "bag 13 15\n" },
        .{
            .file = "names.bsl",
            .old = "pub fn name()",
            .new = "pub fn other() void {}\n\npub fn name()",
            .want = "bag 13 15\n"
        }, // 动了声明：从头编
        .{
            .file = "main.bsl",
            .old = "area.area(3, 4)",
            .new = "area.area(5, 4)",
            .want = "bag 21 15\n",
            .at_most = 1
        },
        // lambda 写错了再改对：带错的那一份不能留着生成；改几次也只有一份
        .{
            .file = "main.bsl",
            .old = "    area.say(",
            .new = "    const seven = 7;\n    const big: Fn(i32) i32 = |x| => if (x > 3 and x.nope > 1) x else seven;\n    if (big(9) != 9) return;\n    area.say(",
            .want = ""
        },
        .{ .file = "main.bsl", .old = "x.nope > 1", .new = "x < 20", .want = "bag 21 15\n", .at_most = 1 },
        .{ .file = "main.bsl", .old = "x < 20", .new = "x < 30", .want = "bag 21 15\n", .at_most = 1 },
        // 错在泛型的实例里：调它的地方改对了，那个实例没人用了，它的错不能还留着（换一个数：和前面哪一步一字不差时用的是那时的目标文件）
        .{ .file = "main.bsl", .old = "area.twice(i32, 5)", .new = "area.twice([]const u8, \"5\")", .want = "" },
        .{
            .file = "main.bsl",
            .old = "area.twice([]const u8, \"5\")",
            .new = "area.twice(i32, 6)",
            .want = "bag 21 18\n"
        },
    };
    for s in steps {
        const path = io.path.join(a, dir, s.file);
        const text = try io.read_file(fs, a, path);
        const at = text.index_of(s.old).!;
        try io.write_file(fs, path, fmt.alloc_print(a, $"{text[0..at]}{s.new}{text[at + s.old.len ..]}"));
        made_again = 0;
        const r = build(testing.allocator(), main_file, .{ .out_dir = io.path.join(a, dir, "out"), .quiet = true });
        defer free_result(testing.allocator(), r);
        try #expect(r.ok == (s.want.len != 0));
        if (!r.ok) continue;
        var got = try process.run(fs, a, .{ .argv = &.{r.exe} });
        defer got.deinit(a);
        try #expect(got.stdout == s.want);
        try #expect(made_again <= s.at_most);
        try #expect(links_same(a, main_file, .{ .out_dir = io.path.join(a, dir, "out"), .quiet = true }, r.exe));
    }
    try #expect(missed == 0);
    var lambdas: usize = 0;
    for f in kept.items[^1].b.w.functions.items { if (f.lambda_of != null and f.unit == 0) lambdas += 1; }
    try #expect(lambdas == 1);
    while (kept.pop()) |x| x.destroy();
}

@tag(.serial) // 同上
test "留着的构建：接着编时报的警告也照包的规矩——关掉的、标准库里的不冒出来" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    const was = enabled;
    enabled = true;
    defer enabled = was;
    const dir = fmt.alloc_print(a, $"basalt-out/live-test-{time.Instant.now().ns}");
    try fs.make_path(dir);
    defer fs.delete_tree(a, dir) catch {};
    try io.write_file(
        fs, io.path.join(a, dir, "package.jsonc"), "{ \"name\": \"app\", \"warnings\": { \"style\": \"off\" } }\n"
    );
    const main_file = io.path.join(a, dir, "main.bsl");
    for body in [_][]const u8{ "n / 2", "n / 3", "n / 4" } {
        try io.write_file(fs, main_file, fmt.alloc_print(
            a,
            $"import std.io;\n\nfn part(n: u32) !u32 {{\n    return {body};\n}}\n\npub fn main() !void {{\n    io.println($\"{{try part(12)}}\");\n}}\n"
        ));
        const r = build(testing.allocator(), main_file, .{ .out_dir = io.path.join(a, dir, "out"), .quiet = true });
        defer free_result(testing.allocator(), r);
        try #expect(r.ok and kept.items[^1].b.w.diags.items.len == 0);
    }
    while (kept.pop()) |x| x.destroy();
}

@tag(.serial) // 同上
test "留着的构建：嵌进来的文件和计算核没变就接着用，变了、后来才有的都看得出" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    const was = enabled;
    enabled = true;
    defer enabled = was;
    const dir = fmt.alloc_print(a, $"basalt-out/live-embed-{time.Instant.now().ns}");
    try fs.make_path(io.path.join(a, dir, "kernels"));
    defer fs.delete_tree(a, dir) catch {};
    const kernel = "import std.gpu;\n\n@kernel(64)\npub fn scale(out: gpu.RwBuffer(u32)) void {\n    const i = gpu.global_id().x;\n    out[i] = out[i] * 2;\n}\n";
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }\n" },
        .{ "kernels/package.jsonc", "{ \"name\": \"kernels\", \"target\": \"spirv-vulkan\" }\n" },
        .{ "kernels/scale.bsl", kernel }, .{ "note.txt", "one" },
        .{
            "main.bsl",
            "import std.io;\n\nconst note = #embed_file(\"note.txt\");\nconst scale = #gpu_module(\"kernels/scale.bsl\");\n\npub fn main() void {\n    io.println($\"{note} {scale.len != 0} 1\");\n}\n"
        },
    };
    for f in files { try io.write_file(fs, io.path.join(a, dir, f[0]), f[1]); }
    // file 写成 text（null 是删掉）以后再编：打什么（空的是编不过）、是不是接着上一次的
    const Step = struct { file: []const u8, text: ?[]const u8, want: []const u8, on: bool };
    const main_text = files[4][1];
    const steps = [_]Step{
        .{ .file = "main.bsl", .text = main_text, .want = "one true 1\n", .on = false },
        .{ .file = "main.bsl", .text = main_text.replace(a, " 1\\\"", " 2\\\""), .want = "one true 1\n", .on = true },
        .{ .file = "main.bsl", .text = main_text.replace(a, "} 1", "} 2"), .want = "one true 2\n", .on = true },
        .{ .file = "kernels/scale.bsl", .text = kernel.replace(a, "* 2", "* 3"), .want = "one true 2\n", .on = false },
        .{ .file = "main.bsl", .text = main_text.replace(a, "} 1", "} 3"), .want = "one true 3\n", .on = true },
        .{ .file = "note.txt", .text = "two", .want = "two true 3\n", .on = false },
        .{ .file = "note.txt", .text = null, .want = "", .on = false },
        .{ .file = "note.txt", .text = "back", .want = "back true 3\n", .on = false },
        .{ .file = "kernels/scale.bsl", .text = "pub fn main() void { nope(); }\n", .want = "", .on = false },
        .{ .file = "kernels/scale.bsl", .text = kernel, .want = "back true 3\n", .on = false },
    };
    for s in steps {
        const path = io.path.join(a, dir, s.file);
        if (s.text) |t| try io.write_file(fs, path, t) else try fs.delete(path);
        for x in kept.items { x.edits = 100; } // 做个记号：从头来的是 0
        const r = build(
            testing.allocator(),
            io.path.join(a, dir, "main.bsl"),
            .{ .out_dir = io.path.join(a, dir, "out"), .quiet = true }
        );
        defer free_result(testing.allocator(), r);
        try #expect(r.ok == (s.want.len != 0));
        if (!r.ok) continue;
        try #expect((kept.items[^1].edits >= 100) == s.on);
        var got = try process.run(fs, a, .{ .argv = &.{r.exe} });
        defer got.deinit(a);
        try #expect(got.stdout == s.want);
    }
    while (kept.pop()) |x| x.destroy();
}

@tag(.serial) // 借用全局的那张表
test "留着的构建：几个线程一起拿、一起放，一份只在一个人手里，多出来的只放掉一次" {
    const gpa = mem.c_allocator();
    const go: *fn (usize) void = |seed| => {
        for i in [0..400) {
            var name: [16]u8 = undefined;
            const key = fmt.buf_print(&name, $"race-{(seed * 7 + i) % 4}") catch return;
            const x = take(key) ?? made(key);
            x.edits += 1; // 别人也拿着的话，这里和下面会乱
            put(x);
        }
    };
    var ts: [4]thread.Thread(void) = undefined;
    for *t, i in &ts, [0..) { t.* = try thread.spawn(gpa, .{}, go, .{i}); }
    for *t in &ts { t.join(); }
    try #expect(kept.items.len <= max_kept);
    while (kept.pop()) |x| x.destroy();
}

test fn made(key: []const u8) *Kept {
    const gpa = mem.c_allocator();
    const x = mem.create(gpa, Kept);
    x.* = .{ .key = mem.dupe(gpa, u8, key), .b = .{
        .a = gpa,
        .input = "",
        .opts = .{},
        .arena = mem.Arena.init(gpa),
        .p = load.Program.init(gpa),
        .reader = undefined,
        .live = true
    } };
    return x;
}
