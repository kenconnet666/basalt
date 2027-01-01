// 类型里面标了 @deprecated 的（deprecated_members.bsl 用）
@deprecated("use plain")
pub fn generic(x: $T) T { return x; }

pub const Box = struct {
    @deprecated("use b") a: i32 = 0,
    b: i32 = 0,

    @deprecated("use LIMIT") pub const max: i32 = 5;
    @deprecated("use of") pub fn with(self: *const Box, x: $T) T { _ = self; return x; }
};
