// 别的语言的写法：说这里怎么写。认得出来的照对的写法接着解析——后面的代码照常查、不连带报别的；
// 解析不下去的那条语句里，检查器不再报（unknown name 这些多半是连带的）
import std.io;

const P = struct {
    x: i32 = 0,

    fn get(self: *const P) i32 {
        return this.x; // #error(S001): unknown name 'this'; did you mean 'self'?
    }
};

function twice(a: i32) i32 { // #error(P001): a function is declared with 'fn': 'fn name(a: i32) i32 { … }'
    return a * 2;
}

fn arrow(a: i32) -> i32 { // #error(P001): the return type follows the ')' directly, without '->': 'fn f(a: i32) i32'
    return a;
}

fn kinds(
    a: int, // #error(S001): unknown type 'int'; did you mean 'i32'?
    b: string, // #error(S001): unknown type 'string'; did you mean '[]const u8'?
    c: double, // #error(S001): unknown type 'double'; did you mean 'f64'?
    d: boolean, // #error(S001): unknown type 'boolean'; did you mean 'bool'?
) void {
    _ = .{ a, b, c, d };
}

fn text(s: String) bool { // #error(S001): unknown type 'String'; did you mean '[]const u8'?
    return s.len != 0;
}

pub fn main() void {
    var i: i32 = twice(arrow(3));
    const yes = i > 1;
    if (yes && i < 9) i += 1; // #error(P001): '&&' is written 'and' here
    if (yes || i < 9) i += 1; // #error(P001): '||' is written 'or' here
    if (i == 1) {
        i = 2;
    } elif (i == 2) { // #error(P001): 'elif' is written 'else if' here
        i = 3;
    }
    let a = i + 1; // #error(P001): a name is declared with 'const NAME = …' ('var' when it changes)
    b := a + 1; // #error(P001): there's no ':=' here: declare a name with 'const NAME = …' ('var' when it changes)
    i32 c = b + 1; // #error(P001): a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)
    P p; // #error(P001): a declaration puts the name first: 'var NAME: TYPE = …;' ('const' when it doesn't change)
    i = a + b + c + p.x; // 上面四个名字都声明出来了
    switch (i) {
        1 => i = 2,
        default: i = 3, // #error(P001): the prong for everything else is 'else => …' here
    }
    // 解析不下去的：只报这一句，这条语句里别的（unknown name 'not' / 'new' / 'throw'）不报
    i++; // #error(P001): there's no 'i++' here: write 'i += 1'
    i--; // #error(P001): there's no 'i--' here: write 'i -= 1'
    const d = yes ? 1 : 2; // #error(P001): there's no '?:' here: write 'if (cond) a else b'
    if (not yes) i = 0; // #error(P001): 'not' is written '!' here ('!done'); only 'not in' and 'is not' use the word
    const q = new P(); // #error(P001): there's no 'new' here: write 'T{ .field = … }', or call the type's own function ('T.init(…)')
    throw error.bad; // #error(P001): there's no 'throw' here: an error is returned, 'return error.name;'
    switch (i) {
        case 1: i = 2; // #error(P001): a switch prong is 'VALUE => …' (no 'case', several values with commas); the one for everything else is 'else => …'
        else => {},
    }
    // 别的语言的字面量、运算符
    var o: ?*P = nil; // #error(S001): unknown name 'nil'; did you mean 'null'?
    o = nullptr; // #error(S001): unknown name 'nullptr'; did you mean 'null'?
    const t = True; // #error(S001): unknown name 'True'; did you mean 'true'?
    const f = flase; // #error(S001): unknown name 'flase'; did you mean 'false'?
    if (i <> 1) i = 0; // #error(S012): '<>' isn't 'not equal' here: write '!='
    const s = "a" + "b"; // #error(S002): '+' needs numbers, found []const u8: text isn't joined with '+' ('++' joins text known when compiling; at run time it allocates: use fmt.alloc_print or a List)
    io.println($"{i} {o == null} {t} {f} {s} {text("x")}");
    kinds(1, "x", 2.0, true);
}

class Q { } // #error(P001): a type is declared as a value: 'const Name = struct { … };' (also enum, union, interface)
