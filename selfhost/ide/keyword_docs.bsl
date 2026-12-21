//*
上下文关键字的悬停说明（from、where、orderby、collect、test …）：它们写出来是名字、在那个位置上当关键字用（解析器的 keywords 表记着位置），
悬停时给一句话说明和 docs/syntax.md 里讲它的章节。
*//

pub const Doc = struct { word: []const u8, text: []const u8 };

pub const docs = [_]Doc{
    .{ .word = "from", .text = "`from x in xs …`：查询的开头，x 是范围变量，xs 是数组、切片、List、迭代器或者 SQL 数据源（docs/syntax.md 第 14 节）" },
    .{ .word = "in", .text = "`from x in xs`：范围变量 x 取遍 xs 里的元素" },
    .{ .word = "let", .text = "`let y = 表达式`：查询里的中间值，后面的子句都能用 y" },
    .{ .word = "where", .text = "`where 条件`：只留条件为真的（SQL 里是 WHERE；group … into g 以后是 HAVING）。声明里的 `where T: Shape` 是泛型的约束" },
    .{ .word = "orderby", .text = "`orderby 键 [descending], …`：按键排序（SQL 里是 ORDER BY；多个键用逗号隔开）" },
    .{ .word = "descending", .text = "`orderby 键 descending`：这个键从大到小" },
    .{ .word = "ascending", .text = "`orderby 键 ascending`：这个键从小到大（默认）" },
    .{ .word = "select", .text = "`select 值`：查询的结果（一个值、`.{ 字段 = … }` 或者元组）；结果的类型由它推出来" },
    .{ .word = "group", .text = "`group 值 by 键 into g`：按键分组；以后的 where 是 HAVING，select 里用 g.key、g.count()、g.sum(|x| => …) 等" },
    .{ .word = "by", .text = "`group 值 by 键`：分组的键" },
    .{ .word = "into", .text = "`group … into g` / `select … into y`：把前面的结果起个名字接着查" },
    .{ .word = "join", .text = "`join y in ys on kx equals ky`：内连接，两边的键相等才配上（SQL 里是 INNER JOIN）" },
    .{ .word = "on", .text = "`join … on 左键 equals 右键`：连接的条件" },
    .{ .word = "equals", .text = "`join … on 左键 equals 右键`：左右两个键相等" },
    .{ .word = "left", .text = "`left join y in ys on …`：左连接，y 是 ?T，没配上是 null（SQL 里是 LEFT JOIN）" },
    .{ .word = "right", .text = "`right join y in ys on …`：右连接，前面的范围变量是 ?T（SQL 里是 RIGHT JOIN）" },
    .{ .word = "collect", .text = "`… select x collect list(a)`：把结果收进容器（list / map / set，a 是分配器）或者算聚合（count / sum / min / max / avg / first / last / any / all）" },
    .{ .word = "list", .text = "`collect list(a)`：收进 List(T)，a 是分配器" },
    .{ .word = "map", .text = "`collect map(a)`：收进 HashMap(K, List(V))（配 `group 值 by 键`），a 是分配器" },
    .{ .word = "set", .text = "`collect set(a)`：收进 Set(T)，重复的只留一个，a 是分配器" },
    .{ .word = "count", .text = "`collect count`：结果的个数（i64）" },
    .{ .word = "sum", .text = "`collect sum`：结果的总和" },
    .{ .word = "min", .text = "`collect min`：最小值，没有元素是 null" },
    .{ .word = "max", .text = "`collect max`：最大值，没有元素是 null" },
    .{ .word = "avg", .text = "`collect avg`：平均值（?f64），没有元素是 null" },
    .{ .word = "first", .text = "`collect first`：第一个，没有元素是 null（SQL 里是 LIMIT 1）" },
    .{ .word = "last", .text = "`collect last`：最后一个，没有元素是 null" },
    .{ .word = "any", .text = "`collect any`：有没有元素（bool）" },
    .{ .word = "all", .text = "`collect all`：是不是全都成立（bool）" },
    .{ .word = "test", .text = "`test \"名字\" { … }`：测试，`basalt test` 跑它（docs/syntax.md 第 17 节）" },
    .{ .word = "bench", .text = "`bench \"名字\" { … }`：基准，`basalt bench` 跑它" },
    .{ .word = "fuzz", .text = "`fuzz \"名字\" |输入| { … }`：模糊测试" },
    .{ .word = "auto", .text = "`auto import 模块;`：这个文件夹里的每个文件都能直接用它导出的名字（只能写在 index.bsl 里）" },
    .{ .word = "noalias", .text = "`noalias p: *T`：这个指针参数在函数里没有别的指针指着同一块（让优化器放心）" },
};

pub fn find(word: []const u8) ?Doc {
    for d in docs {
        if (d.word == word) return d;
    }
    return null;
}
