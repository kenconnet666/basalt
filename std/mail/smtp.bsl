// 发信：SMTP 的客户端（RFC 5321、STARTTLS、AUTH PLAIN / LOGIN / XOAUTH2）
import std.core.base64;
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import std.core.time;
import std.io;
import std.tls;
import .address.{Address};
import .compose.{Draft};

/// 走不走 TLS
pub const Security = enum {
    auto, // 端口 465 一连上就是 TLS；别的端口对面会 STARTTLS 就用，不会又要登录的是 error.no_tls（本机的除外）
    tls, // 一连上就是 TLS（465）
    starttls, // 先明文再换成 TLS（587、25）；对面不会是 error.no_tls
    none // 明文，密码也是：只在自己的网里
};

/// 发信的服务器
pub const Server = struct {
    host: []const u8,
    port: u16 = 587,
    security: Security = .auto,
    user: []const u8 = "", // 空的不登录
    password: []const u8 = "", // QQ 邮箱、163、Gmail 要的是在网页上生成的授权码，不是登录密码
    token: []const u8 = "", // OAuth 2 的 access token（Gmail、Outlook）：给了就用它，不用密码
    hello: []const u8 = "localhost", // 报给对面的自己的名字
    timeout: time.Duration = comptime .from_secs(30), // 每一步最多等多久
    roots: ?*const tls.x509.Roots = null, // 信谁签的证书；不写是系统的
};

/// 连上、发一封、断开。被拒的是 error.refused（附着的话是服务器说的："550 5.1.1 no such user"），登录不了是 error.login_failed
pub fn send(fs: io.Io, a: mem.Allocator, server: Server, draft: Draft) !void {
    var c = try Client.connect(fs, a, server);
    defer c.deinit();
    try c.send(draft);
}

