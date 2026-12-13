// 反射补全（第十六批 ②，syntax.md 第 16 节）：#decls(T) / #decls(模块)、#field(T, 名字) 取类型里的函数和常量、#params(f)、#doc(x)、
// #fields / #decls / #params 的项带 .doc
// #output: decls Settings: limit:constant reset:function scale:function Mode:type
// #output: call reset 7 scale 12 limit 9
// #output: params scale: x u32 - 要乘的 | k u32 2 倍数
// #output: doc Settings: 界面的设置 | volume: 音量（0..100） | fast: 快一点
// #output: module: Cmd:type:pub hello:function:pub add:function:pub
// #output: run hello 5 add 7
import std.core.io;
import .cmds;

// 界面的设置
const Settings = struct {
    // 音量（0..100）
    volume: u32 = 50,

    pub const limit: u32 = 9;

    pub fn reset() u32 {
        return 7;
    }

    // 乘一下
    // @param x 要乘的
    // @param k 倍数
    pub fn scale(x: u32, k: u32 = 2) u32 {
        return x * k;
    }

    pub const Mode = enum {
        // 快一点
        fast,
        slow,
    };
};

pub fn main() void {
    io.print("decls Settings:");
    inline for (#decls(Settings)) |d| io.print($" {d.name}:{#tag_name(d.kind)}");
    io.println("");

    const reset = #field(Settings, "reset");
    const scale = #field(Settings, "scale");
    io.println($"call reset {reset()} scale {scale(6, 2)} limit {#field(Settings, "limit")}");

    io.print("params scale:");
    inline for (#params(Settings.scale), 0..) |p, i| {
        const sep = if (i == 0) "" else " |";
        const def = if (comptime #is_constant(p.default)) "2" else "-";
        io.print($"{sep} {p.name} {#type_name(p.type)} {if (p.name == "k") def else "-"} {p.doc}");
    }
    io.println("");

    io.println($"doc Settings: {#doc(Settings)} | volume: {#fields(Settings)[0].doc} | fast: {#fields(Settings.Mode)[0].doc}");

    io.print("module:");
    inline for (#decls(cmds)) |d| io.print($" {d.name}:{#tag_name(d.kind)}{if (d.is_pub) ":pub" else ""}");
    io.println("");
    io.println($"run hello {#field(cmds, "hello")("basal")} add {cmds.add(3, 4)}");
}
