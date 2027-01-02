// 按行读给的那段在读缓冲里，下一次读就盖掉了（S130）：循环里存起来的、下一轮还读的、又读了一行以后还用上一行的；不该报的也在
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.io;

const In = io.BufferedReader;
const Entry = struct { name: []const u8, n: u32 = 0 };
const Names = struct {
    a: mem.Allocator, all: List([]const u8), last: []const u8 = "",

    fn read(self: *Names, in: *In) !void {
        while (try in.take_line()) |line| {
            self.all.push(line); // #error(S130): this keeps a piece of the buffer that 'take_line' reads into, and the next turn of the loop has written over it: keep a copy, 'mem.dupe(a, u8, …)'
            self.last = line.trim(); // #error(S130): this keeps a piece of the buffer
        }
    }
};

fn count(a: mem.Allocator, in: *In) !HashMap([]const u8, u32) {
    var n: HashMap([]const u8, u32) = .{};
    errdefer n.deinit(a);
    while (try in.take_line()) |line| {
        const word = line[0..line.index_of_byte(' ') ?? line.len];
        n.get_or_put(a, word, 0).* += 1; // #error(S130): this keeps a piece of the buffer
    }
    return n;
}

fn copied(a: mem.Allocator, in: *In) !HashMap([]const u8, u32) { // 抄了一份的
    var n: HashMap([]const u8, u32) = .{};
    errdefer n.deinit(a);
    while (try in.take_line()) |line| {
        (n.get_ptr(line) ?? n.get_or_put(a, mem.dupe(a, u8, line), 0)).* += 1;
    }
    return n;
}

fn body(a: mem.Allocator, in: *In) ![]u8 { // 攒进 List(u8)：字节抄过去了，里面没有地址
    var out = List(u8).init(a);
    errdefer out.deinit();
    while (true) {
        const line = (try in.take_line()) ?? return error.end_of_stream;
        if (line == ".") return out.to_owned_slice();
        const x = if (line.starts_with("..")) line[1..] else line;
        out.append_slice(x);
        out.append_slice("\r\n");
    }
}

fn words(a: mem.Allocator, in: *In) !usize {
    var all = List([]const u8).init(a);
    defer all.deinit();
    var room: [64]u8 = undefined;
    while (true) {
        const line = (try in.read_line(&room)) ?? break;
        for w in line.split(" ") { all.push(w); } // #error(S130): this keeps a piece of the buffer that 'read_line' reads into
    }
    return all.items.len;
}

fn columns(a: mem.Allocator, in: *In) !usize { // 每一轮重新填的
    var parts = List([]const u8).init(a);
    defer parts.deinit();
    var most: usize = 0;
    while (try in.take_line()) |line| {
        parts.clear();
        for w in line.split(",") { parts.push(w); }
        most = #max(most, parts.items.len);
    }
    return most;
}

fn head(a: mem.Allocator, in: *In) !usize { // 只读一行的：循环里没有再读
    var parts = List([]const u8).init(a);
    defer parts.deinit();
    const line = (try in.take_line()) ?? return 0;
    for w in line.split(",") { parts.push(w); }
    return parts.items.len;
}

fn found(a: mem.Allocator, in: *In) !usize { // 存完就离开循环的
    var out = List(Entry).init(a);
    defer out.deinit();
    while (try in.take_line()) |line| {
        if (line.starts_with("name ")) {
            out.push(.{ .name = line[5..] });
            break;
        }
    }
    return out.items.len;
}

fn unique(in: *In) !u32 {
    var last: []const u8 = "";
    var n: u32 = 0;
    while (try in.take_line()) |line| {
        if (line == last) continue;
        last = line; // #error(S130): 'last' is read again in the next turn of the loop, and by then 'take_line' has written over it
        n += 1;
    }
    return n;
}

fn longest(in: *In) !bool {
    var best: []const u8 = "";
    while (try in.take_line()) |line| {
        if (line.len > best.len) best = line; // 长短在切片自己里，读它没事
    }
    return best.trim() == "x"; // #error(S130): 'best' still points into the buffer that 'take_line' reads into, and a later call has written over it
}

fn entries(in: *In) !u32 { // 装在结构体里的
    var last = Entry{ .name = "" };
    var n: u32 = 0;
    while (try in.take_line()) |line| {
        const e = Entry{ .name = line, .n = 1 };
        if (e.name != last.name) n += e.n;
        last = e; // #error(S130): 'last' is read again in the next turn of the loop
    }
    return n;
}

fn used_at_once(in: *In) !usize { // 赋了值、这一轮就用，下一轮先赋值
    var key: []const u8 = undefined;
    var n: usize = 0;
    while (try in.take_line()) |line| {
        key = line[0..1];
        n += key.len;
    }
    return n;
}

fn two(in: *In) !bool {
    const first = (try in.take_line()) ?? return false;
    const second = (try in.take_line()) ?? return false;
    return first == second; // #error(S130): 'first' still points into the buffer that 'take_line' reads into
}

fn apart(in: *In) !bool { // 各写进各的一段
    var x: [32]u8 = undefined;
    var y: [32]u8 = undefined;
    const first = (try in.read_line(&x)) ?? return false;
    const second = (try in.read_line(&y)) ?? return false;
    return first == second;
}

// 自己写的、每次给同一块缓冲的：标上 @until_next_call 一样管；只抄了外面一层的不够
const Rows = struct {
    cells: [2][]const u8 = .{ "", "" }, in: *In,

    @until_next_call
    fn next(self: *Rows) !?[]const []const u8 {
        self.cells[0] = (try self.in.take_line()) ?? return null;
        return &self.cells;
    }
};

fn table(a: mem.Allocator, in: *In) !usize {
    var r = Rows{ .in };
    var all = List([]const []const u8).init(a);
    defer all.deinit();
    while (try r.next()) |cells| all.push(cells); // #error(S130): this keeps a piece of the buffer that 'next' reads into
    while (try r.next()) |cells| all.push(mem.dupe(a, []const u8, cells)); // #error(S130): this keeps a piece of the buffer that 'next' reads into
    return all.items.len;
}

fn stepping(in: *In) !usize { // 步进里又读一行
    var line = try in.take_line();
    var n: usize = 0;
    while (line) |x| : (line = try in.take_line()) n += x.len;
    return n;
}

fn branch(in: *In) !usize { // 只在一支里又读过：看不准，不报
    const first = (try in.take_line()) ?? return 0;
    if (first.len == 0) {
        const second = (try in.take_line()) ?? return 0;
        return second.len;
    }
    return first.len;
}

fn by_column(a: mem.Allocator, in: *In) !usize { // 一列一个容器，经 *l 存进去的：l 是这一轮的，cols 不是
    var r = Rows{ .in };
    var cols = [2]List([]const u8){ .init(a), .init(a) };
    defer { for *l in cols { l.deinit(); } }
    while (try r.next()) |cells| { for *l, cell in cols, cells { l.push(cell); } } // #error(S130): this keeps a piece of the buffer that 'next' reads into
    while (try r.next()) |cells| { for *l, cell in cols, cells { l.push(cell.dupe(a)); } } // 抄了一份
    while (try r.next()) |cells| {
        for *l in cols { l.clear(); } // 每一轮重新攒
        for *l, cell in cols, cells { l.push(cell); }
    }
    return cols[0].items.len;
}

pub fn main() void {
    _ = .{ Names, count, copied, body, words, columns, head, found, unique, longest, entries, used_at_once, two, apart, stepping, branch, table, by_column };
}
