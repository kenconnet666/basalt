// 泛型类型的方法外面没人调，头一次用到就在它自己（和互相调的两个）里：“是谁造的”不能绕圈（2026-12-31 卡死过）
fn Tree(T: type) type {
    return struct {
        v: T,
        next: ?*const Self = null,
        fn sum(self: *const Self) T { return self.v + (if (self.next) |n| n.sum() else 0); }
        fn even(self: *const Self) bool { return if (self.next) |n| n.odd() else true; }
        fn odd(self: *const Self) bool { return if (self.next) |n| n.even() else false; }
    };
}

pub fn main() void {
    const a = Tree(u32){ .v = 1 };
    _ = a;
}
