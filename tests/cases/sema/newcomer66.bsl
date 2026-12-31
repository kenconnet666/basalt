// 照 Zig、Rust、Python 的直觉写一个备份工具：命令行的字段标属性、strftime、按键排序、容器的别名、模块里的函数当方法、?? 后面接 catch
import std.core.collections.{List, Set};
import std.core.mem;
import std.core.seq;
import std.core.time;
import std.heap;
import std.io;
import std.io.process;
import std.thread.tasks;

const Args = struct {
    @positional file: []const u8, // #error(S025): a field without a default is given by its place
    @option out: ?[]const u8 = null, // #error(S025): a field with a default is an option, '--its-name'
    @short("v") verbose: bool = false, // #error(S025): a one-letter option is '@cli.Short('p')'
};

const File = struct { name: []const u8, size: u64, made: struct { by: []const u8 } };

fn len_of(p: []const u8) !u64 {
    return if (p.len > 3) p.len as u64 else error.too_short;
}

// 收两个分配器的：说它用的那个
fn count(tmp: mem.Allocator, a: mem.Allocator) usize {
    var out = List(u32).init(a); // #error(S106): 'out' has a 'deinit' but is never released
    out.push(1);
    mem.free(tmp, mem.alloc(tmp, u8, 1));
    return out.items.len;
}

pub fn main() !void {
    const a = heap.gpa();
    var files = List(File).init(a);
    defer files.deinit();
    files.items.sort_by(|f| => f.name); // #error(S010): '|x, y| => x.name.compare(y.name) < 0'
    files.items.sort_by(|f| => f.made.by); // #error(S010): '|x, y| => x.made.by.compare(y.made.by) < 0'
    files.items.sort_by(|f| => f.size); // #error(S010): '|x, y| => x.size < y.size'
    _ = files.items.sum_by(|f| => f.size); // #error(S012): 'seq.items(xs).map(|x| => x.size).sum()'
    const now = time.DateTime.now_local();
    io.println($"{now:%Y%m%d-%H%M%S}"); // #error(S002): is strftime's: here it's ':yyyyMMdd-HHmmss'
    io.println($"{now:%F at %R}"); // #error(S002): here it's ':yyyy-MM-dd 'at' HH:mm'
    var known = Set(u32){};
    defer known.deinit(a);
    for k in known.keys() { _ = k; } // #error(S012): a set is looped over itself, 'for x in s { … }'
    const sys = io.blocking();
    const all = try io.walk(sys, a, ".");
    defer sys.free_walk(a, all); // #error(S012): it's a function of the module: 'io.free_walk(a, all)'
    _ = Vec(i32).init(a); // #error(S001): a list that grows is 'List(T)'
    _ = Map([]const u8, i32).init(a); // #error(S001): a map is 'HashMap(K, V)'
    _ = process.Init{}; // #error(S012): 'main' takes nothing here ('pub fn main() !void')
    _ = seq.items(all).map(|p| => { // #error(S026): write the type on one of them, 'null as ?T'
        _ = len_of(p) catch |e| return e;
        return null;
    });
    _ = tasks.map(a, all, |p| => p.len); // #error(S012): 'parallel_map'
}

fn there(io: io.Io, p: []const u8) bool { // #error(S003): parameter 'io' shadows a declaration
    return io.is_dir(io, p); // #error(S012): 'io' is a value here, not the module
}
