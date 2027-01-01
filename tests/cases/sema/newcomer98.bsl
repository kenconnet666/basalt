// 照别的语言的习惯写，提示要说到点子上（2026-12-31，写表格排版时撞出来的）
import std.io;

const Group = struct { from: usize, to: usize };

fn group_of(all: []Group, row: usize) ?*const Group {
    return all.find_ptr(|g| => row >= g.from and row < g.to); // #error(S012): 'find' gives a copy; for a pointer to the item
}

fn cut(fs: io.Io, f: io.File, at: u64) !void {
    try fs.set_len(f, at); // #error(S012): it's a method of File, write 'f.set_len(fs, at)'
}

fn wider(g: Group) void {
    const x = .{ ..g, .more = 1 as u32 }; // #error(S006): '..x' needs the literal's type
    _ = x;
}

pub fn main() void {
    wider(.{ .from = 0, .to = 1 });
    var all = [_]Group{.{ .from = 0, .to = 2 }};
    _ = group_of(&all, 1);
}
