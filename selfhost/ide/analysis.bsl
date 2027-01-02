//*
给编辑器和代理的分析：把一个文件当入口装整个程序、
按测试构建查一遍（test / bench / fuzz 块也查），顺手记 LSP 的索引（sema/code_index.bsl）；没存盘的文件由 Session 给。
查完的 Analysis 只读，几个请求并发查同一份；位置按协商的编码换算（std.lsp 的 Encoding）。

    // Session.init(a) 创建会话，set_file 更新未保存的文本，analyze 得到本次分析。
    // diagnostics 读取结果后调用 an.destroy()，整个会话结束时再调用 s.deinit()。

编译器出了 bug（越界、断言）时整个进程停下（自己定的：basalt 没有跨栈帧的恢复；以后按需要放到子进程里分析）。
*//

import std.core.mem;
import std.core.fmt;
import std.heap;
import std.io;
import std.core.collections.{List, HashMap, RawList};
import std.core.text.{LineIndex, line_starts};
import std.lsp;
import std.lsp.{Encoding, Text};
import basalt.cinterop.reader as c_reader_mod;
import basalt.front.load;
import basalt.front.glimpse;
import .c_home;
import .completion.{Dotted};
import .importing.{Outlines};
import basalt.front.types;
import basalt.front.checker.{World, Span, Diag, check_world};
import basalt.front.code_index.{CodeIndex, Probe};
import basalt.driver.build;
import basalt.syntax.ast;
import basalt.syntax.parser;
import basalt.syntax.lexer.{Diags};
import basalt.platform.target as platform;

import std.lsp.protocol;
import std.thread.sync;
import std.core.time;
import basalt.front.update;
import std.core.testing;

// 编辑器里打开着的文件（没存盘的那份）；分析从它读，没有的从磁盘读
pub const Session = struct {
    a: mem.Allocator,
    overlay: HashMap([]const u8, []u8) = .{}, // 文件的键（load.file_key）→ 文字
    // 代数：编辑器里的文字真的变了（set_file 的新旧不一样）、磁盘上的变了（disk_changed、invalidate）就加一。
    // 同一代里查出的分析对它装进来的每个文件都一样：打开同一个包里的别的文件可以直接用（Analysis.covers）
    generation: u64 = 0,
    touched: HashMap([]const u8, u64) = .{}, // 文件的键 → 它最后一次变是哪一代
    swept: u64 = 0, // 最后一次“磁盘上变了、不知道是哪个”是哪一代
    // 各份分析共用的解析结果（share_parses 打开；单独分配：会话按值传，分析拿着它的地址）。
    // 只给会话比它的分析活得长的用（LSP 服务端）：分析放掉时还借的条目，会话先没了就是用放掉的内存
    parses: ?*load.SharedParses = null,
    outlines: Outlines, // 没读进来的文件里有哪些 pub 的名字（补全给还没 import 的）
    dotted: Dotted, // 哪些成员别的文件也用（补全排先后）

    pub fn init(a: mem.Allocator) Session {
        return .{ .a, .outlines = .{ .a }, .dotted = .{ .a } };
    }

    // 之后的分析共用解析结果（几份分析不再各解析一遍 std）
    pub fn share_parses(self: *Session) void {
        if (self.parses != null) return;
        const sp = mem.create(self.a, load.SharedParses);
        sp.* = load.SharedParses.init(self.a);
        self.parses = sp;
    }

    // 共用解析结果时：分析都放掉以后才调
    pub fn deinit(self: *Session) void {
        if (self.parses) |sp| {
            sp.deinit();
            mem.destroy(self.a, sp);
        }
        var it = self.overlay.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value);
        }
        self.overlay.deinit(self.a);
        var ti = self.touched.iter();
        while (ti.next()) |e| mem.free(self.a, e.key);
        self.touched.deinit(self.a);
        self.outlines.deinit();
        self.dotted.deinit();
    }

    // path 的文字换成 text（null 是回到磁盘上的）
    pub fn set_file(self: *Session, path: []const u8, text: ?[]const u8) void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const key = io.path.absolute(arena.allocator(), path).!;
        if (self.overlay.get(key)) |cur| {
            if (text) |t| {
                if (cur == t) return; // 一样的文字（打开一个没改过的文件）：不算变
            }
        }
        if (!same_as_before(self, key, text)) self.touch(key);
        if (self.overlay.remove_entry(key)) |old| {
            mem.free(self.a, old.key);
            mem.free(self.a, old.value);
        }
        const t = text ?? return;
        const k = mem.dupe(self.a, u8, key);
        const v = mem.dupe(self.a, u8, t);
        self.overlay.put(self.a, k, v);
    }

    // 分析看到的这个文件会不会变：原来是编辑器里的文字（overlay）就比它，原来读的磁盘就比磁盘上的（打开 / 关掉一个没改过的文件都不算变）
    fn same_as_before(self: *Session, key: []const u8, text: ?[]const u8) bool {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const before: []const u8 = if (self.overlay.get(key)) |cur| cur
            else (io.read_file(io.blocking(), arena.allocator(), key) catch return false);
        const after: []const u8 = if (text) |t| t
            else (io.read_file(io.blocking(), arena.allocator(), key) catch return false);
        return before == after;
    }

    // 磁盘上的文件变了、不知道是哪些：以前的分析都不能再用
    pub fn invalidate(self: *Session) void {
        self.generation += 1;
        self.swept = self.generation;
        self.outlines.stale();
    }

    // 磁盘上变了的是这一个（没在编辑器里开着的）
    pub fn disk_changed(self: *Session, path: []const u8) void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        self.touch(io.path.absolute(arena.allocator(), path).!);
        self.outlines.stale();
    }

    fn touch(self: *Session, key: []const u8) void {
        self.generation += 1;
        if (self.touched.get_ptr(key)) |at| at.* = self.generation
        else self.touched.put(self.a, mem.dupe(self.a, u8, key), self.generation);
    }

    // 从第 since 代起，除了 path 自己别的文件都没变过：那时查的分析对 path 还能用——在它上面换上现在的文字就行
    pub fn others_same(self: *const Session, path: []const u8, since: u64) bool {
        if (self.generation == since) return true;
        if (self.swept > since) return false;
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const key = io.path.absolute(arena.allocator(), path).!;
        var it = self.touched.iter();
        while (it.next()) |e| { if (e.value > since and e.key != key) return false; }
        return true;
    }

    // 把 path 当入口查一遍（没存盘的照 overlay）；结果归调用的人（release 放掉）
    // 同 analyze，另外记下读过的文件的样子：以后能 refresh
    pub fn analyze_live(self: *Session, path: []const u8) *Analysis {
        const at = time.unix() * 1_000_000_000;
        const an = self.analyze(path);
        if (an.loaded) an.stamps = load.Stamps.take(an.arena.allocator(), &an.prog, at);
        return an;
    }

    pub fn analyze(self: *Session, path: []const u8) *Analysis {
        var job = self.begin(path);
        defer job.deinit();
        return job.run();
    }

    // 一次分析要的东西：入口、这一刻没存盘的文字（拷一份）和代数。拿着会话的锁调 begin、放了锁再 job.run：
    // 查的时候不占着会话，几份分析能同时查（同 gopls 每次编辑的 Snapshot、typescript-go 的 overlay 快照）
    pub fn begin(self: *Session, path: []const u8) Job {
        var job = Job{
            .a = self.a,
            .path = mem.dupe(self.a, u8, path),
            .generation = self.generation,
            .parses = self.parses
        };
        var it = self.overlay.iter();
        while (it.next()) |e| (job.overlay.put(self.a, mem.dupe(self.a, u8, e.key), mem.dupe(self.a, u8, e.value)));
        return job;
    }

    // 补全：path 的文字换成 text（光标处的名字换成了探针）再查一遍，探针记下那里能写的名字（不记索引）
    pub fn probe(self: *Session, path: []const u8, text: []const u8, p: *Probe) *Analysis {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const al = arena.allocator();
        var ov: HashMap([]const u8, []u8) = .{}; // 借着 overlay 的文字，只换 path 的
        defer ov.deinit(al);
        var it = self.overlay.iter();
        while (it.next()) |e| (ov.put(al, e.key, e.value));
        ov.put(al, io.path.absolute(al, path).!, mem.dupe(al, u8, text));
        p.stop_at_hit = true;
        defer p.stop_at_hit = false;
        return Analysis.run(self.a, path, &ov, p, self.parses, null, false);
    }
};

