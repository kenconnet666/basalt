// 泛型的实例没有派生出来的 ==、<、哈希：说是哪一格没有；不是泛型的照旧在声明上报（sema/derive）
import std.core.collections.{EnumArray, HashMap, List};
import std.core.mem;

const Side = enum { left, right };
const Plain = struct { n: u32 };

@derive(.eq, .hash, .order)
const Pair(T: type) = struct { a: T, n: u32 };

fn use(a: mem.Allocator, x: EnumArray(Side, List(u32)), y: Pair(Plain), z: Pair(List(u32))) bool {
    _ = x == x; // #error(S012): EnumArray(Side, List(u32)) has no 'operator==': it is derived only when every part has it, and 'items' is [2]List(u32): List(u32) doesn't have it
    _ = y == y; // #error(S012): and 'a' is Plain: put '@derive(.eq)' on Plain too
    _ = #hash(y); // #error(S002): '#hash' can't hash Pair(Plain): it is derived only when every part has it, and 'a' is Plain: put '@derive(.hash)' on Plain too
    return z < z; // #error(S012): has no 'operator<': it is derived only when every part has it, and 'a' is List(u32)
}
