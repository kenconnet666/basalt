// 序列适配器的编译期检查（std.core.seq）：chain 两边的元素类型要一样；
// 泛型类型实例的方法用到才定签名（Seq(I).filter 返回 Seq(Filter(I)) 不会一直造下去），用不到的方法里的错不报
import std.core.seq;

const Holder(T: type) = struct {
    x: T,

    pub fn get(self: Self) T {
        return self.x;
    }

    // 没用到：签名和体都不查（同 C++ 类模板的成员函数）
    pub fn broken(self: Self) T {
        return self.x.no_such_field;
    }

    pub fn wrap(self: Self) Holder(Holder(T)) {
        return .{ .x = self };
    }
};

pub fn main() void {
    const xs = [_]u32{ 1, 2, 3 };
    const names = [_][]const u8{"a"};
    _ = seq.items(xs[0..]).chain(seq.items(names[0..])).count(); // #error(S029): seq.chain: both sides give the same type, found u32 and []const u8
    const h = Holder(u32){ .x = 1 };
    _ = h.get();
    _ = h.wrap().wrap().get();
}
