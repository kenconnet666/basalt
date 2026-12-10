//! 模块的文档注释：只能在文件开头

/// 常量的文档
const a = 1;

const S = struct {
    /// 字段的文档
    @min_len(1)
    name: []const u8,
};

fn f() void {
    /// 不能挂在表达式语句上 // #error(P003): doc comment must be followed
    g();
}

//! 放在后面的模块文档 // #error(P002): must come first
