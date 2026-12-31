// 命令行参数：@cli.Rest、@cli.Place 是属性，写成字段的类型时说该怎么写
import std.io.process.cli;

const Args = struct { file: []const u8, more: cli.Rest };

pub fn main() void {
    const args = cli.parse(Args); // #error(S029): cli: that's an attribute, not a type: write '@cli.Rest more: []const []const u8'
    _ = args.file;
}
