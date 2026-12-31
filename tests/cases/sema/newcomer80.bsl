// 自己读 .git 的小工具（不调 git）时撞上的（2026-12-30）
import std.core.collections.{HashMap};
import std.core.mem;
import std.core.time;
import std.io;

const Repo = struct { @arena a: mem.Allocator, dir: []const u8 };

fn index_of(r: *Repo, names: []const []const u8) usize {
    var seen: HashMap([]const u8, u32) = .{};
    for n in names { seen.put(n, 1); } // #error(S010): pass one first: 'r.a, …'
    return seen.count;
}

fn when(t: time.DateTime) void {
    t.format("%Y-%m-%d %H:%M") catch {}; // #error(S002): expected Writer, found []const u8
}

fn listed(a: mem.Allocator) !usize {
    return (try io.read_dir(io.current(), a, "objects")).len; // #error(S012): it's a method of Io: 'io.blocking().read_dir(a, path)'
}

pub fn main() void {
    const kind = ("tree 120".split_once(" ") ?? return).0; // #error(S012): the fields of Pair have names: '.head'
    const raw = [_]u8{ 0, 0, 1, 0 };
    const n = mem.read(u32, raw[0..], .big); // #error(S002): a slice's pointer is its '.ptr'
    _ = .{ kind, n, listed, when, index_of };
}

// 写塔防时撞上的：css 的简写、范围的头尾
const Look = struct { order: u32 = 0, border_width: f32 = 0, border_color: u32 = 0, border_top_width: f32 = 0 };

fn styled() Look { return .{ .border = 1 }; } // #error(S012): Look has no field 'border': it's written in parts, 'border_color', 'border_width', 'border_top_width'

fn pool(big: bool) usize {
    var n: usize = 0;
    for i in [0 .. if (big) 6 else 22) { n += i; } // 走得通：落到 usize
    return n;
}
