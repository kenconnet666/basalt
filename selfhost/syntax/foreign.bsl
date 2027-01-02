//*
别的语言的写法：解析时认出来，说这里怎么写，能直接换的带改法（basalt fix 套用），照它的意思接着解析——后面的照常查。
解析器（parser.bsl）在认不出来、或者看着就是别的语言的地方来问；要看类型的（格式串、转换、标准库的函数）在检查时说（sema 的 phrasebook.bsl、from_zig.bsl）。
报法有两种：Parser.remark 说完接着走（这条语句不算坏的），Parser.error_at 是照对的写法也接不下去的。
*//

import std.core.collections.{List, RawList};
import std.core.fmt;
import std.core.mem;
import .ast;
import .zig;
import .lexer.{Tok, Fix};
import .ast.{Capture, Attr, Node, Param, PatField, Prong, Span, VarDecl};

// 看着像类型的名字（认别的语言的写法时用：int a 还是 a i32）：内建的、别的语言常见的、大写开头的
pub fn type_word(word: []const u8) bool {
    if (word.len == 0) return false;
    if (word[0] >= 'A' and word[0] <= 'Z') return true;
    if (word.len >= 2 and (word[0] == 'i' or word[0] == 'u' or word[0] == 'f')) {
        var digits = true;
        for c in word[1..] { digits = digits and c >= '0' and c <= '9'; }
        if (digits) return true;
    }
    for w in ([_][]const u8{
        "bool", "usize", "isize", "void", "int", "uint", "long", "short", "float", "double", "char", "byte", "string",
        "str", "boolean", "size_t", "unsigned", "auto"
    }) {
        if (word == w) return true;
    }
    return false;
}

// 带括号的逐项循环各段的记号下标
pub const ItemsFor = struct { name: usize, sep: usize, close: usize };

// C 式数数的 for 各段的记号下标：名字；lo、hi 的头一个记号和结束的分号；右括号
// 一串记号 [from, to)
pub const TokenRange = struct { from: usize, to: usize };

// Zig 的 for (xs, 0..) |x, i|：各个序列、两个 | 的下标
pub const ZigFor = struct { items: []const TokenRange, bar: usize, end: usize };

pub const CountingFor = struct {
    name: usize,
    lo: usize,
    lo_end: usize,
    hi: usize,
    hi_end: usize,
    close: usize,
    inclusive: bool, // i <= hi
    steady: bool, // hi 只是名字、数、取字段
};

// ---------------------------------------------------------------- 说法和改法：在 P001 里接着说这里怎么写

// 别的语言的写法：解析不下去时（要报“expected what”了）认得出来的，说这里怎么写，代替那句泛泛的。
// 只看当前记号和它前面一两个；别处顺着解析下去的几种（&&、||、elif、->、case）在各自的地方（logic_word、if_expr、fn_decl、switch_expr）
pub fn foreign_way(p: *const Parser, what: []const u8) ?[]const u8 {
    const k = p.cur();
    if (k == .question and p.peek(1) == .colon and p.glued(p.pos)) // a ?: b（Kotlin、C 的扩展）
        return "a value to use when it's null is written with '??': 'x ?? other'";
    if (k == .question and p.pos > 0 and p.kind_at(p.pos - 1) == .dot and p.glued(p.pos - 1)) // a.?（Zig）
        return "taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)";
    if (k == .question) return "there's no '?:' here: write 'if (cond) a else b'";
    if (k == .colon and p.peek(1) == .eq and p.glued(p.pos))
        return "there's no ':=' here: declare a name with 'const NAME = …' ('var' when it changes)";
    if (k == .colon and p.peek(1) == .colon and p.glued(p.pos))
        return "'::' is written '.' here ('Color.red', 'io.println')";
    if (k == .kw_if and what == "';'" and !p.newline_before())
        return "a conditional value puts the condition first: 'if (cond) a else b'";
    if (k == .lt and p.pos > 0 and p.kind_at(p.pos - 1) == .dot2 and p.glued(p.pos - 1)) // 0..<10（Swift、Kotlin）
        return "a range that leaves its end out closes with ')': 'for i in [0..10)'";
    if (k == .colon and what == "']'" and p.peek(1) == .int_lit) // xs[0..n :0]（Zig）
        return "a slice that ends in 0 is made by the call that copies it, 'c.dupe_z(a, xs[0..n])' (import std.core.c), or said with 'as' when the 0 is there: 'xs[0..n] as [:0]const u8'";
    if (k == .colon and what == "']'") // [String: Int]（Swift）
        return "a map's type is 'HashMap([]const u8, i32)' (import std.core.collections.{HashMap})";
    if (k == .identifier and what == "';'" and p.cur_text() == "instanceof")
        return "a value's type is known when compiling; which variant a union holds is asked with 'is': 'x is .dog'";
    if (k == .dot2 and what == "';'") // const r = 0..3;
        return "a range isn't a value: write it where it's used, 'for i in [0..3)' or 'xs[0..3]' (to keep one, keep its two ends)";
    if (typeless_var(p, what)) return "the type follows a colon: 'var NAME: TYPE = …'";
    if (k == .lt and what == "'('")
        return "type parameters are ordinary parameters here: 'fn first(T: type, xs: []const T) T'; or name one where it's first used, with a '$' ('xs: []const $T')";
    if (k == .lt and p.pos > 0) { // const Box<T> = …、struct<T> { … }：带类型参数的类型
        const prev = p.kind_at(p.pos - 1);
        const after_const = prev == .identifier and p.pos >= 2 and p.kind_at(p.pos - 2) == .kw_const;
        if (after_const or prev == .kw_struct or prev == .kw_enum or prev == .kw_union or prev == .kw_interface)
            return "a type with type parameters takes them in parentheses after its name, like a function: 'const Box(T: type) = struct { v: T };'";
    }
    if (k == .lt and angle_close(p) != 0) {
        const name = p.text(p.pos - 1);
        if (name == "Result" or name == "Expected")
            return "a result that may be an error is written '!T' (the function returns the error: 'return error.name;')";
        if (name == "Option" or name == "Optional" or name == "Maybe")
            return "a value that may be missing has the type '?T' ('null' when there is none)";
        return "type arguments go in parentheses: 'List(i32)'";
    }
    if (k == .fat_arrow and bare_lambda(p) != p.pos)
        return "a lambda's parameters go between bars: '|x| => x + 1'";
    if (assign_in_condition(p, what)) return "'=' assigns: to compare write '==' (a condition can't assign)";
    if ((what.starts_with("a field") or what.starts_with("a method, 'use'")) and k == .identifier) { // 类型体里
        const word = p.cur_text();
        if (word == "constructor" or word == "__init__" or word == "destructor")
            return "there's no constructor: a value is made with 'T{ .field = … }', or by a function of the type that returns one ('pub fn init(x: i32) Self { return .{ .x = x }; }')";
        // find(name: string): User { … }、async load() { … }、get size() { … }
        const n: usize = if (p.peek(1) == .identifier) 1 else 0;
        if (p.peek(n + 1) == .l_paren) return fmt.alloc_print(
            p.a,
            $"a method starts with 'fn' and takes the value it's called on first: 'fn {p.text(p.pos + n)}(self: *Self, …) RETURN_TYPE {{ … }}'"
        );
    }
    if (what.starts_with("a declaration")) {
        const word = p.cur_text();
        if (word == "using"
                or word == "include"
                or word == "require"
                or word == "from"
                or word == "use"
                or word == "#include")
            return "a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')";
        if (word == "package" or word == "module" or word == "namespace")
            return fmt.alloc_print(
                p.a,
                $"there's no '{word}' line here: a file is a module by where it sits (the file util.bsl in the folder app is 'import app.util;')"
            );
        if (k == .identifier and p.peek(1) == .identifier and p.peek(2) == .l_paren)
            return "a function is declared 'fn NAME(a: TYPE) RETURN_TYPE { … }': 'fn' first, the return type after the ')'";
        for w in ([_][]const u8{ "function", "func", "def", "fun" }) {
            if (word == w) return "a function is declared with 'fn': 'fn name(a: i32) i32 { … }'";
        }
        if ((k == .identifier and (p.peek(1) == .l_paren or p.peek(1) == .dot))
                or k in .{ .kw_if, .kw_for, .kw_while, .kw_return, .kw_switch, .l_brace })
            return "statements go inside a function; the program starts in 'pub fn main() void { … }'";
        if (word == "typedef") return "a type alias is a constant: 'const Count = i32;'";
        if (word == "impl") return "there's no 'impl' here: a type's methods are written inside its braces";
        for w in ([_][]const u8{ "class", "struct", "enum", "union", "interface", "type" }) {
            if (word == w)
                return "a type is declared as a value: 'const Name = struct { … };' (also enum, union, interface)";
        }
        return null;
    }
    if (p.pos == 0) return null;
    const before = p.kind_at(p.pos - 1);
    if (what == "a name" and before == .kw_import and k == .string_lit)
        return "'import' takes a module path, not a file name in quotes: 'import std.io;'";
    // (a: i32) => …：别的语言的 lambda
    if (what == "')'"
            and k == .colon
            and before == .identifier
            and p.pos >= 2
            and p.kind_at(p.pos - 2) == .l_paren)
        return "a lambda's parameters go between bars: '|a: i32| => a + 1'";
    // (i32)x：C 的转换
    if (what == "';'"
            and before == .r_paren
            and p.pos >= 3
            and p.kind_at(p.pos - 3) == .l_paren
            and p.kind_at(p.pos - 2) == .identifier
            and type_word(p.text(p.pos - 2))
            and (k == .identifier or k == .int_lit or k == .float_lit or k == .l_paren))
        return "a conversion is written after the value: 'x as i32'";
    if (what == "';'" and p.comment_ends_line())
        return "expected ';' before the comment: '//' starts a comment here (dividing whole numbers is '/')";
    if (what == "']'" and k == .kw_for) // [x * x for x in xs if x > 2]
        return "a list isn't built with a 'for' inside brackets: 'seq.items(xs).filter(|x| => x > 2).map(|x| => x * x).collect(a)' (import std.core.seq), or push in a loop";
    if (what == "';'" and k == .comma) { // a, b = b, a;、const a = 1, b = 2;
        const first = p.kind_at(p.stmt_from);
        if (first == .kw_const or first == .kw_var)
            return "each name gets its own declaration: 'const a = 1; const b = 2;'";
        if (first == .identifier and p.peek(1) == .identifier and p.peek(2) == .colon) // area, err := f()
            return "an error isn't a second value: 'const area = try f();' hands it to the caller, 'const area = f() catch |err| { … };' handles it here";
        if (first == .identifier)
            return "several names are set at once in braces: '.{ a, b } = .{ b, a };'";
    }
    if (what == "an expression") {
        if (k == .lt and p.peek(1) == .minus and p.glued(p.pos)) // <-ch
            return "a value is taken from a channel with 'ch.recv()' (null once it's closed and empty)";
        if (k == .gt and before == .shr and p.glued(p.pos - 1))
            return "there's no '>>>' here: '>>' on an unsigned integer already shifts zeros in (convert first, '(x as u32) >> 1')";
        if (k == .percent and before == .shl and p.glued(p.pos - 1))
            return "there's no '<<%' here: '<<' already drops the bits shifted out ('<<|' stops at the largest value)";
        if (k == .gt and before == .lt_eq and p.glued(p.pos - 1))
            return "there's no '<=>' here: compare with '<', '==' and '>'";
        if (k == .eq and (before == .star_star or before == .question2) and p.glued(p.pos - 1)) {
            const op = p.text(p.pos - 1);
            return fmt.alloc_print(p.a, $"there's no '{op}=' here: write it out, 'x = x {op} …'");
        }
        if (k == .plus and before == .eq and p.glued(p.pos - 1))
            return "'=+' isn't an operator: adding to a name is 'x += 1'";
        if (k == .plus) return "there's no unary '+' here: write the number as it is";
        if (k == .kw_extern and p.peek(1) == .kw_fn) // speak: *const extern fn (…) i32
            return "a pointer to a function is '*fn (…) R', C's and basalt's alike: there's no 'extern' in the type";
        if (brackets_after_type(p)) return "a slice type has the brackets in front: '[]i32'";
        if (before == .r_bracket
                and p.pos >= 3
                and p.kind_at(p.pos - 3) == .l_bracket
                and p.kind_at(p.pos - 2) == .identifier
                and type_word(p.text(p.pos - 2))) // xs: [i32]
            return "a slice type has empty brackets in front: '[]i32' (an array says how many: '[3]i32')";
        if (before == .eq and p.cur_text() in .{ "@derive", "@layout", "@flags" }) // const P = @derive(.eq) struct { … }
            return fmt.alloc_print(
                p.a,
                $"'{p.cur_text()}(…)' goes in front of the declaration: '{p.cur_text()}(…) const Name = struct {{ … }};'"
            );
        if (p.cur_text() == "@import")
            return "a module is brought in with 'import' at the top of the file: 'import std.io;' (names from it: 'import std.io.{println};')";
        if (k == .plus_plus) return "there's no '++i' here: write 'i += 1' as its own statement";
        if (before == .plus_plus) return "there's no 'i++' here: write 'i += 1'";
        if (before == .minus and p.pos >= 2 and p.kind_at(p.pos - 2) == .minus and p.glued(p.pos - 2))
            return "there's no 'i--' here: write 'i -= 1'";
        if (before == .minus and k == .gt and p.glued(p.pos - 1))
            return "there's no '->' here: a pointer's fields are reached with '.' ('p.x')";
        return null;
    }
    if (what == "';'" and p.is_ident("with") and p.peek(1) == .l_brace)
        return "there's no 'with' here: copy the value and change the copy ('var q = p; q.x = 2;')";
    if (before != .identifier) return null;
    const word = p.text(p.pos - 1);
    if (word == "throws")
        return "there's no 'throws' here: a function that can fail has '!' in front of its return type ('fn f() !void')";
    if (what == "'=>'") {
        if (word == "case" or word == "default")
            return "a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'";
        return null;
    }
    if (word == "not") return "'not' is written '!' here ('!done'); only 'not in' and 'is not' use the word";
    if (word == "lambda") return "a lambda is written with its parameters between bars: '|x| => x + 1'";
    if (what == "';'") {
        if (word == "goto")
            return "there's no 'goto' here: a loop takes a label ('outer: while (…) { … break :outer; }'), and cleanup runs with 'defer'";
        if (word == "using" and (k == .kw_var or k == .kw_const or k == .identifier))
            return "what has to be closed is closed by a 'defer' on the next line: 'var f = …; defer f.close(io);'";
        if (word == "await") return "there's no 'await' here: a call already waits for its result";
        if (word == "assert")
            return "there's no 'assert' here: write 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')";
        if (word == "del" or word == "delete")
            return "nothing is deleted by hand here: a local lasts until its block ends; memory from an allocator goes back with 'mem.free(a, s)' / 'mem.destroy(a, p)', a map's entry with 'm.remove(key)'";
        if (word == "go" or word == "spawn")
            return "a call runs to its end here: to run it alongside, start a thread, 'thread.spawn(a, .{}, f, .{ args })' (import std.thread)";
    }
    if (k == .identifier
            and what != "';'"
            and (word == "unsigned" or word == "signed" or word == "long" or word == "short"))
        return "C's 'unsigned int', 'long long' and the like are sized types here: u8, u16, u32, u64, i8, i16, i32, i64 (usize for a size)";
    if (k == .dot3)
        return "nothing is spread with '...' here: a tuple's elements become the arguments with '#call(f, args)'; a function that takes any number of them takes a slice, 'xs: []const T', and is given '&.{ a, b }'";
    if (word == "yield")
        return no_yield;
    if (word == "throw" or word == "raise")
        return "there's no 'throw' here: an error is returned, 'return error.name;'";
    if (word == "new")
        return "there's no 'new' here: write 'T{ .field = … }', or call the type's own function ('T.init(…)')";
    if (word == "loop" and k == .l_brace) return "there's no 'loop' here: write 'while (true) { … }'";
    if (word == "match" and what == "';'")
        return "'match' is written 'switch' here, with the value in parentheses: 'switch (value) { … }'";
    if (word == "f" and k == .string_lit and p.glued(p.pos - 1))
        return "text with values in it is written with a '$' in front: '$\"n = {n}\"'";
    if (k != .identifier) return null;
    for w in ([_][]const u8{ "let", "val", "auto", "final", "mut", "local", "dim" }) {
        if (word == w) return "a name is declared with 'const NAME = …' ('var' when it changes)";
    }
    // 类型 名字 = …;（C 的声明）：前面那个名字是一条语句的开头，后面跟着名字再跟 = 或 ;
    const starts = p.pos < 2 or switch (p.kind_at(p.pos - 2)) {
        .semicolon, .l_brace, .r_brace => true,
        else => false,
    };
    if (starts and what == "';'" and (p.peek(1) == .eq or p.peek(1) == .semicolon))
        return "a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)";
    return null;
}

