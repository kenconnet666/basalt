// 写外排序的小工具时撞到的：临时文件夹、并行排序、几 MiB 的写法在别处的叫法
import std.core.fmt;
import std.core.mem;
import std.io;
import std.thread.tasks;

fn work(fs: io.Io, a: mem.Allocator, pool: *tasks.Pool, xs: []i32) !void {
    const dir = try fs.make_temp_dir(a, "x"); // #error(S012): Io has no method 'make_temp_dir': 'var tmp = try io.TempDir.create(a, "name")' makes a folder of its own
    const most = try fmt.parse_bytes("64MiB"); // #error(S012): it's a function of Bytes: 'fmt.Bytes.parse(…)'
    tasks.par_sort(pool, a, xs, |x, y| => x.* < y.*); // #error(S012): did you mean 'parallel_sort_by'?
    tasks.parallel_sort_by(pool, a, xs, |x, y| => x.* < y.*);
    _ = .{ dir, most };
}

pub fn main() void { _ = work; }
