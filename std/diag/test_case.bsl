// 测试和基准共用 BsTest 的布局和过滤规则。只用描述符时不引入测试运行器的导出入口。
pub const Test = struct {
    name: [*:0]const u8,
    run: ?*anyopaque,
    file: [*:0]const u8,
    line: i32,
    each: ?*anyopaque, // 表测试：按组跑
    cases: u32,
    fuzz: ?*anyopaque, // 模糊测试块：语料里的每个文件跑一遍
    corpus: ?[*:0]const u8,
    tags: [*:0]const u8, // 逗号分开的标签（@tag）
};

// 名字里含任一个片段才跑（没有片段时全跑）
pub fn selected(name: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| {
        if (name.index_of(f) != null) return true;
    }
    return false;
}
