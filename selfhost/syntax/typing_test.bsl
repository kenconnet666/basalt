//*
随便拼起来的记号喂给语法分析和格式化：不崩，出来的每个节点、每条诊断的位置都是文字里顺着的一段。编辑器里的文件大半时间是写到一半的，
语言服务每打一个字就解析一遍；照位置切文字的地方很多，倒着的一段（结尾在开头前面）迟早有一处切崩。

    basalt fuzz selfhost/syntax/typing_test.bsl --release -- 拼起来      # libFuzzer 照覆盖率一直找，找到存在 basalt-out/fuzz
*//
import std.core.collections.{List, RawList};
import std.core.mem;
import std.core.testing;
import std.io;
import .ast;
import .format;
import .lexer;
import .parser;

test const pieces =
    \\a b f T 1 2.5 0x 'c' "s" """ $" $"{ { } ; , : . .. ... .{ .a .! .? ?. ?? ? ! = == != => -> := += + - * / % & && | || ^ ~ < > <= << @ #
    \\( ) [ ] { } () [] {} [_] [*] [:0] |x| |*x| |x, .{} .{.a=1} f(a) a[1..] a.b
    \\const var fn pub if else for while switch return break continue defer errdefer try catch comptime inline struct enum union interface error
    \\import test extern export type opaque and or not in is as where undefined null true Self self u32 []const u8 anyopaque Fn( test "t" { fuzz
    \\#define #include typedef int char func let mut def class public static void new function async await match impl use package std. // //* *// \\
    \\template <typename std::vector<int> std::cout << std::endl List<String> Map<K, V>> record P( data extension guard let when ( synchronized (
    \\public: virtual func fun final mutating instanceof :: 0..< $0 \\( val auto new
    \\void { fn f() void { const x = if (a) else for i in [0.. switch (x) { .a => struct { a: u32, enum { a, b } import std.core.{ pub fn f(
    \\impl use mod package type map[ make( make(map[k]v) func go go.f( interface #[ #[derive(X)] constructor( 'ab' 'a' `${x}` `${
    \\"./geo" from import"fmt" import( {it*2} ->x $0 0u8 1u8; [0u8;4] n=1; ++ i++ this. await &x |v|=> _in private static get set class T{
;

// 字节挑词；最高的一位：后面是换行还是空格，次高的：不隔开
test fn torn(@arena a: mem.Allocator, data: []const u8) []const u8 {
    var words = List([]const u8).init(a);
    for w in pieces.split_whitespace() { words.push(w); }
    var out = List(u8).init(a);
    var k: usize = 0;
    while (k + 1 < data.len) : (k += 2) {
        out.append_slice(words.items[data[k] as usize % words.items.len]);
        out.append_slice(switch (data[k + 1] % 4) { 0 => "\n", 1 => "", else => " " });
    }
    return out.to_owned_slice();
}

test fn check_spans(@arena a: mem.Allocator, text: []const u8) !void {
    var diags = lexer.Diags{ .a };
    const m = parser.parse(a, text, &diags);
    const ordered: Fn(ast.Span) bool = |s| => s.begin <= s.end and s.end as usize <= text.len;
    for d in diags.list.items {
        errdefer io.eprintln($"'{d.message}' is at {d.begin}..{d.end} in:\n{text}");
        try #expect(d.begin <= d.end and d.end as usize <= text.len);
    }
    for s in m.broken { try #expect(ordered(s)); }
    var all = RawList(*ast.Node){};
    for d in m.decls { ast.walk(a, d, &all); }
    for n in all.items {
        errdefer io.eprintln($"a {#tag_name(n.data)} is at {n.span.begin}..{n.span.end} in:\n{text}");
        try #expect(ordered(n.span));
    }
    _ = format.format(a, text);
}

fuzz "随便拼起来的记号：解析、格式化都走得完，位置都是顺着的" |data| {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try check_spans(a, torn(a, data));
}

test "正写到一半的几段：走得完，位置都是顺着的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    for text in [_][]const u8{
        "const f(void a\nf(\n"
    } {
        arena.reset();
        try check_spans(arena.allocator(), text);
    }
}

test "随便拼起来的记号：几千段都走得完，位置都是顺着的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    var seed: u64 = 1;
    for round in [0..4000) {
        arena.reset();
        var data: [60]u8 = undefined;
        for *b in data { // xorshift：每次一样，坏了照轮数就能重来
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            b.* = #trunc(u8, seed >> 32);
        }
        const text = torn(arena.allocator(), data[0 .. 4 + round % 56]);
        errdefer io.eprintln($"round {round}:\n{text}");
        try check_spans(arena.allocator(), text);
    }
}