// Session.begin 给的：不拿锁就能跑的一次分析
pub const Job = struct {
    a: mem.Allocator,
    path: []u8,
    generation: u64,
    parses: ?*load.SharedParses,
    cancel: ?*const bool = null, // 别的线程置上时这份分析尽早停下（结果的 cancelled 是真：别用）
    entry_only: bool = false, // 只查入口文件和它用到的（Analysis.entry_only）
    overlay: HashMap([]const u8, []u8) = .{},

    pub fn run(self: *Job) *Analysis {
        const an = Analysis.run(self.a, self.path, &self.overlay, null, self.parses, self.cancel, self.entry_only);
        an.generation = self.generation;
        return an;
    }

    pub fn deinit(self: *Job) void {
        var it = self.overlay.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            mem.free(self.a, e.value);
        }
        self.overlay.deinit(self.a);
        mem.free(self.a, self.path);
    }
};

// 两份文字不一样的地方都在一个顶层声明里：给它在新文字里从哪到哪；不然是整篇
pub fn changed_part(u: *const load.Unit, text: []const u8) [2]u32 {
    var a: usize = 0;
    const most = #min(u.text.len, text.len);
    while (a < most and u.text[a] == text[a]) a += 1;
    var z: usize = 0; // 末尾一样的有多长
    while (z < most - a and u.text[u.text.len - 1 - z] == text[text.len - 1 - z]) z += 1;
    const end = u.text.len - z;
    for d in u.module.decls {
        if (d.span.begin as usize <= a and end <= d.span.end as usize)
            return .{ d.span.begin, (d.span.end as usize + text.len - u.text.len) as u32 };
    }
    return .{ 0, text.len as u32 };
}

const max_glimpsed = 256 * 1024 * 1024; // 瞄的时候的文字也留在 arena 里：一共这么多字节就不在这份上瞄了
const max_edits = 500; // 换下来的树、HIR 都留在 arena 里：攒多了整个重查一遍

