// defer 马上要放掉的又返回出去（given_back.bsl）：调用的人拿到的时候已经没了
import std.core.collections.{HashMap, List, RawList};
import std.core.fmt;
import std.core.json;
import std.core.mem;
import std.core.text;

const Config = struct { name: []const u8 };
const Box = struct { text: []const u8, n: usize };

fn freed(a: mem.Allocator, s: []const u8) []const u8 {
    const t = s.dupe(a);
    defer mem.free(a, t);
    return t; // #error(S031): the 'defer' frees 't' before the caller sees this, so it can't be returned: the caller gets it without the 'defer' (and frees it), or a copy of it
}

fn part(a: mem.Allocator, s: []const u8) ![]const u8 {
    const t = s.dupe(a);
    defer mem.free(a, t);
    if (t.len == 0) return error.empty;
    return t[1..]; // #error(S031): the 'defer' frees 't' before the caller sees this
}

fn through_call(a: mem.Allocator, s: []const u8) []const u8 {
    const t = s.dupe(a);
    defer mem.free(a, t);
    const u = t.trim();
    return text.clip(u, 3); // #error(S031): 'clip' gives back what it's handed, and the 'defer' releases that, 't', before the caller sees it
}

fn object(a: mem.Allocator) *Config {
    const p = mem.new(a, Config{ .name = "x" });
    defer mem.destroy(a, p);
    return p; // #error(S031): the 'defer' frees 'p' before the caller sees this
}

fn items(a: mem.Allocator) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    out.print($"{1 as u32}");
    return out.items; // #error(S031): the 'defer' releases 'out' before the caller sees this, so it can't be returned: 'return out.to_owned_slice();' hands over what's in it, and the 'defer' stays for the ways out that fail
}

fn boxed(a: mem.Allocator) Box {
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    out.push(a, 'x');
    return .{ .text = out.items[0..], .n = 1 }; // #error(S031): the 'defer' releases 'out' before the caller sees this
}

fn whole(a: mem.Allocator) List(u8) {
    var out = List(u8).init(a);
    defer out.deinit();
    out.push('x');
    return out; // #error(S031): write 'errdefer out.deinit(…)' instead, for the ways out that fail
}

fn from_area(a: mem.Allocator, s: []const u8) !Config {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    return try json.parse(Config, arena.allocator(), s); // #error(S130): this was allocated from 'arena', and the 'defer' releases all of it before the caller sees it
}

fn printed(a: mem.Allocator) []const u8 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    return fmt.alloc_print(al, $"x{1 as u32}"); // #error(S130): this was allocated from 'arena'
}

fn listed(a: mem.Allocator) []u32 {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var xs = List(u32).init(arena.allocator());
    xs.push(1);
    return xs.to_owned_slice(); // #error(S130): this was allocated from 'arena'
}

// ---------------------------------------------------------------- 没事的

fn taken(a: mem.Allocator) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    out.push('x');
    return out.to_owned_slice();
}
fn on_error(a: mem.Allocator, n: u32) ![]const u8 {
    const t = mem.alloc(a, u8, 4);
    errdefer mem.free(a, t);
    if (n == 0) return error.none;
    return t;
}
fn copied(a: mem.Allocator, s: []const u8) []const u8 {
    const t = s.dupe(a);
    defer mem.free(a, t);
    return t.trim().dupe(a);
}
fn counted(a: mem.Allocator, s: []const u8) usize {
    const t = s.dupe(a);
    defer mem.free(a, t);
    return t.len;
}
fn in_block(a: mem.Allocator, s: []const u8) []const u8 {
    var t: []const u8 = s;
    if (s.len > 3) {
        const u = s.dupe(a);
        defer mem.free(a, u); // 出了这一块就做完了
        t = s[0..u.len - 1];
    }
    return t;
}
fn element(a: mem.Allocator) []const u8 { // 元素指着的不归列表放
    var xs = List([]const u8).init(a);
    defer xs.deinit();
    xs.push("static");
    return xs.items[0];
}
fn looked_up(a: mem.Allocator, all: *const HashMap([]const u8, []const u8), k: []const u8) ?[]const u8 {
    const key = k.trim().dupe(a);
    defer mem.free(a, key);
    return all.get(key);
}
fn moved(a: mem.Allocator) []const u8 {
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    out.push(a, 'x');
    const r = out.items;
    out = .{}; // 拿走了
    return r;
}
fn from_caller(a: mem.Allocator, s: []const u8) !Config {
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const t = try json.parse(Config, arena.allocator(), s);
    return .{ .name = t.name.dupe(a) };
}

pub fn main() !void {
    const a = mem.c_allocator();
    var m: HashMap([]const u8, []const u8) = .{};
    defer m.deinit(a);
    _ = .{
        freed(a, "a"), try part(a, "ab"), through_call(a, "abc"), object(a), items(a), boxed(a), whole(a), try from_area(a, "{}"), printed(a), listed(a),
        taken(a), try on_error(a, 1), copied(a, "a"), counted(a, "a"), in_block(a, "abcd"), element(a), looked_up(a, &m, "x"), moved(a), try from_caller(a, "{}")
    };
}
