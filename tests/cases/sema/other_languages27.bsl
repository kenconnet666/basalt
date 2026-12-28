// 照 TypeScript 写的声明（2026-12-27）：只有字段的 interface、export、尖括号的类型参数、?:、字符串枚举、只写了默认值的参数、写在外面的语句
import std.io;
import std.core.collections.{List};

interface User { // #error(P001): a type with fields is a struct: 'const User = struct { … };' (an interface has only functions)
    id: i64,
    email?: []const u8, // #error(P001): a field that may be missing has an optional type: 'NAME: ?TYPE = null'
}

export const most = 4; // #error(P001): what other files may use is marked 'pub'

class Shelf { // #error(P001): a type is declared as a value: 'const Shelf = struct { … };'
    users: List<User>, // #error(P001): type arguments go in parentheses: 'List(i32)'
    last: Option<User>, // #error(P001): a value that may be missing has the type '?T'
    find(id: i64) { return null; } // #error(P001): a method starts with 'fn' and takes the value it's called on first: 'fn find(self: *Self, …) RETURN_TYPE { … }'
}

enum Role { // #error(P001): a type is declared as a value: 'const Role = enum { … };'
    admin = "admin", // #error(S019): give the name 'admin' as text: leave the value out
    guest = "visitor" // #error(S019): give the name 'guest' as text: its text comes from a function with a switch
}

fn greet(name: []const u8, greeting = "Hello") void { // #error(P001): a parameter has its type written, default or not: 'greeting: []const u8 = …'
    io.println($"{greeting}, {name}");
}

fn load(_count?: u32) void {} // #error(P001): a parameter that may be missing has an optional type
fn wait() Promise<void> {} // #error(P001): a function just runs and gives back its value

pub fn main() void {
    greet("ada");
}

main(); // #error(P001): statements go inside a function; the program starts in 'pub fn main() void { … }'
