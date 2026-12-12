// 热重载（basalt run --hot，第八批）：程序跑着的时候改 greeting 的返回值，补丁装进去以后下一次调进来就是新的；
// 全局变量留在原地（count 接着数）；on_reload 每打一次补丁调一次。第二次存盘改回原样：入口还原（reverted）
// #slow：热重载：等补丁编好装上（长），不进 CI
// #hot: return "hello"; => return "patched";
// #hot: return "patched"; => return "hello";
// #output: 0 hello
// #output: reloaded
// #output: patched
// #output: hot: patched 1 function
// #output: hot.greeting
// #output: (reverted 1)
// #output: back to hello after
import std.core.io;
import std.core.thread;
import std.core.time;
import std.core.mem;

var count: u32 = 0;
var reloads: u32 = 0;

fn greeting() []const u8 {
    return "hello";
}

pub fn on_reload() void {
    reloads += 1;
    io.print("reloaded\n");
}

// 等 greeting 变成 want（每 0.05 秒看一次，至多一分钟）
fn wait_for(want: []const u8) void {
    var i: u32 = 0;
    while (i < 1200 and !mem.eql(greeting(), want)) : (i += 1) {
        count += 1;
        thread.sleep(time.Duration.from_ms(50));
    }
}

pub fn main() void {
    io.print($"0 {greeting()}\n");
    wait_for("patched");
    io.print($"{greeting()} (reloads {reloads})\n");
    wait_for("hello");
    io.print($"back to hello after {reloads} reloads\n");
}
