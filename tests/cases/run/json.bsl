// std.core.json（std.md 第 5 节）：按编译期反射直接解析成结构体（缺的字段用默认值 / null，多的忽略），转义和 \u 代理对，生成再读回来
// #output: user ada 36 admin=true tags=2 rust,c note=true level=high score=9.5 nums=1+2+3
// #output: text café 😀 "q"
// #output: out {"name":"ada","age":36,"admin":true,"tags":["rust","c"],"note":null,"level":"high","score":9.5,"nums":[1,2,3],"retries":3}
// #output: errors missing_field overflow syntax unknown_field
import std.io;
import std.core.mem;
import std.core.json;

const Level = enum { low, high };

const User = struct {
    name: []const u8,
    age: u8,
    admin: bool,
    tags: [][]const u8,
    note: ?[]const u8,
    level: Level,
    score: f64,
    nums: [3]i32,
    retries: u32 = 3,
};

const Small = struct { v: u8 };

fn err_name(r: json.Error!Small) []const u8 {
    if (r) |_| return "ok" else |e| return #error_name(e);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    const text =
        \\{ "name": "ada", "age": 36, "admin": true, "extra": {"x": [1, {"y": null}]},
        \\  "tags": ["rust", "c"], "level": "high", "score": 9.5, "nums": [1, 2, 3] }
    ;
    const u = json.parse(User, a, text, .{}) catch |err| return err;
    io.println($"user {u.name} {u.age} admin={u.admin} tags={u.tags.len} {u.tags[0]},{u.tags[1]} note={u.note == null} level={u.level} score={u.score} nums={u.nums[0]}+{u.nums[1]}+{u.nums[2]}");
    const s = json.parse([]const u8, a, "\"caf\\u00e9 \\ud83d\\ude00 \\\"q\\\"\"", .{}) catch |err| { json.free(User, a, u); return err; };
    io.println($"text {s}");
    io.print("out ");
    json.write(io.stdout(), u) catch |err| { mem.free(a, s); json.free(User, a, u); return err; };
    io.println("");
    const e1 = err_name(json.parse(Small, a, "{}", .{}));
    const e2 = err_name(json.parse(Small, a, "{\"v\": 300}", .{}));
    const e3 = err_name(json.parse(Small, a, "{\"v\": 1} x", .{}));
    const e4 = err_name(json.parse(Small, a, "{\"v\": 1, \"w\": 2}", .{ .ignore_unknown = false }));
    io.println($"errors {e1} {e2} {e3} {e4}");
    mem.free(a, s);
    json.free(User, a, u);
}
