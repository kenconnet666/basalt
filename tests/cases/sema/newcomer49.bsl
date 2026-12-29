// 写跟踪文件的汇总、反向代理时撞上的（2026-12-28）
import std.core.json;
import std.core.mem;
import std.http;
import std.io.event; // #error(S012): what the folder 'event' has for others is given out by 'std.io': 'import std.io.{Evented,

const Trace = struct { traceEvents: []const u8 = "" }; // #error(S107): field 'traceEvents' should be snake_case: 'trace_events'

fn show(req: *http.Request) !void {
    for h in req.head.headers { _ = h; } // #error(S012): 'headers' is a method; call it: 'headers()'
}

pub fn main() !void {
    const a = mem.c_allocator();
    _ = try json.from_text(Trace, a, "{}"); // #error(S012): text is read into a type by 'json.parse(T, a, text)'
    _ = try json.unmarshal(Trace, a, "{}"); // #error(S012): text is read into a type by 'json.parse(T, a, text)'
    try http.serve(.{}, show);
    _ = event;
}
