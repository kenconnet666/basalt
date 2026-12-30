// 会用的人写一个静态站撞出来的：String、列表当切片给、Io 给在第一个实参里、名字撞上模块的加 _、区的参数
// #not: wasm32
import std.core.collections.{HashMap, List};
import std.core.math.{Vec3};
import std.core.math.{d64}; // #error(S012): 'd64' is a type of the language, there everywhere: write 'd64', with nothing to import
import std.core.mem;
import std.core.seq;
import std.core.text.string.{String}; // #error(S004): 'std.core.text' doesn't export a module 'string' (other packages only see what its index.bsl exports): write 'import std.core.text.{String};'
import std.core.testing;
import std.io;

fn add(out: *String, s: []const u8) void { out.append(s); }

fn sum(xs: []const i32) i32 { return seq.items(xs).sum(); }

fn a1(a: mem.Allocator, s: []const u8) []const []const u8 {
    return seq.of(s.split(",")).map(|x| => x.trim()).collect(a); // #error(S002): (its items are a slice: '….collect(…).items')
}

fn a2(xs: *List(i32)) i32 {
    return sum(&xs.*); // #error(S002): expected []const i32, found *List(i32)
}

fn a3(io_: io.Io, a: mem.Allocator, p: []const u8) !void {
    try io.make_dirs(io_, p); // #error(S012): it's a method of Io: 'io.blocking().make_path(path)'
    const s = a.print($"{p}!"); // #error(S012): an Allocator only gives memory
    _ = s;
}

fn a4(a: mem.Allocator, m: *HashMap([]const u8, List(i32))) usize {
    _ = a;
    return m.get("x").!.len(); // #error(S029): use get_ptr
}

fn a5(xs: []const u32) bool {
    const ys = [_]u32{ 1, 2 };
    return ys == xs; // #error(S002): compare what's in them with 'eql', the array by its address: 'xs.eql(&ys)'
}

fn a6() void {
    const v = Vec3{ 1, 2, 3 };
    var each: [v.len]f32 = undefined; // 几个分量：编译期就知道
    each.fill(0);
    _ = testing.tmp_dir(); // #error(S012): 'var tmp = try io.TempDir.create(a, "name")'
}

fn a7(off: u32, o: u5) u32 {
    const low = off - (1 as u32) << o; // #error(S123): '-' goes before '<<': this is '(off - (1 as u32))', then '<<'
    const top = (1 as u32) << o - 1; // #error(S123): '-' goes before '<<'
    return low + top + (off - ((1 as u32) << o)) + ((off + 1) << o) + (off << (o - 1));
}

pub fn main() void {}