// foreign 认出来的里面，换一下记号就对的几种的改法：i++ / i--、not x、throw / raise
pub fn foreign_fix(p: *Parser, what: []const u8) ?Fix {
    if (p.pos == 0) return null;
    const before = p.t[p.pos - 1];
    if (p.cur() == .colon and p.peek(1) == .colon and p.glued(p.pos))
        return p.written(p.cur_span().to(p.span_of(p.pos + 1)), ".");
    if (typeless_var(p, what)) return p.written(.{ .begin = before.end, .end = before.end }, ":");
    if (p.cur() == .lt and what == "'('") return generic_header(p);
    if (what == "';'" and p.cur() == .comma) return several_at_once(p);
    if (p.cur() == .lt and what != "'('" and angle_close(p) != 0) {
        // List<i32>、Map<K, List<V>>：尖括号都换成圆括号（里面只有类型的记号）
        const close = angle_close(p);
        const text = mem.dupe(p.a, u8, p.cut(p.cur_span().begin, p.t[close].end));
        for *ch in text {
            if (ch.* == '<') ch.* = '(';
            if (ch.* == '>') ch.* = ')';
        }
        return p.written(p.cur_span().to(p.span_of(close)), text);
    }
    if (p.cur() == .fat_arrow and bare_lambda(p) != p.pos) {
        // x => …、(x, y) => …：参数放进两条竖线里
        const from = bare_lambda(p);
        const inner = if (p.kind_at(from) == .l_paren) p.cut(p.t[from].end, before.begin)
            else p.cut(p.t[from].begin, before.end);
        return p.written(
            p.span_of(from).to(p.span_of(p.pos - 1)), fmt.alloc_print(p.a, $"|{inner}|")
        );
    }
    if (assign_in_condition(p, what)) return p.written(p.cur_span(), "==");
    if (what == "an expression" and brackets_after_type(p)) { // i32[] → []i32
        const name = p.span_of(p.pos - 2);
        return p.written(name.to(p.cur_span()), fmt.alloc_print(p.a, $"[]{p.text(p.pos - 2)}"));
    }
    if (what == "an expression" and p.cur() == .kw_extern and p.peek(1) == .kw_fn and before.kind in .{
        .star, .kw_const
    }) {
        const from = if (before.kind == .kw_const) before.begin else p.cur_span().begin;
        return p.written(.{ .begin = from, .end = p.t[p.pos + 1].begin }, "");
    }
    if (what == "an expression") {
        const step = p.cur() == .semicolon or (p.cur() == .r_paren and step_part(p)); // while (n--)、f(i++)：在式子里的换不了
        if (before.kind == .plus_plus) return if (step) p.written(p.span_of(p.pos - 1), " += 1") else null;
        if (before.kind == .minus and p.cur() == .gt and p.glued(p.pos - 1))
            return p.written(p.span_of(p.pos - 1).to(p.cur_span()), ".");
        if (before.kind == .minus
                and p.pos >= 2
                and p.kind_at(p.pos - 2) == .minus
                and step
                and p.glued(p.pos - 2))
            return p.written(p.span_of(p.pos - 2).to(p.span_of(p.pos - 1)), " -= 1");
        return null;
    }
    if (before.kind != .identifier or what == "'=>'") return null;
    const word = p.text(p.pos - 1);
    // not x：连后面的空白换成 !
    if (word == "not") return p.written(.{ .begin = before.begin, .end = p.cur_span().begin }, "!");
    if (word == "throw" or word == "raise") return p.written(p.span_of(p.pos - 1), "return");
    return null;
}

// 现在在右括号上：这一对括号是循环的步进——while (…) : (i++)、for (…; …; i++)
fn step_part(p: *const Parser) bool {
    var i = p.pos;
    var depth: i32 = 0;
    while (i > 0) {
        i -= 1;
        depth += bracket_delta(p.kind_at(i));
        if (depth == 0 and p.kind_at(i) == .semicolon) return true;
        if (depth == 1) return i > 0 and p.kind_at(i - 1) == .colon;
    }
    return false;
}

// if (x = 1)、while (x = next())：等着 ) 时碰上 =，而且这层括号是 if / while 的条件
pub fn assign_in_condition(p: *const Parser, what: []const u8) bool {
    if (what != "')'" or p.cur() != .eq) return false;
    var depth: i32 = 0;
    var i = p.pos;
    while (i > 0) {
        i -= 1;
        depth += bracket_delta(p.kind_at(i));
        if (depth > 0) return i > 0 and (p.kind_at(i - 1) == .kw_if or p.kind_at(i - 1) == .kw_while);
    }
    return false;
}

// i32[]（现在在 ] 上）：类型的名字后面跟一对空的方括号
pub fn brackets_after_type(p: *const Parser) bool {
    return p.cur() == .r_bracket
        and p.pos >= 2
        and p.kind_at(p.pos - 1) == .l_bracket
        and p.kind_at(p.pos - 2) == .identifier
        and type_word(p.text(p.pos - 2));
}

// var x i32 = 1：var / const、名字、后面直接跟着类型（少了冒号）；正要报“expected ';'”
pub fn typeless_var(p: *const Parser, what: []const u8) bool {
    if (what != "';'" or p.pos < 2 or p.newline_before()) return false;
    const lead = p.kind_at(p.pos - 2);
    if ((lead != .kw_var and lead != .kw_const) or p.kind_at(p.pos - 1) != .identifier) return false;
    return switch (p.cur()) {
        .identifier, .star, .question, .l_bracket => true,
        else => false,
    };
}

// println!("…")、vec![1, 2]（Rust 的宏；现在在 ! 上，前面是小写开头的名字、后面紧跟着括号）：这里怎么写
pub fn macro_call(p: *const Parser) ?[]const u8 {
    if (p.cur() != .bang or p.pos == 0 or p.kind_at(p.pos - 1) != .identifier) return null;
    if (!p.glued(p.pos - 1) or !p.glued(p.pos)) return null;
    if (p.peek(1) != .l_paren and p.peek(1) != .l_bracket) return null;
    const name = p.text(p.pos - 1);
    if (name[0] < 'a' or name[0] > 'z') return null;
    const how = if (name == "println" or name == "print" or name == "eprintln" or name == "eprint" or name == "dbg")
        "printing is 'io.println($\"n = {n}\")' (import std.io)"
    else if (name == "format" or name == "write" or name == "writeln")
        "text with values in it is built with 'fmt.alloc_print(a, $\"n = {n}\")' (import std.core.fmt)"
    else if (name == "vec")
        "a list that grows is 'List(T).init(a)' (std.core.collections); a fixed set of values is an array, '[_]i32{ 1, 2, 3 }'"
    else if (name == "assert" or name == "assert_eq" or name == "assert_ne" or name == "debug_assert")
        "a check is 'if (!cond) #panic(\"…\")' (in a test, 'try #expect(cond)')"
    else if (name == "panic" or name == "todo" or name == "unimplemented" or name == "unreachable")
        "stopping the program is '#panic(\"…\")'"
    else "what it does is written as an ordinary call";
    return fmt.alloc_print(p.a, $"there are no macros here ('{name}!'): {how}");
}

// x !in …、x !is T（Kotlin 的写法）：说这里怎么写，跳过那个 !、当没有它接着解析
pub fn bang_word(p: *Parser) bool {
    const word = if (p.is_ident_at(1, "in")) "not in"
        else if (p.is_ident_at(1, "is")) "is not"
        else return false;
    const at = p.cur_span().to(p.span_of(p.pos + 1));
    const space = if (p.glued(p.pos - 1)) " " else "";
    p.remark(
        at, fmt.alloc_print(p.a, $"it's written with words: '{word}'"),
        p.written(at, fmt.alloc_print(p.a, $"{space}{word}"))
    );
    _ = p.advance();
    return true;
}

// 别的语言的 &&、||、orelse（在一个值的后面）：是这里的哪个词；占几个记号
pub fn logic_word(p: *const Parser, count: *usize) ?Tok {
    if (p.is_ident("orelse")) {
        count.* = 1;
        return .question2;
    }
    if (p.cur() == .pipe2) {
        count.* = 1;
        return .kw_or;
    }
    if (p.cur() == .amp and p.peek(1) == .amp and p.glued(p.pos)) {
        count.* = 2;
        return .kw_and;
    }
    return null;
}

/// 第 i 个记号是开括号：和它配对的闭括号后面紧跟着 {（match (x) { … }）
pub fn brace_after_group(p: *const Parser, i: usize) bool {
    var depth: i32 = 0;
    var k = i;
    while (k < p.t.len and p.kind_at(k) != .eof) {
        depth += bracket_delta(p.kind_at(k));
        k += 1;
        if (depth <= 0) break;
    }
    return depth == 0 and k < p.t.len and p.kind_at(k) == .l_brace;
}

// ---------------------------------------------------------------- 声明

// 别的语言的修饰词：public 是 pub；private / static / internal 不用写（不写 pub 的本来就只在这个文件里用；
// 类型里不带 self 的函数、const / var 本来就是类型上的）。连着几个的（public static）都认
pub fn foreign_modifiers(p: *Parser, in_type: bool) void {
    while (p.cur() == .identifier) {
        const next = p.peek(1);
        const word = p.cur_text();
        if (word == "inline" and next in .{ .kw_fn, .kw_export, .kw_pub, .kw_extern }) {
            no_inline(p, p.pos);
            _ = p.advance();
            continue;
        }
        if (next not in .{ .kw_fn, .kw_const, .kw_var, .kw_pub, .identifier }
                and !(next == .tilde and word == "virtual"))
            return;
        if (word == "public") {
            p.remark(p.cur_span(), "'public' is written 'pub' here", p.written(p.cur_span(), "pub"));
            p.t[p.pos].kind = .kw_pub;
            return;
        }
        if (word == "virtual" or word == "abstract") { // virtual double area() const = 0;：整个成员就这一句
            p.error_at(
                p.cur_span(),
                "what several types share is an interface: 'const Shape = interface { fn area(self: *const Self) f64; };'"
            );
            return;
        }
        const changes = if (in_type) word in .{ "final", "readonly", "mutating", "override", "protected" }
            else word in .{ "final", "constexpr", "consteval" } and next in .{ .kw_const, .kw_fn };
        if (word != "private" and word != "static" and word != "internal" and word != "async" and !changes) return;
        const why = if (word == "async")
            "a function just runs and its caller waits (to run things side by side, start threads: std.thread)"
            else if (word == "mutating") "a method that changes the value takes a pointer to it, 'self: *Self'"
            else if (word == "override") "a method an interface asks for is just written, with the same name and types"
            else if (word == "constexpr" or word == "consteval")
            "any function can be called at compile time ('comptime f()', the value of a global 'const')"
            else if (!in_type
                and word == "final") "a 'const' never changes, and there's no subclass to override a function"
            else if (word == "final" or word == "readonly")
            "a field changes when the whole value can (a 'const' written in a type belongs to the type)"
            else if (in_type and word == "static")
            "a function in a type that takes no 'self' is called on the type, and a 'const' or 'var' in it belongs to the type"
            else "a declaration without 'pub' is private to its file";
        p.remark(
            p.cur_span(),
            fmt.alloc_print(p.a, $"there's no '{word}' here: {why}"),
            .{
                .title = "remove it",
                .begin = p.cur_span().begin,
                .end = p.span_of(p.pos + 1).begin,
                .text = ""
            }
        );
        _ = p.advance();
    }
}

