// CSV 读成结构体、分组汇总、键排好写出去；HashMap 的键和值抄成切片
// #output: north 307.50 / south, east 7.25
// #output: line 3, column units: invalid_number
// #output: 2 rows; 2026-01-02 day 4
import std.core.csv;
import std.core.collections.{HashMap};
import std.core.mem;
import std.core.time;
import std.heap;
import std.io;

const Sale = struct { date: time.Date, region: []const u8, amount: f64, units: u32 = 1 };

pub fn main() !void {
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    const sales = try csv.parse(Sale, a, "region,date,amount,units\nnorth,2026-01-02,12.5,3\n\"south, east\",2026-01-02,7.25,1\nnorth,2026-01-03,30,9\n");
    var by: HashMap([]const u8, f64) = .{};
    for *s in sales { by.get_or_put(a, s.region, 0).* += s.amount * s.units as f64; }
    const names = by.keys(a);
    names.sort();
    for n, i in names, [0..) { io.print($"{if (i > 0) " / " else ""}{n} {by.get(n).!:.2}"); }
    io.println("");
    var d = csv.Diagnostic{};
    if (csv.parse(Sale, a, "date,region,amount,units\n2026-01-02,x,1,2\n2026-01-02,x,1,two", .{ .diag = &d })) |_| {}
    else |e| io.println($"line {d.line}, column {d.column}: {#error_name(e)}");
    const short = try csv.parse(Sale, a, "date;region;amount\n2026-01-02;x;1\n2026-01-03;y;2", .{ .sep = ';' });
    io.println($"{short.len} rows; {short[0].date} day {short[0].date.weekday()}");
}
