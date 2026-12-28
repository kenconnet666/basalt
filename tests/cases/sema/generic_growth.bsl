// 泛型拿越来越大的实参实例化自己：报错，不会一直造下去。实例的名字定长，套着的靠数层数发现
const Deeper(T: type) = struct { next: ?*Deeper(Deeper(T)) }; // #error(S028): the arguments of 'Deeper' keep growing (65 generics deep)
const Pointers(T: type) = struct { next: ?*Pointers(*T) }; // #error(S028): the arguments of 'Pointers' keep growing (65 generics deep)
const Pair(A: type, B: type) = struct { a: ?*A, b: ?*B };
const Tuples(T: type) = struct { next: ?*Tuples(Pair(T, []const T)) }; // #error(S028): the arguments of 'Pair' keep growing (65 generics deep)

pub fn main() void {
    const a: Deeper(u8) = .{ .next = null };
    const b: Pointers(u8) = .{ .next = null };
    const c: Tuples(u8) = .{ .next = null };
    _ = a.next == null and b.next == null and c.next == null;
}

// 类型函数造自己也一样（以前一直造到编译器的栈用完，2026-12-28）
fn Made(T: type) type {
    return struct { next: ?*Made(Made(T)) }; // #error(S028): the arguments of 'Made' keep growing
}

fn use_made() void {
    const d: Made(u8) = .{ .next = null };
    _ = d;
}
