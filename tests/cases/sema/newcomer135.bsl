// 写终端里的电子表格时撞上的：切、取可能是错误、可能没有的东西，以前劝人写 &.{ words() }
import std.core.mem;
import std.heap;

fn words() ![]const u8 { return "abc"; }
fn maybe() ?[]const u8 { return "abc"; }
fn name_of(n: u32) []const u8 { return if (n == 0) "none" else "some"; }

pub fn main() !void {
    const a = heap.gpa();
    const x = words()[1..]; // #error(S002): can't slice ![]const u8: it may be an error, take the value out first, '(try words())[…]'
    const y = words()[1]; // #error(S002): can't index ![]const u8: it may be an error, take the value out first, '(try words())[…]'
    const z = maybe()[1..]; // #error(S002): can't slice ?[]const u8: it may be null, say what to use then, '(maybe() ?? …)[…]', or write 'maybe().![…]' (panics on null)
    const k = maybe()[1]; // #error(S002): can't index ?[]const u8: it may be null, say what to use then, '(maybe() ?? …)[…]'
    // 少写的类型照调用给的猜
    const copy = mem.dupe(a, name_of(2)); // #error(S010): write it after the allocator: '(a, u8, …)'
    _ = .{ x, y, z, k, copy, (try words())[1..], (maybe() ?? "")[0..0], maybe().![0] };
}
