//*
上下文关键字的悬停说明（where、test、bench …）：它们写出来是名字、在那个位置上当关键字用（解析器的 keywords 表记着位置），
悬停时给一句话说明和 docs/syntax.md 里讲它的章节。
*//

pub const Doc = struct { word: []const u8, text: []const u8 };

pub const docs = [_]Doc{
    .{
        .word = "in",
        .text = "`for x in xs`：x 取遍 xs 里的元素；`x in [a..b)`、`x in xs`：x 在不在这个范围、这几个里（docs/syntax.md 的“成员判断”）"
    },
    .{
        .word = "is",
        .text = "`v is T`：v 现在装的是不是 T（带标签的联合按运行时的标签，`?T` 是有没有值）；`v is T name`、`v is .成员 x` 顺便把值取出来起名字；"
            ++ "反过来写 `v is not T`（docs/syntax.md 第 9.1、9.2 节）"
    },
    .{
        .word = "not",
        .text = "`x not in xs`：x 不在里面，就是 `!(x in xs)`；`v is not T`：就是 `!(v is T)`，后面不能取名字"
    },
    .{ .word = "where", .text = "声明里的 `where T: Shape` 是泛型的约束；switch 分支的 `where (条件)` 是守卫" },
    .{ .word = "test", .text = "`test \"名字\" { … }`：测试，`basalt test` 跑它（docs/syntax.md 第 17 节）" },
    .{ .word = "bench", .text = "`bench \"名字\" { … }`：基准，`basalt bench` 跑它" },
    .{ .word = "fuzz", .text = "`fuzz \"名字\" |输入| { … }`：模糊测试" },
    .{
        .word = "auto",
        .text = "`auto import 模块;`：这个文件夹里的每个文件都能直接用它导出的名字（只能写在 index.bsl 里）"
    },
    .{
        .word = "packed",
        .text = "`packed struct(u32) { a: u5, b: u11, … }`：字段按位从低往高挨着排，整个就是括号里那个整数；和整数互转写 `#bit_cast`。按字节紧排的是 `@layout(.packed)`（syntax.md 第 5 节）"
    },
    .{ .word = "noalias", .text = "`noalias p: *T`：这个指针参数在函数里没有别的指针指着同一块（让优化器放心）" },
};

pub fn find(word: []const u8) ?Doc {
    for d in docs {
        if (d.word == word) return d;
    }
    return null;
}
