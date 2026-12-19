// 文本：正则（回溯 / 状态机）、数字格式化和解析、JSON 读写
import std.core.regex;
import std.core.fmt;
import std.core.json;
import std.core.collections.{RawList};
import std.core.io.{BytesWriter};

var sink: u64 = 0;

bench "正则：找邮箱和日期" {
    var re = regex.compile_static(alloc(), "[a-z]+@[a-z]+\\.com|[0-9]{4}-[0-9]{2}-[0-9]{2}");
    defer re.deinit();
    const t = text();
    var at: usize = 0;
    var n: u64 = 0;
    while (at < t.len) {
        const m = re.find_at(t, at) ?? break;
        n += 1;
        at = if (m.end > at) m.end else at + 1;
    }
    sink +%= n;
}

bench "格式化 10 万个整数和浮点数" {
    var buf: [64]u8 = undefined;
    for i in [0..100_000) {
        const s = try fmt.buf_print(&buf, $"{i * 7919} {(i as f64) * 0.37}");
        sink +%= s.len;
    }
}

var out: ?BytesWriter = null; // 写出用的缓冲（复用：BytesWriter 没有放掉内存的方法）

const Point = struct { x: i64, y: i64, name: []const u8, tags: []const []const u8 };

bench "JSON 写出、读回 2 万个对象" {
    if (out == null) out = BytesWriter.init(alloc());
    const w = &out.!;
    w.clear();
    const tags = [_][]const u8{ "a", "bb", "ccc" };
    var pts = RawList(Point){};
    defer pts.deinit(alloc());
    for i in [0..20_000) { pts.push(alloc(), .{ .x = i as i64, .y = -(i as i64), .name = "point", .tags = &tags }); }
    try json.write(w.writer(), pts.items);
    const back = try json.parse([]Point, alloc(), w.data(), .{});
    sink +%= back.len;
    json.free([]Point, alloc(), back);
}
