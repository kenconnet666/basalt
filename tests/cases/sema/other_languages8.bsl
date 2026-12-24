// 别的语言的类型声明：struct Name { … }（class、enum、interface）、字段的 ; 和 int x;、self / &self / &mut self、static、
// type 别名、typedef、#define、Size(1, 2)、Size{ 1, 2 }、{ .w = 1 }
import std.io;

struct Point { // #error(P001): a type is declared as a value: 'const Point = struct { … };'
    x: i32,
    y: i32,
}

class Animal { // #error(P001): a type is declared as a value: 'const Animal = struct { … };'
    legs: i32; // #error(P001): a field ends with ',' (not ';')
    tail i32, // #error(P001): a field is written 'NAME: TYPE'
};

enum Color { red, green } // #error(P001): a type is declared as a value: 'const Color = enum { … };'

interface Shape { // #error(P001): a type is declared as a value: 'const Shape = interface { … };'
    fn area(&self) i32; // #error(P001): the receiver has its type written out: 'self: Self' (a copy), 'self: *const Self', or 'self: *Self' to change it
}

const Size = struct {
    w: i32,
    h: i32,

    pub fn area(self) i32 { // #error(P001): the receiver has its type written out: 'self: Self' (a copy), 'self: *const Self', or 'self: *Self' to change it
        return self.w * self.h;
    }

    static fn unit() Size { // #error(P001): there's no 'static' here: a function in a type that takes no 'self' is called on the type, and a 'const' or 'var' in it belongs to the type
        return Size{ .w = 1, .h = 1 };
    }

    fn scale(&mut self, by: i32) void { // #error(P001): the receiver has its type written out: 'self: Self' (a copy), 'self: *const Self', or 'self: *Self' to change it
        self.w *= by;
    }
};

type Id = i32; // #error(P001): a type alias is a constant: 'const Id = i32;'
typedef i32 Count; // #error(P001): a type alias is a constant: 'const Count = i32;'
#define LIMIT 10 // #error(P001): there's no preprocessor here: a constant is 'const limit = 10;', and a function does what a macro would
pub static const total = 1; // #error(P001): there's no 'static' here: a declaration without 'pub' is private to its file

impl Size { // #error(P001): there's no 'impl' here: a type's methods are written inside its braces
    fn twice(self: Size) i32 {
        return self.w * 2;
    }
}

fn values() i32 {
    const p = Point{ .x = 1, .y = 2 };
    const a = Animal{ .legs = 4, .tail = 1 };
    const t = Size(1, 2); // #error(S011): 'Size' is a type; initialize it with 'Size{ .w = 1, .h = 2 }'
    const u = Size{ 1, 2 }; // #error(S002): 'Size' is initialized by field name: '.{ .w = 1, .h = 2 }'
    const v: Size = { .w = 1, .h = 2 }; // #error(P001): a struct value in braces is written with a dot in front: '.{ .x = 1 }'
    const i: Id = 3;
    _ = .{ t, u, Color.red };
    return p.x + a.legs + v.area() + Size.unit().w + i + total;
}

// 上面教的写法
const Box = struct {
    w: i32,
    h: i32,

    pub fn area(self: Self) i32 {
        return self.w * self.h;
    }

    fn unit() Box {
        return Box{ .w = 1, .h = 1 };
    }

    fn scale(self: *Self, by: i32) void {
        self.w *= by;
    }

    fn width(self: *const Self) i32 {
        return self.w;
    }
};

const Kind = enum { small, large };

const Area = interface {
    fn area(self: *const Self) i32;
};

const Count2 = i32;
const limit = 10;

fn taught() i32 {
    var b = Box{ .w = 1, .h = 2 };
    b.scale(2);
    const c: Box = .{ .w = 1, .h = 2 };
    const n: Count2 = limit;
    const k = Kind.small;
    return b.area() + c.width() + Box.unit().h + n + (if (k == .small) 1 else 2);
}

pub fn main() void {
    io.println($"{values()} {taught()}");
}