pub const Analysis = struct {
    gpa: mem.Allocator,
    arena: mem.Arena, // 下面的都从它分配（除了 prog 自己的 arena）
    prog: load.Program,
    tt: types.TypeTable,
    w: World,
    index: CodeIndex,
    reader: c_reader_mod.Reader = undefined,
    path: []const u8, // 入口（调用的人给的写法）
    loaded: bool = false,
    lines: [][]u32 = &.{}, // 每个模块每行开头的字节偏移
    generation: u64 = 0, // 查的时候 Session 是哪一代
    holders: u32 = 1, // 几处拿着它（编辑器里几个打开的文件共用一份）：release 减到 0 才放
    lock: sync.RwLock = .{}, // 查它的（悬停、跳转……）拿读锁，在上面改的（edit）拿写锁
    edits: u32 = 0, // 在这份上增量改过几次
    glimpsed: usize = 0, // 补全在这份上瞄过的文字一共多长
    stamps: load.Stamps = .{}, // 读过的文件那时的样子（refresh；要跟磁盘的才记）
    cancelled: bool = false, // 查到一半被取消了（Job.cancel）：结果不全，别装、别用
    entry_only: bool = false, // 包里别的文件只查了入口用到的那些：着色、悬停、跳转够用，诊断和引用不全

    fn run(
        gpa: mem.Allocator, path: []const u8, overlay: *const HashMap([]const u8, []u8), probe: ?*Probe,
        parses: ?*load.SharedParses, cancel: ?*const bool, entry_only: bool
    ) *Analysis {
        const self = mem.create(gpa, Analysis);
        self.* = .{
            .gpa,
            .arena = mem.Arena.init(gpa),
            .prog = load.Program.init(gpa),
            .tt = undefined,
            .w = undefined,
            .index = undefined,
            .path = "",
            .entry_only
        };
        const al = self.arena.allocator();
        self.tt = types.TypeTable.init(al);
        self.index = .{ .a = al, .heap = gpa };
        self.path = mem.dupe(al, u8, path);
        // 包写了 "target" 按它（GPU 的计算核、固件）；打开的是某个平台的变体（evented.linux.bsl）时按它的标签，
        // 是在这个目标上被变体盖住的默认那份（Windows 上的 roots_system.bsl）时换一个用它的目标
        const base = load.package_target(al, path) ?? platform.host;
        const target = load.target_of_file(al, path, base);
        self.reader = build.c_reader(al, target, "");
        const p = &self.prog;
        p.tests = true; // test / bench / fuzz 块也查
        p.entry_only = entry_only;
        p.std_near_entry = true; // 查工作树里的文件用那份工作树的 std
        p.target = target;
        p.overlay = overlay;
        p.shared = parses;
        p.c_headers = self.reader.headers();
        p.fetcher = packages.fetcher();
        self.w = .{
            .a = al,
            .prog = p,
            .types = &self.tt,
            .opts = .{ .tests = true, .index = if (probe == null) &self.index else null, .probe, .target, .cancel }
        };
        self.loaded = p.load(self.path); // 装模块记着入口的写法（disk）：给它分析自己的那份
        p.overlay = null; // overlay 归 Session：之后不再读
        if (self.loaded) {
            self.w.setup();
            if (probe) |pr| pr.unit = self.unit_of(al, path); // 先查探针所在的文件
            check_world(&self.w);
            self.cancelled = self.w.cancelled();
            if (!self.cancelled) self.w.settle_diags();
            self.w.opts.cancel = null; // 标记是调用的人的，做完就没了
        }
        self.lines = mem.alloc(al, []u32, p.units.items.len);
        for u, i in p.units.items, [0..) { self.lines[i] = line_starts(al, u.text); }
        return self;
    }

    // path 的文字换成 text、别的文件没变：只动了函数体时在这份上只重查变了的几个函数（front/sema/update.bsl），给 true；
    // 给 false 的要整个重查（这份没动过，照旧能用）。cancel 同 Job.cancel：停在半路的 cancelled 是真，别再用。
    // 拿着写锁做：正在查这份的请求先做完
    pub fn edit(self: *Analysis, path: []const u8, text: []const u8, cancel: ?*const bool) bool {
        var g = self.lock.write();
        defer g.deinit();
        var tmp = mem.Arena.init(self.gpa);
        defer tmp.deinit();
        if (!self.loaded or self.cancelled or self.edits >= max_edits) return false;
        const unit = self.unit_of(tmp.allocator(), path) ?? return false;
        const al = self.arena.allocator();
        const own = mem.dupe(al, u8, text);
        var diags = Diags{ .a = tmp.allocator() };
        defer diags.deinit();
        const fresh = parser.parse(al, own, &diags);
        if (load.needs_more(&self.prog, unit, own, &fresh)) return false;
        self.w.opts.cancel = cancel;
        defer self.w.opts.cancel = null; // 标记是调用的人的，做完就没了
        if (!update.edit(&self.w, unit, own, &fresh)) return false;
        self.edits += 1;
        self.cancelled = self.w.cancelled();
        self.lines[unit] = line_starts(al, own);
        self.prog.replace_parse_diags(unit, &diags);
        return true;
    }

    // 补全：text 是 path 现在的文字、光标处的名字换成了探针（在 at）。只查探针所在的那一小段（front/sema/glimpse.bsl），这份不变；
    // 写锁由调的人拿着。false 是没探到
    pub fn glimpse(self: *Analysis, path: []const u8, text: []const u8, at: u32, p: *Probe) bool {
        if (!self.loaded or self.cancelled or self.glimpsed >= max_glimpsed) return false;
        var tmp = mem.Arena.init(self.gpa);
        defer tmp.deinit();
        const unit = self.unit_of(tmp.allocator(), path) ?? return false;
        const al = self.arena.allocator(); // 造出来的类型会指着树：和分析一样长
        const own = mem.dupe(al, u8, text);
        const part = changed_part(&self.prog.units.items[unit], own);
        var diags = Diags{ .a = tmp.allocator() };
        defer diags.deinit();
        const fresh = parser.parse_part(al, own, part[0], part[1], &diags);
        if (load.needs_more(&self.prog, unit, own[part[0]..part[1]], &fresh)) return false;
        self.glimpsed += text.len;
        self.w.opts.probe = p;
        defer self.w.opts.probe = null;
        return glimpse.probe(&self.w, unit, own, fresh.decls, at);
    }

    // 跟上磁盘上的改动（MCP：两次调用之间代理改了文件）：没变、或者只动了函数体的就地改好，给 true；要整个重查的给 false。
    // 根包自己带 C 头文件的每次整个重查
    pub fn refresh(self: *Analysis) bool {
        if (!self.loaded or self.cancelled) return false;
        var tmp = mem.Arena.init(self.gpa);
        defer tmp.deinit();
        return self.stamps.follow(
            tmp.allocator(),
            &self.prog,
            |unit, text| => self.edit(self.prog.disk.items[unit as usize], text, null)
        ) and !self.w.doubtful;
    }

    // 同一代里打开 path 时能不能直接用这份：path 在这份分析里、是打开的包的（不是依赖包）、按同一个目标查的
    pub fn covers(self: *const Analysis, tmp: mem.Allocator, path: []const u8) bool {
        if (!self.loaded or self.entry_only) return false;
        const u = self.unit_of(tmp, path) ?? return false;
        if (self.prog.units.items[u].lazy) return false;
        const base = load.package_target(tmp, path) ?? platform.host;
        return load.target_of_file(tmp, path, base).eql(self.prog.target);
    }

    // 多一处拿着（共用给别的打开的文件）
    pub fn retain(self: *Analysis) void {
        _ = #atomic_rmw(&self.holders, .add, 1, .acq_rel);
    }

    // 少一处拿着，没人拿了放掉
    pub fn release(self: *Analysis) void {
        if (#atomic_rmw(&self.holders, .sub, 1, .acq_rel) == 1) self.destroy();
    }

    pub fn destroy(self: *Analysis) void {
        const gpa = self.gpa;
        self.index.deinit();
        self.tt.deinit();
        self.prog.deinit();
        self.arena.deinit();
        mem.destroy(gpa, self);
    }

    pub fn unit_count(self: *const Analysis) u32 {
        return self.prog.units.items.len as u32;
    }

    pub fn text_of(self: *const Analysis, unit: u32) Text {
        return .{ .bytes = self.prog.units.items[unit].text, .lines = self.lines[unit] };
    }

    // 同一份行表按编译器的写法：行、列从 1 数，列按码点
    pub fn lines_of(self: *const Analysis, unit: u32) LineIndex {
        return .{ .text = self.prog.units.items[unit].text, .starts = self.lines[unit] };
    }

    // 模块的路径（照入口的写法拼的：诊断按它分文件，编辑器给的 URI 换回来的路径和它一样写）
    pub fn path_of(self: *const Analysis, unit: u32) []const u8 {
        return self.prog.disk.items[unit];
    }

    // path 是分析里的哪个模块（按文件的键比，写法不同也认）
    pub fn unit_of(self: *const Analysis, tmp: mem.Allocator, path: []const u8) ?u32 {
        const key = io.path.absolute(tmp, path).!;
        for u, i in self.prog.units.items, [0..) {
            if (u.key == key) return i as u32;
        }
        return null;
    }

    pub fn position(self: *const Analysis, unit: u32, offset: u32, enc: Encoding) protocol.Position {
        return self.text_of(unit).position_of(offset, enc);
    }

    pub fn range(self: *const Analysis, s: Span, enc: Encoding) protocol.Range {
        const t = self.text_of(s.unit);
        return .{ .start = t.position_of(s.begin, enc), .end = t.position_of(s.end, enc) };
    }

    pub fn offset(self: *const Analysis, unit: u32, pos: protocol.Position, enc: Encoding) u32 {
        return self.text_of(unit).offset_of(pos, enc) as u32;
    }

    pub fn location(self: *const Analysis, a: mem.Allocator, s: Span, enc: Encoding) !protocol.Location {
        if (self.prog.units.items[s.unit].is_c) if (self.in_header(a, s)) |x| {
            const at = protocol.Position{ .line = x.line, .character = x.column };
            const wide = (s.end - s.begin) as u32;
            return .{
                .uri = try lsp.path_to_uri(a, x.path),
                .range = .{ .start = at, .end = .{ .line = at.line, .character = at.character + wide } }
            };
        };
        return .{ .uri = try lsp.path_to_uri(a, self.path_of(s.unit)), .range = self.range(s, enc) };
    }

    // C 模块里的一个声明在哪个头文件的哪一行；@link_name("…") 写着它在 C 里的名字，没写的把去掉的前缀补回来试
    fn in_header(self: *const Analysis, a: mem.Allocator, s: Span) ?c_home.Spot {
        const u = &self.prog.units.items[s.unit];
        const name = self.span_text(s);
        if (name.len == 0) return null;
        var arena = mem.Arena.init(a);
        defer arena.deinit();
        const t = arena.allocator();
        var names = List([]const u8).init(t);
        const line = u.text[0 .. s.begin as usize];
        const from = if (line.last_index_of("\n")) |k| k + 1 else 0;
        if (line[from..].strip_prefix("@link_name(\"")) |rest| names.push(rest.before("\""));
        for p in u.c_prefixes { names.push(fmt.alloc_print(t, $"{p}{name}")); }
        names.push(name);
        for tag in [_][]const u8{ "struct_", "union_" } { if (name.strip_prefix(tag)) |x| names.push(x); }
        const spot = c_home.find(t, u.c_headers, names.items) ?? return null;
        return .{ .path = mem.dupe(a, u8, spot.path), .line = spot.line, .column = spot.column };
    }

    // 没有位置的（内建的、编译器造的声明）是空的
    pub fn span_text(self: *const Analysis, s: Span) []const u8 {
        if (!self.known(s)) return "";
        const t = self.prog.units.items[s.unit].text;
        return t[#min(s.begin as usize, t.len)..#min(s.end as usize, t.len)];
    }

    pub fn known(self: *const Analysis, s: Span) bool {
        return s.unit < self.prog.units.items.len;
    }
};

// ---------------------------------------------------------------- 诊断

// 一个文件的诊断（分析里的每个文件都有，没诊断的 items 是空的）
pub const FileDiagnostics = struct {
    path: []const u8,
    items: RawList(protocol.Diagnostic) = .{},
};

// 按文件分好的诊断：装模块时的（语法错、import 找不到）和检查的；从 a 分配
pub fn diagnostics(an: *const Analysis, @arena a: mem.Allocator, enc: Encoding) ![]FileDiagnostics {
    var files = List(FileDiagnostics).init(a);
    for u in [0..an.unit_count()) { (files.push(.{ .path = an.path_of(u as u32) })); } // C 头文件翻出来的模块没有路径（是空的）：不发
    for d in an.prog.diags.items {
        const unit = unit_by_display(an, d.file);
        if (unit != null) {
            files.items[unit].items.push(a, .{
                .range = an.range(.{ .unit = unit, .begin = d.begin, .end = d.end }, enc),
                .severity = .error_,
                .code = .{ .string = d.code },
                .source = "basalt",
                .message = .{ .string = d.message }
            });
        } else { // 不是模块的文件（package.jsonc）：从磁盘读来换算位置
            const text = io.read_file(io.blocking(), a, d.file) catch "";
            const t = Text.init(a, text);
            var at: ?usize = null;
            for f, i in files.items, [0..) {
                if (f.path == d.file) at = i;
            }
            var i: usize = undefined;
            if (at) |existing| i = existing else {
                files.push(.{ .path = d.file });
                i = files.items.len - 1;
            }
            files.items[i].items.push(a, .{
                .range = .{ .start = t.position_of(d.begin, enc), .end = t.position_of(d.end, enc) },
                .severity = .error_,
                .code = .{ .string = d.code },
                .source = "basalt",
                .message = .{ .string = d.message }
            });
        }
    }
    for *d in an.w.diags.items {
        if (d.severity == .note or !an.known(d.span)) continue;
        files.items[d.span.unit].items.push(a, try diagnostic(an, a, d, enc));
    }
    return files.to_owned_slice();
}

// 检查的一条诊断 → LSP 的（附注成 relatedInformation）
pub fn diagnostic(an: *const Analysis, @arena a: mem.Allocator, d: *const Diag, enc: Encoding) !protocol.Diagnostic {
    var related = List(protocol.DiagnosticRelatedInformation).init(a);
    for n in d.notes.items {
        if (!an.known(n.span)) continue;
        related.push(.{ .location = try an.location(a, n.span, enc), .message = n.message });
    }
    return .{
        .range = an.range(d.span, enc),
        .severity = switch (d.severity) {
            .error_ => .error_,
            .warning => .warning,
            .hint => .hint,
            .note => .information,
        },
        .code = if (d.code.len == 0) null else .{ .string = d.code },
        .source = "basalt",
        .message = .{ .string = d.message },
        .tags = tags_of(d.code),
        .related_information = if (related.items.len == 0) null else related.to_owned_slice(),
    };
}

const faded = [_]protocol.DiagnosticTag{ .unnecessary };
const struck = [_]protocol.DiagnosticTag{ .deprecated };

// 编辑器照它画：没用的灰掉、废弃的划一道
fn tags_of(code: []const u8) ?[]const protocol.DiagnosticTag {
    if (code in .{ "S102", "S103", "S104", "S126" }) return faded[0..];
    return if (code == "S105") struck[0..] else null;
}

fn unit_by_display(an: *const Analysis, file: []const u8) ?u32 {
    for u, i in an.prog.units.items, [0..) {
        if (u.path == file) return i as u32;
    }
    return null;
}

// ---------------------------------------------------------------- 优化备注

/// 拿来编整个程序的入口：这个文件自己有 main 就是它，没有、包里有 main.bsl 的是那个；都没有（库）是 null，编它的测试
pub fn program_of(an: *const Analysis, a: mem.Allocator) ?[]const u8 {
    if (an.prog.units.items.len == 0) return null;
    const entry = &an.prog.units.items[0];
    // 抄一份：拿着它的是后台收备注的线程，an 随时会被新的一份换掉、放了（以前直接给 an.path，接着敲几个字语言服务就倒了。2027-01-02 修）
    for d in entry.module.decls { if (d.data is .fn_decl f and f.name == "main") return an.path.dupe(a); }
    const package = &an.prog.packages.items[entry.package];
    if (package.implicit) return null;
    const main = io.path.join(a, package.dir, "main.bsl");
    _ = io.blocking().stat(main) catch return null;
    return main;
}

// path 的程序按 release 档编一遍（tests：它是库，编它的测试；只出目标文件、不链接；产物放在临时目录，不碰项目的 basalt-out），
// 用户自己的包里的优化备注（做了的、没做的内联、向量化、展开）按文件分好，位置在 .bsl。只用一个线程生成：它在后台跑，别抢编辑器和
// 重新检查的核；cancel 置上就停（结果是空的）
pub fn remark_diagnostics(
    a: mem.Allocator, path: []const u8, tests: bool, enc: Encoding, cancel: *const bool
) []FileDiagnostics {
    const tmp = process.temp_dir(a) catch "/tmp";
    const gpa = heap.gpa(); // 生成的几个线程同时从它分配：要线程安全的（a 多半是请求的 arena）
    const r = build.build(gpa, path, .{
        .release = true,
        .tests,
        .compile_only = true,
        .remarks = true,
        .quiet = true,
        .jobs = 1,
        .cancel,
        .out_dir = io.path.join(a, tmp, "basalt-lsp")
    });
    defer build.free_result(gpa, r);
    if (!r.ok) return &.{};
    var files: RawList(FileDiagnostics) = .{};
    var texts = List(Text).init(a); // 和 files 一一对应
    defer texts.deinit();
    for x in r.remarks {
        const say = x.plain(a) ?? continue;
        var at: ?usize = null;
        for f, i in files.items, [0..) {
            if (f.path == x.file) at = i;
        }
        var i: usize = undefined;
        if (at) |existing| i = existing else {
            const text = io.read_file(io.blocking(), a, x.file) catch continue;
            files.push(a, .{ .path = mem.dupe(a, u8, x.file) });
            texts.push(Text.init(a, text));
            i = files.items.len - 1;
        }
        const t = texts.items[i];
        if (x.line == 0 or x.line > t.lines.len) continue;
        var off = t.lines[x.line - 1] as usize;
        var col: u32 = 1;
        while (col < x.col and off < t.bytes.len and t.bytes[off] != '\n') : (col += 1) { // 列按码点数
            off += 1;
            while (off < t.bytes.len and (t.bytes[off] & 0xC0) == 0x80) off += 1;
        }
        const pos = t.position_of(off, enc);
        // 同一处只说一句（泛型的几个实例、内联进几处的各报一遍，宽度可能不一样）
        if (files.items[i].items.items.last()) |before| {
            if (before.range.start.line == pos.line and before.range.start.character == pos.character) continue;
        }
        files.items[i].items.push(a, .{
            .range = .{ .start = pos, .end = pos },
            .severity = .hint,
            .source = "basalt optimizer",
            .code = .{ .string = mem.dupe(a, u8, x.pass) },
            .message = .{ .string = say }
        });
    }
    return files.to_owned_slice(a);
}

import std.io.process;
import basalt.pkg.packages;

test "共用解析结果：同一个会话的两份分析借同一份语法树、改了的文件换新的；置上取消标记的分析标成 cancelled" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-shared-parses-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    try io.write_file(io.blocking(), path, "pub fn add(x: i32) i32 {\n    return x + 1;\n}\n");
    var s = Session.init(ga);
    s.share_parses();
    defer s.deinit();
    const x = s.analyze(path);
    defer x.release();
    const y = s.analyze(path);
    defer y.release();
    const u = x.unit_of(a, path).!;
    try #expect(x.prog.units.items[u].text.ptr == y.prog.units.items[y.unit_of(a, path).!].text.ptr);
    s.set_file(path, "pub fn add(x: i32) i32 {\n    return x + 2;\n}\n");
    const z = s.analyze(path);
    defer z.release();
    try #expect(z.prog.units.items[z.unit_of(a, path).!].text.ptr != x.prog.units.items[u].text.ptr);
    var job = s.begin(path);
    defer job.deinit();
    const stop = true;
    job.cancel = &stop;
    const c = job.run();
    defer c.release();
    try #expect(c.cancelled);
}

test "共用的语法树查完一个字不变：链式查询改写在自己拷的那份上，上一份分析放掉以后下一份照样查" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-shared-tree-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text = #embed_file("../../tests/cases/run/query_sql_source.bsl");
    try io.write_file(io.blocking(), path, text);
    try io.blocking().make_path(tmp.file(a, "_modules")); // 它 import 旁边的文件
    try io.write_file(
        io.blocking(), tmp.file(a, "_modules/sql_fns.bsl"), #embed_file("../../tests/cases/run/_modules/sql_fns.bsl")
    );
    var s = Session.init(ga);
    s.share_parses();
    defer s.deinit();
    var diags = Diags{ .a };
    defer diags.deinit();
    const fresh = parser.parse(a, text, &diags);
    var want: RawList(u8) = .{};
    defer want.deinit(a);
    ast.dump(a, &want, &fresh);
    for _ in [0..2) {
        const an = s.analyze(path);
        defer an.release();
        try #expect(an.w.errors == 0);
        var got: RawList(u8) = .{};
        defer got.deinit(a);
        ast.dump(a, &got, &an.prog.units.items[an.unit_of(a, path).!].module);
        try #expect(got.items == want.items);
    }
}

