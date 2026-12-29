// 多行字符串里带洞：有洞的行写 $\\，没有洞的写 \\（原样：花括号、反斜杠都不用转义），能混着写；
// $\\ 的行里 {{ }} 是字面的花括号，反斜杠也是原样的
// #output: <title>  hi</title>
// #output: <style>a { content: "\n" }</style>
// #output: <p class="{x}">3 + 1 = 4 \t</p>
// #output:
// #output: end
// #output: one line: 3
import std.io;

pub fn main() void {
    const title = "hi";
    const n = 3;
    io.println(
        $\\<title>{title:>4}</title>
        \\<style>a { content: "\n" }</style>
        $\\<p class="{{x}}">{n} + 1 = {n + 1} \t</p>
        \\
        \\end
    );
    io.println(
        $\\one line: {n}
    );
}
