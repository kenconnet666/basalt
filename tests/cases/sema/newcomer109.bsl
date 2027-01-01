// 模块里没有的名字：那个模块自己是从别处拿来用的，就说从哪（2027-01-01；原来指到碰巧也有同名的 std.http）
import std.io;
import std.compress;

const Options = struct {
    pool: ?*compress.Pool = null // #error(S012): it's in 'std.thread.tasks', where compress takes it from: 'import std.thread.tasks.{Pool};'
};

pub fn main() void {
    io.println($"{Options{}.pool == null}");
    const a: u8 = 3;
    const b: u8 = 9;
    io.println($"{a.abs_diff(b)}");
    io.println($"{#abs_diff(a, b)}"); // #error(S001): how far apart two numbers are is 'a.abs_diff(b)'
}
