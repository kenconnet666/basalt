// 照 Zig 写进来的内建（@intCast(x)、@sizeOf(T)、@memset(xs, 0)）在这里怎么写。解析时报的和检查时报的（要看类型的转换、
// 标准库的函数：front/sema/from_zig.bsl）共用这里的模板

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.core.text.ascii;

/// 一个内建在这里怎么写。ours：能直接换上的名字（'#size_of'、Self）；write：整个调用换成什么（模板，见 fill）；
/// cast：转换，要看目标的类型，检查时才说得出来；都没有的只说（said）
pub const Builtin = struct { said: []const u8, ours: []const u8 = "", write: []const u8 = "", cast: bool = false };

pub fn builtin(word: []const u8) ?Builtin {
    const same = switch (word) {
        "@TypeOf" => "#TypeOf", "@sizeOf" => "#size_of", "@alignOf" => "#align_of", "@offsetOf" => "#offset_of",
        "@bitSizeOf" => "#bits", "@typeName" => "#type_name", "@tagName" => "#tag_name", "@errorName" => "#error_name",
        "@field" => "#field", "@hasField" => "#has_field", "@hasDecl" => "#has_decl", "@unionInit" => "#union_init",
        "@intFromPtr" => "#int_from_ptr", "@min" => "#min", "@max" => "#max", "@abs" => "#abs", "@sqrt" => "#sqrt",
        "@sin" => "#sin", "@cos" => "#cos", "@tan" => "#tan", "@exp" => "#exp", "@exp2" => "#exp2", "@log" => "#log",
        "@log2" => "#log2", "@log10" => "#log10", "@floor" => "#floor", "@ceil" => "#ceil", "@round" => "#round",
        "@ctz" => "#ctz", "@clz" => "#clz", "@popCount" => "#pop_count", "@byteSwap" => "#byte_swap",
        "@bitReverse" => "#bit_reverse", "@panic" => "#panic", "@trap" => "#trap", "@breakpoint" => "#breakpoint",
        "@src" => "#src", "@returnAddress" => "#return_address", "@frameAddress" => "#frame_address",
        "@embedFile" => "#embed_file", "@compileError" => "#compile_error", "@setEvalBranchQuota" => "#eval_quota",
        "@splat" => "#splat",
        "@Vector" => "#Vector",
        "@constCast" => "#const_cast",
        "@volatileCast" => "#volatile_cast",
        "@This" => "Self",
        else => ""
    };
    if (same.len != 0) return .{ .said = if (same == "Self") "'Self'" else "", .ours = same };
    return switch (word) {
        "@as", "@intCast", "@floatCast", "@floatFromInt", "@intFromFloat", "@ptrCast", "@alignCast", "@enumFromInt",
        "@intFromEnum", "@intFromBool", "@truncate", "@bitCast", "@ptrFromInt" => .{ .said = "", .cast = true },
        "@typeInfo" => .{ .said = "asked a piece at a time: '#type_kind(T)', '#fields(T)', '#elem(T)', '#params(F)'" },
        "@memcpy" => .{ .said = "'mem.copy(to, from)'", .ours = "mem.copy" },
        "@memmove" => .{ .said = "'mem.copy(to, from)'", .ours = "mem.copy" },
        "@memset" => .{ .said = "'xs.fill(value)'", .write = "$r0.fill($1)" },
        "@divTrunc", "@divExact" => .{ .said = "'a / b' (toward zero)", .write = "($o0 / $o1)" },
        "@divFloor" => .{ .said = "'num.div_floor(a, b)' (import std.core.num)", .write = "num.div_floor($0, $1)" },
        "@reduce" => .{
            .said = "'#reduce_add(v)', '#reduce_min(v)', '#reduce_max(v)', …: the operation is in the name",
            .write = "#reduce_$n0($1)"
        },
        "@mod" => .{ .said = "'num.wrap(a, b)', in [0, b) (import std.core.num)", .write = "num.wrap($0, $1)" },
        "@rem" => .{ .said = "'a % b' (the sign of a)", .write = "($o0 % $o1)" },
        else => null
    };
}

