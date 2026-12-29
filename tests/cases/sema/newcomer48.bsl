// 写图片解码、物理小程序时撞上的（2026-12-28）
import std.io;

const V3 = #Vector(3, f32);
const Pose = struct { at: V3 };
const Stmt = struct {
    pub fn finalize(_: *Stmt) void {}
};

pub fn main() void {
    const at = .{ 1.0 as f32, 2.0 as f32, 3.0 as f32 };
    _ = Pose{ .at }; // #error(S002): without a type '.{ … }' makes a tuple: say what it is where it's made, 'at: #Vector(3, f32)'
    var s = Stmt{};
    s.close(); // #error(S012): Stmt has no method 'close'; did you mean 'finalize'?
    var to: [4]u8 = undefined;
    to[0..].copy_from("abcd"); // #error(S012): a copy into memory that's there is 'mem.copy(dst, src)'
    io.println(to[0..]);
}
