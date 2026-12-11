// 撞上关键字、基本类型名的名字后面加 _ 不报命名（S107）：error_、type_（同读 C 头文件的规矩；json 写键时去掉这个 _）
pub const Reply = struct {
    error_: ?u32 = null,
    type_: u8 = 0,
};

pub fn kind(r: Reply) u8 {
    return r.type_;
}
