//*
补全：编译器自己认的那些 .名字——属性的实参（@inline(.always)）、内建的选项（#atomic_store(&x, 1, .release)、#asm 的 .{ .out = … }）。
它们不是哪个枚举的成员，检查器只照名字比，没有类型可以探：在这里照记号认出是哪个的第几个实参，从表里给。

    options.at(text, toks, start)      // 光标前打了一半的名字从 start 开始；不是这种地方是 null

新添一个这样的属性、内建时在 table 里添一行。
*//

import std.core.mem;
import basalt.syntax.lexer;

pub const Option = struct { name: []const u8, docs: []const u8 = "" };

// of 的第几个实参（any：哪个都行；-1：选项的 .{ } 里的字段名）能写哪些
const any: i32 = 100;
const in_braces: i32 = -1;
const Choice = struct { of: []const []const u8, arg: i32 = any, names: []const Option };

const load_orders = [_]Option{
    .{ .name = "acquire", .docs = "what follows stays after it: pairs with a .release store" },
    .{ .name = "relaxed", .docs = "only the value is atomic: orders nothing else" },
    .{ .name = "seq_cst", .docs = "one order for all .seq_cst operations of the program" },
};
const store_orders = [_]Option{
    .{ .name = "release", .docs = "what came before stays before it: pairs with an .acquire load" }, load_orders[1],
    load_orders[2]
};
const both_orders = [_]Option{
    .{ .name = "acq_rel", .docs = "both .acquire and .release" }, load_orders[0], store_orders[0], load_orders[1],
    load_orders[2]
};
const fence_orders = [_]Option{ both_orders[0], load_orders[0], store_orders[0], load_orders[2] };

const table = [_]Choice{
    .{ .of = &.{"@inline"}, .names = &.{
        .{ .name = "always", .docs = "copied into every caller, also in a debug build" },
        .{ .name = "never", .docs = "always a real call" }
    } },
    .{ .of = &.{"@derive"}, .names = &.{
        .{ .name = "eq", .docs = "== and !=, field by field" },
        .{ .name = "hash", .docs = "usable as a key of a HashMap" },
        .{ .name = "order", .docs = "<, <=, > and >=, the fields in order" },
        .{ .name = "format", .docs = "how it prints in $\"{x}\"" },
        .{ .name = "deinit", .docs = "a deinit that releases the fields" }
    } },
    .{ .of = &.{"@layout"}, .names = &.{
        .{ .name = "packed", .docs = "bytes without padding" },
        .{ .name = "std430", .docs = "laid out like a GPU storage buffer" },
        .{ .name = "std140", .docs = "laid out like a GPU uniform buffer" },
        .{ .name = "scalar", .docs = "laid out like a GPU buffer with scalar alignment" }
    } },
    .{ .of = &.{"@float_mode"}, .names = &.{
        .{ .name = "fast", .docs = "may reorder and contract floating point: sums can be vectorized" },
        .{ .name = "strict", .docs = "exactly as written (IEEE), the default" }
    } },
    .{ .of = &.{"@vectorize"}, .names = &.{
        .{ .name = "independent", .docs = "the iterations don't touch each other's memory" },
        .{ .name = "require", .docs = "an error when the release build can't vectorize it" }
    } },
    .{ .of = &.{"@tag"}, .names = &.{.{ .name = "slow", .docs = "only runs with --slow, --tags=slow or when named" }} },
    .{ .of = &.{"#atomic_load"}, .arg = 1, .names = &load_orders },
    .{ .of = &.{"#atomic_store"}, .arg = 2, .names = &store_orders },
    .{ .of = &.{"#atomic_rmw"}, .arg = 1, .names = &.{
        .{ .name = "add" }, .{ .name = "sub" }, .{ .name = "xchg", .docs = "store the value, give the old one" },
        .{ .name = "and_" }, .{ .name = "or_" }, .{ .name = "xor" }, .{ .name = "nand" }, .{ .name = "min" },
        .{ .name = "max" }
    } },
    .{ .of = &.{"#atomic_rmw"}, .arg = 3, .names = &both_orders },
    .{ .of = &.{ "#atomic_cmpxchg", "#atomic_cmpxchg_weak" }, .arg = 3, .names = &both_orders },
    .{ .of = &.{ "#atomic_cmpxchg", "#atomic_cmpxchg_weak" }, .arg = 4, .names = &load_orders },
    .{ .of = &.{"#fence"}, .names = &fence_orders },
    .{ .of = &.{"#branch_hint"}, .names = &.{
        .{ .name = "likely", .docs = "this branch is the usual one" },
        .{ .name = "unlikely", .docs = "this branch is rarely taken" },
        .{ .name = "cold", .docs = "this branch is almost never taken: kept away from the hot code" },
        .{ .name = "unpredictable", .docs = "either way: prefer code without a branch" }
    } },
    .{ .of = &.{"#gpu_id"}, .names = &.{
        .{ .name = "global", .docs = "this invocation among all" }, .{ .name = "local", .docs = "within its group" },
        .{ .name = "group", .docs = "which group" }, .{ .name = "groups", .docs = "how many groups" }
    } },
    .{ .of = &.{"#Int"}, .arg = 0, .names = &.{ .{ .name = "signed" }, .{ .name = "unsigned" } } },
    .{ .of = &.{"#asm"}, .arg = in_braces, .names = &.{
        .{ .name = "out", .docs = "the output: .{ \"=r\", T }" },
        .{ .name = "in", .docs = "the inputs: .{ .{ \"r\", value }, … }" },
        .{ .name = "clobber", .docs = "registers and memory it changes: .{ \"memory\", \"cc\" }" },
        .{ .name = "pure", .docs = "no side effects: removable when the output isn't used" }
    } },
    .{ .of = &.{"#prefetch"}, .arg = in_braces, .names = &.{
        .{ .name = "rw", .docs = ".read or .write: what the line is about to be used for" },
        .{ .name = "locality", .docs = "0 to 3: how long it stays useful" }
    } },
    .{ .of = &.{"#store"}, .arg = in_braces, .names = &.{
        .{ .name = "nontemporal", .docs = "write around the cache (a vector)" },
        .{ .name = "stride", .docs = "elements from one column to the next (a matrix)" }
    } },
    .{ .of = &.{"#load"}, .arg = in_braces, .names = &.{
        .{ .name = "stride", .docs = "elements from one column to the next (a matrix)" }
    } },
};

