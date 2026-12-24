// 别的语言里声明的写法：带类型参数的类型、Result / Option、trait、class { … }、func(…) 当值、throws、@import、
// id<i32>(1)、[i32]、with、for (i, x) in、unsafe { … }、static、auto 当类型
const io = @import("std").io; // #error(P001): a module is brought in with 'import' at the top of the file: 'import std.io;'

const Box<T> = struct { v: T }; // #error(P001): a type with type parameters takes them in parentheses after its name, like a function: 'const Box(T: type) = struct { v: T };'

trait Shape { // #error(P001): a type is declared as a value: 'const Shape = interface { … };'
    fn area(self: *Self) f64;
}

const P = class { x: i32 }; // #error(P001): there's no 'class' here: a type with fields is a 'struct'

fn first() Result<i32, Error> { // #error(P001): a result that may be an error is written '!T'
    return 1;
}

fn second() Option<i32> { // #error(P001): a value that may be missing has the type '?T' ('null' when there is none)
    return 1;
}

fn third() throws void {} // #error(P001): there's no 'throws' here: a function that can fail has '!' in front of its return type ('fn f() !void')

fn id(x: $T) T {
    return x;
}

fn values(p: P) void {
    const f = func(x: i32) i32 { return x; }; // #error(P001): a function value is a lambda, with its parameters between bars: '|a: i32| => a + 1'
    const one = id<i32>(1); // #error(P001): a type argument is an ordinary argument here: 'id(i32, …)' (a parameter written '$T' takes its type from the value, with nothing to pass)
    const q = p with { .x = 2 }; // #error(P001): there's no 'with' here: copy the value and change the copy ('var q = p; q.x = 2;')
    _ = .{ f, one, q };
}

fn types() void {
    var xs: [i32] = .{}; // #error(P001): a slice type has empty brackets in front: '[]i32' (an array says how many: '[3]i32')
    _ = xs;
}

fn loops(xs: []const i32) void {
    for (i, x) in xs.enumerate() { // #error(P001): the index comes from a second sequence, side by side with the items: 'for x, i in xs, [0..) { … }'
        _ = i + x;
    }
    _ = xs.len;
}

fn blocks() i32 {
    unsafe { // #error(P001): there's no 'unsafe' block here: the code is written as it is
    }
    static var n: i32 = 0; // #error(P001): there's no 'static' inside a function: a variable that outlives the call is declared outside it
    n += 1;
    const x: auto = 1; // #error(S001): unknown type 'auto': leave the type out and it's taken from the value: 'const x = 1;'
    return n + x;
}
