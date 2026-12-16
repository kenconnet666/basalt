// 序列适配器（std.core.seq，syntax.md 第 14 节的方法链）：切片 / 生成器 / 容器的迭代器包成 Seq，
// filter / map / take / skip / take_while / skip_while / enumerate / zip / chain 接起来，for 或者 collect / count / fold …… 跑完；
// 生成器归链管（跑完、提前 break 都放掉它的帧，挂起着的跑它的 关闭回调）；lambda 抓外层的变量
// #output: adults ann cid
// #output: squares 0 1 4 9 16 | sum 14 | count 3
// #output: gen 6 12 18 | dropped 1
// #output: break 0 1 2 | dropped 2
// #output: window 3 4 5 | while 1 2 3 | after 4 5 1
// #output: enum 0:a 1:b 2:c | zip 1a 2b
// #output: chain 1 2 3 10 11
// #output: fold 120 | any true false | all true false
// #output: find 6 none | first 1 | last 9 | min -4 | max 7 | empty none
// #output: map keys 3 | range 15
// #output: each 42 6 34 3 14 | gen 30 | dropped 3
import std.io;
import std.core.co;
import std.core.seq;
import std.core.mem;
import std.core.collections.{HashMap};

const User = struct {
    name: []const u8,
    age: u32,
};

var dropped: u32 = 0;

async fn multiples(step: u32) co.Gen(u32) {
    #coro_on_close(|| => { dropped += 1; });
    var x: u32 = 0;
    while (true) : (x += step) yield x;
}

// 查的就是 seq 自己：能写成查询的链（S114）也照写
@allow(.style)
pub fn main() anyerror!void {
    const a = mem.c_allocator();

    // 切片 → filter → map → collect
    const users = [_]User{ .{ .name = "ann", .age = 30 }, .{ .name = "bob", .age = 12 }, .{ .name = "cid", .age = 18 } };
    const min_age: u32 = 18;
    var names = seq.items(users[0..]).filter(|u| => u.age >= min_age).map(|u| => u.name).collect(a) catch |err| return err;
    io.print("adults");
    for (names.as_slice()) |n| io.print($" {n}");
    io.print("\n");

    // map 推出结果类型；sum / count
    const xs = [_]i64{ 0, 1, 2, 3, 4 };
    io.print("squares");
    for (seq.items(xs[0..]).map(|x| => x * x)) |y| io.print($" {y}");
    io.print($" | sum {seq.items(xs[0..]).map(|x| => x * x).take(4).sum()}");
    io.print($" | count {seq.items(xs[0..]).filter(|x| => x % 2 == 0).count()}\n");

    // 生成器：无穷的序列 take 几个；跑完放掉帧（关闭回调 跑了）
    io.print("gen");
    for (seq.of(multiples(3)).skip(1).filter(|x| => x % 2 == 0).take(3)) |x| io.print($" {x}");
    io.print($" | dropped {dropped}\n");

    // 提前 break：链也放掉
    io.print("break");
    for (seq.of(multiples(1))) |x| {
        if (x == 3) break;
        io.print($" {x}");
    }
    io.print($" | dropped {dropped}\n");

    // skip + take、take_while、skip_while
    io.print("window");
    for (seq.range(0, 10).skip(3).take(3)) |i| io.print($" {i}");
    const ys = [_]u32{ 1, 2, 3, 4, 5, 1 };
    io.print(" | while");
    for (seq.items(ys[0..]).take_while(|y| => y < 4)) |y| io.print($" {y}");
    io.print(" | after");
    for (seq.items(ys[0..]).skip_while(|y| => y < 4)) |y| io.print($" {y}");
    io.print("\n");

    // enumerate、zip
    const letters = [_][]const u8{ "a", "b", "c" };
    io.print("enum");
    for (seq.items(letters[0..]).enumerate()) |e| io.print($" {e.index}:{e.value}");
    io.print(" | zip");
    for (seq.range(1, 10).zip(seq.items(letters[0..2]))) |p| io.print($" {p.a}{p.b}");
    io.print("\n");

    // chain：两段接起来（另一段可以是别的迭代器）
    io.print("chain");
    for (seq.range(1, 4).chain(seq.range(10, 12))) |i| io.print($" {i}");
    io.print("\n");

    // fold / any / all
    const ns = [_]u32{ 1, 2, 3, 4, 5 };
    const prod = seq.items(ns[0..]).fold(1 as u64, |acc, n| => acc * n);
    io.print($"fold {prod}");
    io.print($" | any {seq.items(ns[0..]).any(|n| => n > 4)} {seq.items(ns[0..]).any(|n| => n > 5)}");
    io.print($" | all {seq.items(ns[0..]).all(|n| => n > 0)} {seq.items(ns[0..]).all(|n| => n > 1)}\n");

    // find / first / last / min / max
    const zs = [_]i32{ 1, 7, -4, 6, 9 };
    const big = seq.items(zs[0..]).find(|z| => z % 2 == 0 and z > 0);
    const none = seq.items(zs[0..]).find(|z| => z > 100);
    io.print($"find {big.?} {if (none == null) "none" else "some"}");
    io.print($" | first {seq.items(zs[0..]).first().?} | last {seq.items(zs[0..]).last().?}");
    io.print($" | min {seq.items(zs[0..]).min().?} | max {seq.items(zs[0..]).take(4).max().?}");
    const empty = seq.items(zs[0..0]).min();
    io.print($" | empty {if (empty == null) "none" else "some"}\n");

    // 容器的迭代器；range
    var m: HashMap(u32, u32) = .{};
    const failed_with: ?anyerror = finish: {
        m.put(a, 1, 10) catch |err| break :finish err;
        m.put(a, 2, 20) catch |err| break :finish err;
        m.put(a, 3, 30) catch |err| break :finish err;
        io.print($"map keys {seq.of(m.iter()).count()} | range {seq.range(0, 6).sum()}\n");

        // 跑完的方法走各节的 each：take 拿够了还接着给 chain 的后一段；生成器没有 each，退回 next()
        const e1 = seq.range(0, 10).take(2).chain(seq.range(20, 22)).sum();
        const e2 = seq.items(ys[0..]).take_while(|y| => y < 4).sum();
        const e3 = seq.range(0, 10).skip(7).sum() + seq.range(0, 10).skip_while(|i| => i < 9).sum() + seq.range(0, 10).skip(20).sum() + seq.range(0, 2).sum();
        const e4 = seq.items(letters[0..]).enumerate().filter(|e| => e.index > 0).count() + seq.range(0, 3).take(0).count() + seq.range(0, 5).take(1).count();
        const e5 = seq.items(ys[0..]).skip_while(|y| => y < 4).sum() + seq.items(ys[0..]).take(1).sum() + seq.range(0, 3).take(9).sum();
        io.print($"each {e1} {e2} {e3} {e4} {e5}");
        io.print($" | gen {seq.of(multiples(5)).take(4).sum()} | dropped {dropped}\n");
        break :finish null;
    };
    m.deinit(a);
    names.deinit(a);
    if (failed_with) |failure| return failure;
}
