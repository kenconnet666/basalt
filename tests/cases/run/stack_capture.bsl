// #release
// #output: capture ok
// 同一层两次取栈，第二次跳过当前帧，第一项应是同一调用者的返回地址。
import std.io;

extern fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32;

@inline(.never)
fn read_pair() anyerror!void {
    var full: [9]usize = #zero([9]usize);
    var one = [_]usize{ 0, 71 };
    full[8] = 73;
    #expect(bs_capture_stack(&one, 0, 0) == 0 and one[0] == 0) catch |err| return err;
    #expect(bs_capture_stack(&one, 1, 0xffffffff) == 0) catch |err| return err;
    const n = bs_capture_stack(&full, 8, 0);
    #expect(n >= 2 and n <= 8 and full[0] != 0 and full[8] == 73) catch |err| return err;
    #expect(bs_capture_stack(&one, 1, 1) == 1 and one[1] == 71) catch |err| return err;
    #expect(full[1] == one[0] and one[0] != 0) catch |err| return err;
}

pub fn main() anyerror!void {
    read_pair() catch |err| return err;
    io.println("capture ok");
}
