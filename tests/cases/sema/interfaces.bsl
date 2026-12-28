// 接口的编译期检查（syntax.md 第 12.1 节）：缺方法、签名对不上、where 用错、不能当运行时的接口值、指向 const 的不能调改自己的方法
const Shape = interface {
    fn area(self: *const Self) f32;
};

const Ord = interface {
    fn operator<(a: Self, b: Self) bool;
};

const Counter = interface {
    fn bump(self: *Self) void;
};

const Circle = struct {
    r: f32,

    pub fn area(self: *const Circle) f32 {
        return self.r;
    }
    pub fn bump(self: *Circle) void {
        self.r += 1;
    }
};

const Square = struct {
    side: f32,

    pub fn area(self: *const Square) f64 {
        return self.side;
    }
};

fn total(xs: []const $T) f32 where T: Shape {
    return xs[0].area();
}

fn smallest(a: $T, b: T) T where T: Ord {
    return if (a < b) a else b;
}

fn bad(x: i32) void where T: Shape { // #error(S027): constrains the type parameters of a generic function
    _ = x;
}

fn use(c: Circle, s: Square) void {
    const cs = [_]Circle{c};
    const ss = [_]Square{s};
    _ = total(cs[0..]);
    _ = total(ss[0..]); // #error(S027): Square doesn't satisfy Shape: its 'area' is fn (*const Square) f64, the interface has fn (*const Square) f32
    _ = smallest(1 as i32, 2); // 数满足只有比较运算符的接口
    _ = smallest(c, c); // #error(S027): Circle doesn't satisfy Ord
    _ = &c as Ord; // #error(S027): Ord can't be a runtime interface value
    _ = &c as Counter; // #error(S027): a pointer to const can't become Counter
    _ = c as Shape; // #error(S027): an interface value is made from a pointer
}

const Named = interface {
    fn name(self: *const Self) []const u8;
    fn shout(self: *const Self) []const u8 {
        return self.name();
    }
};

const Loud = struct {
    pub fn name(self: *const Loud) []const u8 {
        _ = self;
        return "x";
    }
    pub fn shout(self: *const Loud) i32 {
        _ = self;
        return 1;
    }
};

const Iter = interface {
    const Item: type;
    fn next(self: *Self) ?Item;
};

const NoItem = struct {
    pub fn next(self: *NoItem) ?u32 {
        _ = self;
        return null;
    }
};

fn first(it: *$I) void where I: Iter {
    _ = it.next();
}

const Bytes = struct {
    pub const Item = u8;

    pub fn next(self: *Bytes) ?u8 {
        _ = self;
        return null;
    }
};

// 绑关联类型：绑的要和类型的一样；没绑全的不能当接口值；只能绑接口里有的
fn bind(b: *Bytes) void {
    _ = b as Iter(.{ .Item = u32 }); // #error(S027): Bytes doesn't satisfy Iter(Item = u32): its Item is u8
    _ = b as Iter; // #error(S027): Iter can't be a runtime interface value: bind its associated 'Item' first, e.g. 'Iter(.{ .Item = u32 })'
    _ = b as Iter(.{ .Elem = u8 }); // #error(S027): 'Iter' has no associated type 'Elem'
}

fn more(l: Loud, n: *NoItem, c: Circle) void {
    _ = &l as Named; // #error(S027): Loud.shout doesn't match the default in Named: it should be fn (*const Loud) []const u8
    first(n); // #error(S027): NoItem doesn't satisfy Iter: it has no 'pub const Item'
    _ = Shape.area_default(&c); // #error(S012): 'Shape.area' has no default implementation
    _ = Shape.perimeter(&c); // #error(S012): Shape has no method 'perimeter'
}

const Holder = struct {
    use Shape; // #error(S027): 'use' goes inside an interface
    x: i32,
};
