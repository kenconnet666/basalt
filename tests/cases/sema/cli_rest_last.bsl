// 命令行参数：@cli.Rest 把它后面的词原样都收走，后面再写选项就永远轮不到
import std.io;
import std.io.process.{cli};

const Find = struct {
    @cli.Rest words: []const []const u8 = &.{},
    top: u32 = 10,
};

const Run = struct { dry: bool = false, @cli.Rest command: []const []const u8 = &.{} };

pub fn main() void {
    const a = cli.parse(Find); // #error(S029): cli: 'words' takes every word after it as it is, options too, so it goes last
    const b = cli.parse(Run);
    io.println($"{a.top} {b.dry}");
}
