// 库定义的属性（syntax.md 第 6 节，第十六批 ①；照 D 的 UDA）：属性就是一个普通的结构体类型，@ui.Range(.{ … }) 的值是
// ui.Range{ … }（编译期常量）；挂在类型、字段、枚举成员、联合变体、函数上，#attr(x, T) 读出 ?T、#attrs(x, T) 读出全部
// #output: volume 0..100 音量
// #output: speed 0..1 -
// #output: secret hidden
// #output: type Settings: 设置
// #output: fn reset: 重置 true
// #output: medium: 中
// #output: labels 2
import std.core.io;
import .ui;

@ui.Label(.{ .text = "设置" })
const Settings = struct {
    @ui.Range(.{ .max = 100 })
    @ui.Label(.{ .text = "音量" })
    volume: f32 = 50,
    @ui.Range
    speed: f32 = 0.5,
    @ui.Hidden
    secret: u32 = 0,
};

const Quality = enum {
    low,
    @ui.Label(.{ .text = "中" })
    medium,
    high,
};

@ui.Label(.{ .text = "重置" })
@ui.Label(.{ .text = "恢复默认" })
fn reset() void {}

pub fn main() void {
    inline for (#fields(Settings)) |f| {
        if (#attr(f, ui.Hidden) != null) {
            io.println($"{f.name} hidden");
        } else if (#attr(f, ui.Range)) |r| {
            const label = if (#attr(f, ui.Label)) |l| l.text else "-";
            io.println($"{f.name} {r.min}..{r.max} {label}");
        }
    }
    io.println($"type Settings: {#attr(Settings, ui.Label).?.text}");
    io.println($"fn reset: {#attr(reset, ui.Label).?.text} {#attr(reset, ui.Hidden) == null}");
    inline for (#fields(Quality)) |m| {
        if (#attr(m, ui.Label)) |l| io.println($"{m.name}: {l.text}");
    }
    io.println($"labels {#attrs(reset, ui.Label).len}");
}
