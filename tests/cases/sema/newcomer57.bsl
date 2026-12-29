// 写 Git 历史查看器、小电子表格撞到的（2026-12-29）：后台任务给的结果是指着切片的指针，没有时想给个空的切片；
// 自己写了 format、不收 spec 的类型后面写精度、进制
import std.io;
import std.io.process;

const Got = struct { value: ?*const []const u32 = null };

const P = struct {
    x: f64,

    pub fn format(self: P, w: io.Writer) !void { try w.print($"<{self.x}>"); }
};

fn count(xs: []const u32) usize { return xs.len; }

pub fn main() void {
    const g = Got{};
    _ = count(
        g.value // #error(S002): read what it points at with '.*'
            ?? &.{} // #error(S002): '&.{ … }' is a slice, and here it takes a pointer to one
    );
    _ = count(if (g.value) |x| x.* else &.{});
    const p = P{ .x = 1.5 };
    io.println($"{p:<8} {p:.2}"); // #error(S002): P writes itself, and its 'format' doesn't take the spec
    io.println($"{p:x}"); // #error(S002): only a width, a fill and an alignment work
    var child = process.spawn(io.blocking(), .{ .argv = &.{"x"} }) catch return;
    _ = child.wait_timeout(3); // #error(S012): 'process.run_with(io, a, cmd, .{ .timeout = .from_secs(5) })'
    p.deinit(); // #error(S012): it doesn't say how to release it
}
