// #output: line 3, column 14, $.jobs[1].every: expected Duration as text, found a string that isn't one
// #output: line 1, column 11, $.jobs: expected an array, found a string
// #output: line 1, column 1, $: expected an object
// #output: 250ms
// JSON 没读成：错误附着在哪一行哪个字段、要什么、写的是什么（main 带着它退出时打的就是这句）；读得成的不付代价
import std.core.json;
import std.core.mem;
import std.core.time;
import std.diag;
import std.io;

const Job = struct { every: time.Duration };
const Config = struct { jobs: []const Job };

fn said(a: mem.Allocator, text: []const u8) void {
    var buf: [200]u8 = undefined;
    if (json.parse(Config, a, text)) |c| io.println($"{c.jobs[0].every}")
    else |_| io.println(diag.error_said(&buf));
}

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    said(a, "{ \"jobs\": [\n  { \"every\": \"250ms\" },\n  { \"every\": \"3 parsecs\" } ] }");
    said(a, "{ \"jobs\": \"none\" }");
    said(a, "nope");
    said(a, "{ \"jobs\": [{ \"every\": \"250ms\" }] }");
}