test "剪掉的分支里试查：别处的声明第一次解析到也照样查，局部类型的不留，真用到的泛型实例还会查" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-trial-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    // 数组的长度在收声明时就要算：len 的体（和里面剪掉的分支）比 box.bsl 的声明先查
    try io.write_file(io.blocking(), path,
        \\import .box.{Box, half};
        \\pub const Row = struct { cells: [comptime len()]u8 = undefined };
        \\fn len() usize {
        \\    if (comptime false) {
        \\        const Local = struct {
        \\            fn bad() i32 { return "x"; }
        \\        };
        \\        _ = Local.bad();
        \\        _ = Box{};
        \\        _ = half(1.5 as f32);
        \\    }
        \\    return 4;
        \\}
        \\pub fn use() f32 { return half(2 as f32); }
    );
    const box = tmp.file(a, "box.bsl");
    const text =
        \\pub const Box = struct {
        \\    w: i32 = 0,
        \\    pub fn twice(self: *const Box) i32 { return self.w * 2; }
        \\};
        \\pub fn half(x: $T) T { return x + "half"; }
    ;
    try io.write_file(io.blocking(), box, text);
    var s = Session.init(ga);
    defer s.deinit();
    const an = s.analyze(path);
    defer an.release();
    try #expect(an.w.errors == 1);
    try #expect(an.span_text(an.w.diags.items[0].span) == "+");
    const u = an.unit_of(a, box).!;
    const at = text.index_of("self.w").! as u32;
    var found = false;
    for r in an.index.refs.items { found = found or (r.use.unit == u and r.use.begin == at); }
    try #expect(found);
}

