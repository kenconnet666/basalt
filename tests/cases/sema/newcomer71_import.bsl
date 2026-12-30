import std.core.html; // #error(S012): it's 'import std.core.text.html'
import std.core.yaml; // #error(S012): the standard library reads JSON
import std.core.math.rand; // #error(S012): module 'std.core.math' has no 'rand': it's 'import std.core.random'

fn dice() u32 { return rng.below(6); } // #error(S001): std.core.random

// 写成别的语言那样收参数：查的时候就说，不等到运行
pub fn main(args: []const []const u8) !void { // #error(S002): the command line is read into a struct with 'cli.parse(Args)'
    _ = args;
}
