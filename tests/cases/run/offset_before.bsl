// #offset_of 写在它说的那个类型前面（常量、别的结构体的默认值）：字段先解析全；数组长度、#fields 本来就这样
// #output: 8 true 8
import std.io;

const Book = struct { next_at: usize = #offset_of(Node, "next"), id_at: usize = #offset_of(Node, "id"), first: ?*Node = null };
const at = #offset_of(Node, "next");
const Node = struct { value: u64, next: ?*Node, id: u32 };

pub fn main() void {
    const b = Book{};
    io.println($"{b.next_at} {b.id_at == 8 + #size_of(usize)} {at}");
}
