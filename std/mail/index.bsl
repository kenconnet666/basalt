//*
邮件（docs/std.md 第 6 节；2026-12-31 自己定的）。发一封：

    try mail.send(fs, a, .{ .host = "smtp.example.com", .user = "noreply@example.com", .password = secret }, .{
        .from = "小站 <noreply@example.com>",
        .to = &.{"张三 <zhang@example.com>"},
        .subject = "验证码",
        .text = "你的验证码是 482913。",
        .html = "<p>你的验证码是 <b>482913</b>。</p>",          // 两样都给：看信的软件挑一样
        .attachments = &.{.{ .name = "账单.pdf", .data = pdf }},
    });

端口 465 直接走 TLS，别的先 STARTTLS；对面没有 TLS 就不把密码发出去（error.no_tls）。被拒的是 error.refused，附着的话是服务器说的那句。
一次发很多封的用 mail.Client：连上一次，发完再断。

读一封（.eml、从 IMAP 取来的、mbox 里的一段）：

    var m = try mail.parse(a, bytes);   // 里面的字可能指着 bytes：先别放
    defer m.deinit();
    m.subject; m.from.name; m.date; m.text(); m.html();    // 都是 UTF-8 了
    for f in m.attachments() { try io.write_file(fs, f.name, f.data); }

    var box = mail.mbox(bytes);
    while (box.next()) |one| { … }

只读得到的不抱怨：真的信写得五花八门，能认多少认多少；一个头也没有的才是 error.not_mail。
*//

pub import .address.{Address, addresses, parse_date};
pub import .parse.{Message, Part, Header, Mbox, parse, mbox};
pub import .compose.{Draft, Attachment};
pub import .smtp.{Client, Server, Security, send};
