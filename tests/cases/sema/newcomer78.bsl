// 写频谱图时撞上的（2026-12-30）
import std.core.mem;
import std.io.process;

fn walk(n: usize) usize {
    var sum: usize = 0;
    for i in [0..n) step 4 { sum += i; } // #error(P001): every few is a sequence: 'seq.range(0, n).step_by(4)'
    for i in [0..n] by 2 { sum += i; } // #error(P001): 'seq.range(0, n + 1).step_by(2)'
    return sum;
}

pub fn main() !void {
    const turn: f32 = 2 * #pi(f32); // #error(S001): it's a constant of std.core.math: 'math.pi', 'math.tau'
    const even = #is_power_of_two(8 as u32); // #error(S001): 'num.is_power_of_two(n)'
    var args = try process.args(mem.c_allocator());
    defer args.deinit(mem.c_allocator());
    const demo = args.flag("demo"); // #error(S012): const args = cli.parse(struct
    _ = .{ turn, even, demo, walk(8) };
}

fn narrower(n: ?u32) ?u8 { return n; } // #error(S002): expected ?u8, found ?u32

const Index = struct { rows: BTreeMap([]const u8, u32) = .{} }; // #error(S001): 'SortedMap(K, V)'

fn command(args: []const []const u8) usize {
    return switch (args) {
        .{ "put", k, v } => k.len + v.len, // #error(S001): '.{ "put", _, _ } => |.{ _, k, v }|'
        .{ "scan", ..rest } => rest.len, // #error(S001): '.{ "scan", .. } => |.{ _, rest }|'
        else => 0,
    };
}

fn half_done(xs: []const u32) u32 {
    return switch (xs) { // #error(S021): '.{}' and '.{ _, .. }'
        .{ 1, .. } => 1,
        .{ _, _, .. } => 2,
        .{} => 0,
    };
}

fn twice(xs: []const u32) bool {
    return switch (xs) {
        .{ .., 1, .. } => true, // #error(S002): one '..' stands for any number of them
        else => false,
    };
}

fn pair_of(a: u32, b: u32) u32 {
    return switch (.{ a, b }) {
        .{ 1, y } => y, // #error(S001): '.{ 1, _ } => |.{ _, y }|'
        else => 0,
    };
}
