// 别的语言的类型和调用：this / 直接写字段名、constructor、继承、E::a、命名参数、变参、let mut、not(x)、typeof、to_i32、x is 3
import std.io;

const Color = enum { red, green };

const Base = struct { id: i32 };

const Point = struct {
    x: i32,
    y: i32,

    fn sum(self: Self) i32 {
        const a = this.x; // #error(S001): unknown name 'this': the receiver is the parameter 'self'
        const b = y; // #error(S001): unknown name 'y': a field is reached through the receiver, 'self.y'
        return a + b;
    }

    fn origin() i32 {
        return x; // #error(S001): unknown name 'x': it's a field of Point, so it belongs to a value ('p.x'); a function that works on one takes it as 'self: Self'
    }

    constructor(x: i32) {} // #error(P001): there's no constructor: a value is made with 'T{ .field = … }', or by a function of the type that returns one ('pub fn init(x: i32) Self { return .{ .x = x }; }')
};

const Derived = struct extends Base { // #error(P001): there's no inheritance: keep the other struct in a field ('base: Base') and call through it; what several types share goes in an interface
    extra: i32,
};

class Child // #error(P001): a type is declared as a value: 'const Child = struct { … };'
    : public Base { // #error(P001): there's no inheritance
    more: i32,
}

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn many(xs: ...i32) i32 { // #error(P001): a function takes a fixed number of parameters: for any number of values take a slice, 'xs: []const T' (the caller writes 'f(&.{ 1, 2, 3 })')
    return 0;
}

fn kwargs(**kw) void {} // #error(P001): a function takes a fixed number of parameters

fn calls() void {
    const c = Color::red; // #error(P001): '::' is written '.' here ('Color.red', 'io.println')
    _ = add(1, b = 2); // #error(P001): arguments go by position: there are no named arguments (options by name go in a struct: 'f(.{ .b = … })')
    _ = add(1, b: 2); // #error(P001): arguments go by position: there are no named arguments
    const head = "abc"[..2]; // #error(P001): a slice says where it starts: 's[0..hi]'
    const first = "abc"[:2]; // #error(P001): a slice says where it starts: 's[0..hi]'
    _ = .{ head, first };
    let mut n = 1 as i32; // #error(P001): a name is declared with 'const NAME = …' ('var' when it changes)
    n += 1;
    if (not(n == 2)) {} // #error(S001): unknown function 'not': 'not' is written '!' here ('!done')
    if (n is 3) {} // #error(S002): 'is' needs a union, found i32 (compare with '==')
    is_on_values(null, .red, add(1, 2)) catch {};
    io.println(typeof(n)); // #error(S001): unknown function 'typeof': the type of a value is '#TypeOf(x)' (its name as text: '#type_name(#TypeOf(x))')
    const f = n.to_f64(); // #error(S012): i32 has no method 'to_f64': a number converts with 'as': 'x as i32'
    _ = .{ c, f };
}

const Hue = enum { red, green };

fn parsed(n: u32) !u32 {
    if (n == 0) return error.zero;
    return n;
}

// is 只问联合是哪一支；别的说该写什么
fn is_on_values(x: ?u32, h: Hue, p: i32) !void {
    if (x is null) return; // #error(S002): 'is' needs a union, found ?u32 (compare with '==')
    if (x is not null) return; // #error(S002): 'is' needs a union, found ?u32 (compare with '==')
    if (x is u32) return; // #error(S002): 'is' needs a union, found ?u32 ('!= null' asks whether it holds a value, 'if (x) |v|' names it)
    if (h is .red) return; // #error(S002): 'is' needs a union, found Hue (compare with '==')
    const r = parsed(0);
    if (r is error) return; // #error(S002): a !u32 holds a value or an error: take it apart
    if (r is error.zero) return; // #error(S002): a !u32 holds a value or an error: take it apart with 'if (x) |v| { … } else |err| { … }' (then 'err == error.name')
    if (r) |_| {} else |err| {
        if (err is error.zero) return; // #error(S002): 'is' needs a union, found anyerror (compare with '==')
    }
    const at = Point2{ .x = p, .y = 0 };
    if (at is Point2) return; // #error(S002): 'is' needs a union, found Point2 ('is' asks which variant a union holds; values are compared with '==')
}

// 上面教的写法
const Point2 = struct {
    x: i32,
    y: i32,

    pub fn init(x: i32) Self {
        return .{ .x = x, .y = 0 };
    }

    fn sum(self: Self) i32 {
        return self.x + self.y;
    }
};

const Derived2 = struct {
    base: Base,
    extra: i32,
};

const Options = struct { b: i32 = 0 };

fn add2(a: i32, o: Options) i32 {
    return a + o.b;
}

fn many2(xs: []const i32) i32 {
    var total: i32 = 0;
    for x in xs { total += x; }
    return total;
}

fn taught() i32 {
    const c = Color.red;
    var n: i32 = add2(1, .{ .b = 2 });
    n += many2(&.{ 1, 2, 3 });
    if (!(n == 2)) { n += 1; }
    if (c == .red) { n += 1; }
    io.println(#type_name(#TypeOf(n)));
    const f = n as f64;
    const d = Derived2{ .base = .{ .id = 1 }, .extra = 2 };
    return Point2.init(1).sum() + (f as i32) + d.base.id + d.extra;
}

pub fn main() void {
    io.println($"{taught()}");
    _ = .{ Point, Derived, Child, many, kwargs, calls };
}
