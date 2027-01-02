// 命令行参数：一定要给的里头一个标了 @cli.Place、另一个什么也没标——不标的也是按位置给，写的人多半以为是 --名字（2027-01-01）
import std.io.process.cli;

const Args = struct { @cli.Place file: []const u8, tracker: []const u8, piece: u32 = 256 };

pub fn main() void {
    const args = cli.parse(Args); // #error(S029): cli: 'tracker' has no default, so it's given by its place too, with nothing saying so: write '@cli.Place tracker: …' like the other, or '@cli.Named tracker: …' for --tracker
    _ = args.file;
}
