// AddressSanitizer（--sanitize=address，第八批）：[*]T 不查边界，堆上越界写一个字节由 ASan 查到（报告指到 .bsl 的行）；
// heap.Gpa 在消毒时直接找系统，Gpa 分配的块越界也查得到；退出码 1
// #not: aarch64-windows（mingw 的 aarch64 包没有 ASan 运行时库（libclang_rt.asan_dynamic））
// #sanitize: address
// #exit: 1
// #output: gpa ok 16
// #output: AddressSanitizer: heap-buffer-overflow
// #output: asan.bsl:23
import std.core.mem;
import std.heap;
import std.io;

pub fn main() void {
    const g = heap.gpa();
    const ys = mem.alloc(g, u8, 16);
    for *y, i in ys, [0..) { y.* = i as u8; }
    io.print($"gpa ok {ys.len}\n");
    mem.free(g, ys);

    const a = heap.gpa();
    const xs = mem.alloc(a, u8, 16);
    const p = xs.ptr;
    p[16] = 7; // 越界一个字节
    mem.free(a, xs);
}