test "增量检查：体外只动空白和注释也走得通、位置跟着挪；当值传过的函数改了不冒假错误；体外动了记号的给 false" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-incremental-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text =
        \\const Box = struct {
        \\    w: i32,
        \\    fn twice(self: *const Box) i32 { return self.w * 2; }
        \\};
        \\fn ask(f: Fn(*const Box) i32, b: *const Box) i32 { return f(b); }
        \\pub fn use(b: *const Box) i32 { return ask(Box.twice, b); }
    ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, text); // 编辑器里开着的：语法树单独一份
    const an = s.analyze(path);
    defer an.release();
    const u = an.unit_of(a, path).!;
    const lands: Fn([]const u8) bool = |now| => {
        const at = now.index_of("Box.twice").! as u32 + 4;
        const decl = now.index_of("twice(").! as u32;
        for r in an.index.refs.items {
            if (r.use.unit == u and r.use.begin == at) return r.decl.begin == decl;
        }
        return false;
    };
    const spaced = fmt.alloc_print(
        a, $"// 说明\n\n{text[0..text.index_of("fn ask").!]}\n// 问一下\nfn  ask{text[text.index_of("(f:").!..]}"
    );
    try #expect(an.edit(path, spaced, null));
    try #expect(an.w.diags.items.len == 0 and lands(spaced));
    const changed = fmt.alloc_print(
        a, $"{text[0..text.index_of("self.w * 2").!]}self.w * 30{text[text.index_of("; }\n};").!..]}"
    );
    try #expect(an.edit(path, changed, null));
    try #expect(an.w.diags.items.len == 0 and lands(changed));
    const other = fmt.alloc_print(a, $"{text}\nfn more() void {{}}");
    try #expect(!an.edit(path, other, null));
}

