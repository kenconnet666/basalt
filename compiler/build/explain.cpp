// basalt explain <编号>（build.md 第 4.5 节）：每个报错编号的详细说明和例子。编号不复用；加了新编号就在这里加一条
// （单元测试查：编译器源码里出现的编号这里都有）。说明是给用户看的输出，用英文（AGENTS.md：运行时的报错和日志用英文）。
// 从生成 C 那版（存档 basalt-c 的 driver/explain.c）移植，按现在的语言改了（scope 和 take、属性表、C 的调用约定、C 头文件）。
#include "build/driver.h"
#include "test.h"

#include <llvm/Support/FileSystem.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

namespace bs {

namespace {

struct Explain {
    const char *code;
    const char *text;
};

const Explain kExplains[] = {
    // ---- 词法
    {"L001", "Unexpected character.\n\nSource files are UTF-8 with LF or CRLF line endings. Identifiers are ASCII; other text (Chinese included)\n"
             "goes in comments and strings. Tabs are only allowed in comments and strings.\n"},
    {"L002", "A '@', '#' or '$' must be followed directly by a name, and a `quoted` identifier can't be empty.\n\n    @cold    #expect(x)    $T\n"},
    {"L003", "Malformed number literal.\n\n'_' goes only between digits (1_000_000), digits must follow a prefix (0x1f, 0b101, 0o755),\n"
             "and there are no unit suffixes: write 16, not 16px.\n"},
    {"L004", "Unterminated string or character literal.\n\nStrings can't span lines; for several lines write \\\\ lines:\n\n"
             "    const text =\n        \\\\first line\n        \\\\second line\n    ;\n\nA character literal holds exactly one code point: 'a', '\\n', '\\u{1F600}'.\n"},
    {"L005", "Invalid escape sequence.\n\nKnown escapes: \\n \\r \\t \\\\ \\' \\\" \\0, \\xNN (two hex digits) and \\u{N} (1-6 hex digits).\n"},
    {"L006", "Unbalanced braces in an interpolated string.\n\nA hole is {expr}; a literal brace is written twice: $\"{{literal}} {value}\".\n"},
    {"L010", "Interpolated strings are nested too deeply. Move the inner string into a variable.\n"},
    {"L011", "A block comment isn't closed: a '//*' line without a matching '*//' line before the end of the file.\n\n"
             "A block comment runs from a line that is just '//*' to a line that is just '*//'. They nest, so each\n"
             "inner '//*' line needs its own '*//' line:\n\n"
             "    //*\n    commented out:\n    //*\n    an older block\n    *//\n    still inside\n    *//\n"},
    // ---- 语法
    {"P001", "Syntax error: the parser expected something else here.\n\nThe message says what was expected. The parser keeps going after the error, so later errors\n"
             "may be follow-ups: fix the first one first.\n"},
    // ---- 语义
    {"S001", "Unknown name.\n\nThe name isn't a local, a declaration of this module, a pub declaration of a file in the same folder,\n"
             "an 'auto import' of an index.bsl above, a name brought in with 'import x.*', or a package name.\n"
             "Check the spelling, or import the module it lives in:\n\n    import std.core.io;\n    io.println(\"hi\");\n"},
    {"S002", "Types don't match.\n\nbasalt converts implicitly only where no information is lost (u8 -> u32, f32 -> f64, *T -> *const T,\n"
             "T -> ?T). Everything else is written with 'as':\n\n    const n: u32 = total as u32;   // total: i64\n\n"
             "A distinct type mixes only with itself and with untyped literals (syntax.md section 2).\n"},
    {"S003", "Declared twice, or shadowing.\n\nA local may not shadow another local of the same name; give it another name. A field, member or\n"
             "prong value may appear only once.\n"},
    {"S004", "The import can't be resolved.\n\nPaths are resolved segment by segment: within the package by files and folders (import .util;\n"
             "import app.render.mesh;), in other packages only through what their index.bsl exports.\n"
             "Unknown packages go into \"deps\" in package.jsonc ('basalt add <url>' writes them).\n"},
    {"S005", "Not part of basalt, or not allowed here (a construct from other languages, like 'while … else' or 'opaque' types,\n"
             "or a declaration in the wrong place). The message says what to write instead.\n"},
    {"S006", "A literal or '.name' needs a type.\n\nLiterals take the type of where they're used; when there is none, write it:\n\n"
             "    var n: i32 = 1;\n    const c: Color = .red;\n"},
    {"S007", "A literal doesn't fit, or a constant expression divides by zero / shifts too far.\n\n    const b: u8 = 300;   // doesn't fit in u8\n"},
    {"S008", "Signed and unsigned integers don't mix (syntax.md section 2.2). Convert one side with 'as'.\n"},
    {"S009", "Can't assign to this: only variables, fields and elements can be assigned, and not through 'const'.\n\n"
             "    const x: u32 = 1;\n    x = 2;               // declare it with 'var'\n"},
    {"S010", "Wrong arguments: too many or too few (parameters with default values may be left out from the end),\n"
             "or a trailing block given to a function whose last parameter isn't 'Fn'.\n"},
    {"S011", "This can't be called: it's not a function (a type is initialized with 'T{ … }'), or a '#tail' call doesn't\n"
             "meet the rules (a direct call with the same signature, nothing passed by address, no pending defer).\n"},
    {"S012", "No such field, member or method.\n\nMethods are called as x.method(); a type's function without self as Type.function().\n"},
    {"S013", "'break' / 'continue' outside a loop, or with an unknown label.\n"},
    {"S014", "The function returns a value but some path reaches the end without 'return'.\n"},
    {"S015", "A cycle: a type contains itself by value (use a pointer), or a declaration depends on itself.\n\n"
             "    const Node = struct { next: ?*Node };   // a pointer is fine\n"},
    {"S016", "Can't take the address of this value: only of variables, fields and elements (not of a bit field).\n"
             "A '|*x|' capture needs a variable to point into.\n"},
    {"S017", "Not pub: the declaration lives in another module and isn't marked 'pub'.\n"},
    {"S018", "Not a type: a type was expected here (or a compile-time value was used as a type).\n"},
    {"S019", "A compile-time constant is needed here (switch prongs, enum values, global initial values, default values,\n"
             "comptime arguments, array lengths).\n"},
    {"S020", "'try' needs the function to return an error union (E!T or !T).\n\n    fn load(path: []const u8) !Data { const f = try open(path); … }\n"},
    {"S021", "The switch isn't exhaustive: handle every enum member / union variant / error, or add 'else'.\n"
             "Switches on integers and strings always need 'else'.\n"},
    {"S022", "A variable is returned while a 'defer x.deinit(…)' is still pending: the defer runs as the function returns, so the\n"
             "caller gets a released value (syntax.md section 10.1). To hand over something you built, release it only when\n"
             "returning an error: 'errdefer'. When the function can't fail, drop the defer (the caller releases it).\n\n"
             "    var r = try fs.open(src);\n"
             "    errdefer r.deinit();     // not 'defer'\n"
             "    try r.check();\n"
             "    return r;                // the caller owns it now\n"},
    {"S023", "'auto import' goes in a folder's index.bsl: it applies to every file in that folder and below.\n"},
    {"S024", "Parameter default values must be compile-time constants and must come after the parameters without one.\n\n"
             "    pub fn draw_text(s: []const u8, size: f32 = 16, color: Color = .white) void { … }\n"},
    {"S025", "Attribute misused: unknown, in the wrong place, or with wrong arguments (syntax.md section 4.1).\n\n"
             "The compiler knows: @inline(.always / .never), @cold, @hot, @export(\"name\"), @section(\".x\"), @deprecated(\"…\"),\n"
             "@align(N), @layout(.packed), @releases, @target(\"…\"), @float_mode(.fast), @unroll, @vectorize,\n"
             "@derive(.eq, .hash, .order, .format, .deinit), @delegate(.{ … }), @flags.\n"},
    {"S026", "Generics (syntax.md section 12): a type parameter couldn't be inferred, or a generic function / type constructor\n"
             "was used without its arguments. Each use with new arguments makes an instance; errors inside an instance\n"
             "carry notes saying where it was instantiated.\n\n"
             "    pub fn max(a: $T, b: T) T { return if (a > b) a else b; }\n"
             "    const m = max(3 as i32, 7);     // T = i32 (from the first argument); max(3, 7) can't tell what T is\n"
             "    const List(T: type) = struct { items: []T };\n"
             "    var xs: List(u32) = …;          // 'List' alone is not a type\n"},
    {"S027", "Interfaces (syntax.md section 12.1): a type doesn't have a method the interface asks for, a 'where' names no type\n"
             "parameter or no interface, or an interface can't be a runtime value. A type satisfies an interface by having the\n"
             "methods (same names, same signatures with Self replaced by the type); there is no 'impl'.\n\n"
             "    pub const Shape = interface { fn area(self: *const Self) f32; };\n"
             "    fn total(xs: []const $T) f32 where T: Shape { … }   // checked when total is instantiated\n"},
    {"S028", "Compile-time evaluation failed (syntax.md section 16): 'comptime f(…)', an array length, an 'inline for' sequence\n"
             "or another place that needs a compile-time value ran into something that only exists at run time (a local\n"
             "variable, a 'var', an extern function, an interface value) or an error (division by zero, an index out of\n"
             "bounds, 'unreachable', #panic, too many steps or too deep calls). Notes show where it failed and through which\n"
             "calls. Runtime arithmetic rules hold (wrapping, division by zero is an error); 'as' that doesn't fit is an error.\n\n"
             "    const table = comptime make_table();   // runs make_table while compiling; the program gets the finished table\n"},
    {"S029", "An error a library reports while compiling (syntax.md section 16.1): '#compile_error(msg)' or\n"
             "'#compile_error_at(s, offset, msg)' was reached in code that is checked (a branch a compile-time condition doesn't\n"
             "cut off). Libraries use it to check strings they parse at compile time (SQL, formats, paths); the _at form points\n"
             "into the string literal you passed.\n"},
    {"S030", "This can't be passed to or from C (syntax.md section 17): a function called the C way (extern fn, export fn,\n"
             "*fn) has a parameter or result type C has no equivalent for, such as an interface value, a Fn closure or a\n"
             "type only known at compile time. Slices, optionals, error unions and tagged unions are passed as C structs\n"
             "with the same layout.\n"},
    // ---- C 头文件
    {"C001", "Reading C headers failed (syntax.md section 17.2): clang reported errors for the headers of a C module in\n"
             "package.jsonc's \"c\" (the message has clang's output), or the command doesn't set up the toolchain.\n"
             "Check \"headers\", \"include\" and \"defines\" of that module.\n"},
    // ---- 警告
    {"S101", "Warning: the return value is not used. Use it, or discard it on purpose: _ = f();\n"},
    {"S102", "Warning: the import is never used. Remove it.\n"},
    {"S103", "Warning: a local variable or parameter is never used. Use it, write _ = x;, or rename it to _x.\n"},
    {"S104", "Warning: this code is never reached (something before it returns, breaks or never finishes).\n"},
    {"S105", "Warning: the declaration is marked @deprecated. The message says what to use instead.\n"},
    {"S106", "Warning: the local's type has a 'deinit' (it's a resource), but the local is never released or handed out.\n"
             "Only fresh values count (from a call, a literal, a parameter); a copy read out of a field or an element is S112.\n\n"
             "    var buf = Buffer.init();\n"
             "    defer buf.deinit();                   // released at the end of the block\n"
             "    return value;                         // handing it out is fine too\n"},
    {"S110", "Warning: a 'return' or 'try' between a resource's declaration and its release ('defer x.deinit(…)' further down, or a\n"
             "manual 'x.deinit(…)') leaves without releasing it: a leak. Write the defer right after the declaration (Zig's habit),\n"
             "so every exit runs it. When the release is a 'defer' with no other defer in between, the fix moves it up.\n\n"
             "    var list: List(u8) = .{};\n"
             "    defer list.deinit(a);                 // here, not after the 'try'\n"
             "    try read_into(&list);\n"},
    {"S111", "Weak warning (shown in the editor, and on the command line with --hints): a resource's 'defer x.deinit(…)' is a few\n"
             "lines below its declaration. Nothing leaks yet (S110 is the one with an early exit in between), but right after the\n"
             "declaration it can't be skipped by a 'return' added later; the fix moves it up when no other defer is in between.\n"},
    {"S112", "Warning: a value with a 'deinit' is copied out of a field, an element, '*p', a union payload or a global. The copy\n"
             "shares its memory with the original, which still owns it: releasing the copy releases it twice. Look at it through\n"
             "a pointer, or clone it to own a copy (containers' 'get' won't hand out such values: use 'get_ptr').\n\n"
             "    const l = &self.lines;                // not 'const l = self.lines;'\n"},
    {"S113", "Warning: a fresh value with a 'deinit' (returned by a call) is thrown away with '_ =' or by ignoring the result,\n"
             "so it's never released: a leak. Keep it and release it, or hand it on. APIs that pair acquire / release by hand\n"
             "offer a variant without the resource (Mutex.lock_raw with unlock).\n\n"
             "    var f = try fs.open(p);\n"
             "    defer f.deinit();\n"},
    {"S032", "Error: a loop marked '@vectorize(.require)' wasn't vectorized when compiling with --release (only release builds vectorize, so\n"
             "debug builds don't check). The message lists LLVM's reasons; the usual fixes:\n\n"
             "    a float sum needs reassociation:     @float_mode(.fast) on the loop\n"
             "    the iterations might overlap:        @vectorize(.independent) if you know they don't\n"
             "    an unknown trip count / a call:      loop over a slice with a known length, inline the call\n\n"
             "basalt build --release --remarks prints every vectorization decision.\n"},
    {"S114", "Warning (kind 'style'): this isn't the usual way to write it (syntax.md section 24 lists one way per idea).\n"
             "The fix writes it the usual way ('basalt fix' applies them all):\n\n"
             "    .{ .x = x }            ->  .{ .x }\n"
             "    var p: P = P{ .x }     ->  var p: P = .{ .x }\n"
             "    f() catch oom()        ->  f().!          (a noreturn helper of your own)\n"
             "    a.trim()  instead of   str.trim(a)     (std's functions on slices and strings are written as methods)\n\n"
             "To keep a spot as it is, write @allow(.style) in front of it.\n"},
    {"S115", "Error: this way of writing it was removed (syntax.md section 24: a form that warned with S114 for a batch, then went away).\n\n"
             "    comptime T: type       ->  T: type          (a type parameter is always known when compiling)\n"
             "    import x.*             ->  import x.{a, b}  (in a folder's index.bsl, 'pub import x.*' still re-exports)\n"},
    {"S031", "Error: the address of something local to this function leaves it, and it's gone when the function returns (safety.md section 2).\n"
             "Only the obvious cases are reported: returning '&x', a slice of a local array, or a value holding them (a struct, an\n"
             "interface value made from '&x', a lambda that uses local variables); storing them in a global or through a pointer\n"
             "parameter (the caller's memory) when nothing clears that place before the function returns. Functions that only run\n"
             "at compile time (called with 'comptime') aren't reported: there a slice of a local array becomes a constant.\n\n"
             "    fn bad() *const u32 { const x: u32 = 1; return &x; }   // error\n"
             "    global = &x; defer global = null;                      // fine: cleared on the way out\n"},
    {"S108", "Warning: a tag in a declaration's doc comment (the comment right above it) doesn't match the declaration (syntax.md section 1.2).\n\n"
             "The tags: @param name text (a parameter that exists, once), @return text (not on functions returning void),\n"
             "@error name text (a name in the function's error set, when the set is written out), @example (code on the\n"
             "following lines), @see name. Only functions take @param / @return / @error (type constructors take @param).\n"
             "A line starting with another @word is plain text, unless it looks like a misspelled tag (@parm, @throws).\n\n"
             "    //*\n"
             "    Area of a w x h rectangle.\n"
             "    @param w width in pixels\n"
             "    @param height height    (warning: there's no parameter 'height')\n"
             "    @return the area\n"
             "    *//\n"
             "    fn area(w: u32, h: u32) u32 { return w * h; }\n"},
    {"S107", "Warning: the name doesn't follow the naming convention (syntax.md section 1.1): types are PascalCase\n"
             "(abbreviations as one word: HttpServer), everything else snake_case. A type alias is a type (const Bytes = []const u8;).\n"
             "Names of C functions and type aliases starting with c_ (c_int, c_long) are exempt.\n"},
    // ---- 构建
    {"B001", "package.jsonc is invalid: it must be a JSON(C) object with a \"name\"; \"deps\" entries are\n"
             "{ \"path\": \"…\" } or { \"url\": \"…\", \"hash\": \"sha256-…\" } (basalt add writes both).\n"},
    {"B002", "An external package (\"url\" dependency) couldn't be fetched, or its content hash doesn't match package.jsonc.\n"
             "If the package changed on purpose, check it and update the hash.\n"},
    {"B003", "Packages depend on each other in a cycle. Move the shared part into a package both depend on.\n"},
    {"B004", "One package is required in two versions (two different urls / paths under the same name). A build has\n"
             "one version of each package: pick one in the root package's \"overrides\":\n\n"
             "    \"overrides\": { \"json\": { \"url\": \"…/v1.3.0/json.tar.gz\", \"hash\": \"sha256-…\" } }\n"},
    {"B005", "Two packages use the same symbol prefix, so their symbol names would collide. Give one a \"prefix\"\n"
             "in its package.jsonc.\n"},
};

} // namespace

std::optional<std::string> explain_code(StringRef code) {
    for (const Explain &e : kExplains)
        if (code.equals_insensitive(e.code)) {
            std::string text = e.text;
            if (int k = warning_kind(StringRef(e.code)); k >= 0) // 警告：都能就地消掉、按包改级别（build.md 第 4.5 节）
                text += std::string("\nWhen the code has to stay this way, write @allow(.") + kWarningKinds[k] +
                        ") in front of the declaration, field, local or loop;\nfor a whole package, \"warnings\": { \"" + kWarningKinds[k] +
                        "\": \"off\" } in package.jsonc (\"error\" makes it an error).\n";
            return text;
        }
    return std::nullopt;
}

// ---------------------------------------------------------------- 测试

TEST("basalt explain：编译器源码里出现的每个报错编号都有说明") {
    std::string std_root = std_dir();
    CHECK(!std_root.empty());
    if (std_root.empty()) return;
    llvm::SmallString<256> compiler(llvm::sys::path::parent_path(llvm::sys::path::parent_path(std_root))); // std_dir 是仓库的 std/core
    llvm::sys::path::append(compiler, "compiler");
    std::error_code ec;
    unsigned files = 0;
    for (llvm::sys::fs::recursive_directory_iterator it(compiler, ec), end; it != end && !ec; it.increment(ec)) {
        StringRef p = it->path();
        if (!(p.ends_with(".cpp") || p.ends_with(".h")) || p.ends_with("explain.cpp")) continue;
        auto buf = llvm::MemoryBuffer::getFile(p);
        if (!buf) continue;
        files++;
        StringRef text = (*buf)->getBuffer();
        for (size_t k = 0; k + 6 <= text.size(); k++) { // "S012" 这样的字符串字面量
            if (text[k] != '"' || text[k + 5] != '"' || !StringRef("LPSBC").contains(text[k + 1])) continue;
            StringRef code = text.substr(k + 1, 4);
            if (!llvm::all_of(code.drop_front(), llvm::isDigit)) continue;
            if (!explain_code(code)) {
                std::fprintf(stderr, "  %s uses %s, which basalt explain doesn't know\n", p.str().c_str(), code.str().c_str());
                CHECK(false);
            }
        }
    }
    CHECK(files > 50);
    CHECK(StringRef(*explain_code("S021")).contains("exhaustive"));
    CHECK(StringRef(*explain_code("s022")).contains("errdefer")); // 不分大小写
    CHECK(StringRef(*explain_code("S107")).contains("@allow(.naming)")); // 警告都带就地消掉的写法
    CHECK(!explain_code("S999"));
}

} // namespace bs