/// 连着的一个服务器：一次发很多封
pub const Client = struct {
    a: mem.Allocator,
    line: *Line, // 放在堆上：TLS 记着它里面的地址
    timeout: time.Duration,
    can: struct {
        starttls: bool = false,
        plain: bool = false,
        login: bool = false,
        xoauth2: bool = false,
        size: u64 = 0
    } = .{},

    const Line = struct {
        conn: io.Stream(io.TcpStream),
        tls: ?tls.Conn = null,
        buf: [4096]u8 = undefined,
        in: io.BufferedReader = undefined,
        said: [600]u8 = undefined, // 最近一次的回话
        said_len: usize = 0,
        dead: bool = false, // 断了、乱了：不用再说再见
    };

    pub fn connect(fs: io.Io, a: mem.Allocator, server: Server) !Client {
        const conn = io.connect(fs, server.host, server.port, server.timeout)
            catch |e| return if (e in .{ error.timed_out, error.canceled }) e else error.connect_failed;
        const line = mem.create(a, Line);
        line.* = .{ .conn };
        line.in = .init(line.conn.reader(), &line.buf);
        var c = Client{ .a, .line, .timeout = server.timeout };
        errdefer c.deinit();
        const direct = server.security == .tls or (server.security == .auto and server.port == 465);
        if (direct) try c.secure(server);
        if (try c.answer() != 220) return c.refused(error.refused);
        try c.hello(server.hello);
        if (!direct and server.security != .none) {
            if (c.can.starttls) {
                if (try c.ask($"STARTTLS") != 220) return c.refused(error.no_tls);
                if (c.line.in.buffered() != 0) return error.bad_reply; // 换成 TLS 以前塞进来的话：不能当是对面说的
                try c.secure(server);
                try c.hello(server.hello);
            } else if (server.security == .starttls or (server.user.len != 0 and !local(server.host)))
                return error.no_tls;
        }
        if (server.user.len != 0) try c.login(server);
        return c;
    }

    /// 说再见、断开
    pub fn deinit(self: *Client) void {
        if (!self.line.dead) _ = self.ask($"QUIT") catch 0;
        if (self.line.tls) |*t| {
            if (!self.line.dead) t.close();
            t.deinit();
        }
        self.line.conn.close();
        mem.destroy(self.a, self.line);
    }

    /// 发一封。收信人里有一个被拒就都不发（error.refused）：发给谁了、没发给谁不用猜
    pub fn send(self: *Client, draft: Draft) !void {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        const from = Address.parse(a, draft.from) ?? return error.bad_address;
        var to = List([]const u8).init(a);
        for group in [_][]const []const u8{ draft.to, draft.cc, draft.bcc } {
            for s in group { to.push((Address.parse(a, s) ?? { about(s); return error.bad_address; }).email); }
        }
        try self.send_raw(from.email, to.items, try draft.to_text(a));
    }

    /// 发写好的一封（.eml 的原样）：from、to 是光的地址
    pub fn send_raw(self: *Client, from: []const u8, to: []const []const u8, bytes: []const u8) !void {
        if (to.len == 0) return error.no_recipient;
        for s in to { if (!clean(s)) { about(s); return error.bad_address; } }
        if (!clean(from)) { about(from); return error.bad_address; }
        if (self.can.size != 0 and bytes.len as u64 > self.can.size) return error.too_large;
        errdefer if (!self.line.dead) _ = self.ask($"RSET") catch 0; // 这封不要了，连接还能接着用
        if (try self.ask($"MAIL FROM:<{from}>") / 100 != 2) return self.refused(error.refused);
        for s in to { if (try self.ask($"RCPT TO:<{s}>") / 100 != 2) return self.refused(error.refused); }
        if (try self.ask($"DATA") != 354) return self.refused(error.refused);
        var buf: [8192]u8 = undefined;
        var w = io.BufferedWriter.init(self.writer(), &buf);
        self.pour(&w, bytes) catch |e| { self.line.dead = true; return self.reason(e); };
        if (try self.answer() / 100 != 2) return self.refused(error.refused);
    }

    // 正文：换行统一成 CRLF，. 开头的行多加一个点，单独一个点是完了
    fn pour(self: *Client, w: *io.BufferedWriter, bytes: []const u8) !void {
        var at: usize = 0;
        while (at < bytes.len) {
            const n = bytes[at..].index_of_byte('\n') ?? bytes.len - at;
            const one = bytes[at..][0..n];
            self.line.conn.deadline = time.Instant.now() + self.timeout;
            if (one.starts_with(".")) try w.write(".");
            try w.write(one.strip_suffix("\r") ?? one);
            try w.write("\r\n");
            at += n + 1;
        }
        try w.write(".\r\n");
        try w.flush();
    }

    fn writer(self: *Client) io.Writer { return if (self.line.tls) |*t| t.writer() else self.line.conn.writer(); }

    fn secure(self: *Client, server: Server) !void {
        var store = tls.RootStore.init(self.a);
        defer store.deinit();
        var system: tls.x509.Roots = undefined;
        if (server.roots == null) {
            store = tls.RootStore.system(self.a) catch return error.tls_failed;
            system = store.roots();
        }
        const l = self.line;
        l.conn.deadline = time.Instant.now() + self.timeout;
        l.tls = tls.Conn.connect(self.a, l.conn.reader(), l.conn.writer(), .{
            .host = server.host,
            .roots = server.roots ?? &system
        })
            catch |e| {
                l.dead = true;
                return if (l.conn.failure == error.timed_out) error.timed_out
                    else if (e == error.out_of_memory) e
                    else error.tls_failed;
            };
        l.in = .init(l.tls.reader(), &l.buf);
    }

    // EHLO：它会什么
    fn hello(self: *Client, name: []const u8) !void {
        self.can = .{};
        if (!clean(name)) return error.bad_address;
        if (try self.ask_with($"EHLO {name}", true) / 100 == 2) return;
        if (try self.ask($"HELO {name}") / 100 != 2) return self.refused(error.refused);
    }

    fn login(self: *Client, server: Server) !void {
        if (try self.try_login(server) / 100 != 2) return self.refused(error.login_failed);
    }

    // 最后那句回话的号码
    fn try_login(self: *Client, server: Server) !u32 {
        var arena = mem.Arena.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        if (server.token.len != 0) {
            if (!clean(server.user) or !clean(server.token)) return error.login_failed;
            const both = fmt.alloc_print(a, $"user={server.user}\x01auth=Bearer {server.token}\x01\x01");
            const n = try self.ask($"AUTH XOAUTH2 {sixty_four(a, both)}");
            return if (n == 334) self.ask($"") else n; // 不行的话先给一段说明，回个空行它才说完
        }
        if (self.can.plain or !self.can.login)
            return self.ask($"AUTH PLAIN {sixty_four(a, fmt.alloc_print(a, $"\0{server.user}\0{server.password}"))}");
        for s in [_][]const u8{ "AUTH LOGIN", sixty_four(a, server.user) } {
            const n = try self.ask($"{s}");
            if (n != 334) return if (n / 100 == 2) 535 else n;
        }
        return self.ask($"{sixty_four(a, server.password)}");
    }

    fn ask(self: *Client, what: fmt.Interp) !u32 { return self.ask_with(what, false); }

    // 说一句，等它回
    fn ask_with(self: *Client, what: fmt.Interp, listing: bool) !u32 {
        var buf: [1024]u8 = undefined;
        var w = io.BufferedWriter.init(self.writer(), &buf);
        self.line.conn.deadline = time.Instant.now() + self.timeout;
        tell(&w, what) catch |e| { self.line.dead = true; return self.reason(e); };
        return self.answer_with(listing);
    }

    fn answer(self: *Client) !u32 { return self.answer_with(false); }

    // 回话：几行 "250-…"，最后一行 "250 …"
    fn answer_with(self: *Client, listing: bool) !u32 {
        const l = self.line;
        l.said_len = 0;
        l.conn.deadline = time.Instant.now() + self.timeout;
        while (true) {
            const s = (l.in.take_line() catch |e| { l.dead = true; return self.reason(e); }) ?? {
                l.dead = true;
                return error.connection_closed;
            };
            const code = if (s.len >= 3) fmt.parse_int(u32, s[0..3]) catch 0 else 0;
            if (code < 200 or code > 599) { l.dead = true; return error.bad_reply; }
            // 记下头一行、后面的接上：退回来的原因常常写在第二行
            for part in [_][]const u8{
                if (l.said_len == 0) s[0..3] else "", if (s.len > 4) " " else "", if (s.len > 4) s[4..] else ""
            } {
                const n = #min(part.len, l.said.len - l.said_len);
                mem.copy(l.said[l.said_len..], part[0..n]);
                l.said_len += n;
            }
            if (listing and s.len > 4) self.note(s[4..]);
            if (s.len == 3 or s[3] != '-') return code;
        }
    }

    // EHLO 列的一条："SIZE 35882577"、"AUTH PLAIN LOGIN"
    fn note(self: *Client, s: []const u8) void {
        var it = s.split_whitespace();
        const name = it.next() ?? return;
        if (ascii.eql_ignore_case(name, "STARTTLS")) self.can.starttls = true;
        if (ascii.eql_ignore_case(name, "SIZE")) self.can.size = fmt.parse_int(u64, it.next() ?? "0") catch 0;
        if (!ascii.eql_ignore_case(name, "AUTH")) return;
        while (it.next()) |way| {
            if (ascii.eql_ignore_case(way, "PLAIN")) self.can.plain = true;
            if (ascii.eql_ignore_case(way, "LOGIN")) self.can.login = true;
            if (ascii.eql_ignore_case(way, "XOAUTH2")) self.can.xoauth2 = true;
        }
    }

    fn refused(self: *Client, e: anyerror) anyerror {
        about(self.line.said[0..self.line.said_len]);
        return e;
    }

    fn reason(self: *Client, e: anyerror) anyerror {
        return if (self.line.conn.failure == error.timed_out) error.timed_out else e;
    }
};