test "没人实例化的泛型：跟类型参数无关的错也报，改了体照新的算、改好了就没了" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-unused-generic-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text =
        \\pub fn Box(T: type) type {
        \\    return struct {
        \\        items: []const T,
        \\        pub fn size(self: *const Box(T)) usize { return self.items.len; }
        \\    };
        \\}
        \\pub fn keep(x: $T) T { return x; }
    ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, text);
    const an = s.analyze(path);
    defer an.release();
    try #expect(an.w.diags.items.len == 0);
    const wrong = fmt.alloc_print(
        a, $"{text[0..text.index_of("self.items.len").!]}self.items.leng{text[text.index_of("; }\n    };").!..]}"
    );
    try #expect(an.edit(path, wrong, null));
    try #expect(an.w.diags.items.len == 1 and an.w.diags.items[0].code == "S012"); // 切片有什么跟 T 无关
    const at = text.index_of("return x").!;
    const lost = fmt.alloc_print(a, $"{text[0..at]}return y{text[at + "return x".len ..]}");
    try #expect(an.edit(path, lost, null));
    try #expect(an.w.diags.items.len == 1 and an.w.diags.items[0].code == "S001" and an.w.errors == 1);
    try #expect(an.edit(path, text, null));
    try #expect(an.w.diags.items.len == 0 and an.w.errors == 0);
}

