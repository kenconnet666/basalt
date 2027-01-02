// 照会用的人写 ninja 那样的工具撞到的（2027-01-02）。子进程的标准流：把打开的文件直接给了 stdout（要说是哪一支：.{ .file = f }，能自动改）、给了文件的名字、标准输出跟着自己走
import std.core.collections.{RawList};
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;

pub fn main() !void {
    const fs = io.blocking();
    const f = try fs.create("x.log");
    defer f.close(fs);
    const ls: []const []const u8 = &.{"ls"};
    var a = try process.spawn(fs, .{ .argv = ls, .stdout = f }); // #error(S002): expected Stdio, found File (say which one it is: '.{ .file = f }')
    _ = a.wait(fs);
    var b = try process.spawn(fs, .{ .argv = ls, .stdout = .{ .file = "x.log" } }); // #error(S002): that's its name; open it first: 'try fs.create(path)' to write
    _ = b.wait(fs);
    var c = try process.spawn(fs, .{ .argv = ls, .stdout = .stdout }); // #error(S012): Stdio has no variant 'stdout' (it has inherit, pipe, ignore, file)
    _ = c.wait(fs);
    var d = try process.spawn(fs, .{ .argv = ls, .stdout = .{ .file = f }, .stderr = .stdout }); // 这样写
    _ = d.wait(fs);
}

// 经可空指针的参数交出去、在里面用区的分配器放东西：不是漏放（以前报 S106）
const Box = struct {
    @arena a: mem.Allocator,
    n: u32 = 0,

    fn add(self: *Box, to: ?*RawList(u32)) void { if (to) |t| t.push(self.a, self.n); }
};

pub fn in_arena() u32 {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    var b = Box{ .a = arena.allocator() };
    var xs: RawList(u32) = .{};
    b.add(&xs);
    return xs.items.len as u32;
}

// print 是 io.Writer 的方法，自己写的、定长的那几种 Writer 身上没有：说从哪看过去（以前只说同一个文件夹里还有谁有 print）
const Loud = struct {
    n: usize = 0,

    pub fn write(self: *Loud, bytes: []const u8) !void { self.n += bytes.len; }

    fn say(self: *Loud) !void {
        try self.print($"{self.n}"); // #error(S012): it belongs to io.Writer, which this can be seen as: '(self as io.Writer).print(…)'
    }
};

pub fn through_writer() !void {
    var room: [32]u8 = undefined;
    var fixed = io.FixedWriter{ .buf = &room };
    try fixed.print("x"); // #error(S012): FixedWriter has no method 'print': it belongs to io.Writer, which this can be seen as: '(&fixed as io.Writer).print(…)'
    var loud = Loud{};
    try loud.say();
}
