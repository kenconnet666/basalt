// 从值推类型（syntax.md 第 16.3 节）：schema 是编译期的常量值，Infer 是类型函数（收编译期的结构体值），check 的 inline for 展开成一个字段一段
// #output: ok: 0
// #output: bad: 3 name too short / age too large / email not an email address
// #output: type: []const u8 u8 ?[]const u8
// #output: parse: bob 41 null / invalid age too large
import std.io;
import std.mem;
import std.json;
import std.schema;

const user_schema = comptime schema.object(.{
    .name = schema.str().min(1).max(32),
    .age = schema.int(u8).range(0, 150),
    .email = schema.str().email().optional(),
});
pub const User = schema.Infer(user_schema);

pub fn main() !void {
    var issues: [4]schema.Issue = undefined;
    const good = User{ .name = "ada", .age = 36, .email = "ada@example.com" };
    io.println($"ok: {user_schema.check(&good, &issues)}");
    const bad = User{ .name = "", .age = 200, .email = "nope" };
    const n = user_schema.check(&bad, &issues);
    io.println($"bad: {n} {issues[0].field} {issues[0].reason} / {issues[1].field} {issues[1].reason} / {issues[2].field} {issues[2].reason}");
    inline for (#fields(User)) |f| {
        if (f.name[0] == 'n') io.print($"type: {f.type}") else io.print($" {f.type}");
    }
    io.println("");
    // parse：JSON 按描述的类型解析、再校验
    const a = mem.c_allocator();
    const p = try user_schema.parse(a, "{\"name\": \"bob\", \"age\": 41}", &issues);
    defer json.free(User, a, p);
    const email: []const u8 = if (p.email) |_| "set" else "null";
    io.print($"parse: {p.name} {p.age} {email} / ");
    if (user_schema.parse(a, "{\"name\": \"x\", \"age\": 200}", &issues)) |_| io.println("ok") else |e| io.println($"{#error_name(e)} {issues[0].field} {issues[0].reason}");
}
