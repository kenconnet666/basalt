// 没写 pub 的函数、常量、变量，这个文件里没有一处用它（S126）；体里提到自己（递归）不算用
import std.io;

const unused_number: u32 = 3; // #error(S126): nothing uses 'unused_number', and only this file can see it
const used: u32 = 4;
var never: u32 = 0; // #error(S126): nothing uses 'never'
const Shape = struct { side: u32 }; // #error(S126): nothing uses 'Shape'

fn dead(n: u32) u32 { return if (n == 0) 0 else dead(n - 1); } // #error(S126): nothing uses 'dead'
fn alive() u32 { return used; }
fn only_from_template() u32 { return 1; } // 没调过的泛型里用着：算用了
fn _kept() void {}
@allow(.unused)
fn allowed() void {}

pub fn template(T: type, v: T) T { return v + only_from_template() as T; }
export fn for_c() u32 { return 2; }
pub fn for_others() void {}

const x: u32 = 5;
fn short() u32 { return .{ .x }.x; } // .{ .x } 里用的是变量 x

pub fn main() void { io.println($"{alive()} {short()}"); }
