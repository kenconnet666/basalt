// 判空的条件先起了名字：判的东西后来可能变了的不算——var、经指针的字段；条件自己是 var 的也不算
const Node = struct { next: ?u32 = null };

fn changed(p: *Node) u32 {
    const there = p.next != null;
    p.next = null;
    if (there) return p.next; // #error(S002): expected u32, found ?u32
    return 0;
}

pub fn main() void {
    var x: ?u32 = 1;
    const ok = x != null;
    x = null;
    if (ok) { const n: u32 = x; _ = n; } // #error(S002): expected u32, found ?u32
    const y: ?u32 = 2;
    var good = y != null;
    good = true;
    if (good) { const n: u32 = y; _ = n; } // #error(S002): expected u32, found ?u32
    const either = y != null or changed(&.{}) > 0;
    if (either) { const n: u32 = y; _ = n; } // #error(S002): expected u32, found ?u32
}
