// 往调用给回来的拷贝里写：说清楚是拷贝、该写哪；切片按条件数、有没有，直接给对的写法
import std.core.collections.List;

const Item = struct { n: u32 };

pub fn bump(xs: *List(Item)) void {
    xs.last().!.n += 1; // #error(S009): can't assign into the value 'last()' returned (it's a copy, the change would be lost): the element itself is 'xs.items[^1]'
    xs.items[^1].n += 1;
}

fn made() ?Item { return .{ .n = 1 }; }

pub fn lost() void {
    made().!.n = 2; // #error(S009): can't assign into the value a call returned (it's a temporary, the change would be lost): store it in a 'var' first
}

pub fn big(xs: []const Item) usize {
    return xs.count(|x| => x.n > 3); // #error(S002): 'count' looks for one value; the ones that fit a test: 'xs.count_where(|x| => x.n > 3)'
}

pub fn has(xs: []const Item) bool {
    return xs.contains(|x| => x.n > 3); // #error(S002): 'contains' looks for one value; the ones that fit a test: 'xs.any(|x| => x.n > 3)'
}
