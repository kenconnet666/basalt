// 分支的两边都带实参（release 档跳转穿透以后常见）：先生成的那边拷完要跳，不能顺着掉进另一边的拷贝。
// 以前自己的后端在“是”那边的目标正好是下一个块时省了 jmp，走“是”的落进了“否”那边（块注释的结尾一直找不到）
// #release
// #output: end 13
// #output: end 19
// #output: null
import std.io;
import std.core.mem;
import std.core.fmt;

const BlockMark = enum { none, open, close };

fn block_mark(text: []const u8, line_begin: u32) BlockMark {
    var e = text.line_end(line_begin) as u32;
    var b = line_begin;
    while (b < e and (text[b] == ' ' or text[b] == '\t' or text[b] == '\r')) b += 1;
    while (e > b and (text[e - 1] == ' ' or text[e - 1] == '\t' or text[e - 1] == '\r')) e -= 1;
    const t = text[b..e];
    return if (t == "//*") .open else if (t == "*//") .close else .none;
}

fn block_comment_end(text: []const u8, open_line: u32) ?u32 {
    var depth: u32 = 0;
    var ls = open_line;
    while (ls < text.len) {
        const le = text.line_end(ls) as u32;
        const m = block_mark(text, ls);
        if (m == .open) {
            depth += 1;
        } else if (m == .close) {
            depth -= 1;
            if (depth == 0) {
                var k = ls;
                while (!(text[k] == '*' and text[k + 1] == '/' and text[k + 2] == '/')) k += 1;
                return k + 3;
            }
        }
        ls = le + 1;
    }
    return null;
}

fn show(r: ?u32) void {
    io.println(if (r) |v| fmt.alloc_print(mem.c_allocator(), $"end {v}") else "null");
}

pub fn main() void {
    show(block_comment_end("//*\nhello\n*//\nafter", 0));
    show(block_comment_end("//*\n  //*\n  *//\n*//\nx", 0));
    show(block_comment_end("//*\nnever closed\n", 0));
}
