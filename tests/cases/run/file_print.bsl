// 往文件里写带插值的文字：File.print（一句一出去）、File.writer（自己给缓冲，写完 flush）、当 io.Writer 交出去；
// 一段段读：File.reader 按行、按字节、读满
// #output: 1 one
// #output: line 0 1 4 9 16 25 36 49
// #output: done 32
// #output: [1 one] l [ine 0 1 4 9 ] [16 25 36 49] [done 32] end
// WebAssembly 上也跑
import std.io;
import std.core.mem;

fn squares(w: io.Writer, n: u32) !void {
    for k in [0..n) { try w.print($" {k * k}"); }
}

pub fn main() !void {
    const fs = io.blocking();
    const a = mem.c_allocator();
    const path = "basalt-out/file_print.txt";
    var f = try io.File.open(fs, path, .{ .write = true, .create = true, .truncate = true });
    try f.print(fs, $"{1} {"one"}\n");
    var buf: [16]u8 = undefined; // 小：中间要写出去几回
    var out = f.writer(fs, &buf);
    try out.print($"line");
    try squares(&out as io.Writer, 8);
    try out.print($"\n");
    try out.flush();
    var bare = f.writer(fs); // 不给缓冲：写一段出去一段
    try bare.print($"done {32}\n");
    f.close(fs);
    const text = try io.read_file(fs, a, path);
    defer mem.free(a, text);
    io.print($"{text}");
    const g = try fs.open(path, .{});
    defer fs.close(g);
    var small: [8]u8 = undefined; // 比一行短也行
    var in = g.reader(fs, &small);
    var line: [64]u8 = undefined;
    io.print($"[{(try in.read_line(&line)).!}] {(try in.read_byte()).!:c} ");
    var twelve: [12]u8 = undefined;
    try in.read_exact(&twelve);
    io.print($"[{twelve[0..]}]");
    while (try in.read_line(&line)) |l| { io.print($" [{l}]"); }
    io.println(" end");
}
