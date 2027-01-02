// 写死的路径模式编译期就查：别的框架的写法照字面比一条也对不上，悄悄地全是 404（2027-01-01）
// #not: wasm32, 32bit
import std.http;

fn handle(r: *http.Request) !void {
    if (r.matches(.get, "/rooms/:room")) |p| return r.respond_text(200, p["room"]);
    if (r.matches(.get, "/rooms/{room}")) |_| return; // #error(S035): the part of a path that varies is written ':id'
    if (r.matches(.get, "rooms")) |_| return; // #error(S035): a path starts with '/'
    if (r.matches(.get, "/rooms?all=1")) |_| return; // #error(S035): what's after the '?' isn't in the path
    return r.respond_text(404, "no such page");
}

pub fn main() !void {
    try http.serve(.{}, handle);
}
