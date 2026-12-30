// @unchecked：发布版里 .! 和除以 0 不查（同 C）；调试版照查，停下时说得出是哪一行
// #exit: 101
// #output: 12 3
// #output: unwrapped a null pointer
import std.io;

const Node = struct { value: i32, next: ?*Node = null };

@unchecked
@inline(.never)
fn sum(first: ?*const Node) i32 {
    return first.!.value + first.!.next.!.value;
}

@unchecked
@inline(.never)
fn split(a: i32, b: i32) i32 { return a / b; }

pub fn main() void {
    var tail = Node{ .value = 5 };
    const head = Node{ .value = 7, .next = &tail };
    io.println($"{sum(&head)} {split(sum(&head) - 5, sum(&head) - 10)}");
    _ = sum(&tail);
}
