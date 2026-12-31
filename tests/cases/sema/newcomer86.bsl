// 写看 JSON Lines 的小工具时撞到的：动态的值照别的库的叫法取、一项是两个字段的结构体、切开的字收成一列
import std.core.c;
import std.core.collections.{HashMap};
import std.core.json;
import std.core.mem;
import std.core.text;

fn values(v: json.Value) void {
    _ = v.as_str(); // #error(S012): Value has no method 'as_str': 'if (v is .string s) …' takes it out ('v.string' when it can't be another)
    if (v.is_null()) return; // #error(S012): Value has no method 'is_null': write 'v is .nil'
    _ = v.as_f64(); // #error(S012): Value has no method 'as_f64'; did you mean 'number'?
    _ = v.name; // #error(S012): Value has no variant 'name': a key is looked up with '.get("name")'
    _ = v.pointer("/a/0"); // #error(S012): Value has no method 'pointer'; did you mean 'at'?
    for k, x in v.object { _ = .{ k, x }; } // #error(S010): for has 1 sequence but 2 captures: an item is taken apart with '.{ … }': 'for .{ .key = k, .value = x } in …'
    for .{ .key, .value } in v.object { _ = .{ key, value }; }
}

fn cells(a: mem.Allocator, line: []const u8) void {
    const parts = line.split(",").collect(a); // #error(S012): Split has no method 'collect'; did you mean 'to_slice'?
    _ = parts;
    var t = text.Table.init(a);
    defer t.deinit();
    t.add_row(line.split(",").to_slice(a)); // #error(S012): Table has no method 'add_row'; did you mean 'row'?
}

fn count(a: mem.Allocator, lines: []const []const u8) void {
    var n: HashMap([]const u8, u32) = .{};
    defer n.deinit(a);
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    for line in lines {
        const g = n.get_or_put(a, mem.dupe(scratch.allocator(), u8, line), 0); // #error(S130): this is allocated from 'scratch' and kept in 'n', which lives on after 'scratch.reset()' takes it back: 'get_or_put_copy' keeps a copy of the key, made when it's new
        g.* += 1;
        n.get_or_put_copy(a, line.to_upper_ascii(scratch.allocator()), 0).* += 1;
        scratch.reset();
    }
}

fn path_of(a: mem.Allocator, s: []const u8) usize {
    const z = c.dupe_z(a, s);
    defer mem.free(a, z); // #error(S002): [:0]u8 ends in a 0 that was allocated with it, and 'mem.free' would leave it out: give it back with 'c.free_z(a, …)'
    return z.len;
}

pub fn main() void { _ = .{ values, cells, count, path_of }; }
