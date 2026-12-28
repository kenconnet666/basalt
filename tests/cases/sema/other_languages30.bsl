// Zig 标准库的路径：指到这里真有的东西；没有那个模块、那个名字的不让人去 import（2026-12-28）
const Job = struct { id: u32 };
const Kind = enum { a, b };

fn f(buf: []u8, text: []const u8) !void {
    const start = std.time.milliTimestamp(); // #error(S001): in this standard library it's 'time.Instant.now' ('import std.core.time;' or the name from it)
    std.time.sleep(10); // #error(S001): in this standard library it's 'thread.sleep' ('import std.thread;' or the name from it)
    var prng = std.rand.DefaultPrng.init(42); // #error(S001): in this standard library it's 'random.Random'
    std.log.info("made", .{}); // #error(S001): 'import std.diag.log;' at the top, then 'log.info'
    std.process.exit(1); // #error(S001): 'import std.io.process;' at the top, then 'process.exit'
    var map = std.StringHashMap(u32).init(buf); // #error(S001): in this standard library it's 'HashMap([]const u8, V)'
    const v = std.meta.stringToEnum(Kind, text); // #error(S012): it's written 'fmt.parse_enum(Kind, text)'
    const h = std.hash.Wyhash.hash(0, text); // #error(S012): it's written 'hash.rapidhash(text, 0)'
    const e = std.base64.standard.Encoder; // #error(S001): no module 'std.base64.standard': 'base64' is a module of the package std.core, import 'std.core.base64'
    const m = std.meta.activeTag(3); // #error(S001): no module 'std.meta': there's nothing to import: types are looked at with builtins
    try std.json.stringify(v, .{}, buf); // #error(S012): there's no 'json.stringify' here: a value is written with 'json.pretty(a, value)' (to text, indented) or 'json.write(writer, value)' (on one line)
    _ = .{ start, prng, map, h, e, m };
}
