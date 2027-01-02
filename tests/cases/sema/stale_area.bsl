// 从一个区要来的，区 reset() 以后就没了（S130）：每轮收一次区、把这一轮的键存进循环外面的表；收了以后还读的；不该报的几种
import std.core.collections.{HashMap, List, RawList};
import std.core.{json, mem};

const Item = struct { name: []const u8, n: u32 = 0 };

fn name_of(a: mem.Allocator, line: []const u8) []const u8 { return mem.dupe(a, u8, line.trim()); }
fn find(_: mem.Allocator, items: []Item, name: []const u8) ?*Item {
    for *x in items { if (x.name == name) return x; }
    return null;
}

fn count(a: mem.Allocator, lines: []const []const u8) HashMap([]const u8, u32) {
    var out: HashMap([]const u8, u32) = .{};
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    for line in lines {
        scratch.reset();
        const key = name_of(scratch.allocator(), line);
        out.get_or_put(a, key, 0).* += 1; // #error(S130): this is allocated from 'scratch' and kept in 'out', which lives on after 'scratch.reset()' takes it back: 'get_or_put_copy' keeps a copy of the key, made when it's new
    }
    return out;
}

fn later(@arena a: mem.Allocator, lines: []const []const u8) !List(json.Value) {
    var out = List(json.Value).init(a);
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator(); // 存成变量的也认
    for line in lines {
        const v = try json.parse(json.Value, sa, line);
        if (v is .string s) out.push(.{ .string = s }); // #error(S130): this is allocated from 'scratch' and kept in 'out'
        scratch.reset();
    }
    return out;
}

fn after(a: mem.Allocator, line: []const u8) usize {
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    const x = name_of(scratch.allocator(), line);
    const n = x.len;
    scratch.reset();
    const y = name_of(scratch.allocator(), line);
    return n + y.len + x[0]; // #error(S130): 'x' was allocated from 'scratch', and 'scratch.reset()' has taken it back
}

fn fine(a: mem.Allocator, lines: []const []const u8, items: []Item) void {
    var out: HashMap([]const u8, u32) = .{};
    defer out.deinit(a);
    var hits: RawList(*Item) = .{};
    defer hits.deinit(a);
    var scratch = mem.Arena.init(a);
    defer scratch.deinit();
    for line in lines {
        defer scratch.reset();
        const key = name_of(scratch.allocator(), line);
        if (out.get_ptr(key)) |n| { n.* += 1; continue; }
        out.put(a, mem.dupe(a, u8, key), 1); // 抄了一份的
        if (find(scratch.allocator(), items, key)) |x| hits.push(a, x); // 单个指针的：多半不是从区里来的
        var words: RawList([]const u8) = .{}; // 活不过这一轮的
        defer words.deinit(a);
        for w in line.split(" ").to_slice(scratch.allocator()) { words.push(a, w); }
    }
    var kept: RawList([]const u8) = .{}; // 区没收过
    defer kept.deinit(a);
    var whole = mem.Arena.init(a);
    defer whole.deinit();
    for line in lines { kept.push(a, name_of(whole.allocator(), line)); }
}

pub fn main() void { _ = .{ count, later, after, fine }; }
