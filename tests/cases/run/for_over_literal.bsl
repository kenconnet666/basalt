// for 的头里直接写一个结构体字面量：{ .名字 = 开头的不会是循环体（2027-01-01，位棋盘的程序里撞到的）
import std.io;

const Bits = struct {
    left: u64,

    pub fn next(self: *Bits) ?u6 {
        if (self.left == 0) return null;
        const at = self.left.trailing_zeros() as u6;
        self.left &= self.left - 1;
        return at;
    }
};

const Pair(T: type) = struct { items: [2]T };

pub fn main() void {
    const left: u64 = 9;
    for s in Bits{ .left = 0b10110 } { io.print($"{s} "); }
    for s in Bits{ .left } { io.print($"{s} "); }
    for x in Pair(u8){ .items = .{ 7, 8 } }.items { io.print($"{x} "); }
    io.println(""); // #output: 1 2 4 0 3 7 8 
}
