// distinct 的值怎么写出来：{v}、{v:?}、一串里的，都照底下的类型；distinct bool 和 bool 之间写 as（2026-12-28，以前这几样编不过）
// #output: Row{ .lv = 7, .id = 9, .w = -5, .m = 2.5, .t = 1.25, .on = true }
// #output: 7 9 -5 2.50 1.25
// #output: [1, 2] [001, 002] [1.00, 2.00] [1.0, 2.0] [1, 2]
// #output: true false
import std.io;
const Level = distinct i32;
const Id = distinct u64;
const Wide = distinct i128;
const Meters = distinct f64;
const Thin = distinct f32;
const Row = struct { lv: ?Level, id: Id, w: Wide, m: Meters, t: Thin, on: Yes };
const Yes = distinct bool;
pub fn main() void {
    const r = Row{ .lv = 7 as Level, .id = 9 as Id, .w = -5 as Wide, .m = 2.5 as Meters, .t = 1.25 as Thin, .on = true as Yes };
    io.println($"{r:?}");
    io.println($"{r.lv:?} {r.id} {r.w} {r.m:.2} {r.t}");
    const xs = [_]Level{ 1 as Level, 2 as Level };
    const ms = [_]Meters{ 1 as Meters, 2 as Meters };
    const ts = [_]Thin{ 1 as Thin, 2 as Thin };
    io.println($"{xs:?} {xs:03} {ms:.2} {ts:.1} {ms:?}");
    io.println($"{pick(1 < 2) as bool} {!(pick(true) as bool)}");
}

fn pick(b: bool) Yes { return b as Yes; }
