// 新手写法第 91 批：问一句、问是不是；给 const 数组排序
import std.io;

pub fn main() !void {
    const name = input("your name: "); // #error(S001): a question is asked with 'try terminal.ask(a, "name: ")'
    if (!confirm("go on?")) return; // #error(S001): 'try terminal.confirm("delete them?")'
    const line = io.input("x"); // #error(S012): one answer is 'try terminal.ask(a, "name: ")'
    const names = [_][]const u8{ "b", "a" };
    names.sort(); // #error(S002): 'names' is declared 'const', so its items can't be changed: declare it with 'var'
    names[0..1].sort(); // #error(S002): 'names' is declared 'const'
    const more: []const []const u8 = &names;
    more.sort(); // #error(S002): it's read-only: a '[]const' slice can't become a writable one
    io.println($"{name} {line} {names[0]} {more[0]}");
}
