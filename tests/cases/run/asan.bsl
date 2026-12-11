// AddressSanitizer（--sanitize=address，第八批）：[*]T 不查边界，堆上越界写一个字节由 ASan 查到（报告指到 .bsl 的行）；
// mem.Gpa 在消毒时直接找系统，Gpa 分配的块越界也查得到；退出码 1
// #sanitize: address
// #exit: 1
// #output: gpa ok 16
// #output: AddressSanitizer: heap-buffer-overflow
// #output: asan.bsl:21
import std.core.mem;
import std.core.io;

pub fn main() void {
    const g = mem.gpa();
    const ys = mem.alloc(g, u8, 16) catch return;
    for (ys, 0..) |*y, i| y.* = i as u8;
    io.print($"gpa ok {ys.len}\n");
    mem.free(g, ys);

    const a = mem.gpa();
    const xs = mem.alloc(a, u8, 16) catch return;
    const p = xs.ptr;
    p[16] = 7; // 越界一个字节
    mem.free(a, xs);
}
