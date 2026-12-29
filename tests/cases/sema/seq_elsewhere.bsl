// 序列（std.core.seq）上写别处的叫法：C# 的 LINQ、Kotlin、Rust、JS、Python，说这里叫什么
import std.core.collections.{HashMap, List};
import std.core.mem;
import std.core.seq;

pub fn main() void {
    const a = mem.c_allocator();
    const xs = [_]i32{ 3, 1, 2 };
    _ = seq.items(xs[0..]).where(|x| => x > 1).count(); // #error(S012): did you mean 'filter'?
    _ = seq.items(xs[0..]).select(|x| => x * 2).count(); // #error(S012): did you mean 'map'?
    _ = seq.items(xs[0..]).select_many(|x| => xs[0..]).count(); // #error(S012): did you mean 'flat_map'?
    _ = seq.items(xs[0..]).distinct(a).count(); // #error(S012): did you mean 'unique'?
    _ = seq.items(xs[0..]).concat(xs[0..]).count(); // #error(S012): did you mean 'chain'?
    _ = seq.items(xs[0..]).sorted_by(a, |x| => x).count(); // #error(S012): did you mean 'order_by'?
    _ = seq.items(xs[0..]).order_by_descending(a, |x| => x).count(); // #error(S012): did you mean 'order_by_desc'?
    _ = seq.items(xs[0..]).aggregate(0 as i32, |acc, x| => acc + x); // #error(S012): did you mean 'fold'?
    _ = seq.items(xs[0..]).chunked(a, 2).count(); // #error(S012): did you mean 'batches'?
    _ = seq.items(xs[0..]).some(|x| => x > 1); // #error(S012): did you mean 'any'?
    _ = seq.items(xs[0..]).every(|x| => x > 1); // #error(S012): did you mean 'all'?
    _ = seq.items(xs[0..]).average(); // #error(S012): did you mean 'avg'?
    _ = seq.items(xs[0..]).to_dictionary(a, |x| => x); // #error(S012): did you mean 'to_map'?
    _ = seq.items(xs[0..]).tap(|_| => {}).count(); // #error(S012): did you mean 'inspect'?
    _ = seq.items(xs[0..]).drop(1).count(); // #error(S012): did you mean 'skip'?
    _ = seq.items(xs[0..]).first_or_default(); // #error(S012): did you mean 'first'?
    // 直接写在切片上的：说链从哪起、这里叫什么；切出一段的、改长短的另说
    const s: []const i32 = xs[0..];
    _ = s.distinct(a); // #error(S012): it's 'unique' of a chain, 'seq.items(s).unique(…)'
    _ = s.drop(1); // #error(S012): it's 'skip' of a chain, 'seq.items(s).skip(…)'
    _ = s.aggregate(0, |acc, x| => acc + x); // #error(S012): it's 'fold' of a chain
    _ = s.tail(); // #error(S012): everything after the first is 'xs[1..]'
    _ = s.drop_last(); // #error(S012): all but the last is 'xs[0..^1]'
    s.retain(|x| => x > 1); // #error(S012): a slice has a fixed length
    // 映射、List：从哪起，头上拿放怎么写，整个并进来叫什么
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    _ = m.filter(|e| => e.value > 1); // #error(S012): chains go over its entries
    m.merge(a, &m); // #error(S012): did you mean 'put_all'?
    var l: List(u32) = .init(a);
    defer l.deinit();
    _ = l.shift(); // #error(S012): from the front it's 'xs.remove(0)'
    l.unshift(3); // #error(S012): at the front it's 'xs.insert(0, x)'
    _ = l.delete_at(0); // #error(S012): did you mean 'remove'?
}
