// 参数里有推断变量的运算符：对不上的照常说收不了；编译期参数不能用；标准库没有的 Channel 说 io.Queue；format 的参数个数
import std.io;
import std.thread.sync;

fn Mat(R: usize, C: usize) type {
    return struct {
        m: [R][C]f32 = #zero,

        pub fn operator*(_: Self, _: Mat(C, $K)) Mat(R, K) { return .{}; }
    };
}

const Bad = struct {
    pub fn operator+(_: Bad, comptime n: usize) Bad { _ = n; return .{}; } // #error(S005): an operator can't take a compile-time parameter
};

const Odd = struct {
    pub fn format(self: Odd) !void { _ = self; }
};

fn use(q: *sync.Channel(i32)) void { _ = q; } // #error(S012): module 'sync' has no 'Channel': a bounded queue that can be closed is 'io.Queue(T)'

pub fn main() void {
    const a = Mat(2, 3){};
    _ = a * a; // #error(S012): Mat(2, 3) has no 'operator*' taking Mat(2, 3)
    const ok: Mat(2, 4) = a * Mat(3, 4){};
    _ = ok;
    _ = sync.Channel(i32); // #error(S012): a bounded queue that can be closed is 'io.Queue(T)'
    io.println($"{Odd{}}"); // #error(S002): should be 'fn format(self, w: io.Writer) !void'
}
