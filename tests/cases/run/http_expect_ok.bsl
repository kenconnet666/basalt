// 没办成的回应当错误：带着状态、网址（不带密钥）、对面说的；网址、查询照字段拼
// #not: wasm32
// #output: /v1/pets/a%2Fb/photos?limit=10&q=%E7%8C%AB%20%26&tag=x&tag=y
// #output: 404 Not Found from http://127.0.0.1/v1/pets/9: no such pet (id 9)
// #output: 500 Internal Server Error from http://127.0.0.1/page
// #output: bad_segment
import std.core.fmt;
import std.core.text.url;
import std.diag;
import std.heap;
import std.http;
import std.io;

fn answer(r: *http.Request) !void {
    if (r.path() == "/page") return r.respond_html(500, "<h1>oops</h1>");
    if (r.path().ends_with("/9")) return r.respond(404, &.{}, "no such pet\n(id 9)\n");
    return r.respond(200, &.{}, r.head.target);
}

pub fn main() !void {
    try http.with_server(heap.gpa(), answer, |s| => {
        const api = s.url("/v1/");
        const cursor: ?[]const u8 = null;
        const at = try url.build(s.a, api, .{ "pets", "a/b", "photos" }, .{ .limit = 10 as u32, .q = "猫 &", .tag = &.{ "x", "y" }, .cursor });
        const res = try s.client().fetch(at);
        defer res.deinit();
        try res.expect_ok();
        io.println($"{try res.read_all(s.a)}");
        for path in [_][]const u8{ "/v1/pets/9?key=secret", "/page" } {
            const bad = try s.fetch(path);
            defer bad.deinit();
            bad.expect_ok() catch {
                var buf: [300]u8 = undefined;
                const said = diag.error_said(&buf);
                io.println($"{said.replace(s.a, fmt.alloc_print(s.a, $":{s.port}"), "")}"); // 端口每回不一样
            };
        }
        const empty = ""; // 空的 id：不会变成 DELETE /v1/pets/
        _ = url.build(s.a, api, .{ "pets", empty }, .{}) catch |e| { io.println($"{e}"); return; };
    });
}
