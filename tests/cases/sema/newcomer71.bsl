// 照别的语言顺手写的：排序先给分配器
import std.core.mem;
import std.core.sort;
import std.core.text;
import std.io;
import std.thread;

fn smallest(a: mem.Allocator, xs: []f64) f64 {
    sort.sort(a, xs); // #error(S012): there's no 'sort.sort' here: it's written 'xs.sort()'
    sort.sort(xs, |x, y| => x < y); // #error(S012): it's written 'xs.sort_by(|x, y| => x < y)'
    return xs[0];
}

const Temp = struct {
    deg: f64,

    pub fn format(self: *const Temp, w: *io.Writer) !void { // #error(S002): 'format' takes the writer as it is, 'w: io.Writer'
        try w.print($"{self.deg} deg");
    }
};

fn half(n: i32) !i32 { return if (n % 2 == 0) n / 2 else error.odd; }

fn pick(a: ?i32, n: i32) i32 {
    return a ?? half(n) catch 3; // #error(S002): this 'catch' takes all of 'a ?? half(n)'
}

fn show() void {
    io.println($"{Temp{ .deg = 3 }} {pick(null, 4)}");
}

// 码点上的方法：是 std.core.text 的函数
fn letters(s: []const u8) usize {
    var n: usize = 0;
    for ch in text.chars(s) { if (ch.is_alphanumeric()) n += 1; } // #error(S012): a code point is looked at with functions of std.core.text
    return n;
}

// 响一声
fn ring() void { io.print("\a"); } // #error(L005): there's no '\a': write the byte, '\x07'
fn brace(n: u32) void { io.print($"\{ {n} }}"); } // #error(L005): a brace itself is written twice

// Go 的通道
fn relay(ch: *thread.Channel(i32)) void {
    ch <- 3; // #error(S002): a value is sent to a channel with 'try ch.send(v)'
}
