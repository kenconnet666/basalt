// 字段路径的判空收窄：哪些不收窄（要报 S002）
const Inner = struct { n: i32 };
const Box = struct { inner: ?Inner = null, count: ?i32 = null, items: []?i32 = &.{} };

fn make() Box {
    return .{};
}

// 没判过的
fn unchecked(b: Box) i32 {
    return b.inner.n; // #error(S002): ?Inner
}

// 判的是别的字段
fn other_field(b: Box) i32 {
    if (b.count != null) return b.inner.n; // #error(S002): ?Inner
    return 0;
}

// 判的是别的对象的同一个字段
fn other_object(a: Box, b: Box) i32 {
    if (a.inner != null) return b.inner.n; // #error(S002): ?Inner
    return 0;
}

// 路径里有调用、下标的不算（每次算出来的可能不一样）
fn through_call() i32 {
    if (make().count != null) return make().count + 1; // #error(S002): ?i32
    return 0;
}

fn through_index(b: Box) i32 {
    if (b.items[0] != null) return b.items[0] + 1; // #error(S002): ?i32
    return 0;
}

// 赋过值（整个对象、这个字段）以后不算数
fn after_assign(b: *Box, other: Box) i32 {
    if (b.inner == null) return 0;
    b.* = other;
    return b.inner.n; // #error(S002): ?Inner
}

fn after_field_assign(b: *Box) i32 {
    if (b.count == null) return 0;
    b.count = null;
    return b.count + 1; // #error(S002): ?i32
}

// 出了判过的块就不算了
fn outside(b: Box) i32 {
    if (b.inner != null) {
        _ = b.inner.n;
    }
    return b.inner.n; // #error(S002): ?Inner
}

// 循环里后面赋了值：回到开头时可能已经空了
fn in_loop(b: *Box) i32 {
    var total: i32 = 0;
    if (b.count == null) return 0;
    while (total < 10) {
        total += b.count; // #error(S002): ?i32
        b.count = null;
    }
    return total;
}