fn tell(w: *io.BufferedWriter, what: fmt.Interp) !void {
    try w.print(what);
    try w.write("\r\n");
    try w.flush();
}

fn sixty_four(@arena a: mem.Allocator, s: []const u8) []const u8 {
    return base64.encode(mem.alloc(a, u8, base64.encoded_len(s.len)), s);
}

// 放进一条命令里不会变成两条的
fn clean(s: []const u8) bool {
    for c in s { if (c <= 0x20 or c >= 0x7f or c in .{ '<', '>' }) return false; }
    return s.len != 0;
}

fn local(host: []const u8) bool { return host in .{ "localhost", "127.0.0.1", "::1" }; }

extern fn bs_error_about(text: [*]const u8, n: usize) void; // std.diag 的 error_about

fn about(s: []const u8) void { bs_error_about(s.ptr, s.len); }

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.thread;

// 照剧本回话的服务器：一句开头是 ask 的来了就回 say；DATA 的正文读到单独一个点。听到的都记下
test const Turn = struct { ask: []const u8, say: []const u8 };
test const Script = struct {
    l: io.TcpListener,
    turns: []const Turn,
    heard: List(u8),
    fs: io.Io,

    fn play(self: *Script) void { self.play_all() catch |e| self.heard.print($"[{e}]"); }

    fn play_all(self: *Script) !void {
        const s = try self.l.accept(self.fs);
        defer s.close(self.fs);
        var conn = io.stream(s, self.fs);
        var secure: ?tls.Conn = null;
        defer if (secure) |*t| t.deinit();
        var buf: [4096]u8 = undefined;
        var in = io.BufferedReader.init(conn.reader(), &buf);
        for t, i in self.turns, [0..) {
            if (i != 0) {
                const said = try in.take_line() ?? break;
                self.heard.print($"{said}\n");
                if (!said.starts_with(t.ask)) { self.heard.print($"[wanted {t.ask}]"); return; }
            }
            const w = if (secure) |*x| x.writer() else conn.writer();
            try w.write(t.say);
            if (t.ask == "DATA") {
                while (true) {
                    const said = try in.take_line() ?? break;
                    if (said == ".") break;
                    self.heard.print($"| {said}\n");
                }
                try w.write("250 queued\r\n");
            }
            if (t.ask != "STARTTLS") continue;
            const key = try tls.ServerKey.from_pem(#embed_file("../tls/testdata/server_p256.key"));
            secure = try tls.Conn.accept(testing.allocator(), conn.reader(), conn.writer(), .{
                .cert_chain = &.{#embed_file("../tls/testdata/server_p256.der")},
                .key
            });
            in = .init(secure.reader(), &buf);
        }
    }
};

test fn with_script(turns: []const Turn, server: Server, draft: Draft, said: *[200]u8) ![]const u8 {
    const a = testing.allocator();
    const fs = io.blocking();
    var s = Script{ .l = try io.TcpListener.listen(fs, io.Address.localhost(0)), .turns, .heard = .init(a), .fs };
    defer s.l.close(fs);
    defer s.heard.deinit();
    const port = try s.l.port();
    var t = try thread.spawn(a, .{}, Script.play, .{&s});
    const result = send(fs, a, .{ ..server, .host = "localhost", .port }, draft);
    t.join();
    const n = #min(said.len, s.heard.items.len);
    mem.copy(said[0..], s.heard.items[0..n]);
    if (result) |_| return said[0..n] else |e| return e;
}

test "发一封：每个收信人（连密送的）一句，点开头的行多加一个点，密码走 AUTH" {
    var said: [200]u8 = undefined;
    const heard = try with_script(&.{
        .{ .ask = "", .say = "220 hi\r\n" },
        .{ .ask = "EHLO localhost", .say = "250-me\r\n250-SIZE 9000\r\n250 AUTH LOGIN PLAIN\r\n" },
        .{ .ask = "AUTH PLAIN AHUAcA==", .say = "235 ok\r\n" }, .{ .ask = "MAIL FROM:<a@x.com>", .say = "250 ok\r\n" },
        .{ .ask = "RCPT TO:<b@x.com>", .say = "250 ok\r\n" }, .{ .ask = "RCPT TO:<c@x.com>", .say = "250 ok\r\n" },
        .{ .ask = "DATA", .say = "354 go\r\n" }, .{ .ask = "QUIT", .say = "221 bye\r\n" }
    },
        .{ .host = "", .user = "u", .password = "p" },
        .{ .from = "a@x.com", .to = &.{"b@x.com"}, .bcc = &.{"c@x.com"}, .text = "x" },
        &said);
    try #expect(heard.contains("DATA\n| From: a@x.com\n| To: b@x.com\n") and !heard.contains("["));
}

test "先换成 TLS 再登录；对面不会 TLS 的不把密码给它；被拒的整封不发" {
    var said: [200]u8 = undefined;
    const root = try tls.x509.Certificate.parse(#embed_file("../tls/testdata/server_p256.der"));
    const list = [1]tls.x509.Certificate{root};
    const roots = tls.x509.Roots{ .certs = &list };
    const d = Draft{ .from = "a@x.com", .to = &.{ "b@x.com", "c@x.com" }, .text = ".x" };
    const hi = Turn{ .ask = "", .say = "220 hi\r\n" };
    const heard = try with_script(&.{
        hi, .{ .ask = "EHLO", .say = "250-me\r\n250 STARTTLS\r\n" }, .{ .ask = "STARTTLS", .say = "220 go\r\n" },
        .{ .ask = "EHLO", .say = "250-me\r\n250 AUTH LOGIN\r\n" },
        .{ .ask = "AUTH LOGIN", .say = "334 VXNlcm5hbWU6\r\n" },
        .{ .ask = "dQ==", .say = "334 UGFzc3dvcmQ6\r\n" },
        .{ .ask = "cA==", .say = "235 ok\r\n" },
        .{ .ask = "MAIL", .say = "250 ok\r\n" },
        .{ .ask = "RCPT", .say = "250 ok\r\n" },
        .{ .ask = "RCPT", .say = "250 ok\r\n" },
        .{ .ask = "DATA", .say = "354 go\r\n" },
        .{ .ask = "QUIT", .say = "221 bye\r\n" }
    }, .{ .host = "", .user = "u", .password = "p", .roots = &roots }, d, &said);
    try #expect(heard.starts_with("EHLO localhost\nSTARTTLS\nEHLO localhost\nAUTH LOGIN\ndQ==\ncA==\nMAIL")
        and !heard.contains("["));
    try #expect_error(error.no_tls, with_script(&.{
        hi,
        .{ .ask = "EHLO", .say = "250 me\r\n" },
        .{ .ask = "QUIT", .say = "221 bye\r\n" }
    },
        .{ .host = "", .security = .starttls }, d, &said));
    try #expect_error(error.refused, with_script(&.{
        hi,
        .{ .ask = "EHLO", .say = "250 me\r\n" },
        .{ .ask = "MAIL", .say = "250 ok\r\n" },
        .{ .ask = "RCPT", .say = "250 ok\r\n" },
        .{ .ask = "RCPT", .say = "550-5.1.1 no such\r\n550 5.1.1 user\r\n" },
        .{ .ask = "RSET", .say = "250 ok\r\n" },
        .{ .ask = "QUIT", .say = "221 bye\r\n" }
    }, .{ .host = "" }, d, &said));
    try #expect_error(
        error.bad_reply,
        with_script(&.{.{ .ask = "", .say = "SSH-2.0-OpenSSH\r\n" }}, .{ .host = "" }, d, &said)
    );
}
