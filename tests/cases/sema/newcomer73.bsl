// 写一个读 .git 的小工具撞到的：文件夹没有句柄、比先后是个数、结构体不能按下标取、写到哪里没给、第一行
import std.core.hex;
import std.io;
import std.io.fs;

fn f(s: []const u8, id: [20]u8) !void {
    _ = fs.cwd(); // #error(S012): a folder is just its path, there's no handle to open
    var d: fs.Dir = undefined; // #error(S012): a folder is just its path
    switch (s.compare("x")) {
        .lt => {}, // #error(S002): which one comes first is a number
        else => {}
    }
    const two = s.split_once(" ") ?? return;
    _ = two[0]; // #error(S002): it has '.head', '.tail'
    _ = hex.encode(id); // #error(S010): 'out' is where it's written, a buffer of your own that's big enough
    _ = s.first_line(); // #error(S012): it's 's.before("\n")'
}

fn on(target: []const u8) bool {
    return target == .wasm32; // #error(S002): text is written in quotes, '"wasm32"'
}

pub fn main() !void { _ = on("x"); try f("a b", #zero([20]u8)); }
