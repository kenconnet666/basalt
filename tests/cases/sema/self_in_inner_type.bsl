// 套在里面的类型里 Self 是里面那个：拿外面的来填，说清楚怎么写
pub fn Bag(T: type) type {
    return struct {
        items: []const T,

        pub fn each(self: *const Self) Walk {
            return .{ .bag = self, .at = 0 }; // #error(S002): expected *const Bag(u32).Walk, found *const Bag(u32) (inside 'Walk', 'Self' is 'Walk' itself: for the type around it write 'const Outer = Self;' next to 'Walk' and use that)
        }

        pub const Walk = struct { bag: *const Self, at: usize };
    };
}

pub fn main() void {
    const b = Bag(u32){ .items = &.{1} };
    _ = b.each();
}