test "增量检查：坏掉的那一句记的是新文字里的位置——从语法坏着改成别的错，照新的判断是不是连带的" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-broken-moves-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const body: Fn([]const u8) []const u8 = |x| => fmt.alloc_print(
        a, $"fn first() u32 {{ return 1; }}\npub fn main() void {{\n    {x}\n}}\n"
    );
    const broken = body("const late = = 1; // 一句很长很长的注释，坏掉的这一句比改好以后的整个文件还靠后");
    try io.write_file(io.blocking(), path, broken);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, broken);
    const an = s.analyze(path);
    defer an.release();
    try #expect(an.prog.units.items[an.unit_of(a, path).!].module.broken.len == 1);
    try #expect(an.edit(path, body("_ = late;"), null)); // 以前拿旧位置切新文字：越界，语言服务退出
    try #expect(an.w.errors == 1 and an.w.diags.items[0].code == "S001");
}

// 一份索引里根包的引用、声明写成一行行、排好：位置、指到哪、种类、别名
fn index_lines(a: mem.Allocator, an: *const Analysis) []const []const u8 {
    @allow(.deinit) // 交出去
    var out = RawList([]const u8){};
    for r in an.index.refs.items {
        const where = if (an.known(r.decl)) an.prog.disk.items[r.decl.unit] else "built in";
        out.push(a, fmt.alloc_print(
            a,
            $"ref {r.use.unit}:{r.use.begin}-{r.use.end} {where}:{r.decl.begin} {#tag_name(r.kind)} {r.alias} {r.shorthand}"
        ));
    }
    for d in an.index.decls.items {
        out.push(a, fmt.alloc_print(a, $"decl {d.name.unit}:{d.name.begin}-{d.name.end} {#tag_name(d.kind)}"));
    }
    out.items.sort_by(|x, y| => x.*.compare(y.*) < 0);
    return out.items;
}

test "增量检查：被调的函数会出的错误变了，别处按错误分支的 switch 重新核对；最后一处用 import 的那句没了就说没用到" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-incremental-errors-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text =
        \\import std.core.mem;
        \\fn load(n: u32) !u32 {
        \\    if (n > 3) return error.too_big;
        \\    return n;
        \\}
        \\pub fn shown(n: u32) u32 {
        \\    return load(n) catch |e| switch (e) { error.too_big => 0 };
        \\}
        \\pub fn copy(to: []u8, from: []const u8) void { mem.copy(to, from); }
    ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, text);
    const an = s.analyze(path);
    defer an.release();
    const said: Fn([]const u8) []const u8 = |now| => { // 接着改成 now 以后报的（代号，空格隔开）
        if (!an.edit(path, now, null)) #panic("needs a whole recheck");
        var out: []const u8 = "";
        for d in an.w.diags.items { out = fmt.alloc_print(a, $"{out}{d.code} "); }
        return out;
    };
    try #expect(an.w.diags.items.len == 0);
    try #expect(said(text.replace(a, "error.too_big;", "error.odd;")) == "S021 ");
    try #expect(said(text) == "");
    try #expect(said(text.replace(a, "    return n;", "    return if (n == 1) error.one else n;")) == "S021 ");
    try #expect(said(text.replace(a, "mem.copy(to, from);", "_ = to; _ = from;")) == "S102 ");
    try #expect(said(text) == "");
}

test "增量检查：地址隔着函数交给了 @keeps 的参数（S130）——中间那个函数改了，写着 &n 的那一处跟着报、跟着消" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-incremental-keeps-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    const text =
        \\var last: ?*const u32 = null;
        \\fn keep(@keeps p: *const u32) void { last = p; }
        \\fn pass(p: *const u32) u32 {
        \\    return p.*;
        \\}
        \\pub fn go() u32 {
        \\    const n: u32 = 3;
        \\    return pass(&n);
        \\}
    ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, text);
    const an = s.analyze(path);
    defer an.release();
    const said: Fn([]const u8) usize = |now| => {
        if (!an.edit(path, now, null)) #panic("needs a whole recheck");
        var n: usize = 0;
        for d in an.w.diags.items { if (d.code == "S130") n += 1; }
        return n;
    };
    const kept = text.replace(a, "    return p.*;", "    keep(p); return p.*;");
    try #expect(said(kept) == 1 and said(kept) == 1);
    try #expect(said(kept.replace(a, "= 3;", "= 4;")) == 1); // 改的是报着的那个函数自己
    try #expect(said(text) == 0);
}