/// 模板里的 $0…$9 换成实参的原文。前面带一个字母的：$r0 当方法的接收者（去掉前面的 &，&.{ … } 写成 [_][]const u8{ … }，
/// 该套括号的套上），$o0 当运算数（该套括号的套上），$e0 放在 == 一边（8 as usize 不套），$s0 单个的字符写成字符串（',' → ","），$n0 枚举成员的名字（.Add → add），
/// $d0 指针指着的那个（&x → x，p → p.*）。
/// 实参不够是空
pub fn fill(a: mem.Allocator, template: []const u8, args: []const []const u8) []const u8 {
    var out = List(u8).init(a);
    defer out.deinit();
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] != '$') {
            out.push(template[i]);
            continue;
        }
        const kind = template[i + 1];
        if (!ascii.is_digit(kind)) i += 1;
        i += 1;
        const at = (template[i] - '0') as usize;
        if (at >= args.len) return "";
        const text = args[at];
        switch (kind) {
            'r' => {
                if (text.starts_with("&.{")) out.append_slice("[_][]const u8");
                out.append_slice(
                    if (text.starts_with("&.{")) text[2..]
                        else if (text.starts_with("&")) text[1..]
                        else operand(a, text)
                );
            },
            'o' => out.append_slice(operand(a, text)),
            'd' => if (text.starts_with("&")) out.append_slice(text[1..])
                else { out.append_slice(operand(a, text)); out.append_slice(".*"); },
            'e' => out.append_slice(side(a, text)), // 放在 == 一边的
            'n' => for ch in text { if (ch != '.') out.push(ascii.to_lower(ch)); }, // .Add → add
            's' => {
                if (text == "'\"'") {
                    out.append_slice("\"\\\"\"");
                } else if (text.len > 2 and text[0] == '\'' and text[text.len - 1] == '\'') {
                    out.push('"');
                    out.append_slice(text[1 .. text.len - 1]);
                    out.push('"');
                } else {
                    out.append_slice(text);
                }
            },
            else => out.append_slice(text),
        }
    }
    return out.to_owned_slice();
}

/// 放在 == 一边的：8 as usize 不用括号（as 结合得紧），别的同 operand
pub fn side(a: mem.Allocator, s: []const u8) []const u8 {
    if (s.split_once(" as ")) |x| if (operand(a, x.head) == x.head and operand(a, x.tail) == x.tail) return s;
    return operand(a, s);
}

/// 一段表达式的原文；最外层有空白或者运算符（a + b）的套上括号，好接 .len、as
pub fn operand(a: mem.Allocator, s: []const u8) []const u8 {
    var depth: i32 = 0;
    var quote: u8 = 0; // 在字符串、字符里
    for ch, i in s, [0..) {
        if (quote != 0) {
            if (ch == quote and s[i - 1] != '\\') quote = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            quote = ch;
            continue;
        }
        if (ch == ')' or ch == ']' or ch == '}') depth -= 1;
        const suffix = i > 0 and s[i - 1] == '.' and (ch == '!' or ch == '*') // x.!、p.*、x?.y：还是一整个
            or ch == '?' and i + 1 < s.len and s[i + 1] == '.';
        if (depth == 0 and !suffix and !ascii.is_ident(ch) and ch not in .{
            '.', '#', '@', '(', ')', '[', ']', '{', '}'
        })
            return fmt.alloc_print(a, $"({s})");
        if (ch == '(' or ch == '[' or ch == '{') depth += 1;
    }
    return s;
}

test "模板：接收者、运算数、字符写成字符串" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    try #expect(operand(a, "p.!.what") == "p.!.what" and operand(a, "q.*") == "q.*" and operand(a, "a?.b") == "a?.b");
    try #expect(operand(a, "a + b") == "(a + b)"
        and operand(a, "!x") == "(!x)"
        and operand(a, "a.b * c") == "(a.b * c)");
    try #expect(fill(a, "$r0.fill($1)", &.{ "&xs", "0" }) == "xs.fill(0)");
    try #expect(fill(a, "($o0 / $o1)", &.{ "a + b", "f(x, 2)" }) == "((a + b) / f(x, 2))");
    try #expect(fill(a, "$r1.split($s2)", &.{ "u8", "line", "','" }) == "line.split(\",\")");
    try #expect(fill(a, "$r2.join($0, $1)", &.{ "a", "\", \"", "&.{ x, y }" })
        == "[_][]const u8{ x, y }.join(a, \", \")");
    try #expect(operand(a, "\"a b\"") == "\"a b\"" and operand(a, "!x") == "(!x)");
    try #expect(fill(a, "$1", &.{"x"}) == "");
}
