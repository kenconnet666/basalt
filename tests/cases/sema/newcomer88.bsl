// 照别的语言的名字找邮件、编码转换的模块（2026-12-31）
import std.smtp; // #error(S004): mail is read and sent by 'std.mail'
import std.iconv; // #error(S004): are in 'std.core.text.charset'
import std.core.text.encoding; // #error(S012): it's 'import std.core.text.charset'

fn note(address: []const u8) !void {
    try mail.send(address); // #error(S001): add 'import std.mail;'
}

pub fn main() !void { try note("a@example.com"); }
