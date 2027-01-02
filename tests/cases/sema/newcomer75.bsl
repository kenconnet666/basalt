// 写键值库撞到的几处：手边有 Io 就说那一个、方法在里面一层、没有 init 的怎么写、头尾两个数的当循环用
import std.core.collections.{List};
import std.core.mem;
import std.io;
import std.thread.sync;
import std.thread.tasks as pools;

const Log = struct {
    fs: io.Io,
    file: io.File,
    end: u64 = 0,

    fn size(self: *const Log) !u64 {
        return self.file.len(); // #error(S010): 'io' says how it waits: pass 'self.fs' first
    }

    fn push(self: *Log, n: u64) void {
        self.end += n;
    }
};

const Store = struct { log: sync.RwLocked(Log) };

fn copy(fs: io.Io, a: mem.Allocator) !void {
    const text = try io.read_file("x"); // #error(S010): '(fs, a, …)'
    defer mem.free(a, text);
}

fn make(log: Log) Store {
    return .{ .log = .init(log) }; // #error(S012): it's written out: '.{ .value = … }'
}

fn grow(s: *Store) void {
    var g = s.log.write();
    defer g.deinit();
    g.push(3); // #error(S012): it's in 'value', '.value.push(…)'
}

fn all(pool: *pools.Pool) void {
    pools.parallel_for(pool, 5, .{}, |r| => {
        for i in r { _ = i; } // #error(S002): from one to the other is '[r.start..r.end)'
    });
}

// 没 import 的模块、别的语言里的库名
fn others() void {
    if (builtin.os == .windows) return; // #error(S001): add 'import builtin;'
    tasks.start(); // #error(S001): add 'import std.thread.tasks;'
    zlib.compress("x"); // #error(S001): compress.compress(a, data, .{ .container = .gzip })
    sha256.sum("x"); // #error(S001): const d = crypto.Sha256.hash(data);
    env.get("HOME"); // #error(S001): try process.env_var(a, "HOME")
    log.info("x"); // #error(S001): (import std.diag.log)
    yaml.parse("x"); // #error(S001): the module 'std.core.yaml' isn't imported here, add 'import std.core.yaml;'
    sqlite.open("x"); // #error(S001): databases are packages of their own
}

fn takes(argv: []const []const u8) void { _ = argv; }

fn shell(on: bool, l: []const u8) void {
    const argv = if (on) &.{ "cmd", "/c", l } else &.{ "sh", "-c", l };
    takes(argv); // #error(S002): say this one where it's declared: 'argv: []const []const u8 = …'
}

// 旁边那个文件不往外给的：说转出了它的那一层；借来的池不归 Group 放
fn channel(pool: *pools.Pool) void {
    const c = pools.Channel(u32).init(4); // #error(S012): it's 'thread.Channel' (import std.thread)
    var g = pools.Group{ .pool };
    defer g.deinit(); // #error(S012): Group has no method 'deinit'
    _ = c;
}

// 写明了是 !void 的（不是泛型里碰巧是）照旧说没有值
fn plain() !void {}

fn caught() void {
    if (plain()) |v| { _ = v; } else |_| {} // #error(S002): !void carries no value to capture
}

// 接口没有造它的函数：有那些方法的，指针就是
fn drain(l: *List(u8), src: *io.FileReader) void {
    const r = io.Reader.of(src); // #error(S012): an interface value is made with 'as', 'src as io.Reader'
    l.shrink(3); // #error(S012): 'truncate'
    _ = r;
}

pub fn main() void {}
