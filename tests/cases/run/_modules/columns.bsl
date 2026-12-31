// late_union.bsl 用：联合当 Fn 的结果写在类型函数里，头一次用到它的是别的模块里一个全局的 lambda
pub const Value = union(enum) { none, text: []const u8, real: f64 };

pub fn Column(T: type) type {
    return struct { key: []const u8 = "", value: ?Fn(*const T) Value = null };
}
