// 第 84 份：配置放哪、锁文件、终端里上颜色
import std.core.mem;
import std.io;
import std.io.path;
import std.io.terminal;

fn settings(a: mem.Allocator) ?[]u8 { return io.known_folder(a, "app"); } // #error(S012): 'io.path.app_dir(a, .config, "myapp")' is where a program keeps its files

fn cache(a: mem.Allocator) ?[]u8 { return path.user_cache_dir(a); } // #error(S012): did you mean 'app_dir'?

fn alone() void { _ = io.FileLock{}; } // #error(S012): an open file locks itself

fn late() void { io.println($"{terminal.red("late")}"); } // #error(S012): colors go through paint

fn scratch(a: mem.Allocator) !void { _ = try io.TempDir.init(a); } // #error(S012): what makes one is 'TempDir.create(a, prefix)'

pub fn main() void {
    _ = .{ settings, cache, alone, late, scratch };
}
