// 从值推类型（syntax.md 第 16.3 节）：schema 是编译期的常量值，Infer 是类型函数（收编译期的结构体值），check 的 反射循环 展开成一个字段一段
// #output: ok: 0
// #output: bad: 3 name too short / age too large / email not an email address
// #output: type: []const u8 u8 ?[]const u8
// #output: parse: bob 41 null / invalid age too large
// #output: of: 0 2 title too long / pages too small
// #output: of parse: dune 412 tags=2 / invalid author.name too short
// #output: msg: 2 mail 请填写邮箱 / age 要满 18 岁 | mail 邮箱格式不对 / age too large | 0
// #output: chars: 0 1 too long 1 too short | must: 不能有空格 要是偶数 0
// #output: deep: 4 title: too long; author.name: too short; tags[1]: too short
import std.io;
import std.core.mem;
import std.core.json;
import std.core.schema;

const user_schema = comptime schema.object(.{
    .name = schema.str().min(1).max(32),
    .age = schema.int(u8).range(0, 150),
    .email = schema.str().email().optional(),
});
pub const User = schema.Infer(user_schema);

// 已有的结构体推 schema，再给几个字段加限制
const Author = struct { name: []const u8, born: ?u16 };
const Book = struct { title: []const u8, pages: u32, author: Author, tags: ?[]const []const u8 = null, draft: bool = false };
const book_schema = comptime schema.of(Book).with(.{
    .title = schema.str().max(8),
    .pages = schema.int(u32).range(1, 5000),
    .author = schema.of(Author).with(.{ .name = schema.str().min(2) }),
    .tags = schema.array(schema.str().min(1)).max(3).optional(),
});

// 给人看的原因：msg 改的是刚加的那条限制的
const signup_schema = comptime schema.object(.{
    .mail = schema.str().min(1).msg("请填写邮箱").email().msg("邮箱格式不对"),
    .age = schema.int(u8).min(18).msg("要满 18 岁").max(150),
});
const Signup = schema.Infer(signup_schema);

// 长度按字数；自己的条件
fn no_spaces(s: []const u8) bool { return s.index_of(" ") == null; }
fn even(n: u8) bool { return n % 2 == 0; }
const Seat = struct { who: []const u8, no: u8 };
const seat_schema = comptime schema.of(Seat).with(.{
    .who = schema.str().min(2).max(4).must(no_spaces, "不能有空格"),
    .no = schema.int(u8).must(even, "要是偶数"),
});

pub fn main() !void {
    var issues: [4]schema.Issue = undefined;
    const good = User{ .name = "ada", .age = 36, .email = "ada@example.com" };
    io.println($"ok: {user_schema.check(&good, &issues)}");
    const bad = User{ .name = "", .age = 200, .email = "nope" };
    const n = user_schema.check(&bad, &issues);
    io.println($"bad: {n} {issues[0].field} {issues[0].reason} / {issues[1].field} {issues[1].reason} / {issues[2].field} {issues[2].reason}");
    for f in #fields(User) {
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
    // of / with
    const b1 = Book{ .title = "dune", .pages = 412, .author = .{ .name = "frank", .born = 1920 } };
    const b2 = Book{ .title = "a very long title", .pages = 0, .author = .{ .name = "fh", .born = null } };
    const nb = book_schema.check(&b2, &issues);
    io.println($"of: {book_schema.check(&b1, &issues)} {nb} {issues[0].field} {issues[0].reason} / {issues[1].field} {issues[1].reason}");
    const b3 = try book_schema.parse(a, "{\"title\": \"dune\", \"pages\": 412, \"author\": {\"name\": \"frank\", \"born\": null}, \"tags\": [\"sf\", \"classic\"]}", &issues);
    const ntags = if (b3.tags) |t| t.len else 0;
    io.print($"of parse: {b3.title} {b3.pages} tags={ntags} / ");
    if (book_schema.parse(a, "{\"title\": \"x\", \"pages\": 1, \"author\": {\"name\": \"f\", \"born\": 1}}", &issues)) |_| io.println("ok") else |e| io.println($"{#error_name(e)} {issues[0].field}.name {issues[0].reason}");
    json.free(Book, a, b3);
    var more: [4]schema.Issue = undefined;
    const s1 = Signup{ .mail = "", .age = 12 };
    const s2 = Signup{ .mail = "nope", .age = 200 };
    const s3 = Signup{ .mail = "a@b.co", .age = 18 };
    const n1 = signup_schema.check(&s1, &issues);
    _ = signup_schema.check(&s2, &more);
    io.print($"msg: {n1} {issues[0].field} {issues[0].reason} / {issues[1].field} {issues[1].reason} | ");
    io.println($"{more[0].field} {more[0].reason} / {more[1].field} {more[1].reason} | {signup_schema.check(&s3, &issues)}");
    const ok4 = seat_schema.check(&Seat{ .who = "一二三四", .no = 2 }, &issues); // 12 个字节、4 个字
    const long = seat_schema.check(&Seat{ .who = "一二三四五", .no = 2 }, &issues);
    const short = seat_schema.check(&Seat{ .who = "一", .no = 2 }, &more);
    io.print($"chars: {ok4} {long} {issues[0].reason} {short} {more[0].reason} | ");
    _ = seat_schema.check(&Seat{ .who = "a b", .no = 3 }, &issues);
    io.println($"must: {issues[0].reason} {issues[1].reason} {seat_schema.check(&Seat{ .who = "ab", .no = 4 }, &issues)}");
    // 每一处都报、带着完整的位置；放不下的只数
    const worse = Book{
        .title = "a very long title", .pages = 1, .author = .{ .name = "f", .born = null },
        .tags = &.{ "sf", "", "x", "" }
    };
    var few: [3]schema.Issue = undefined;
    const tags3 = comptime book_schema.with(.{ .tags = schema.array(schema.str().min(1)).max(4).optional() });
    const all = tags3.check(&worse, &few);
    io.println($"deep: {all} {few[0].at}: {few[0].reason}; {few[1].at}: {few[1].reason}; {few[2].at}: {few[2].reason}");
}