// 第 at 个记号是 inline：不用写
fn no_inline(p: *Parser, at: usize) void {
    p.remark(
        p.span_of(at),
        "'inline fn' isn't part of basalt: declare 'fn' (LLVM inlines small functions; '@inline(.always)' forces it)",
        .{ .title = "remove it", .begin = p.span_of(at).begin, .end = p.span_of(at + 1).begin, .text = "" }
    );
}

// C 的预处理（#define、#include、#ifdef……）：说这里怎么写，跳过这一行（它不以 ; 结尾，照语句恢复会吃掉下一条声明）
pub fn preprocessor(p: *Parser) bool {
    if (p.cur() != .builtin) return false;
    const word = p.cur_text();
    var msg: []const u8 = "";
    if (word == "#include" or word == "#import") {
        msg = "a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')";
    } else if (word == "#define" or word == "#undef") {
        msg = "there's no preprocessor here: a constant is 'const limit = 10;', and a function does what a macro would";
    } else if (word == "#ifdef" or word == "#ifndef" or word == "#endif" or word == "#pragma") {
        msg = "there's no preprocessor here: code for one target goes in its own file ('name.windows.bsl', 'name.posix.bsl')";
    } else {
        return false;
    }
    var end = p.pos + 1; // 这一行到哪
    while (p.kind_at(end) != .eof and !p.t[end].newline_before) end += 1;
    const whole = p.cur_span().to(p.span_of(end - 1));
    const new = c_directive(p, word, end);
    const fix: ?Fix = if (new) |x| if (x.len != 0) p.written(whole, x)
        else Fix{ .title = "remove it", .begin = whole.begin, .end = whole.end, .text = "" } else null;
    p.error_with(p.cur_span(), msg, fix);
    p.go(end);
    p.mend();
    p.silenced = false;
    return true;
}

// 别的语言的 struct Name { … }（class、enum、union、interface 同样）：说这里怎么写，照 const Name = struct { … }; 接着解析。
// 改法把整个声明换一遍（头上换成 const Name = struct、末尾补 ;）：里面别的改法和它碰着，留到下一遍
pub fn named_type(p: *Parser, start: usize, is_pub: bool, at: []Attr) ?*Node {
    const k = p.cur();
    const class = p.is_ident("class");
    const face = p.is_ident("trait") or p.is_ident("protocol"); // Rust、Swift 的接口
    if (!class and !face and k != .kw_struct and k != .kw_enum and k != .kw_union and k != .kw_interface)
        return null;
    if (p.peek(1) != .identifier) return null;
    const open = clause_end(p, p.pos + 2); // class Q extends P {：{ 在子句后面
    if (p.kind_at(open) != .l_brace) return null;
    const record = k == .kw_interface and lists_fields(p, open + 1); // interface User { id: number; }（TS）：是一份数据
    const word = if (class or record) "struct" else if (face) "interface" else p.cur_text();
    const name_span = p.span_of(p.pos + 1);
    const name = p.text(p.pos + 1);
    var close = open;
    var depth: i32 = 0;
    while (p.kind_at(close) != .eof) {
        depth += bracket_delta(p.kind_at(close));
        if (depth == 0) break;
        close += 1;
    }
    const head = p.cur_span().to(name_span);
    var fix: ?Fix = null;
    if (p.kind_at(close) == .r_brace and open == p.pos + 2) { // 带着继承子句的不给改法：去掉它不是一回事
        const last = if (p.kind_at(close + 1) == .semicolon) close + 1 else close; // C 的 struct P { … };
        const body = p.cut(p.t[open].begin, p.t[close].end);
        fix = .{
            .title = fmt.alloc_print(p.a, $"write 'const {name} = {word} {{ … }};'"),
            .begin = head.begin,
            .end = p.t[last].end,
            .text = fmt.alloc_print(p.a, $"const {name} = {word} {body};")
        };
    }
    p.remark(
        head,
        if (record) fmt.alloc_print(
            p.a, $"a type with fields is a struct: 'const {name} = struct {{ … }};' (an interface has only functions)"
        )
            else fmt.alloc_print(p.a, $"a type is declared as a value: 'const {name} = {word} {{ … }};'"),
        fix
    );
    _ = p.advance();
    _ = inheritance(p, p.pos + 1);
    if (p.cur() == .l_brace) p.pos -= 1; // 跳过了子句：停在 { 前面那个记号上
    // { 前面那个记号当 struct（trait 当 interface）：后面照 struct { … } 解析
    p.t[p.pos].kind = if (class or record) Tok.kw_struct else if (face) Tok.kw_interface else k;
    const d = mem.create(p.a, VarDecl);
    d.* = .{ .name, .name_span };
    d.is_const = true;
    d.is_pub = is_pub;
    d.attrs = at;
    d.value = p.primary(0);
    if (d.value) |v| p.needs.slices = p.needs.slices or Parser.derives_slices(at, v);
    _ = p.accept(.semicolon);
    return p.make(p.since(start), .{ .var_decl = d });
}

// 从 i 起头一样是不是字段：id: number、email?: string、readonly id: number
fn lists_fields(p: *const Parser, i0: usize) bool {
    const i = if (p.kind_at(i0) == .identifier and p.kind_at(i0 + 1) == .identifier) i0 + 1 else i0;
    if (p.kind_at(i) != .identifier) return false;
    return p.kind_at(i + 1) == .colon or (p.kind_at(i + 1) == .question and p.kind_at(i + 2) == .colon);
}

// export class Store、export const x、export default function f（JS、TS）：别的文件看得见的是 pub。
// 换成 pub 接着解析；export fn（导出给 C）照旧不管
pub fn foreign_export(p: *Parser) void {
    if (p.cur() != .kw_export) return;
    if (p.is_ident_at(1, "inline") and p.peek(2) == .kw_fn) { // export inline fn：照 export fn 接着解析
        no_inline(p, p.pos + 1);
        _ = p.advance();
        p.t[p.pos].kind = .kw_export;
        return;
    }
    const default = p.is_ident_at(1, "default");
    const n: usize = if (default) 2 else 1;
    const word = p.text(p.pos + n);
    if (p.peek(n) not in .{ .kw_const, .kw_var, .kw_interface, .kw_enum, .kw_struct, .kw_union }
        and word not in .{ "class", "function", "type", "abstract", "async", "let" }) return;
    const at = if (default) p.cur_span().to(p.span_of(p.pos + 1)) else p.cur_span();
    p.remark(
        at, "what other files may use is marked 'pub' ('export fn' makes a function C can call)", p.written(at, "pub")
    );
    if (default) _ = p.advance();
    p.t[p.pos].kind = .kw_pub;
}

// 值的位置上的 List<u8>：一对尖括号配得上，后面跟的又不像还有一个操作数——是类型参数，不是比大小
pub fn angles_ahead(p: *const Parser) bool {
    const close = angle_close(p);
    if (close == 0) return false;
    const next = if (p.kind_at(close) == .shr and p.kind_at(close + 1) == .shr) close else close + 1;
    return p.kind_at(next) in .{ .r_paren, .comma, .dot, .l_paren, .l_brace, .semicolon, .r_brace, .gt, .shr };
}

// 类型后面的尖括号：Map<string, User>。说写圆括号，照它的意思接着解析
pub fn angle_arguments(p: *Parser, start: usize, t: *Node) *Node {
    if (p.cur() != .lt) return t;
    const close = angle_close(p);
    if (close == 0) return t;
    // 最里头的一层只用 >> 的头一个 >，剩下的留给外面那层
    var half = p.kind_at(close) == .shr;
    for t0 in p.t[p.pos + 1 .. close] { half = half and t0.kind != .lt; }
    const end = if (half) p.t[close].begin + 1 else p.t[close].end;
    const whole: Span = .{ .begin = p.cur_span().begin, .end };
    const name = p.text(p.pos - 1);
    const maybe = name in .{ "Option", "Optional", "Maybe" };
    const fails = name in .{ "Result", "Expected" };
    const later = name in .{ "Promise", "Future", "Task" };
    if (maybe or fails or later) {
        const first = p.cut(p.cur_span().end, p.t[first_end(p, close)].begin); // Result<T, E> 只要 T
        p.remark(
            .{ .begin = p.t[start].begin, .end },
            if (maybe) "a value that may be missing has the type '?T' ('null' when there is none)"
                else if (fails) "a result that may be an error is written '!T' (the function returns the error: 'return error.name;')"
                else "a function just runs and gives back its value: the return type is the value's own",
            .{
                .title = "write the type itself", .begin = p.t[start].begin, .end,
                .text = fmt.alloc_print(p.a, $"{if (maybe) "?" else if (fails) "!" else ""}{first}")
            }
        );
    } else p.remark(
        whole, "type arguments go in parentheses: 'List(i32)'",
        p.written(whole, fmt.alloc_print(p.a, $"({p.src[p.cur_span().end .. end - 1]})"))
    );
    _ = p.advance();
    var args = List(*Node).init(p.a);
    while (p.pos < close) {
        args.push(p.declared_type());
        if (!p.accept(.comma)) break;
    }
    p.go(close);
    if (half) {
        p.t[close].kind = .gt;
        p.t[close].begin += 1;
    } else _ = p.advance();
    const xs = args.to_owned_slice();
    if (xs.len == 0) return t;
    if (maybe) return p.make(p.since(start), .{ .optional_type = xs[0] });
    if (fails) return p.make(p.since(start), .error_node); // 错误是哪些不知道：用到它的地方不接着报
    if (later) return xs[0];
    return p.make(p.since(start), .{ .call = .{ .callee = t, .args = xs } });
}

// 现在在 < 上：头一个类型参数到哪个记号为止
fn first_end(p: *const Parser, close: usize) usize {
    var depth: i32 = 0;
    for i in [p.pos + 1 .. close) {
        const k = p.kind_at(i);
        if (k == .comma and depth == 0) return i;
        depth += if (k == .lt) 1 else if (k == .gt) -1 else if (k == .shr) -2 else 0;
    }
    return close;
}

// email?: string（TS）的 ?：说可以空的写在类型上，跳过它，给 true
pub fn optional_mark(p: *Parser, what: []const u8) bool {
    if (p.cur() != .question or p.peek(1) != .colon) return false;
    // 类型到哪为止：后面没写默认值的一起补上 = null
    var end = p.pos + 2;
    var depth: i32 = 0;
    while (p.kind_at(end) != .eof) : (end += 1) {
        const k = p.kind_at(end);
        depth += bracket_delta(k);
        if (depth < 0 or depth == 0 and (k in .{ .comma, .semicolon, .eq } or p.t[end].newline_before)) break;
    }
    const ty = p.cut(p.t[p.pos + 2].begin, p.t[end - 1].end);
    const none = if (p.kind_at(end) == .eq) "" else " = null";
    p.remark(
        p.cur_span().to(p.span_of(p.pos + 1)),
        fmt.alloc_print(p.a, $"{what} that may be missing has an optional type: 'NAME: ?TYPE = null'"),
        p.written(
            .{ .begin = p.cur_span().begin, .end = p.t[end - 1].end }, fmt.alloc_print(p.a, $": ?{ty}{none}")
        )
    );
    _ = p.advance();
    return true;
}

// 参数只写了默认值（greeting = "Hello"）：说类型也要写，照默认值猜一个
pub fn type_from_default(p: *Parser, name: []const u8, at: Span) *Node {
    const ty: []const u8 = switch (p.peek(1)) {
        .string_lit, .istring_begin => "[]const u8",
        .int_lit => "i32",
        .float_lit => "f64",
        .kw_true, .kw_false => "bool",
        else => "TYPE"
    };
    const fix = Fix{
        .title = fmt.alloc_print(p.a, $"write its type, '{ty}'"), .begin = at.end, .end = at.end,
        .text = fmt.alloc_print(p.a, $": {ty}")
    };
    p.remark(
        at, fmt.alloc_print(p.a, $"a parameter has its type written, default or not: '{name}: {ty} = …'"),
        if (ty == "TYPE") null else fix
    );
    return p.make(at, .error_node);
}

// struct extends Base {、class Q : Base {、class Q(Base) {、class Q implements A, B {——from 是名字后面那个记号。
// 是继承的写法就报一条、跳到 { 上，给 true（体照常解析）
pub fn inheritance(p: *Parser, from: usize) bool {
    const open = clause_end(p, from);
    if (open == from) return false;
    p.remark(
        p.span_of(from).to(p.span_of(open - 1)),
        "there's no inheritance: keep the other struct in a field ('base: Base') and call through it; what several types share goes in an interface",
        null
    );
    while (p.pos < open) _ = p.advance();
    return true;
}

// 从 from 起的继承子句（extends A、: public A, B、(A)、implements A）后面那个 { 的位置；不是子句就是 from
pub fn clause_end(p: *const Parser, from: usize) usize {
    const k = p.kind_at(from);
    const word = k == .identifier and (p.text(from) == "extends" or p.text(from) == "implements");
    const base = (k == .colon or k == .l_paren) and p.kind_at(from + 1) == .identifier;
    if (!word and !base) return from;
    var i = from + 1;
    while (i < from + 16) : (i += 1) {
        switch (p.kind_at(i)) {
            .identifier, .comma, .dot, .r_paren => {},
            .l_brace => return i,
            else => return from,
        }
    }
    return from;
}

// room: [64]u8 align(16) = …（Zig）：对齐是写在前面的属性。start 是这个字段、声明的第一个记号
pub fn zig_align(p: *Parser, start: usize) ?ast.Attr {
    if (!p.is_ident("align") or p.peek(1) != .l_paren) return null;
    const word = p.cur_span();
    _ = p.advance();
    _ = p.advance();
    const args = mem.alloc(p.a, *Node, 1);
    args[0] = p.expr(0);
    const end = p.cur_span();
    _ = p.expect(.r_paren);
    const all = p.span_of(start).to(end);
    const text = fmt.alloc_print(p.a, $"@{p.cut(word.begin, end.end)} {p.cut(all.begin, word.begin).trim()}");
    p.remark(word.to(end), fmt.alloc_print(p.a, $"the alignment goes in front: '{text}'"), p.written(all, text));
    return .{ .name = "align", .span = word, .args };
}

