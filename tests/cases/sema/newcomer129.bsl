// 照会用的人写真工具撞到的（2027-01-02，一起管几个程序的小工具）：话要说到点子上
import std.core.fmt;
import std.core.num;
import std.diag;
import std.io.process.{cli};

const Args = struct {
    @cli.Place
    names: [][]const u8 = &.{}
};

fn say(line: []const u8) void { _ = line; }

pub fn main() void {
    const args = cli.parse(Args); // #error(S029): cli: 'names' is a list of words, and those are only read: write its type as '[]const []const u8'
    const n = num.parse(u16, "12"); // #error(S012): module 'num' has no 'parse': a number is read from text with 'fmt.parse_int(u16, s)'
    _ = n;
    say($"exited with {args.names.len}"); // #error(S019): an interpolated string used as a value
    if (diag.why(error.x) == "no") {} // #error(S012): Why has no 'operator==': compare what '.words()' gives, []const u8
    const wide = args.names.max_of(|x| => x.len); // #error(S012): the largest of something of each is 'seq.items(xs).map(|x| => x.size).max()'
    _ = wide;
}