test "增量检查：改了函数体以后的索引和整个重查的一条条一样——泛型的几个实例、贴进来的函数、别名、剪掉的分支、没人实例化的泛型、拿 #Struct 造的类型" {
    const ga = testing.allocator();
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-incremental-index-test");
    defer tmp.deinit();
    const path = tmp.file(a, "app.bsl");
    try io.write_file(
        io.blocking(), tmp.file(a, "lib.bsl"),
        "pub fn made(comptime spec: $T) type {\n    const fs = #fields(T);\n    return #Struct(&[_]#StructField{ .{ .name = fs[0].name, .type = i32 }, .{ .name = fs[1].name, .type = i32 } });\n}\npub fn apply(xs: []const i32, f: Fn(i32) i32) i32 {\n    var n: i32 = 0;\n    for x in xs { n += f(x); }\n    return n;\n}\npub fn first(xs: []const $T) T {\n    return xs[0];\n}\npub const total = apply;\n"
    );
    const text =
        \\import .lib;
        \\import .lib.first as head;
        \\const Point = struct { x: i32, y: i32 };
        \\fn pick(T: type, v: T) T {
        \\    const kept = v;
        \\    if (comptime #size_of(T) == 4) { return kept; } else { return head(&[_]T{v}); }
        \\}
        \\fn nobody(v: $T) usize { return v.len + v.size; }
        \\const Pair = lib.made(.{ .left = 1 as i32, .right = 2 as i32 });
        \\pub fn use(p: Point) i32 {
        \\    const .{ .x, .y } = p;
        \\    const pair = Pair{ .left = x, .right = y };
        \\    if (pair.left == 9) return pair.right;
        \\    const base = pick(i32, x) + pick(i64, y as i64) as i32;
        \\    return lib.total(&.{ x, y }, |v| => v + base) + lib.apply(&.{1}, |v| => v * 2);
        \\}
        \\pub fn other() i32 { return use(.{ .x = 1, .y = 2 }); }
    ;
    try io.write_file(io.blocking(), path, text);
    var s = Session.init(ga);
    defer s.deinit();
    s.set_file(path, text);
    const an = s.analyze(path);
    defer an.release();
    const swap: Fn([]const u8, []const u8, []const u8) []const u8 = |from, old, new| => from.replace(a, old, new);
    const moved = swap(text, "const kept = v;", "const spare = v;\n    const kept = spare;");
    const steps = [_][]const u8{
        moved, // 泛型的体：几个实例都重查
        swap(moved, "== 9)", "== 10)"), // 上面多了一行以后重查：造出来的类型的字段也跟着挪了
        swap(text, "v * 2)", "v * 3 + p.y)"), // 传给贴进来的函数的闭包
        swap(text, "return v.len + v.size;", "const n = v.len;\n    return n + v.size;"), // 没人实例化的泛型
        text // 改回来
    };
    for now, k in steps, [0..) {
        if (!an.edit(path, now, null)) #panic(fmt.alloc_print(a, $"step {k} needs a whole recheck"));
        var fresh = Session.init(ga);
        defer fresh.deinit();
        fresh.set_file(path, now);
        const whole = fresh.analyze(path);
        defer whole.release();
        const x = index_lines(a, an);
        const y = index_lines(a, whole);
        for i in [0..#max(x.len, y.len)) {
            const have = if (i < x.len) x[i] else "(nothing)";
            const want = if (i < y.len) y[i] else "(nothing)";
            if (have != want) #panic(fmt.alloc_print(a, $"step {k}: incremental '{have}', whole '{want}'"));
        }
    }
}

test "优化备注：有 main 的程序按程序编（原来编的是测试，一条都没有）；只说用得上的，一处一句" {
    const ga = testing.allocator();
    const lib = try process.env_var(ga, "BASALT_LIB");
    if (lib == null) return; // 不是 basalt test 起的（找不到 LLVM 的库）：跳过
    mem.free(ga, lib);
    var arena = mem.Arena.init(ga);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(ga, "basalt-remarks-test");
    defer tmp.deinit();
    const path = tmp.file(a, "sum.bsl");
    try io.write_file(
        io.blocking(), path,
        \\import std.io;
        \\@inline(.never)
        \\fn total(xs: []const f32) f32 {
        \\    var s: f32 = 0;
        \\    for x in xs { s += x; }
        \\    return s;
        \\}
        \\@inline(.never)
        \\fn scale(xs: []f32, k: f32) void {
        \\    for *x in xs { x.* *= k; }
        \\}
        \\pub fn main() void {
        \\    var xs: [1000]f32 = #splat([1000]f32, 1.5);
        \\    scale(&xs, 2);
        \\    io.println($"{total(&xs)}");
        \\}
    );
    const stop = false;
    const files = remark_diagnostics(a, path, false, .utf8, &stop);
    try #expect(files.len == 1);
    const said = files[0].items.items;
    try #expect(said.len >= 2); // 铺满那个数组的一圈有的机器上也有一条
    const on: Fn(u32) []const u8 = |line| => {
        for *d in said { if (d.range.start.line == line) return d.message.string; }
        return "";
    };
    // 求和：x86 上不放开次序就不能向量化；arm64 有按次序加的指令，直接就是“向量化了”（macOS 的 CI 上红过）
    try #expect(on(4).contains("@float_mode(.fast)") or on(4).starts_with("vectorized: "));
    try #expect(on(9).starts_with("vectorized: "));
    try #expect(remark_diagnostics(a, path, true, .utf8, &stop).len == 0); // 没有测试块：当库编什么都没有
}