/// 光标前的 .名字 从 start 开始，它在哪个属性、内建的第几个实参上：能写的那几个；不归这里管是 null
pub fn at(
    a: mem.Allocator, text: []const u8, toks: []const lexer.Token, start: u32, kinds: []const []const u8
) ?[]const Option {
    var i: usize = 0;
    while (i < toks.len and toks[i].kind != .eof and toks[i].end <= start) i += 1;
    if (i < 2 or toks[i - 1].kind != .dot) return null; // 前面是 .
    // . 前面是 ( , .{ 才是新的一项，不然是取成员（p.）
    const before = toks[i - 2].kind;
    if (before != .l_paren and before != .comma and before != .dot_brace) return null;
    var arg: i32 = 0;
    var braces = false; // 已经出了一层 .{ }
    var depth: usize = 0;
    var k = i - 1;
    while (k > 0) {
        k -= 1;
        switch (toks[k].kind) {
            .r_paren, .r_bracket, .r_brace => depth += 1,
            .l_bracket, .l_brace => { if (depth == 0) return null else depth -= 1; },
            .dot_brace => {
                if (depth != 0) { depth -= 1; continue; }
                if (braces) return null;
                braces = true;
                arg = 0;
            },
            .comma => { if (depth == 0) arg += 1; },
            .semicolon => { if (depth == 0) return null; },
            .l_paren => {
                if (depth != 0) { depth -= 1; continue; }
                if (k == 0) return null;
                const name = toks[k - 1];
                if (name.kind != .annotation and name.kind != .builtin) return null;
                return named(a, text[name.begin..name.end], if (braces) in_braces else arg, kinds);
            },
            else => {},
        }
    }
    return null;
}

fn named(a: mem.Allocator, of: []const u8, arg: i32, kinds: []const []const u8) ?[]const Option {
    if (of == "@allow" and arg >= 0) { // 警告的种类：检查器那边的表
        const out = mem.alloc(a, Option, kinds.len);
        for *o, k in out, kinds { o.* = .{ .name = k, .docs = "kind of warning" }; }
        return out;
    }
    for x in table { if ((x.arg == arg or (x.arg == any and arg >= 0)) and x.of.contains(of)) return x.names; }
    return null;
}

import std.core.fmt;
import std.core.testing;
import basalt.syntax.lexer.{Diags};

test "属性、内建的固定名字：照是第几个实参给；取成员的、嵌在里面别的调用里的不算" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    // 光标在 | 那里
    const given: Fn([]const u8) []const u8 = |written| => {
        const start = written.index_of("|").!;
        const code = fmt.alloc_print(a, $"{written[0..start]}{written[start + 1 ..]}");
        var diags = Diags{ .a };
        defer diags.deinit();
        const xs = at(a, code, lexer.lex(a, code, &diags), start as u32, &.{ "unused", "doc" }) ?? return "-";
        var names = mem.alloc(a, []const u8, xs.len);
        for *o, x in names, xs { o.* = x.name; }
        return names.join(a, " ");
    };
    try #expect(given("@inline(.|)") == "always never" and given("@allow(.doc, .|)") == "unused doc");
    try #expect(given("#atomic_rmw(&n, .|").starts_with("add sub xchg"));
    try #expect(given("#atomic_rmw(&n, .add, f(1, 2), .|)").starts_with("acq_rel acquire"));
    try #expect(given("_ = #atomic_cmpxchg(&n, 0, 1, .acquire, .|);") == "acquire relaxed seq_cst");
    try #expect(given("#atomic_store(&x, 1, .|") == "release relaxed seq_cst" and given("#atomic_store(&x, .|") == "-");
    try #expect(given("#asm(\"cpsid i\", .{ .|") == "out in clobber pure");
    try #expect(given("#asm(\"mrs {0}, primask\", .{ .out = .{ \"=r\", u32 }, .|") == "out in clobber pure");
    try #expect(given("#asm(\"\", .{ .in = .{ .|") == "-" and given("#atomic_load(p.|") == "-");
    try #expect(given("#atomic_store(&x, f(.|") == "-" and given("draw(.|") == "-" and given("x = .|") == "-");
}
