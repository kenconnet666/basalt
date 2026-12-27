// 别处的叫法登记在标准库的声明上（@also_called）：模块里的函数、转出来的函数、接口的方法、类型自己的函数都认得
import std.core.time;
import std.http;
import std.io;
import std.io.fs;
import std.io.process;

fn page(req: *http.Request) !void {
    const want = try req.query_param("q"); // #error(S012): *Request has no method 'query_param'; did you mean 'query'?
    try req.send_json(200, want); // #error(S012): *Request has no method 'send_json'; did you mean 'respond_json'?
}

pub fn main() !void {
    try fs.mkdir("a"); // #error(S012): module 'fs' has no 'mkdir': it's a method of Io: 'fs.blocking().make_dir(…)'
    try fs.write("a", "b"); // #error(S012): module 'fs' has no 'write': it's a method of File, called on one: 'x.write_all(…)'
    try io.blocking().unlink("a"); // #error(S012): Io has no method 'unlink'; did you mean 'delete'?
    try fs.copy(io.blocking(), "a", "b"); // #error(S012): module 'fs' has no 'copy'; did you mean 'copy_file'?
    fs.append("a", "b"); // #error(S012): writing at the end is a way of opening
    const day = time.today(); // #error(S012): module 'time' has no 'today': it's a function of Date: 'time.Date.today_utc(…)'
    const at = time.strptime("2026-12-27"); // #error(S012): it's a function of DateTime: 'time.DateTime.parse(…)'
    const me = process.getpid(); // #error(S012): module 'process' has no 'getpid'; did you mean 'id'?
    http.listen(8080, page); // #error(S012): module 'http' has no 'listen'; did you mean 'serve'?
    _ = .{ day, at, me };
}
