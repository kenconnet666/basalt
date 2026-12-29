//*
读文件和解析的结果：常驻进程的文件缓存、几个 Program 共用的语法树。
*//

import builtin;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;
import std.io;
import std.core.collections.{HashMap};
import std.thread;
import std.thread.sync;
import std.thread.tasks;
import basalt.syntax.lexer.{Diags};
import basalt.syntax.ast;
import basalt.syntax.parser;

// 不分 ASCII 大小写地在 list 里（不分大小写的文件系统上找文件）
pub fn contains_fold(list: []const []const u8, s: []const u8) bool {
    for x in list {
        if (ascii.eql_ignore_case(x, s)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- 程序

// 常驻进程（driver/daemon/server.bsl）设上：没变的文件不再开（Windows 上开文件要等杀毒软件扫；没改的小程序读包的 65 ms 大半卡在这里）。
// 给出去的内容归缓存，请求做完由它 sweep
pub var file_cache: ?*io.FileCache = null;

pub fn read_source(a: mem.Allocator, path: []const u8) ![]const u8 {
    if (file_cache) |fc| return fc.read(io.blocking(), path);
    if (frozen) |z| { if (z.under(path)) return z.read(path); }
    return io.read_file(io.blocking(), a, path);
}

/// 大小、修改时间；没有是 null。常驻进程里监视着的包没有变化通知就不再问（在 Windows 上问一个 0.3 ms，界面库的程序六百多个
/// 文件、C 的几百个头文件，没改动的构建一大半时间在这里，2026-12-28 剖析的）
pub fn stat(path: []const u8) ?io.Stat {
    if (file_cache) |fc| return fc.stat(io.blocking(), path) catch null;
    return io.blocking().stat(path) catch null;
}

/// 有这个文件（夹）
pub fn exists(path: []const u8) bool { return stat(path) != null; }

/// 监视 dir（连子目录）：之后没改的构建不再一个个 stat 这里的文件。不在常驻进程里什么也不做。
/// 只在 Windows 上：别的系统问一个文件一两微秒，每次现问就好，也就不用担心通知还没到（macOS 攒一小段时间才报）
pub fn watch(dir: []const u8) void {
    if (builtin.os != .windows) return;
    if (file_cache) |fc| fc.watch(io.blocking(), dir);
}

// 是文件 / 是文件夹 / 文件夹里的条目：常驻进程里经 file_cache（监视着的包里没有变化通知就不再问文件系统）
pub fn is_file(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_file(io.blocking(), path);
    if (frozen) |z| { if (z.under(path)) return z.kind(path) == .file; }
    return io.is_file(io.blocking(), path);
}

pub fn is_dir(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_dir(io.blocking(), path);
    if (frozen) |z| { if (z.under(path)) return z.kind(path) == .dir; }
    return io.is_dir(io.blocking(), path);
}

pub fn read_dir(a: mem.Allocator, dir: []const u8) []const io.DirEntry {
    if (file_cache) |fc| return fc.read_dir(io.blocking(), dir) catch &.{};
    if (frozen) |z| { if (z.under(dir)) return z.list(dir); }
    return io.blocking().read_dir(a, dir) catch &.{};
}

// test-cases 设上：几百个用例几十个一起编，每个都把标准库的两百来个文件找一遍、读一遍（2026-12-25 采样：三成时间在开、问、关文件）
pub var frozen: ?*Frozen = null;

// 一个文件夹在这个进程活着时不会变：里面读过的、问过的、列过的都记着，几个构建同时用。给出去的归它，不放
pub const Frozen = struct {
    a: mem.Allocator,
    root: []const u8, // 路径以它开头的才归这里（写法要和装模块时拼的一样）
    lock: sync.RwLock = .{},
    texts: HashMap([]const u8, []const u8) = .{},
    kinds: HashMap([]const u8, Kind) = .{},
    lists: HashMap([]const u8, []const io.DirEntry) = .{},

    const Kind = enum { none, file, dir };

    pub fn init(a: mem.Allocator, root: []const u8) Frozen {
        return .{ .a, .root };
    }

    fn under(self: *const Frozen, path: []const u8) bool {
        return path.starts_with(self.root);
    }

    fn read(self: *Frozen, path: []const u8) ![]const u8 {
        if (self.seen([]const u8, &self.texts, path)) |x| return x;
        return self.keep([]const u8, &self.texts, path, try io.read_file(io.blocking(), self.a, path));
    }

    fn kind(self: *Frozen, path: []const u8) Kind {
        if (self.seen(Kind, &self.kinds, path)) |x| return x;
        const st = io.blocking().stat(path) catch return self.keep(Kind, &self.kinds, path, .none);
        return self.keep(Kind, &self.kinds, path, if (st.is_dir) .dir else .file);
    }

    fn list(self: *Frozen, dir: []const u8) []const io.DirEntry {
        if (self.seen([]const io.DirEntry, &self.lists, dir)) |x| return x;
        return self.keep([]const io.DirEntry, &self.lists, dir, io.blocking().read_dir(self.a, dir) catch &.{});
    }

    fn seen(self: *Frozen, T: type, table: *HashMap([]const u8, T), path: []const u8) ?T {
        var g = self.lock.read();
        defer g.deinit();
        return table.get(path);
    }

    // 别的线程同时读了同一个：都留着（几个字节的事），用先放进去的
    fn keep(self: *Frozen, T: type, table: *HashMap([]const u8, T), path: []const u8, x: T) T {
        var g = self.lock.write();
        defer g.deinit();
        if (table.get(path)) |old| return old;
        table.put(self.a, mem.dupe(self.a, u8, path), x);
        return x;
    }
};

/// 命令行、常驻进程、语言服务设上：碰到一个文件夹时，里面的文件几个线程一起读、一起解析（Program.read_ahead）——
/// 冷着查一遍编译器自己，四成时间在开文件、读、解析，全在一个线程上（2026-12-26 剖析的）。
/// 一个进程里同时编很多个程序的（test-cases）不设：那边的核本来就占满了
pub var readers: ?*tasks.Pool = null;

/// 开着的不再开；线程没事做时睡着，进程结束时一起走
pub fn start_readers() void {
    if (readers != null) return;
    const n = #min(thread.cpu_count() / 2, 8);
    if (n > 1) readers = tasks.Pool.init(mem.c_allocator(), .{ .threads = n - 1 }) catch null;
}

/// 提前读好、解析好的一个文件；装它的时候拿走
pub const Ahead = struct {
    path: []const u8,
    key: []const u8,
    arena: mem.Arena, // 自己的一块：几个线程各写各的，跟着 Program 一起放
    text: []const u8 = "", // 常驻进程的文件缓存只能在一个线程上读：开工前读好放这里
    module: ast.Module = undefined,
    diags: Diags = undefined,
    entry: ?*SharedParses.Entry = null, // 借的共用的那份：语法树、报的错在它那里
    ok: bool = false, // 没读到的装的时候照常再读，由那里报
    taken: bool = false,

    pub fn run(self: *Ahead, shared: ?*SharedParses) void {
        const a = self.arena.allocator();
        if (self.text.len == 0) self.text = read_source(a, self.path) catch return;
        if (shared) |sp| {
            self.entry = sp.acquire(self.key, self.text);
        } else {
            self.text = mem.dupe(a, u8, self.text);
            self.diags = .{ .a };
            self.module = parser.parse(a, self.text, &self.diags);
        }
        self.ok = true;
    }
};

// 常驻进程设上：几次请求共用解析的结果（下面的 SharedParses）。没改的小程序读包的大头是解析 std 的几十个模块（Linux 上也要 54 ms，2026-12-13 量的）
pub var parse_cache: ?*SharedParses = null;

// 几个 Program（LSP 的几份分析、常驻进程的几次请求）共用的解析结果（同 typescript-go 的 ParseCache：按文件和内容认，引用计数）。
// 不共用的话每份都把整个 std 各解析一遍；语法树解析完是只读的（检查器另外生成 HIR，要改写的先 ast.clone），几个线程同时读没事。
// 查表、换条目拿锁，解析在锁外（几份分析同时查时不排队）；条目的文字是自己拷的一份（语法树里的名字指着它）。
// 文件改了换上新的条目，旧的等借着它的分析都放掉（refs 到 0）才放；没人借的现行条目留着给下一份分析
pub const SharedParses = struct {
    a: mem.Allocator,
    lock: sync.Mutex = .{},
    entries: HashMap([]const u8, *Entry) = .{}, // 文件的键 → 现行的那份

    pub const Entry = struct {
        arena: mem.Arena,
        text: []const u8,
        module: ast.Module,
        diags: Diags,
        refs: u32 = 1,
        current: bool = true
    };

    pub fn init(a: mem.Allocator) SharedParses {
        return .{ .a };
    }

    // 借着的分析都放掉以后调
    pub fn deinit(self: *SharedParses) void {
        var it = self.entries.iter();
        while (it.next()) |e| {
            mem.free(self.a, e.key);
            self.free_entry(e.value);
        }
        self.entries.deinit(self.a);
    }

    // key 这个文件、文字是 text 的解析结果：借一份（用完 release）
    pub fn acquire(self: *SharedParses, key: []const u8, text: []const u8) *Entry {
        if (self.borrow(key, text)) |e| return e;
        const p = mem.create(self.a, Entry);
        p.* = .{ .arena = mem.Arena.init(self.a), .text = "", .module = undefined, .diags = undefined };
        const al = p.arena.allocator();
        p.text = mem.dupe(al, u8, text);
        p.diags = Diags{ .a = al };
        p.module = parser.parse(al, p.text, &p.diags);
        var g = self.lock.lock();
        defer g.deinit();
        if (self.entries.get_ptr(key)) |slot| {
            const old = slot.*;
            if (old.text == text) { // 别的分析同时解析了同样的：用它的，这份丢掉
                old.refs += 1;
                self.free_entry(p);
                return old;
            }
            old.current = false;
            slot.* = p;
            if (old.refs == 0) self.free_entry(old);
        } else {
            self.entries.put(self.a, mem.dupe(self.a, u8, key), p);
        }
        return p;
    }

    // 现行的那份文字一样就借它
    fn borrow(self: *SharedParses, key: []const u8, text: []const u8) ?*Entry {
        var g = self.lock.lock();
        defer g.deinit();
        const e = self.entries.get(key) ?? return null;
        if (e.text != text) return null;
        e.refs += 1;
        return e;
    }

    pub fn release(self: *SharedParses, e: *Entry) void {
        var g = self.lock.lock();
        defer g.deinit();
        e.refs -= 1;
        if (e.refs == 0 and !e.current) self.free_entry(e);
    }

    fn free_entry(self: *SharedParses, e: *Entry) void {
        e.arena.deinit();
        mem.destroy(self.a, e);
    }
};

pub fn std_sort(a: mem.Allocator, items: [][]const u8) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and mem.less(x, items[j - 1])) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
    _ = a;
}

test "一轮里不会变的文件夹：读过的、问过的都记着（磁盘上改了也照记着的），外面的照旧每次看" {
    const a = testing.allocator();
    var arena = mem.Arena.init(a); // 记着的都不放：放进区里
    defer arena.deinit();
    const al = arena.allocator();
    var tmp = try io.TempDir.create(a, "basalt-frozen-test");
    defer tmp.deinit();
    const inside = tmp.file(al, "std/a.bsl");
    const other = tmp.file(al, "b.bsl");
    try io.blocking().make_path(tmp.file(al, "std"));
    for x in [_][]const u8{ inside, other } { try io.write_file(io.blocking(), x, "one"); }
    var z = Frozen.init(al, tmp.file(al, "std"));
    try #expect(z.under(inside) and !z.under(other));
    try #expect((try z.read(inside)) == "one" and z.kind(inside) == .file and z.kind(tmp.file(al, "std")) == .dir);
    try #expect(z.kind(tmp.file(al, "std/no.bsl")) == .none and z.list(tmp.file(al, "std")).len == 1);
    try io.write_file(io.blocking(), inside, "two");
    try io.write_file(io.blocking(), tmp.file(al, "std/no.bsl"), "");
    try #expect((try z.read(inside)) == "one" and z.kind(tmp.file(al, "std/no.bsl")) == .none);
}
