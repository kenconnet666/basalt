// 值给人看的样子（debug.py 的 shown）：指针指着的、结构体里嵌着的容器也列出装着什么；时间、原子量是打印出来的样子；128 位的数
import std.core.atomic.{Atomic};
import std.core.collections.{HashMap, List, Set};
import std.core.mem;
import std.core.time;

const Shelf = struct { name: []const u8, rows: List(u32), by: HashMap(u32, []const u8), next: ?*Shelf = null };

@inline(.never)
fn look(shelf: *Shelf, by: *HashMap(u32, []const u8)) usize {
    const wait = time.Duration.from_ms(1500);
    const when = time.DateTime.from_unix(1_800_000_000);
    const hits = Atomic(u32).init(5);
    var big: u128 = 1;
    big <<= 100;
    var low: i128 = -5;
    low -= 1;
    @allow(.deinit) // 空的：没有要放的
    const seen: Set(u8) = .{};
    const raw = [_]u8{ 0, 0x61, 0x73, 0x6d, 1, 0, 0, 0 };
    const bytes: []const u8 = &raw; // 不是文字的一片
    const packet: []const u8 = "GET /\x07 HTTP";
    const count = &shelf.rows.items[1]; // 指着一个数
    _ = #black_box(.{ &wait, &when, &hits, &big, &low, &seen, &bytes, &packet, &count });
    return shelf.rows.items.len + by.len(); // 停在这儿：25 行
}

pub fn main() void {
    const a = mem.c_allocator();
    var last = Shelf{ .name = "last", .rows = .init(a), .by = .{} };
    var shelf = Shelf{ .name = "top", .rows = List(u32).from(a, &.{ 3, 4 }), .by = .{}, .next = &last };
    shelf.by.put(a, 7, "seven");
    if (look(&shelf, &shelf.by) != 3) #panic("bad");
    shelf.by.deinit(a);
    shelf.rows.deinit();
    var posts = [_]Post{
        .{ .front = .{ .day = .of(2026, 1, 2), .title = "b" } },
        .{ .front = .{ .day = .of(2025, 3, 4), .title = "a" } }
    };
    const all: []Post = &posts;
    all.sort_by_key(|p| => p.front.day); // 断在这一行：外面停一次，lambda 里再停
    if (all[0].front.title != "a") #panic("bad");
}

const Post = struct { front: struct { day: time.Date, title: []const u8 } };
