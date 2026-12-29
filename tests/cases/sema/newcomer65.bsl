// 照 Python 的直觉写：列表推导式、生成器当实参、List 上直接写链、遍历一个不存在的方法给的东西
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.core.seq;

const Row = struct { who: []const u8, paid: f64 };

fn total(xs: []const f64) f64 {
    var sum: f64 = 0;
    for x in xs { sum += x; }
    return sum;
}

fn report(a: mem.Allocator, rows: *const List(Row), by: *const HashMap([]const u8, f64)) f64 {
    const big = [r.who for r in rows.items if r.paid > 5]; // #error(P001): there are no comprehensions; a chain reads left to right: 'seq.items(rows.items).filter(|r| => r.paid > 5).map(|r| => r.who).collect(a)'
    const all = [r for r in rows.items]; // #error(P001): there are no comprehensions; a chain reads left to right: 'seq.items(rows.items).collect(a)'
    const sum = total(r.paid * 2 for r in rows.items); // #error(P001): there are no comprehensions; a chain reads left to right: 'seq.items(rows.items).map(|r| => r.paid * 2)'
    _ = .{ big, all, sum, a };
    for who, x in by.sorted() { // #error(S012): HashMap([]const u8, f64) has no method 'sorted': 'm.to_slice(a)' copies the entries into a slice
        _ = .{ who, x };
    }
    _ = seq.items(rows).count(); // #error(S002): 'items' takes []const $T for 'xs', found *const List(Row); pass its '.items'
    return rows.map(|r| => r.paid).sum(); // #error(S012): List(Row) has no method 'map': its elements are in '.items' (a slice 'xs'), where chains start from 'seq.items(xs)'
}
