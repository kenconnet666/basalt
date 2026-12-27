// 新手会写的：别的库里的叫法（@also_called 登记的）、一个值写在要几个的地方、一个数写成 .{ .id = 3 }
import std.io;

const User = struct { id: i64 = 0, name: []const u8 = "" };

const Store = struct {
    n: usize = 0,

    /// 存几行
    @also_called("add_all", "save")
    pub fn insert(self: *Store, rows: []const User) void {
        self.n += rows.len;
    }

    @also_called("get_by_id")
    pub fn find(self: *const Store, id: i64) ?User {
        return if (id as usize <= self.n) User{ .id } else null;
    }

    @also_called // #error(S025): '@also_called' takes the names other libraries give this: '@also_called("append", "add")'
    pub fn nothing(self: *const Store) void {
        _ = self;
    }
};

fn Outer(T: type) type {
    return struct {
        t: T,

        pub fn Inner(U: type) type {
            return struct { u: U };
        }
    };
}

pub fn main() void {
    var s = Store{};
    s.save(&.{}); // #error(S012): Store has no method 'save'; did you mean 'insert'?
    _ = s.getById(3); // #error(S012): Store has no method 'getById'; did you mean 'find'?
    s.insert(.{ .name = "ada" }); // #error(S002): '.{ … }' can't initialize []const User; it takes several values: one of them alone is '&.{ .{ … } }'
    s.insert(.{ User{}, User{} }); // #error(S002): '.{ … }' can't initialize []const User; a slice points at the values: write '&.{ … }'
    _ = s.find(.{ .id = 3 }); // #error(S002): '.{ … }' can't initialize i64: it's one value, write '3'
    const deep = Outer(u32).Inner(bool){ .u = true };
    _ = deep.x; // #error(S012): Inner(bool) has no field 'x'
}

@discardable
fn wrote(n: u32) !u32 {
    return if (n == 0) error.empty else n;
}

fn counted(n: u32) !u32 {
    return if (n == 0) error.empty else n;
}

fn runs() !void { // 标了 @discardable 的，try 出来的值也可以不接
    try wrote(3);
    wrote(4) catch return;
    try counted(3); // #error(S002): the value (u32) is not used; write '_ = …' to discard it
}

fn call(comptime f: *const fn () i32) i32 {
    return f();
}

fn Hold(comptime f: *const fn () i32) type {
    return struct {
        pub fn go() i32 {
            return f();
        }
    };
}

fn one() i32 {
    return 1;
}

fn wrong_values() i32 { // 编译期的参数也照声明的类型查：0 不会悄悄当成空的函数指针
    _ = call(0); // #error(S002): expected *fn () i32, found integer literal: it wants a function, '|| => 0'
    _ = call("x"); // #error(S002): expected *fn () i32, found []const u8
    _ = Hold(0).go(); // #error(S002): expected *fn () i32, found integer literal
    _ = Hold("x").go(); // #error(S002): expected *fn () i32, found []const u8
    return call(one) + call(|| => 3) + Hold(one).go();
}
