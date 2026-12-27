// 关键字当字段、成员的名字：点后面的、成员声明里的只能是名字，不用写反引号；JSON 照原名读写
// #output: {"error":"none","if":3,"null":null}
// #output: none 3 true
// #output: defer return
import std.io;
import std.core.json;
import std.core.mem;

const Reply = struct { error: []const u8, if: i32, null: ?i32 = 1 };
const Word = enum { defer, return, other };

pub fn main() !void {
    const a = mem.c_allocator();
    const text = "{\"error\":\"none\",\"if\":3,\"null\":null}";
    const r = try json.parse(Reply, a, text, .{});
    try json.write(io.stdout(), r);
    io.println("");
    io.println($"{r.error} {r.if} {r.null == null}");
    const w = Word.defer;
    io.println($"{#tag_name(w)} {#tag_name(if (w == .defer) .return as Word else .other)}");
}
