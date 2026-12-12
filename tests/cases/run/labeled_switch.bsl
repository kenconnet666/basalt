// 带标签的 switch（syntax.md 第 7 节，同 Zig 0.14）：分支里 continue :sw 值 再分派一次——状态机、解释器的分派这样写
// #output: words 3, digits 2
// #output: steps 7
import std.core.io;

const State = enum { start, word, digit, space, done };

// 数一行里的词和数字：每读一个字节按状态分派
fn count(s: []const u8) struct { words: u32, digits: u32 } {
    var words: u32 = 0;
    var digits: u32 = 0;
    var i: usize = 0;
    sw: switch (State.start) {
        .start, .space => {
            if (i == s.len) continue :sw .done;
            const c = s[i];
            i += 1;
            if (c >= '0' and c <= '9') {
                digits += 1;
                continue :sw .digit;
            }
            if (c == ' ') continue :sw .space;
            words += 1;
            continue :sw .word;
        },
        .word, .digit => {
            if (i == s.len) continue :sw .done;
            const c = s[i];
            i += 1;
            if (c == ' ') continue :sw .space;
            continue :sw .word; // 一个词 / 数没完：接着读
        },
        .done => {},
    }
    return .{ .words, .digits };
}

pub fn main() void {
    const r = count("ab 12 cd ef 3");
    io.println($"words {r.words}, digits {r.digits}");
    var steps: u32 = 0;
    var k: u32 = 0;
    run: switch (k) {
        0...5 => {
            steps += 1;
            k += 1;
            continue :run k;
        },
        else => steps += 1,
    }
    io.println($"steps {steps}");
}
