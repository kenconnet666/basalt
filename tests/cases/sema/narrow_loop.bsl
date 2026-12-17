// while 的条件判过空：只管循环体、到赋值为止；步进语句里不算（体里可能已经赋过）
const Node = struct { parent: ?*Node, value: u32 };

fn after_assign(start: ?*Node) u32 {
    var p = start;
    var n: u32 = 0;
    while (p != null) {
        p = p.parent;
        n += p.value; // #error(S002): ?*Node
    }
    return n;
}

fn in_step(start: ?*Node) u32 {
    var p = start;
    var n: u32 = 0;
    while (p != null) : (n += p.value) { // #error(S002): ?*Node
        p = null;
    }
    return n;
}

fn branch_assign(start: ?*Node, skip: bool) u32 {
    var p = start;
    var n: u32 = 0;
    while (p != null) {
        if (skip) p = p.parent;
        n += p.value; // #error(S002): ?*Node
        p = null;
    }
    return n;
}

fn taken(start: ?*Node) u32 {
    var p = start;
    const q = &p;
    var n: u32 = 0;
    while (p != null) {
        n += p.value; // #error(S002): ?*Node
        q.* = null;
    }
    return n;
}

fn redundant(start: ?*Node) u32 {
    var p = start;
    var n: u32 = 0;
    while (p != null) {
        n += p.!.value; // #error(S116): 'p' was already checked for null here
        p = p.parent;
    }
    return n;
}

pub fn main() void {
    _ = redundant(null);
    _ = after_assign(null);
    _ = in_step(null);
    _ = branch_assign(null, false);
    _ = taken(null);
}
