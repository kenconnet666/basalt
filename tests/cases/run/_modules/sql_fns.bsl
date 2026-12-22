// query_sql_source 用：带 @SqlFn 的函数和贴进查询的函数写在别的文件里（它调的函数只有这个文件里有）

const SqlFn = struct { any: []const u8 = "" };

@SqlFn(.{ .any = "sha($1)" })
fn digest(s: []const u8) []const u8 {
    return s;
}

pub fn has_digest(p: $P, want: []const u8) bool {
    return digest(p.name) == want;
}