// *align(1) T、[]align(16) u8（Zig）：指针的类型里不写对齐
pub fn pointer_align(p: *Parser) void {
    if (!p.is_ident("align") or p.peek(1) != .l_paren) return;
    const start = p.cur_span();
    _ = p.advance();
    _ = p.advance();
    _ = p.expr(0);
    const all = start.to(p.cur_span());
    _ = p.expect(.r_paren);
    p.remark(
        all,
        "a pointer's type doesn't say how it's aligned: what may start at any byte is a struct marked '@layout(.packed)', or is read with 'mem.int_at'",
        .{ .title = "remove it", .begin = all.begin, .end = p.cur_span().begin, .text = "" }
    );
}

// const std = @import("std");、const util = @import("util.zig");、const Point = @import("geo.zig").Point;（Zig）：
// std 这一行去掉（用到的模块各自 import），别的换成 import
pub fn zig_import(p: *Parser, start: usize, name: []const u8) ?*Node {
    const said = "a module is brought in with 'import' at the top of the file: 'import std.io;' (names from it: 'import std.io.{println};')";
    const from = p.pos + 2; // 路径那个字符串
    while (p.cur() not in .{ .semicolon, .eof } and (p.pos < from or !p.newline_before()))
        _ = p.advance();
    _ = p.accept(.semicolon);
    const whole = p.since(start);
    const path = if (from < p.pos and p.kind_at(from) == .string_lit) p.text(from).trim("\"") else "";
    const rest = p.cut(p.t[#min(from + 2, p.pos)].begin, whole.end).trim_end().strip_suffix(";") ?? ""; // .Point
    const file = path.strip_suffix(".zig") ?? "";
    var new = "";
    if (file.len != 0 and !file.contains("..")) {
        const module = file.replace(p.a, "/", ".");
        const last = module[(if (module.last_index_of(".")) |i| i + 1 else 0)..];
        if (rest.len == 0 and last == name) new = fmt.alloc_print(p.a, $"import .{module};");
        if (rest.len > 1 and rest[1..] == name) new = fmt.alloc_print(p.a, $"import .{module}.{{{name}}};");
    }
    if (new.len != 0 or (path == "std" and rest.len == 0)) p.remark(whole, said, p.written(whole, new))
    else p.error_at(whole, said);
    return p.make(whole, .error_node);
}

// const { x, y: w } = p、const [a, b] = v（JS）、const (a, b) = t（Rust、Swift）：说解构在这里怎么写，照它的意思接着解析
pub fn foreign_pattern(p: *Parser) ?*Capture {
    const by_name = p.cur() == .l_brace;
    const close: Tok = switch (p.cur()) {
        .l_brace => .r_brace,
        .l_bracket => .r_bracket,
        .l_paren => .r_paren,
        else => return null,
    };
    var end = p.pos + 1;
    while (p.kind_at(end) == .identifier or p.kind_at(end) == .comma
        or (by_name and p.kind_at(end) == .colon)) end += 1;
    if (p.kind_at(end) != close or p.kind_at(end + 1) != .eq) return null; // 不是一串名字：照旧报
    const start = p.pos;
    const c = mem.create(p.a, Capture);
    c.* = .{ .destructure = true, .positional = !by_name };
    var fields = List(PatField).init(p.a);
    var text: []const u8 = "";
    _ = p.advance();
    while (p.cur() == .identifier) {
        const sub = mem.create(p.a, Capture);
        sub.* = .{};
        var f = PatField{};
        const name = p.expect_ident(&f.span);
        const gap = if (fields.items.len == 0) "" else ", ";
        if (by_name and p.accept(.colon)) { // { x: a }：字段 x 叫成 a
            sub.name = p.expect_ident(&sub.span);
            f.name = name;
            f.sub = sub;
            text = fmt.alloc_print(p.a, $"{text}{gap}.{name} = {sub.name}");
        } else if (by_name) {
            f.name = name;
            text = fmt.alloc_print(p.a, $"{text}{gap}.{name}");
        } else {
            sub.name = name;
            sub.span = f.span;
            f.sub = sub;
            text = fmt.alloc_print(p.a, $"{text}{gap}{name}");
        }
        fields.push(f);
        if (!p.accept(.comma)) break;
    }
    while (p.cur() != close and p.cur() != .eof) _ = p.advance();
    _ = p.advance();
    c.fields = fields.to_owned_slice();
    c.span = p.since(start);
    p.remark(
        c.span,
        if (by_name) "taking a struct apart is written '.{ .x, .y }': a dot in front, and one before each field"
            else "taking a tuple or an array apart is written '.{ a, b }'",
        p.written(c.span, fmt.alloc_print(p.a, $".{{ {text} }}"))
    );
    return c;
}

// const a, const b = f()（Zig）、const a, b = f()（Go、Python）：同上，没有括号的。右边也是几个值的（const a, b = 1, 2）
// 不是拆一个值：照旧说一个名字一句
pub fn bare_pattern(p: *Parser) ?*Capture {
    if (p.cur() != .identifier or p.peek(1) != .comma) return null;
    var end = p.pos + 1;
    while (p.kind_at(end) == .comma) {
        end += 1;
        if (p.kind_at(end) == .kw_const or p.kind_at(end) == .kw_var) end += 1;
        if (p.kind_at(end) != .identifier) return null;
        end += 1;
    }
    if (p.kind_at(end) != .eq) return null;
    var depth: i32 = 0;
    for x in p.t[end + 1 ..] {
        if (depth == 0 and x.kind == .comma) return null;
        if (x.kind == .semicolon or x.kind == .eof) break;
        depth += bracket_delta(x.kind);
    }
    const start = p.pos;
    const c = mem.create(p.a, Capture);
    c.* = .{ .destructure = true, .positional = true };
    var fields = List(PatField).init(p.a);
    var text: []const u8 = "";
    while (p.pos < end) {
        if (p.cur() != .identifier) { _ = p.advance(); continue; }
        const sub = mem.create(p.a, Capture);
        sub.* = .{};
        sub.name = p.expect_ident(&sub.span);
        fields.push(.{ .span = sub.span, .sub });
        text = fmt.alloc_print(p.a, $"{text}{if (text.len == 0) "" else ", "}{sub.name}");
    }
    c.fields = fields.to_owned_slice();
    c.span = p.since(start);
    p.remark(
        c.span, "taking a tuple or an array apart is written '.{ a, b }'",
        p.written(c.span, fmt.alloc_print(p.a, $".{{ {text} }}"))
    );
    return c;
}

// 别的语言的局部变量声明——let x = 1;、int x = 1;、Point p;、x := 1;：说这里怎么写，照 var 接着解析
// （名字照样声明出来，后面用到它时不再连带报 unknown name）
pub fn foreign_decl(p: *Parser, start: usize) ?*Node {
    if (p.cur() != .identifier) return null;
    for w in ([_][]const u8{ "goto", "await", "go", "spawn", "del", "delete", "assert" }) {
        if (p.is_ident(w)) return null; // 别的语言的语句：照表达式语句解析，缺 ; 的那条说这里怎么写
    }
    const d = mem.create(p.a, VarDecl);
    // let mut x = …（Rust）：两个词一起换成 var，照 mut x = … 接着解析（下面不再报一遍）
    var said = false;
    if (p.is_ident("let") and p.is_ident_at(1, "mut") and p.peek(2) == .identifier) {
        const both = p.cur_span().to(p.span_of(p.pos + 1));
        p.remark(
            both, "a name is declared with 'const NAME = …' ('var' when it changes)", p.written(both, "var")
        );
        _ = p.advance();
        said = true;
    }
    if (p.peek(1) == .identifier
            and (p.peek(2) == .eq or p.peek(2) == .colon or p.peek(2) == .semicolon)) {
        const word = p.cur_text();
        if (word == "yield") { // yield i;：不是“类型 名字;”
            p.error_at(p.cur_span(), no_yield);
            _ = p.advance();
            const value = p.expr(0);
            _ = p.expect(.semicolon);
            return value;
        }
        var keyword = false;
        for w in ([_][]const u8{ "let", "val", "auto", "final", "mut", "local", "dim" }) {
            keyword = keyword or word == w;
        }
        if (!keyword and p.peek(2) == .colon) return null;
        const second = p.text(p.pos + 1);
        if (second == "in" or second == "is") return null; // x in xs、x is T
        // 改法：let x → const x（mut 是 var）；int x → var x: int（类型名不认识的，检查器接着说它在这里叫什么）
        const both = p.span_of(p.pos).to(p.span_of(p.pos + 1));
        const fix = if (keyword) p.written(p.cur_span(), if (word == "mut") "var" else "const")
            else p.written(
                both, fmt.alloc_print(p.a, $"var {second}: {word}{if (p.peek(2) == .semicolon) " = undefined" else ""}")
            );
        if (!said) p.remark(
            both,
            if (keyword) "a name is declared with 'const NAME = …' ('var' when it changes)"
            else "a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)",
            if (keyword or p.peek(2) != .colon) fix else null
        );
        var ty: ?*Node = null;
        if (keyword) _ = p.advance() else ty = p.declared_type();
        // 不知道它后面改不改：没写类型的当 const（值是字面量也行；后面真去改它，报的是“要用 var”，正是该知道的）
        d.* = .{ .name = p.cur_text(), .name_span = p.cur_span(), .is_const = keyword and word != "mut" };
        _ = p.advance();
        d.ty = ty;
        if (p.accept(.colon)) d.ty = p.declared_type();
    } else if (p.peek(1) == .colon and p.peek(2) == .eq and p.glued(p.pos + 1)) {
        p.remark(
            p.span_of(p.pos + 1).to(p.span_of(p.pos + 2)),
            "there's no ':=' here: declare a name with 'const NAME = …' ('var' when it changes)",
            p.written(
                p.cur_span().to(p.span_of(p.pos + 2)),
                fmt.alloc_print(p.a, $"const {p.cur_text()} =")
            )
        );
        d.* = .{ .name = p.cur_text(), .name_span = p.cur_span(), .is_const = true };
        _ = p.advance();
        _ = p.advance(); // :，后面的 = 照常
    } else {
        return null;
    }
    if (p.accept(.eq)) d.value = p.expr(0);
    _ = p.expect(.semicolon);
    // 类型 名字;（没给值）：名字照样声明出来，“局部变量要有初值”这一条不再跟着报
    if (d.value == null) p.broken.push(p.a, p.since(start));
    return p.make(p.since(start), .{ .var_decl = d });
}

// !T：错误集删了；报错以后当 !T 接着解析
pub fn no_error_set(p: *Parser, start: usize) *Node {
    _ = p.advance();
    const payload = p.type_expr();
    const set = Span{ .begin = p.t[start].begin, .end = payload.span.begin };
    p.remark(
        p.since(start), "error sets are gone: write '!T' (which errors can come out is inferred)",
        .{ .title = "write '!T'", .begin = set.begin, .end = set.end, .text = "!" }
    );
    return p.make(p.since(start), .{ .error_union_type = payload });
}

// const Name = error{ … }; 不要了，文件里写着 Name.a 的地方改成 error.a（Name!T 的由 no_error_set 说）
pub fn error_set_uses(p: *Parser, name: []const u8) void {
    for i in [1 .. p.t.len - 2) {
        if (p.kind_at(i) != .identifier or p.kind_at(i + 1) != .dot or p.kind_at(i + 2) != .identifier)
            continue;
        if (p.kind_at(i - 1) == .dot or p.text(i) != name) continue;
        p.remark(
            p.span_of(i), "error sets are gone: an error is written 'error.name'",
            p.written(p.span_of(i), "error")
        );
        p.t[i].kind = .kw_error; // 照 error.a 接着解析：后面不再说“anyerror 没有这个成员”
    }
}

// error 后面不是 .name（error 已经读过）：当 anyerror 接着解析，后面的照常查
pub fn lone_error(p: *Parser, start: usize) *Node {
    const gone = "error sets are gone: just 'return error.name;' and write the return type as '!T'";
    if (p.cur() == .l_paren) return p.unsupported(start, gone); // error("…")
    const word = p.since(start);
    const any = p.make(word, .{ .ident = "anyerror" });
    const names = p.peek(1) == .identifier and (p.peek(2) == .comma or p.peek(2) == .r_brace);
    if (p.cur() == .l_brace and (names or p.glued(p.pos - 1) and p.peek(1) == .r_brace)) {
        p.skip_group(); // error{ a, b }：错误随写随有。后面接着 !T 的由 no_error_set 说
        if (p.cur() != .bang) {
            const drop = drop_declaration(p, start);
            const whole = p.since(start);
            // fn fail(…) error{ syntax }：只给错误的函数，返回类型就是 anyerror
            if (start > 0 and p.kind_at(start - 1) == .eq) p.remark(whole, gone, drop)
            else p.remark(
                whole,
                "error sets are gone: the type of an error is 'anyerror'; what may fail and gives a T otherwise is '!T'",
                p.written(whole, "anyerror")
            );
            if (drop != null) error_set_uses(p, p.text(start - 2));
        }
        return any;
    }
    // x is error：检查器说该怎么拆
    const asked = start > 0 and (p.text(start - 1) == "is" or p.text(start - 1) == "not");
    if (!asked)
        p.remark(
            word, "the type of an error value is 'anyerror' (one error is 'error.name')",
            p.written(word, "anyerror")
        );
    return any;
}

// const Self = Lru(K, V);（Zig 的泛型里常写；现在在 Self 上）：Self 本来就是这个意思，这一行不要就行
pub fn drop_self(p: *const Parser) ?Fix {
    if (p.pos == 0 or p.kind_at(p.pos - 1) != .kw_const or p.peek(1) != .eq) return null;
    var begin = p.t[p.pos - 1].begin;
    while (begin > 0 and p.src[begin - 1] == ' ') begin -= 1;
    if (begin > 0 and p.src[begin - 1] != '\n') return null;
    const line = p.src[begin..];
    const end = line.index_of("\n") ?? return null;
    if (!line[0..end].trim_end().ends_with(";")) return null; // 写了几行的不动
    return .{
        .title = "remove it ('Self' already means this type)", .begin, .end = begin + end as u32 + 1, .text = ""
    };
}

// const Name = 后面（start 起）到 ; 的这条声明整个不要了：正好占着整行的才给改法
pub fn drop_declaration(p: *Parser, start: usize) ?Fix {
    if (start < 3 or p.cur() != .semicolon or p.kind_at(start - 1) != .eq) return null;
    if (p.kind_at(start - 2) != .identifier or p.kind_at(start - 3) != .kw_const) return null;
    var first = start - 3;
    if (first > 0 and p.kind_at(first - 1) == .kw_pub) first -= 1;
    var begin = p.t[first].begin;
    while (begin > 0 and p.src[begin - 1] == ' ') begin -= 1;
    var end = p.cur_span().end;
    if (begin > 0 and p.src[begin - 1] != '\n') return null;
    if (end as usize < p.src.len and p.src[end] == '\n') end += 1 else return null;
    // 前后都空着一行的：带走一行空行，不留两行
    const blank_before = begin < 2 or p.src[begin - 2] == '\n';
    if (blank_before and end as usize < p.src.len and p.src[end] == '\n') end += 1;
    return .{ .title = "remove the declaration", .begin, .end, .text = "" };
}

// 别的语言的接收者：self（Rust 按值、Python）、&self、&mut self：说这里怎么写，照 self: Self / *const Self / *Self 接着解析
pub fn receiver(p: *Parser, param: *Param) bool {
    const start = p.pos;
    var i = p.pos;
    const amp = p.kind_at(i) == .amp;
    if (amp) i += 1;
    const mutable = amp and p.kind_at(i) == .identifier and p.text(i) == "mut";
    if (mutable) i += 1;
    if (p.kind_at(i) != .identifier or p.text(i) != "self") return false;
    const after = p.kind_at(i + 1);
    if (after != .comma and after != .r_paren) return false;
    const by_pointer = amp or p.in_interface; // 接口的方法多半经指针实现（self: *const Self），照它接着查不连带报“对不上”
    const ty = if (mutable) "*Self" else if (by_pointer) "*const Self" else "Self";
    const whole = p.span_of(start).to(p.span_of(i));
    p.remark(
        whole,
        "the receiver has its type written out: 'self: Self' (a copy), 'self: *const Self', or 'self: *Self' to change it",
        p.written(whole, fmt.alloc_print(p.a, $"self: {ty}"))
    );
    p.go(i);
    param.name = p.expect_ident(&param.span);
    const me = p.make(param.span, .self_type);
    param.ty = if (by_pointer) p.make(whole, .{ .ptr_type = .{ .elem = me, .is_const = !mutable, .many = false } })
        else me;
    return true;
}

// 现在在函数体的 { 上：体里（这一层和里面的块）有没有 return 值;
pub fn returns_value(p: *const Parser) bool {
    var depth: i32 = 0;
    var i = p.pos;
    while (p.kind_at(i) != .eof) : (i += 1) {
        depth += bracket_delta(p.kind_at(i));
        if (depth == 0) break;
        if (p.kind_at(i) == .kw_return and p.kind_at(i + 1) != .semicolon) return true;
    }
    return false;
}

// ---------------------------------------------------------------- 类型

// parts[0]、plan.types[i]：小写开头、又不是 i32 这样的类型名的，是从一串类型里取一个，不是 T[5] 写反了
fn picks_a_type(base: *const Node) bool {
    const name = switch (base.data) { .ident => |s| s, .field => |f| f.name, else => return false };
    return name.len != 0 and name[0] >= 'a' and name[0] <= 'z' and name != "map" and !type_word(name);
}

// 只在声明的类型位置吃掉 |。值里的 a as u32 | b 仍然是按位或。
// 别的语言里写在类型后面的：T[5]（C、Java）、T*（C）、T?（Kotlin、Swift、C#）、T&（C++）——这里都写在前面。
// 报一条、带改法，照这里的类型接着解析（T& 没有对应的，只说）
pub fn foreign_suffix(p: *Parser, start: usize, t0: *Node) *Node {
    var t = t0;
    if (t.data == .index and t.data.index.more.len == 0 and !picks_a_type(t.data.index.base)) {
        const ix = t.data.index;
        if (ix.base.data == .ident and ix.base.data.ident == "map") { // Go 的 map[K]V
            p.error_at(
                p.since(start), "a map type is written 'HashMap(K, V)' (import std.core.collections.{HashMap})"
            );
            return t;
        }
        const whole = p.since(start);
        const elem = p.cut(ix.base.span.begin, ix.base.span.end);
        const len = p.cut(ix.index.span.begin, ix.index.span.end);
        p.remark(
            whole,
            "an array type has its length in front: '[5]i32'",
            p.written(whole, fmt.alloc_print(p.a, $"[{len}]{elem}"))
        );
        t = p.make(whole, .{ .array_type = .{ .len = ix.index, .elem = ix.base } });
    }
    while (!p.newline_before()) {
        const k = p.cur();
        const before = p.since(start);
        const text = p.cut(before.begin, before.end);
        if (k == .star) {
            const whole = before.to(p.cur_span());
            // void*：不知道指着什么的指针是 *anyopaque
            const here = if (text == "void") "*anyopaque" else fmt.alloc_print(p.a, $"*{text}");
            p.remark(
                whole,
                if (text == "void") "a pointer to anything is written '*anyopaque'"
                    else "a pointer type has the '*' in front: '*T'",
                p.written(whole, here)
            );
            _ = p.advance();
            t = p.make(whole, .{ .ptr_type = .{ .elem = t, .is_const = false, .many = false } });
        } else if (k == .question) {
            const whole = before.to(p.cur_span());
            p.remark(
                whole,
                "an optional type has the '?' in front: '?T'",
                p.written(whole, fmt.alloc_print(p.a, $"?{text}"))
            );
            _ = p.advance();
            t = p.make(whole, .{ .optional_type = t });
        } else if (k == .amp) {
            p.error_at(
                p.cur_span(),
                "there are no references here: take a pointer ('p: *T', the caller passes '&x'), or the value itself"
            );
            break;
        } else {
            break;
        }
    }
    return t;
}

// Rust 的 &T、&mut T、&str、&[T]、&mut [T]（现在在 & 上）：说这里怎么写，认得出的带改法；这条声明算坏的
pub fn foreign_reference(p: *Parser) *Node {
    const start = p.pos;
    var i = p.pos + 1;
    const mutable = p.kind_at(i) == .identifier and p.text(i) == "mut";
    if (mutable) i += 1;
    const c = if (mutable) "" else "const ";
    var fix: ?Fix = null;
    if (p.kind_at(i) == .identifier) {
        const after = p.kind_at(i + 1);
        if (after in .{ .comma, .r_paren, .eq, .semicolon, .l_brace, .gt, .shr }) {
            const name = p.text(i);
            const text = if (name == "str") fmt.alloc_print(p.a, $"[]{c}u8")
                else fmt.alloc_print(p.a, $"*{c}{name}");
            fix = p.written(p.cur_span().to(p.span_of(i)), text);
        }
    } else if (p.kind_at(i) == .l_bracket
            and p.kind_at(i + 1) == .identifier
            and p.kind_at(i + 2) == .r_bracket) {
        fix = p.written(
            p.cur_span().to(p.span_of(i + 2)), fmt.alloc_print(p.a, $"[]{c}{p.text(i + 1)}")
        );
    }
    p.error_with(
        p.cur_span(),
        "there are no references here: a pointer type is '*T' ('*const T' to only read through it), a run of values is a slice '[]const T', text is '[]const u8'",
        fix
    );
    return p.make(p.since(start), .error_node);
}

// C 的 const T、const T*（现在在 const 上）：说这里怎么写，认得出的带改法；这条声明算坏的
pub fn foreign_const(p: *Parser) *Node {
    const start = p.pos;
    var fix: ?Fix = null;
    if (p.peek(1) == .identifier) {
        const name = p.text(p.pos + 1);
        if (p.peek(2) == .star) {
            fix = p.written(
                p.cur_span().to(p.span_of(p.pos + 2)), fmt.alloc_print(p.a, $"*const {name}")
            );
        } else {
            fix = p.written(p.cur_span().to(p.span_of(p.pos + 1)), name);
        }
    }
    p.error_with(
        p.cur_span(),
        "'const' isn't written in front of a type: a pointer you only read through is '*const T'; a value is constant when its name is declared with 'const' (parameters always are)",
        fix
    );
    return p.make(p.since(start), .error_node);
}

const no_yield =
    "there's no 'yield': values given one at a time come from a struct with 'pub fn next(self: *Self) ?T' (a 'for' loops over it), or go to a callback, 'fn each(f: Fn(T) void) void'";

// a, b = b, a + b;（Python、Go、Lua）→ .{ a, b } = .{ b, a + b };。两边的个数对不上、带声明的是 null
fn several_at_once(p: *Parser) ?Fix {
    const from = p.stmt_from;
    if (p.kind_at(from) != .identifier) return null;
    var depth: i32 = 0;
    var eq: usize = 0;
    var left: usize = 1;
    var right: usize = 1;
    var i = from;
    while (true) : (i += 1) {
        const k = p.kind_at(i);
        if (k == .eof or k == .l_brace or k == .r_brace) return null;
        if (k in .{ .l_paren, .l_bracket }) depth += 1;
        if (k in .{ .r_paren, .r_bracket }) depth -= 1;
        if (depth != 0) continue;
        if (k == .semicolon) break;
        if (k == .comma) { if (eq == 0) left += 1 else right += 1; }
        if (k == .eq) { if (eq != 0) return null; eq = i; }
    }
    if (eq == 0 or left != right) return null;
    const text = fmt.alloc_print(
        p.a, $".{{ {p.cut(p.t[from].begin, p.t[eq - 1].end)} }} = .{{ {p.cut(p.t[eq + 1].begin, p.t[i - 1].end)} }}"
    );
    return p.written(.{ .begin = p.t[from].begin, .end = p.t[i - 1].end }, text);
}

/// packed struct { r: u8, g: u8, b: u8 }：没写装在多宽的整数里。都是整字节的说普通的 struct 就挨着放（packed 的 u24 占四个字节，
/// 存进文件就错了）；宽度算得出来的写出来，都带改法。start 是 struct 这个词，前一个记号是 packed
pub fn packed_width(p: *Parser, start: usize) void {
    const open = p.pos;
    const plain = "a packed struct names its backing integer: 'packed struct(u8)'";
    var bits: usize = 0;
    var whole = true; // 都是整字节、一样宽的
    var one: usize = 0;
    var i = open + 1;
    while (p.kind_at(open) == .l_brace and p.kind_at(i) != .r_brace) {
        const n = if (p.kind_at(i) == .identifier and p.kind_at(i + 1) == .colon and p.kind_at(i + 2) == .identifier)
            bits_of(p.text(i + 2)) else 0;
        if (n == 0) { bits = 0; break; }
        bits += n;
        whole = whole and n % 8 == 0 and (one == 0 or one == n);
        one = n;
        i += 3;
        while (p.kind_at(i) not in .{ .comma, .r_brace, .eof }) i += 1; // = 默认值
        if (p.kind_at(i) == .comma) i += 1;
    }
    if (bits == 0 or bits > 128) return p.error_at(p.cur_span(), plain);
    const word = p.span_of(start - 1); // packed
    if (whole) return p.remark(
        p.cur_span(),
        "a plain 'struct' already puts whole bytes next to each other; 'packed struct(u8)' is for fields of a few bits inside one integer",
        .{ .title = "make it a plain struct", .begin = word.begin, .end = p.span_of(start).begin, .text = "" }
    );
    const wide = fmt.alloc_print(p.a, $"(u{bits})");
    p.remark(
        p.cur_span(), fmt.alloc_print(p.a, $"a packed struct names its backing integer: 'packed struct{wide}'"),
        p.written(.{ .begin = p.t[start].end, .end = p.t[start].end }, wide)
    );
}

// u3、i16、bool 占几位；别的是 0
fn bits_of(name: []const u8) usize {
    if (name == "bool") return 1;
    if (name.len < 2 or name[0] not in .{ 'u', 'i' }) return 0;
    return fmt.parse_int(usize, name[1..], 10) catch 0;
}

// 别的语言里人人都写的约束（Rust 的 trait、Java 和 C# 的接口）：这里不用写，用到时才查
const everyday_bounds = [_][]const u8{
    "PartialOrd", "Ord", "PartialEq", "Eq", "Copy", "Clone", "Debug", "Display", "Hash", "Default", "Send", "Sync",
    "Sized",
    "Comparable", "IComparable", "Equatable", "Hashable", "Any", "any", "comparable", "class", "unknown", "object",
    "Object"
};

// fn first<T, S: Shape>(xs: []const T, s: S) T { 现在在 < 上：类型参数去掉，第一次用到的地方写 $T，参数里没用到的写成 T: type，
// 约束挪到后面写 where S: Shape。认不全的（带默认值、约束里又有尖括号）是 null
pub fn generic_header(p: *Parser) ?Fix {
    const One = struct { name: []const u8, bound: []const u8 };
    var all = List(One).init(p.a);
    defer all.deinit();
    var i = p.pos + 1;
    while (true) {
        if (p.kind_at(i) != .identifier) return null;
        const name = p.text(i);
        i += 1;
        const bounded = p.kind_at(i) == .colon or p.kind_at(i) == .identifier and p.text(i) == "extends";
        var bound: []const u8 = "";
        if (bounded) {
            i += 1;
            while (p.kind_at(i) in .{ .identifier, .dot, .plus, .amp }) : (i += 1) {
                if (p.kind_at(i) != .identifier) continue;
                var last = p.text(i);
                while (p.kind_at(i + 1) == .dot and p.kind_at(i + 2) == .identifier) {
                    i += 2;
                    last = fmt.alloc_print(p.a, $"{last}.{p.text(i)}");
                }
                if (everyday_bounds[0..].contains(last)) continue;
                bound = if (bound.len == 0) last else fmt.alloc_print(p.a, $"{bound} + {last}");
            }
        }
        all.push(.{ .name, .bound });
        if (p.kind_at(i) == .gt) break;
        if (p.kind_at(i) != .comma) return null;
        i += 1;
    }
    if (p.kind_at(i + 1) != .l_paren) return null;
    const open = i + 1;
    const close = closes_at(p, open);
    if (p.kind_at(close) != .r_paren) return null;
    var out = List(u8).init(p.a);
    defer out.deinit();
    out.push('(');
    var where: []const u8 = "";
    for x in all.items {
        var used = false;
        for k in [open..close) { used = used or p.kind_at(k) == .identifier and p.text(k) == x.name; }
        if (!used) out.print($"{x.name}: type{if (close == open + 1) "" else ", "}");
        if (x.bound.len == 0) continue;
        where = fmt.alloc_print(p.a, $"{where}{if (where.len == 0) " where " else ", "}{x.name}: {x.bound}");
    }
    var from = p.t[open].end;
    for k in [open..close) {
        if (p.kind_at(k) != .identifier) continue;
        for x in all.items {
            if (x.name != p.text(k)) continue;
            var first = true;
            for j in [open..k) { if (p.kind_at(j) == .identifier and p.text(j) == x.name) first = false; }
            if (!first) continue;
            out.append_slice(p.cut(from, p.t[k].begin));
            out.push('$');
            from = p.t[k].begin;
        }
    }
    out.append_slice(p.cut(from, p.t[close].end));
    var end = p.t[close].end;
    if (where.len != 0) { // 约束写在返回类型后面、花括号前面
        var k = close + 1;
        while (p.kind_at(k) not in .{ .l_brace, .semicolon, .eof }) : (k += 1) {
            if (p.kind_at(k) == .identifier and p.text(k) == "where") return null;
        }
        const before = p.t[k - 1].end;
        out.append_slice(p.cut(end, before));
        out.append_slice(where);
        end = before;
    }
    return p.written(.{ .begin = p.cur_span().begin, .end }, mem.dupe(p.a, u8, out.items));
}

/// fn first<T, U: Ord>(xs: []const T) ?T：名字后面的尖括号。给里面的名字、站到 > 后面；不是这样的是空的、不动
pub fn angle_names(p: *Parser) []const []const u8 {
    if (p.cur() != .lt or p.pos == 0 or p.kind_at(p.pos - 1) != .identifier) return &.{};
    var names = List([]const u8).init(p.a);
    var depth: i32 = 0;
    var i = p.pos;
    while (i < p.t.len) : (i += 1) {
        switch (p.kind_at(i)) {
            .lt => depth += 1,
            .gt => depth -= 1,
            .shr => depth -= 2,
            .eof, .l_brace, .semicolon, .l_paren => return &.{},
            .identifier => if (depth == 1 and p.kind_at(i - 1) in .{ .lt, .comma }) names.push(p.text(i)),
            else => {},
        }
        if (depth <= 0) break;
    }
    if (depth != 0 or names.items.len == 0 or i + 1 >= p.t.len or p.kind_at(i + 1) != .l_paren) return &.{};
    p.pos = i + 1;
    return names.to_owned_slice();
}

/// 参数读完了：说类型参数这里怎么写（改法是 generic_header 给的）；树里照改好的来——头一次用到的地方是 $T，后面不连带着报
pub fn settle_angles(p: *Parser, open: usize, names: []const []const u8, params: []ast.Param, fix: ?Fix) void {
    var nodes: RawList(*Node) = .{};
    defer nodes.deinit(p.a);
    for *x in params { if (x.ty) |t| ast.walk(p.a, t, &nodes); }
    for name in names {
        for n in nodes.items {
            if (n.data is .ident id and id == name) { n.data = .{ .infer_type = name }; break; }
        }
    }
    var end = open;
    while (p.kind_at(end) != .l_paren) end += 1;
    p.remark(
        .{ .begin = p.t[open].begin, .end = p.t[end].begin },
        "type parameters are ordinary parameters here: 'fn first(T: type, xs: []const T) T'; or name one where it's first used, with a '$' ('xs: []const $T')",
        fix
    );
}

// 现在在 < 上、前面是个大写开头的名字：配它的 > 的下标（中间只有类型的记号）；不像类型参数是 0
pub fn angle_close(p: *const Parser) usize {
    if (p.pos == 0 or p.kind_at(p.pos - 1) != .identifier) return 0;
    const first = p.text(p.pos - 1)[0];
    if (first < 'A' or first > 'Z') return 0;
    var depth: i32 = 0;
    var i = p.pos;
    while (i < p.t.len) {
        switch (p.kind_at(i)) {
            .lt => depth += 1,
            .gt => depth -= 1,
            .shr => depth -= 2,
            .identifier, .comma, .dot, .star, .question, .l_bracket, .r_bracket, .kw_const => {},
            .amp => { if (p.kind_at(i - 1) not in .{ .lt, .comma, .l_bracket }) return 0; }, // Vec<&str>
            else => return 0,
        }
        const shared = depth == -1 and p.kind_at(i) == .shr; // Map<K, List<V>>：最后两个 > 连成一个记号，里头的用一半
        if (depth <= 0) return if ((depth == 0 or shared) and i > p.pos + 1) i else 0;
        i += 1;
    }
    return 0;
}

// 别的语言的字面量里的一项——名字: 值（Rust、Go、TS）、名字 = 值（C#）；n 是从当前记号数第几个
pub fn foreign_field(p: *const Parser, n: usize) bool {
    if (p.peek(n) != .identifier) return false;
    return p.peek(n + 1) == .colon or (p.peek(n + 1) == .eq and p.peek(n + 2) != .eq);
}

// 现在在名字上：是别的语言的字段（int x;、x i32,）——两个名字连着，后面是 ; , } =
pub fn foreign_member(p: *const Parser) bool {
    const after = p.peek(2);
    return p.peek(1) == .identifier
        and (after == .semicolon or after == .comma or after == .r_brace or after == .eq);
}

// ---------------------------------------------------------------- 语句

// 语句开头的别的语言的写法：++i; / --i;、pass;、unless (…) { … } / until (…) { … }、delete p;。
// 都说这里怎么写（能换的带改法），这条语句跳过去，给一个空块
pub fn foreign_stmt(p: *Parser, start: usize) ?*Node {
    const k = p.cur();
    const inc = k == .plus_plus;
    const dec = k == .minus and p.peek(1) == .minus and p.glued(p.pos);
    if (inc or dec) {
        var name = p.pos + 1;
        if (dec) name += 1;
        if (p.kind_at(name) != .identifier) return null;
        var end = name + 1; // 名字后面一路 .字段，然后是 ;
        while (p.kind_at(end) == .dot and p.kind_at(end + 1) == .identifier) end += 2;
        if (p.kind_at(end) != .semicolon) return null;
        const target = p.text_of(name, end);
        const whole = p.cur_span().to(p.span_of(end - 1));
        const op = if (inc) "+=" else "-=";
        const sign = if (inc) "++" else "--";
        p.error_with(
            whole,
            fmt.alloc_print(p.a, $"there's no '{sign}i' here: write 'i {op} 1'"),
            p.written(whole, fmt.alloc_print(p.a, $"{target} {op} 1"))
        );
        return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
    }
    if (k != .identifier) return null;
    const word = p.cur_text();
    if (word == "pass" and p.peek(1) == .semicolon) {
        // 改法：去掉它；独占一行的连这一行一起去掉
        var from = p.cur_span().begin as usize;
        var to = p.span_of(p.pos + 1).end as usize;
        var line = from;
        while (line > 0 and (p.src[line - 1] == ' ' or p.src[line - 1] == '\t')) line -= 1;
        var after = to;
        while (after < p.src.len and (p.src[after] == ' ' or p.src[after] == '\r')) after += 1;
        if ((line == 0 or p.src[line - 1] == '\n') and after < p.src.len and p.src[after] == '\n') {
            from = line;
            to = after + 1;
        }
        p.remark(
            p.cur_span(),
            "there's no 'pass' here: a body with nothing in it is just '{}'",
            .{ .title = "remove it", .begin = from as u32, .end = to as u32, .text = "" }
        );
        _ = p.advance();
        _ = p.advance();
        return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
    }
    if ((word == "unless" or word == "until")
            and p.peek(1) == .l_paren
            and brace_after_group(p, p.pos + 1)) {
        var close = p.pos + 1;
        var depth: i32 = 0;
        while (p.kind_at(close) != .eof) {
            depth += bracket_delta(p.kind_at(close));
            if (depth == 0) break;
            close += 1;
        }
        const here = if (word == "unless") "if" else "while";
        const cond = p.cut(p.t[p.pos + 1].end, p.t[close].begin);
        const whole = p.cur_span().to(p.span_of(close));
        p.error_with(
            whole,
            fmt.alloc_print(p.a, $"there's no '{word}' here: write '{here} (!(cond)) {{ … }}'"),
            p.written(whole, fmt.alloc_print(p.a, $"{here} (!({cond}))"))
        );
        _ = p.advance();
        p.skip_group(); // (…)
        p.skip_group(); // { … }
        p.mend();
        p.silenced = false;
        return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
    }
    if (word == "delete" and p.peek(1) == .identifier) {
        p.error_at(
            p.cur_span(),
            "there's no 'delete' here: what was allocated goes back through its allocator ('mem.destroy(a, p)', 'mem.free(a, xs)'), or the value's own 'deinit()'"
        );
        return p.make(p.since(start), .{ .block = .{ .stmts = &.{} } });
    }
    return null;
}

// try { … } catch (e) { … } finally { … }（别的语言的）：整个跳过，检查器报这一句
pub fn try_block(p: *Parser, start: usize) *Node {
    const n = p.unsupported(
        start,
        "there's no 'try { … } catch' block here: put 'try' before each call that can fail ('try f();' hands the error to the caller), or handle it right there ('f() catch |e| { … };')"
    );
    while (p.cur() == .kw_catch or p.is_ident("finally") or p.is_ident("except")) {
        _ = p.advance();
        while (p.cur() != .l_brace
                and p.cur() != .semicolon
                and p.cur() != .r_brace
                and p.cur() != .eof) {
            if (p.cur() == .l_paren) p.skip_group() else _ = p.advance(); // catch (e)、except E as e
        }
        if (p.cur() == .l_brace) p.skip_group();
    }
    n.span = p.since(start);
    return n;
}

// match 值 { 模式 => … }（Rust），现在在 match 上：同一行里有 {，后面不远有 =>
pub fn match_ahead(p: *const Parser) bool {
    var depth: i32 = 0;
    var i = p.pos + 1;
    while (p.kind_at(i) not in .{ .eof, .semicolon }) : (i += 1) {
        if (depth == 0 and p.kind_at(i) == .l_brace) break;
        if (p.t[i].newline_before) return false;
        depth += bracket_delta(p.kind_at(i));
    }
    if (p.kind_at(i) != .l_brace or i == p.pos + 1) return false;
    // 花括号里头一个分支：一个模式，接着就是 =>（for x in match(s) { … } 里的 match 是函数）
    depth = 0;
    for k in [i + 1 .. #min(i + 16, p.t.len)) {
        const kind = p.kind_at(k);
        if (depth == 0 and kind == .fat_arrow) return true;
        if (depth < 0 or kind in .{ .semicolon, .eq, .kw_const, .kw_var, .kw_return, .eof }) return false;
        depth += bracket_delta(kind);
    }
    return false;
}

// switch (x) { 值, in [a..b] => |捕获| where (守卫) 体, else => 体 }
pub fn c_prong_ahead(p: *const Parser) bool {
    if (p.is_ident("default")) return p.peek(1) == .colon;
    return p.is_ident("case")
        and p.peek(1) != .fat_arrow
        and p.peek(1) != .comma
        and p.peek(1) != .colon;
}

// C 的分支：case 值: 语句… break;（几个 case 叠着是几个值共用一个分支；default: 是 else）。报一条、整个分支带一处改法，
// 照这里的分支接着解析。体是表达式后面跟逗号的（default: x = 3,）也认
pub fn c_prong(p: *Parser, ps: usize) Prong {
    var pr = Prong{};
    const errors = p.diags.list.items.len;
    var items = List(*Node).init(p.a);
    var head: []const u8 = ""; // 改法里的分支头
    var only_default = true;
    while (c_prong_ahead(p)) {
        if (p.is_ident("default")) {
            pr.is_else = true;
            _ = p.advance();
        } else {
            only_default = false;
            _ = p.advance();
            const from = p.pos;
            while (true) {
                items.push(p.prong_item("a switch prong"));
                if (!p.accept(.comma)) break;
            }
            if (p.pos > from) {
                const values = p.text_of(from, p.pos);
                head = if (head.len == 0) values else fmt.alloc_print(p.a, $"{head}, {values}");
            }
        }
        if (!p.expect(.colon)) return pr;
    }
    if (!pr.is_else) pr.items = items.to_owned_slice();
    var stmts = List(*Node).init(p.a);
    const body_from = p.pos;
    var body_end = p.pos; // 最后一条留下的语句之后（末尾的 break; 不算）
    while (p.cur() != .r_brace and p.cur() != .eof and !c_prong_ahead(p) and !p.prong_ahead()) {
        if (p.cur() == .kw_break and p.peek(1) == .semicolon) {
            _ = p.advance();
            _ = p.advance();
            continue;
        }
        const before = p.pos;
        switch (p.cur()) {
            .kw_const, .kw_var, .kw_defer, .kw_errdefer, .kw_while, .kw_for => {
                if (p.stmt()) |s| stmts.push(s);
            },
            else => {
                stmts.push(p.branch());
                _ = p.accept(.semicolon);
            },
        }
        if (p.silenced) return pr;
        if (p.pos == before) _ = p.advance();
        body_end = p.pos;
        if (p.accept(.comma)) break;
    }
    pr.body = if (stmts.items.len == 1) stmts.items[0]
        else p.make(p.since(body_from), .{ .block = .{ .stmts = stmts.to_owned_slice() } });
    pr.span = p.since(ps);
    // 改法：值, 值 => 语句,（几条语句的套上 { }）
    var last = body_end;
    while (last > body_from and (p.kind_at(last - 1) == .semicolon or p.kind_at(last - 1) == .comma)) last -= 1;
    const one = stmts.items.len == 1;
    const body = if (last == body_from) "{}"
        else if (one) p.text_of(body_from, last)
        else fmt.alloc_print(
            p.a,
            $"{{\n{p.indent_at(ps)}    {p.text_of(body_from, body_end)}\n{p.indent_at(ps)}}}"
        );
    const whole = p.span_of(ps).to(p.span_of(p.pos - 1));
    const fix: ?Fix = if (p.diags.list.items.len != errors) null
        else p.written(whole, fmt.alloc_print(p.a, $"{if (pr.is_else) "else" else head} => {body},"));
    p.remark(
        p.span_of(ps),
        if (only_default) "the prong for everything else is 'else => …' here"
        else "a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'",
        fix
    );
    return pr;
}

// if、while 和 switch 的条件统一用圆括号，缺失时给一次完整的修复。
// if let Some(v) = f() { … }（Rust）、if let v = f() { … }（Swift）、if (const v = f()) { … }（C++）——现在在条件的开头。
// 是的话报一条（认得出形状的带改法，换成 (f()) |v|），这条语句算坏的
pub fn declares_in_condition(p: *Parser) bool {
    const paren = p.cur() == .l_paren;
    var i = p.pos;
    if (paren) i += 1;
    const k = p.kind_at(i);
    // 后面跟着名字（auto 还有 * 名字 =）才是声明；if (let > 3) 里是个叫 let 的变量
    const declares = p.kind_at(i + 1) == .identifier
        or p.kind_at(i + 1) in .{ .star, .amp } and p.kind_at(i + 2) == .identifier and p.kind_at(i + 3) == .eq;
    const word = k == .identifier and (p.text(i) == "let" or p.text(i) == "auto") and declares;
    if (k != .kw_const and k != .kw_var and !word) return false;
    // 形状：关键字 (Some ( NAME ) | NAME) = 值，后面是 {（没括号的）或配对的 )
    var fix: ?Fix = null;
    var j = i + 1;
    var name: []const u8 = "";
    if (p.kind_at(j) == .identifier and p.kind_at(j + 1) == .eq) {
        name = p.text(j);
        j += 2;
    } else if (p.kind_at(j) == .identifier
            and p.kind_at(j + 1) == .l_paren
            and p.kind_at(j + 2) == .identifier
            and p.kind_at(j + 3) == .r_paren
            and p.kind_at(j + 4) == .eq) {
        name = p.text(j + 2);
        j += 5;
    }
    if (name.len != 0) {
        var end = j;
        var depth: i32 = 0;
        while (p.kind_at(end) != .eof) : (end += 1) {
            const e = p.kind_at(end);
            if (depth == 0 and (e == .l_brace or e == .r_paren or e == .semicolon)) break;
            depth += bracket_delta(e);
        }
        const closes = if (paren) p.kind_at(end) == .r_paren else p.kind_at(end) == .l_brace;
        if (closes and end > j) {
            const value = p.text_of(j, end);
            const last = if (paren) end else end - 1;
            fix = p.written(
                p.cur_span().to(p.span_of(last)), fmt.alloc_print(p.a, $"({value}) |{name}|")
            );
        }
    }
    p.error_with(
        p.span_of(i),
        "a condition can't declare a name: taking the value out of an optional is 'if (f()) |v| { … }' ('while (it.next()) |v| { … }')",
        fix
    );
    return true;
}

// ---------------------------------------------------------------- 循环

// C 式的数数：for (var i = lo; i < hi; i += 1)，现在在 ( 上。认得出就给各段的记号下标；别的样子（两个变量、倒着数、步长不是 1）是 null
pub fn counting_for(p: *const Parser) ?CountingFor {
    const open = p.pos;
    var semis = [_]usize{ 0, 0 };
    var found: usize = 0;
    var close: usize = 0;
    var depth: i32 = 0;
    var i = open;
    while (i < p.t.len and p.kind_at(i) != .eof) {
        const k = p.kind_at(i);
        if (k == .l_brace or k == .r_brace) return null;
        depth += bracket_delta(k);
        if (depth == 0) {
            close = i;
            break;
        }
        if (depth == 1 and k == .semicolon) {
            if (found == 2) return null;
            semis[found] = i;
            found += 1;
        }
        i += 1;
    }
    if (close == 0 or found != 2) return null;
    // 头一段：[var / let / int] 名字 [: 类型] = lo
    var eq = open + 1;
    while (eq < semis[0] and p.kind_at(eq) != .eq) eq += 1;
    if (eq + 1 >= semis[0]) return null;
    var name = eq - 1;
    var j = open + 1;
    while (j < eq) {
        if (p.kind_at(j) == .colon) {
            name = j - 1;
            break;
        }
        j += 1;
    }
    if (name <= open or p.kind_at(name) != .identifier or name - open > 3) return null;
    // 第二段：名字 < hi 或者 名字 <= hi
    const cond = semis[0] + 1;
    if (cond + 2 >= semis[1] or !same_name(p, cond, name)) return null;
    const cmp = p.kind_at(cond + 1);
    if (cmp != .lt and cmp != .lt_eq) return null;
    // 第三段：i++、++i、i += 1、i = i + 1
    const step = semis[1] + 1;
    const stepped = switch (close - step) {
        2 => (same_name(p, step, name) and p.kind_at(step + 1) == .plus_plus)
            or (p.kind_at(step) == .plus_plus and same_name(p, step + 1, name)),
        3 => same_name(p, step, name) and p.kind_at(step + 1) == .plus_eq and is_one(p, step + 2),
        5 => same_name(p, step, name)
            and p.kind_at(step + 1) == .eq
            and same_name(p, step + 2, name)
            and p.kind_at(step + 3) == .plus
            and is_one(p, step + 4),
        else => false,
    };
    if (!stepped) return null;
    var steady = true;
    var h = cond + 2;
    while (h < semis[1]) {
        const k = p.kind_at(h);
        if (k != .identifier and k != .int_lit and k != .dot) steady = false;
        h += 1;
    }
    return .{
        .name,
        .lo = eq + 1,
        .lo_end = semis[0],
        .hi = cond + 2,
        .hi_end = semis[1],
        .close,
        .inclusive = cmp == .lt_eq,
        .steady
    };
}

pub fn is_one(p: *const Parser, at: usize) bool {
    return p.kind_at(at) == .int_lit and p.text(at) == "1";
}

pub fn same_name(p: *const Parser, at: usize, name: usize) bool {
    return p.kind_at(at) == .identifier and p.text(at) == p.text(name);
}

// 带括号的逐项循环（现在在 ( 上）：for (x in xs)、for (const x of xs)、for (auto x : xs)、for (T x : xs)。
// 认得出给名字、分隔（in / of / :）、右括号的记号下标
pub fn items_for(p: *const Parser) ?ItemsFor {
    var depth: i32 = 0;
    var sep: usize = 0;
    var i = p.pos;
    while (i < p.t.len and p.kind_at(i) != .eof) {
        const k = p.kind_at(i);
        if (k == .semicolon or k == .l_brace or k == .r_brace) return null;
        depth += bracket_delta(k);
        if (depth == 0) break;
        const word = k == .identifier and (p.text(i) == "in" or p.text(i) == "of");
        if (depth == 1 and sep == 0 and i > p.pos and (word or k == .colon)) sep = i;
        i += 1;
    }
    const name = sep -| 1;
    if (sep == 0 or i >= p.t.len or sep + 1 >= i or name <= p.pos or p.kind_at(name) != .identifier)
        return null;
    if (name - p.pos > 3) return null; // 名字前面最多两个词（const、类型）
    return .{ .name, .sep, .close = i };
}

// Zig 的 for (xs, 0..) |x, i|，现在在 ( 上：各个序列、后面的 | 在哪。序列和名字个数对不上的是 null
pub fn zig_for(p: *Parser) ?ZigFor {
    @allow(.deinit) // 从 p.a（区）分配
    var items = List(TokenRange).init(p.a);
    var depth: i32 = 0;
    var from = p.pos + 1;
    var i = p.pos;
    while (p.kind_at(i) != .eof) : (i += 1) {
        const k = p.kind_at(i);
        if (k == .semicolon) return null;
        depth += bracket_delta(k);
        if (depth == 0 or (depth == 1 and k == .comma)) {
            if (i > from) items.push(.{ .from, .to = i });
            from = i + 1;
        }
        if (depth == 0) break;
    }
    const bar = i + 1;
    if (items.items.len == 0 or bar >= p.t.len or p.kind_at(bar) != .pipe) return null;
    var names: usize = 1;
    var end = bar + 1;
    while (p.kind_at(end) in .{ .identifier, .star, .comma }) : (end += 1) {
        if (p.kind_at(end) == .comma) names += 1;
    }
    if (p.kind_at(end) != .pipe or end == bar + 1 or names != items.items.len) return null;
    return .{ .items = items.items, .bar, .end };
}

// for (xs, 0..n) |x, i| 改成 x, i in xs, [0..n)
pub fn zig_for_text(p: *const Parser, z: ZigFor) []const u8 {
    @allow(.deinit) // 同上
    var out = List(u8).init(p.a);
    out.append_slice(p.cut(p.t[z.bar].end, p.t[z.end].begin).trim());
    out.append_slice(" in ");
    for x, n in z.items, [0..) {
        if (n != 0) out.append_slice(", ");
        const text = p.text_of(x.from, x.to);
        var depth: i32 = 0;
        var dots: usize = 0;
        for i in [x.from..x.to) {
            depth += bracket_delta(p.kind_at(i));
            if (depth == 0 and p.kind_at(i) == .dot2) dots = i;
        }
        if (dots == 0) { out.append_slice(text); continue; }
        const hi = if (dots + 1 < x.to) p.text_of(dots + 1, x.to) else "";
        out.append_slice(fmt.alloc_print(
            p.a, $"[{p.cut(p.t[x.from].begin, p.t[dots].begin).trim()}..{hi})"
        ));
    }
    return out.items;
}

// ---------------------------------------------------------------- 表达式

// Zig 的内建 @sizeOf(T)：说这里怎么写，照着接着解析；不认识的名字是 null（照平常的报）
pub fn from_zig(p: *Parser, start: usize) ?*Node {
    const at = p.cur_span();
    const word = p.cur_text();
    const how = zig.builtin(word) ?? return null;
    if (how.cast) { // @intCast(x)、@as(T, x)：换成什么要看目标的类型，检查时报（sema 的 from_zig.bsl）
        _ = p.advance();
        const args: []*Node = if (p.cur() == .l_paren) p.args() else &.{};
        return p.make(p.since(start), .{ .builtin_call = .{ .name = word, .args } });
    }
    const said = fmt.alloc_print(
        p.a,
        $"'{word}({if (word == "@This") "" else "…"})' is written {if (how.said.len != 0) how.said else fmt.alloc_print(p.a, $"'{how.ours}(…)'")} here"
    );
    const bare = how.ours == "Self" and p.peek(1) == .l_paren and p.peek(2) == .r_paren; // @This() 连括号一起换
    if (how.ours.len != 0)
        p.remark(at, said, p.written(if (bare) at.to(p.span_of(p.pos + 2)) else at, how.ours));
    _ = p.advance();
    const quiet = p.silenced;
    if (how.write.len != 0) p.silenced = true; // 整个换掉的：里面还套着的下一遍再改
    const args: []*Node = if (p.cur() == .l_paren) p.args() else &.{};
    p.silenced = quiet;
    if (how.ours == "Self") return p.make(p.since(start), .self_type);
    if (how.ours.len != 0 and how.ours[0] == '#')
        return p.make(p.since(start), .{ .builtin_call = .{ .name = how.ours[1..], .args } });
    if (how.ours.len != 0) return p.make(p.since(start), .error_node); // mem.copy：换了名字再查
    const whole = p.since(start);
    const texts = mem.alloc(p.a, []const u8, args.len);
    for x, i in args, [0..) { texts[i] = p.cut(x.span.begin, x.span.end); }
    const new = zig.fill(p.a, how.write, texts);
    if (how.write.len != 0 and new.len != 0) p.remark(whole, said, p.written(whole, new))
    else p.error_at(at, said);
    return p.make(whole, .error_node);
}

// c ? a : b（C、JavaScript 的写法），现在在 ? 上：报一条、带改法，照 if (c) a else b 接着解析
pub fn ternary(p: *Parser, start: usize, cond: *Node, flags: u32) *Node {
    const test = p.text_of(start, p.pos);
    const quiet = p.silenced;
    _ = p.advance();
    const from = p.pos;
    p.silenced = true; // 里面还套着的一起改
    const then = p.expr(flags);
    const then_text = ternary_text(p, from, p.pos);
    if (p.cur() != .colon) {
        p.silenced = quiet;
        p.error_at(p.span_of(from - 1), "there's no '?:' here: write 'if (cond) a else b'");
        return cond;
    }
    _ = p.advance();
    const to = p.pos;
    const otherwise = p.expr(flags);
    p.silenced = quiet;
    const whole = Span{ .begin = p.t[start].begin, .end = p.t[p.pos - 1].end };
    const wrapped = p.kind_at(start) == .l_paren and closes_at(p, start) == from - 2;
    const text = fmt.alloc_print(
        p.a,
        $"if {if (wrapped) "" else "("}{test}{if (wrapped) "" else ")"} {then_text} else {ternary_text(p, to, p.pos)}"
    );
    p.remark(whole, "there's no '?:' here: write 'if (cond) a else b'", p.written(whole, text));
    return p.make(whole, .{ .if_expr = .{
        .cond, .then, .otherwise, .capture = null, .else_capture = null
    } });
}

// 记号 [from, to) 的文字；里面最外层还有 ?: 的也改过来
pub fn ternary_text(p: *const Parser, from: usize, to: usize) []const u8 {
    const text = p.text_of(from, to);
    var depth: i32 = 0;
    var ask: usize = 0;
    var open: usize = 0;
    for i in [from..to) {
        depth += bracket_delta(p.kind_at(i));
        if (depth != 0) continue;
        if (p.kind_at(i) == .question) {
            if (ask == 0) ask = i;
            open += 1;
        } else if (p.kind_at(i) == .colon and ask != 0) {
            open -= 1;
            if (open == 0)
                return fmt.alloc_print(
                    p.a,
                    $"if ({p.text_of(from, ask)}) {ternary_text(p, ask + 1, i)} else {ternary_text(p, i + 1, to)}"
                );
        }
    }
    return text;
}

// 第 i 个记号是左括号：配它的在第几个
pub fn closes_at(p: *const Parser, i: usize) usize {
    var depth: i32 = 0;
    var k = i;
    while (p.kind_at(k) != .eof) : (k += 1) {
        depth += bracket_delta(p.kind_at(k));
        if (depth == 0) return k;
    }
    return k;
}

// Rust 的 f(x)?（现在在 ? 上）：紧跟着就收尾的（w: a.parse()?, h: …），或者这条语句往后、这一层里没有配它的 ':'，就不是 ?: 的中间
pub fn passes_up(p: *const Parser) bool {
    if (p.peek(1) in .{ .comma, .r_paren, .r_bracket, .r_brace, .semicolon }) return true;
    var depth: i32 = 0;
    var i = p.pos + 1;
    while (i < p.t.len) {
        const k = p.kind_at(i);
        if (k == .eof or (depth == 0 and (k == .semicolon or k == .l_brace))) return true;
        depth += bracket_delta(k);
        if (depth < 0) return true;
        if (depth == 0 and k == .colon) return false;
        i += 1;
    }
    return true;
}

// 现在在 => 上：前面是别的语言的 lambda 的参数（x 或者 (x, y)，括号里只有名字、逗号、冒号和类型）时，参数开头的记号下标；
// 不是就是 p.pos
pub fn bare_lambda(p: *const Parser) usize {
    if (p.pos == 0) return p.pos;
    const before = p.kind_at(p.pos - 1);
    if (before == .identifier) {
        // 名字前面得是一个值开始的地方（= ( , return）：a.b => 这些不算
        if (p.pos < 2) return p.pos;
        const lead = p.kind_at(p.pos - 2);
        return if (lead == .eq or lead == .l_paren or lead == .comma or lead == .kw_return) p.pos - 1
            else p.pos;
    }
    if (before != .r_paren) return p.pos;
    var i = p.pos - 1;
    while (i > 0) {
        i -= 1;
        switch (p.kind_at(i)) {
            .l_paren => return i,
            .identifier, .comma, .colon, .star, .question, .l_bracket, .r_bracket, .kw_const, .dot => {},
            else => return p.pos,
        }
    }
    return p.pos;
}

// f(y = 2)、f(y: 2)、f(.y = 2)：别的语言的命名参数。报一条，名字跳过、值照常解析
pub fn named_argument(p: *Parser) void {
    const dotted = p.cur() == .dot and p.peek(1) == .identifier and p.peek(2) == .eq;
    const plain = p.cur() == .identifier
        and (p.peek(1) == .eq or p.peek(1) == .colon and p.peek(2) != .colon); // String::length 不是
    if (!dotted and !plain) return;
    const name = p.text(if (dotted) p.pos + 1 else p.pos);
    const upto = if (dotted) p.pos + 2 else p.pos + 1;
    p.error_at(
        p.cur_span().to(p.span_of(upto)),
        fmt.alloc_print(
            p.a,
            $"arguments go by position: there are no named arguments (options by name go in a struct: 'f(.{{ .{name} = … }})')"
        )
    );
    while (p.pos <= upto) _ = p.advance();
}

// 现在在 [ 上：是别的语言的数组字面量（这一层里有逗号，[N]T 里没有；["dev"] 后面就收尾了，不是类型）时，配它的 ] 的下标
pub fn list_in_brackets(p: *const Parser) ?usize {
    var depth: i32 = 0;
    var commas = false;
    var i = p.pos;
    while (i < p.t.len and p.kind_at(i) != .eof) {
        const k = p.kind_at(i);
        if (k == .semicolon) return null;
        depth += bracket_delta(k);
        if (depth == 0) {
            const closes = p.kind_at(i + 1) in .{ .comma, .r_paren, .r_bracket, .r_brace, .semicolon };
            return if (commas or (closes and i > p.pos + 1)) i else null;
        }
        if (depth == 1 and k == .comma) commas = true;
        i += 1;
    }
    return null;
}

/// f([0..n), …)、x = [1..9]：区间只写在 in 后面，不是一个值。整段跳过；open 是 [，不是这种的是 null
pub fn range_alone(p: *Parser, open: usize) ?*Node {
    var depth: i32 = 1;
    var dots = false;
    var i = open + 1;
    while (true) : (i += 1) {
        const k = p.kind_at(i);
        if (k == .eof or k == .semicolon or k == .comma and depth == 1) return null;
        if (k == .dot2 and depth == 1) dots = true;
        depth += bracket_delta(k);
        if (depth == 0) break; // [0..n) 的 ) 也收在这里
    }
    if (!dots) return null;
    const whole = p.span_of(open).to(p.span_of(i));
    const what = p.cut(p.t[open].begin, p.t[i].end);
    if (open > 1 and p.kind_at(open - 1) == .kw_comptime and p.kind_at(open - 2) == .comma) { // for x, i in xs, comptime [0..n)
        const word = p.span_of(open - 1);
        p.remark(
            whole,
            fmt.alloc_print(
                p.a,
                $"'comptime' goes once, in front of the first sequence, and the loop is written out when compiling: 'for a, i in comptime xs, {what}'"
            ),
            .{ .title = "remove 'comptime' here", .begin = word.begin, .end = p.t[open].begin, .text = "" }
        );
        p.mark_broken();
        p.pos = i + 1;
        return p.make(whole, .{ .anon_init = &.{} });
    }
    p.remark(
        whole,
        fmt.alloc_print(
            p.a,
            $"a range isn't a value: '{what}' goes after 'in' only ('for i in {what}', 'x in {what}'); a function takes a count, or the two ends as two arguments"
        ),
        null
    );
    p.mark_broken();
    p.pos = i + 1;
    return p.make(whole, .{ .anon_init = &.{} });
}

/// [r.who for r in rows if r.paid > 5]（Python 的推导式）、sum(r.paid for r in rows) 的实参：说一条链怎么写，整段跳过。
/// open 是前面的括号（现在在它后面第一个记号上），不是这种的是 null
pub fn comprehension(p: *Parser, open: usize) ?*Node {
    var depth: i32 = 1;
    var from: usize = 0; // for 在哪
    var inside: usize = 0; // in
    var only: usize = 0; // 最后面的 if
    var i = open + 1;
    while (true) : (i += 1) {
        const k = p.kind_at(i);
        if (k == .eof or k == .semicolon) return null;
        depth += bracket_delta(k);
        if (depth == 0) break;
        if (depth != 1) continue;
        if (k == .comma and inside == 0 and from == 0) return null; // 几个元素、几个实参
        if (k == .kw_for and from == 0) from = i;
        if (from != 0 and inside == 0 and k == .identifier and p.text(i) == "in") inside = i;
        if (inside != 0 and k == .kw_if) only = i;
    }
    if (inside == 0 or from == open + 1) return null;
    const part: Fn(usize, usize) []const u8 = |x, y| => p.cut(p.t[x].begin, p.t[y - 1].end).trim();
    const elem = part(open + 1, from);
    const names = part(from + 1, inside);
    const source = part(inside + 1, if (only != 0) only else i);
    const kept = if (only != 0) fmt.alloc_print(p.a, $".filter(|{names}| => {part(only + 1, i)})") else "";
    const mapped = if (elem == names) "" else fmt.alloc_print(p.a, $".map(|{names}| => {elem})");
    const list = p.kind_at(open) == .l_bracket;
    const chain = fmt.alloc_print(p.a, $"seq.items({source}){kept}{mapped}{if (list) ".collect(a)" else ""}");
    const whole = if (list) p.span_of(open).to(p.span_of(i)) else p.span_of(open + 1).to(p.span_of(i - 1));
    p.remark(
        whole,
        fmt.alloc_print(
            p.a,
            $"there are no comprehensions; a chain reads left to right: '{chain}' (import std.core.seq{if (list) "; 'a' is an allocator" else ""})"
        ),
        p.written(whole, chain)
    );
    p.mark_broken(); // 照空的接着解析，类型落不上：这条语句里连带的不报
    p.pos = if (list) i + 1 else i;
    return p.make(whole, .{ .anon_init = &.{} });
}

/// 一串字面量是哪一种：都是数、都是文字的给那一种（整数和小数混着算小数），别的是 null
pub fn same_kind(before: ?Tok, k: Tok) ?Tok {
    if (k not in .{ Tok.int_lit, Tok.float_lit, Tok.string_lit }) return null;
    const old = before ?? return k;
    if (old == k) return k;
    return if (old == .string_lit or k == .string_lit) null else .float_lit;
}

/// [(1, 2), (3, 4)]、[[1, 2], [3, 4]]：每一项都是一样长的一行同一种字面量，给出照这里写的样子（带类型）；不是是 null。close 是收尾的 ]
pub fn rows_in_brackets(p: *const Parser, close: usize) ?[]const u8 {
    var out = List(u8).init(p.a);
    defer out.deinit();
    var kind: ?Tok = null;
    var wide: usize = 0;
    var i = p.pos + 1;
    while (i < close) {
        const end = if (p.kind_at(i) == .l_paren) Tok.r_paren else if (p.kind_at(i) == .l_bracket) Tok.r_bracket
            else return null;
        var n: usize = 0;
        i += 1;
        out.append_slice(if (out.items.len == 0) ".{ " else ", .{ ");
        while (true) {
            kind = same_kind(kind, p.kind_at(i)) ?? return null;
            if (n != 0) out.append_slice(", ");
            out.append_slice(p.text(i));
            n += 1;
            i += 1;
            if (p.kind_at(i) == .comma) i += 1;
            if (p.kind_at(i) == end) break;
        }
        if (wide != 0 and n != wide) return null;
        wide = n;
        out.append_slice(" }");
        i += 1;
        if (i < close and p.kind_at(i) != .comma) return null;
        i += 1;
    }
    const elem = switch (kind ?? return null) {
        .int_lit => "i32", .float_lit => "f64", else => "[]const u8"
    };
    return fmt.alloc_print(p.a, $"[_][{wide}]{elem}{{ {out.items} }}");
}

// 现在在 { 上、是一个值的位置（= ( , return 后面）：C 的 {1, 2, 3}、别的语言的 {"a": 1}。里面有分号的是块，不算
pub fn braces_as_value(p: *const Parser) bool {
    if (p.pos == 0) return false;
    const lead = p.kind_at(p.pos - 1);
    if (lead != .eq and lead != .l_paren and lead != .comma and lead != .kw_return) return false;
    var depth: i32 = 0;
    var i = p.pos;
    while (i < p.t.len and p.kind_at(i) != .eof) {
        const k = p.kind_at(i);
        if (k == .semicolon) return false;
        depth += bracket_delta(k);
        if (depth == 0) return true;
        i += 1;
    }
    return false;
}

/// if (x is .text |s|)：竖线的捕获写进条件的括号里头了。说怎么写，照取了名字接着解析；不是这种是 null
pub fn barred_name(p: *Parser) ?*Capture {
    if (p.newline_before()) return null;
    // if (x is .text *s)：想按指针拿。is 给的是真假，后面不会是乘号
    if (p.cur() == .star and p.peek(1) == .identifier and p.peek(2) in .{ .r_paren, .kw_and, .kw_or }) {
        const bare = p.cur_span().to(p.span_of(p.pos + 1));
        const own = p.text(p.pos + 1);
        p.error_at(bare, fmt.alloc_print(
            p.a, $"a pointer to it goes after the condition, in bars: 'if (x is .variant) |*{own}| …'"
        ));
        const c = mem.create(p.a, Capture);
        c.* = .{ .name = own, .span = p.span_of(p.pos + 1) };
        for _ in [0..2) { _ = p.advance(); }
        return c;
    }
    if (p.cur() != .pipe) return null;
    const star = p.peek(1) == .star;
    const at = p.pos + (if (star) 2 else 1) as usize;
    if (p.kind_at(at) != .identifier or p.kind_at(at + 1) != .pipe) return null;
    const bars = p.cur_span().to(p.span_of(at + 1));
    const named = p.text(at);
    if (star) p.error_at(bars, fmt.alloc_print(
        p.a, $"the bars go after the condition: 'if (x is .variant) |*{named}| …'"
    )) else p.error_with(bars, fmt.alloc_print(
        p.a,
        $"the name after 'is' has no bars: 'if (x is .variant {named}) …'; with bars it goes after the condition: 'if (x is .variant) |{named}| …'"
    ), p.written(bars, named));
    const name = mem.create(p.a, Capture);
    name.* = .{ .name = named, .span = p.span_of(at) };
    while (p.pos < at + 2) { _ = p.advance(); }
    return name;
}

pub fn reject_chained_comparison(p: *Parser) void {
    // List<i32>.init(…)、Box<T>{ … }：读成了 List < i32 > …，现在在 > 上
    if (!p.silenced
            and p.cur() == .gt
            and p.pos >= 3
            and p.kind_at(p.pos - 2) == .lt
            and p.kind_at(p.pos - 3) == .identifier
            and (p.peek(1) == .dot or p.peek(1) == .l_paren or p.peek(1) == .l_brace)) {
        const first = p.text(p.pos - 3)[0];
        if (first >= 'A' and first <= 'Z') {
            const whole = p.span_of(p.pos - 2).to(p.cur_span());
            const inner = p.cut(p.t[p.pos - 2].end, p.cur_span().begin);
            p.error_with(
                whole,
                "type arguments go in parentheses: 'List(i32)'",
                p.written(whole, fmt.alloc_print(p.a, $"({inner})"))
            );
            return;
        }
    }
    // id<i32>(1)：读成了 id < i32 > (1)，现在在 > 上
    if (!p.silenced
            and p.cur() == .gt
            and p.pos >= 3
            and p.kind_at(p.pos - 2) == .lt
            and p.kind_at(p.pos - 3) == .identifier
            and p.kind_at(p.pos - 1) == .identifier
            and type_word(p.text(p.pos - 1))
            and p.peek(1) == .l_paren) {
        const whole = p.span_of(p.pos - 2).to(p.span_of(p.pos + 1));
        const t = p.text(p.pos - 1);
        const lone = p.peek(2) == .r_paren;
        p.error_with(
            whole,
            fmt.alloc_print(
                p.a,
                $"a type argument is an ordinary argument here: '{p.text(p.pos - 3)}({t}, …)' (a parameter written '$T' takes its type from the value, with nothing to pass)"
            ),
            p.written(whole, if (lone) fmt.alloc_print(p.a, $"({t}") else fmt.alloc_print(p.a, $"({t}, "))
        );
        return;
    }
    if (binary_prec(p.cur()) == prec_cmp or p.at_membership() or p.is_ident("is")) {
        p.error_at(p.cur_span(), "comparison operators cannot be chained; use 'and'");
    }
}
