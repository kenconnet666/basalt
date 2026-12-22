//*
读文件和解析的结果：常驻进程的文件缓存、几个 Program 共用的语法树。
*//

import std.core.mem;
import std.core.text.ascii;
import std.io;
import std.core.collections.{HashMap};
import std.thread.sync;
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
// 只在常驻进程处理请求的那个线程上用（同时一个请求）；给出去的内容归缓存，请求做完由它 sweep
pub var file_cache: ?*io.FileCache = null;

pub fn read_source(a: mem.Allocator, path: []const u8) ![]const u8 {
    if (file_cache) |fc| return fc.read(io.blocking(), path);
    return io.read_file(io.blocking(), a, path);
}

// 是文件 / 是文件夹 / 文件夹里的条目：常驻进程里经 file_cache（监视着的包里没有变化通知就不再问文件系统）
pub fn is_file(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_file(io.blocking(), path);
    return io.is_file(io.blocking(), path);
}

pub fn is_dir(path: []const u8) bool {
    if (file_cache) |fc| return fc.is_dir(io.blocking(), path);
    return io.is_dir(io.blocking(), path);
}

pub fn read_dir(a: mem.Allocator, dir: []const u8) []const io.DirEntry {
    if (file_cache) |fc| return fc.read_dir(io.blocking(), dir) catch &.{};
    return io.blocking().read_dir(a, dir) catch &.{};
}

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
