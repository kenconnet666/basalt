// #max、#min 收有先后的类型：照它的 < 挑，一样大的给前一个；.名字、.{ … } 照另一边的类型落；两边各只算一次
// #output: ace two 2027-01-02 2s 3 b high 2 first 1 king 9
import std.io;
import std.core.time.{Date, Duration};

@derive(.order)
const Rank = enum(u8) { two = 2, king = 13, ace = 14 };

@derive(.eq, .order)
const Hand = struct { kind: Rank, kick: u8 };

// 只按 n 比的：看得出给的是哪一个
const Tagged = struct {
    n: u8,
    name: []const u8,

    pub fn operator<(a: Tagged, b: Tagged) bool { return a.n < b.n; }
};

var asked: u32 = 0;

fn next() Rank {
    asked += 1;
    return if (asked == 1) .king else .two;
}

const top = comptime #max(Rank.two, .king);

pub fn main() void {
    const r: Rank = .king;
    const late = #max(Date.of(2026, 12, 31), .of(2027, 1, 2));
    const pair = #max(.{ 3 as u8, "a" }, .{ 3, "b" });
    const h = #min(Hand{ .kind = .ace, .kick = 1 }, .{ .kind = .two, .kick = 5 }, .{ .kind = .two, .kick = 2 });
    const same = #max(Tagged{ .n = 1, .name = "first" }, .{ .n = 1, .name = "second" });
    _ = #max(next(), next());
    io.print($"{#max(r, .ace)} {#min(.two, r)} {late} {#max(Duration.from_ms(5), .from_secs(2))} ");
    io.println($"{pair.0} {pair.1} {if (h.kick < 5) "high" else "low"} {h.kick} {same.name} {#min(4, 1 as u8)} {top} {asked + 7}");
}
