// 包（build.md 第 1、2 节）：同文件夹别的文件 pub 的直接用、index.bsl 的 auto import（子文件夹也有）、
// import 文件夹（它的 index.bsl，能转出下层的，pub import .x.* 转出全部）、.{…} 选名字、as 改名、..、包名开头从包根找
// （普通文件里的 import x.* 第十五批删了，S115）
// #output: version 3
// #output: helper 42
// #output: area 12
// #output: again 12 12 3
// #output: shout 207
// #output: twice 52
// #output: hello from text
// #output: glob 52 7
// #output: extra 54 7
import .shapes;
import .shapes.{Circle, area};
import .shapes as sh;
import .text.{twice, loud, shout};
import app.text.more;
import app.extra;
import app.extra.{loud as noisy};

pub fn main() void {
    io.println($"version {version}");
    io.println($"helper {helper()}");
    const c = Circle{ .r = 2 };
    io.println($"area {area(c)}");
    const small: shapes.Circle = .{ .r = 1 };
    io.println($"again {shapes.area(c)} {sh.area(c)} {sh.area(small)}");
    io.println($"shout {shout(2)}");
    io.println($"twice {more.twice(5)}");
    more.hello();
    io.println($"glob {twice(5)} {loud()}"); // text/index.bsl 的 pub import .more.* 转出来的
    io.println($"extra {extra.twice(6)} {noisy()}"); // 包根的 index.bsl 转出的，用包自己的名字找
}
