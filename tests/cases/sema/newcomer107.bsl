// 写记账小工具撞到的（2027-01-01）：别的语言给键 / 列另起名字的属性、十进制的类型名；弃用的说明里点了名的带一键换过去
import std.io;
import std.core.json;
import std.core.csv;
import std.core.decimal.{Decimal}; // #error(S012): decimal numbers are types of the language: 'd64' (16 digits), 'd128' (36 digits)
import std.core.toml;

const Row = struct {
    @json.Name("client_id") id: u32 = 0, // #error(S025): there's no '@json.Name': a field reads and writes the key of its own name, so name the field like the key, 'client_id: …'
    @csv.Column("金额") amount: d64 = 0, // #error(S025): name the field like the column, '`金额`: …' (a name that isn't a word goes in backticks)
    @toml.Rename n: u32 = 0, // #error(S025): name the field like the key, '`content-type`: …'
    @json.Skip seen: u32 = 0
};

fn cost(x: BigDecimal) void { _ = x; } // #error(S001): unknown type 'BigDecimal': decimal numbers are types of the language

pub fn main() !void {
    const r = Row{};
    io.println($"{r.id} {r.amount} {r.n} {r.seen}");
    _ = json.Options{};
    _ = csv.Options{};
    _ = toml.Options{};
}
