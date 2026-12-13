// 库定义的属性：就是普通的结构体类型（用例 run/attrs_lib）
pub const Range = struct {
    min: f32 = 0,
    max: f32 = 1,
};

pub const Label = struct {
    text: []const u8,
};

pub const Hidden = struct {};
