//*
客户端记 cookie（RFC 6265）：登录一次，后面的请求自己带上会话——抓要登录的网站、测自己带登录的服务用（2026-12-31，自己定的）。

    var jar = http.Jar.init(a);
    defer jar.deinit();
    var c = http.Client.init(a);
    c.jar = &jar;
    (try c.send_form("https://example.com/login", .{ .user = "lin", .password = secret })).deinit();
    const page = try c.get("https://example.com/me");                       // 登录时给的 cookie 带着
    try io.write_atomic(fs, a, "cookies.txt", jar.to_text(a));              // 存下来，下次 jar.load(text)；curl、yt-dlp 的格式

规矩同浏览器：写了 Domain 的连子域名，没写的只给那个主机；Path 按目录对；Secure 的只走 https；过了时候的不带、Max-Age=0 是删。
重定向的每一跳都收、都带。自己写了 Cookie 头的那次不掺。几个协程、线程共用一个 Jar 没事。
浏览器有一张公共后缀表（co.uk 不许当 Domain），这里没有：只挡没有点的（com）。SameSite 不管——没有“别的网站的页面”这回事。
*//

import std.core.collections.{List, RawList};
import std.core.fmt;
import std.core.mem;
import std.core.text.ascii;
import std.core.time.{DateTime};
import std.core.time;
import std.thread.sync;
import .client.{Url};
import .head.{Header};

const most_bytes = 4096; // 名字加值最长，再长的不收（同浏览器）
const most_kept = 3000; // 一共最多几个，多了先丢最早的

/// 记着的一个 cookie
pub const Kept = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8, // 小写
    host_only: bool, // 没写 Domain：只给这个主机，不给子域名
    path: []const u8,
    secure: bool = false,
    http_only: bool = false,
    until: ?i64 = null, // Unix 秒；null 是关了就忘（存文件时写 0）

    fn free(self: *const Kept, a: mem.Allocator) void {
        for s in [_][]const u8{ self.name, self.value, self.domain, self.path } { mem.free(a, s); }
    }
};

@also_called("CookieJar", "CookieStore", "Session", "Cookies")
pub const Jar = struct {
    a: mem.Allocator,
    mu: sync.Mutex = .{},
    items: RawList(Kept) = .{}, // 先收的在前；自己走一遍时别和请求一起

    pub fn init(a: mem.Allocator) Jar { return .{ .a }; }

    @arena
    pub fn deinit(self: *Jar) void {
        self.clear();
        self.items.deinit(self.a);
    }

    /// 全忘了：退出登录
    @also_called("reset", "remove_all")
    pub fn clear(self: *Jar) void {
        var g = self.mu.lock();
        defer g.deinit();
        for *k in self.items.items { k.free(self.a); }
        self.items.clear();
    }

    /// 发到 url 时会带上的、叫 name 的那个的值（拷一份）；没有是 null。取 CSRF 的令牌用
    pub fn get(self: *Jar, a: mem.Allocator, url: Url, name: []const u8) ?[]const u8 {
        var g = self.mu.lock();
        defer g.deinit();
        const now = time.unix();
        var best: ?*const Kept = null;
        for *k in self.items.items {
            if (k.name == name and fits(k, &url, now) and (best == null or k.path.len > best.path.len)) best = k;
        }
        return if (best) |k| mem.dupe(a, u8, k.value) else null;
    }

    // 发到 url 的请求该带的 Cookie 头；没有是 null。路径长的在前，一样长的先收的在前
    pub fn header(self: *Jar, a: mem.Allocator, url: Url) ?[]const u8 {
        var g = self.mu.lock();
        defer g.deinit();
        const now = time.unix();
        var found = List(*const Kept).init(a);
        defer found.deinit();
        for *k in self.items.items { if (fits(k, &url, now)) found.push(k); }
        if (found.items.len == 0) return null;
        found.items.sort_stable(a, |x, y| => x.*.path.len > y.*.path.len);
        var out = List(u8).init(a);
        for k, i in found.items, [0..) { out.print($"{if (i == 0) "" else "; "}{k.name}={k.value}"); }
        return out.to_owned_slice();
    }

    // url 回的头里的 Set-Cookie 都收下
    pub fn take(self: *Jar, url: Url, headers: []const Header) void {
        for h in headers { if (ascii.eql_ignore_case(h.name, "set-cookie")) self.take_one(url, h.value); }
    }

    fn take_one(self: *Jar, url: Url, line: []const u8) void {
        const first = line.before(";");
        const eq = first.index_of_byte('=') ?? return;
        const name = first[0..eq].trim();
        const value = first[eq + 1 ..].trim();
        if (name.len == 0 or name.len + value.len > most_bytes or line.any(|c| => c < ' ' and c != '\t')) return;
        const https = ascii.eql_ignore_case(url.scheme, "https") or ascii.eql_ignore_case(url.scheme, "wss");
        var domain: []const u8 = "";
        var path: []const u8 = "";
        var until: ?i64 = null;
        var aged = false; // Max-Age 说了算，不看 Expires
        var k = Kept{ .name, .value, .domain = "", .host_only = true, .path = "" };
        const now = time.unix();
        for part in line.after(";").split(";") {
            const key = part.before("=").trim();
            const v = part.after("=").trim();
            if (ascii.eql_ignore_case(key, "domain")) domain = v.strip_prefix(".") ?? v
            else if (ascii.eql_ignore_case(key, "path")) path = v
            else if (ascii.eql_ignore_case(key, "secure")) k.secure = true
            else if (ascii.eql_ignore_case(key, "httponly")) k.http_only = true
            else if (ascii.eql_ignore_case(key, "max-age")) {
                const digits = v.strip_prefix("-") ?? v;
                if (digits.len == 0 or !digits.all(ascii.is_digit)) continue;
                const n = fmt.parse_int(i64, v) catch (if (v[0] == '-') -1 else 1 << 40);
                until = if (n <= 0) 0 else now +| #min(n, 1 << 40);
                aged = true;
            }
            else if (ascii.eql_ignore_case(key, "expires") and !aged) until = cookie_date(v) ?? until;
        }
        // 名字开头这样写的，要求也得守（RFC 6265bis）
        if (k.secure and !https and !is_local(url.host)) return;
        if (name.starts_with("__Secure-") and !k.secure) return;
        if (name.starts_with("__Host-") and !(k.secure and domain.len == 0 and path == "/")) return;
        if (domain.len != 0) {
            if (!under(url.host, domain)) return; // 替别人家设的不收
            if (domain.index_of_byte('.') == null and !ascii.eql_ignore_case(url.host, domain)) return; // Domain=com
            k.host_only = ascii.eql_ignore_case(url.host, domain) and (url.ipv6 or is_ipv4(url.host));
        }
        k.domain = if (domain.len != 0) domain else url.host;
        k.path = if (path.starts_with("/")) path else default_path(url.target);
        k.until = until;
        self.keep(&k, now);
    }

    fn keep(self: *Jar, k: *const Kept, now: i64) void {
        var g = self.mu.lock();
        defer g.deinit();
        const a = self.a;
        const old = self.items.items.index_where(|x| => x.name == k.name
            and x.path == k.path
            and ascii.eql_ignore_case(x.domain, k.domain));
        const gone = if (k.until) |t| t <= now else false;
        if (gone) {
            if (old) |i| { const was = self.items.remove(i); was.free(a); }
            return;
        }
        const own = Kept{
            ..k.*, .name = mem.dupe(a, u8, k.name), .value = mem.dupe(a, u8, k.value),
            .domain = k.domain.to_lower_ascii(a), .path = mem.dupe(a, u8, k.path)
        };
        if (old) |i| { // 换了值，先后照旧
            self.items.items[i].free(a);
            self.items.items[i] = own;
            return;
        }
        if (self.items.items.len >= most_kept) { const was = self.items.remove(0); was.free(a); }
        self.items.push(a, own);
    }

    /// 写成 cookies.txt（curl、wget、yt-dlp、浏览器插件都认的那种）；关了就忘的也写上
    @also_called("save", "dump", "serialize")
    pub fn to_text(self: *Jar, a: mem.Allocator) []const u8 {
        var g = self.mu.lock();
        defer g.deinit();
        var out = List(u8).init(a);
        out.append_slice("# Netscape HTTP Cookie File\n");
        for *k in self.items.items {
            const say = |b: bool| => if (b) "TRUE" else "FALSE";
            out.print($"{if (k.http_only) "#HttpOnly_" else ""}{if (k.host_only) "" else "."}{k.domain}\t{say(!k.host_only)}\t{k.path}\t{say(k.secure)}\t{k.until ?? 0}\t{k.name}\t{k.value}\n");
        }
        return out.to_owned_slice();
    }

    /// 把 cookies.txt 里的加进来；写得不对的行跳过，给加了几个
    @also_called("from_text", "restore", "import_text")
    pub fn load(self: *Jar, text: []const u8) usize {
        const now = time.unix();
        var n: usize = 0;
        for raw in text.lines() {
            const http_only = raw.starts_with("#HttpOnly_");
            const line = if (http_only) raw["#HttpOnly_".len..] else raw;
            if (line.len == 0 or line[0] == '#') continue;
            var f: [7][]const u8 = undefined;
            var got: usize = 0;
            for x in line.trim_end("\r").split("\t") { if (got < 7) f[got] = x; got += 1; }
            if (got != 7 or f[0].len == 0 or f[5].len == 0) continue;
            const until = fmt.parse_int(i64, f[4]) catch continue;
            self.keep(&Kept{
                .name = f[5], .value = f[6], .domain = f[0].strip_prefix(".") ?? f[0],
                .host_only = !ascii.eql_ignore_case(f[1], "TRUE"), .path = f[2],
                .secure = ascii.eql_ignore_case(f[3], "TRUE"), .http_only, .until = if (until == 0) null else until
            }, now);
            n += 1;
        }
        return n;
    }
};

fn fits(k: *const Kept, url: *const Url, now: i64) bool {
    if (if (k.until) |t| t <= now else false) return false;
    const https = ascii.eql_ignore_case(url.scheme, "https") or ascii.eql_ignore_case(url.scheme, "wss");
    if (k.secure and !https and !is_local(url.host)) return false;
    if (if (k.host_only) !ascii.eql_ignore_case(url.host, k.domain) else !under(url.host, k.domain)) return false;
    const path = url.target.before("?");
    const at = if (path.len == 0) "/" else path;
    return at == k.path or (at.starts_with(k.path) and (k.path.ends_with("/") or at[k.path.len] == '/'));
}

// host 就是 domain，或者是它的子域名（IP 没有子域名）
fn under(host: []const u8, domain: []const u8) bool {
    if (ascii.eql_ignore_case(host, domain)) return true;
    if (host.len <= domain.len or is_ipv4(host)) return false;
    const cut = host.len - domain.len;
    return host[cut - 1] == '.' and ascii.eql_ignore_case(host[cut..], domain);
}

fn is_ipv4(host: []const u8) bool { return host.len != 0 and host.all(|c| => ascii.is_digit(c) or c == '.'); }

// 本机的 http 也算安全的（同浏览器）：测自己的服务时 Secure 的会话照样带
fn is_local(host: []const u8) bool {
    return ascii.eql_ignore_case(host, "localhost") or host in .{ "127.0.0.1", "::1" };
}

// 没写 Path：网址里最后一个 / 前面的
fn default_path(target: []const u8) []const u8 {
    const path = target.before("?");
    const i = path.last_index_of("/") ?? return "/";
    return if (i == 0) "/" else path[0..i];
}

// Expires 的日期，各家写法不一：照 RFC 6265 第 5.1.1 节，按词认（时:分:秒、日、月名、年），先后不管
fn cookie_date(s: []const u8) ?i64 {
    var clock: ?[3]u8 = null;
    var day: ?u8 = null;
    var month: ?u8 = null;
    var year: ?i32 = null;
    for w in s.split_any(" \t,;-/") {
        if (w.len == 0) continue;
        if (clock == null and w.contains(":")) {
            var t: [3]u8 = .{ 0, 0, 0 };
            var n: usize = 0;
            for x in w.split(":") { if (n < 3) t[n] = fmt.parse_int(u8, x) catch return null; n += 1; }
            if (n != 3) return null;
            clock = t;
        } else if (day == null and w.len <= 2 and w.all(ascii.is_digit)) day = fmt.parse_int(u8, w) catch return null
        else if (month == null and w.len >= 3 and ascii.is_alpha(w[0])) {
            const names = "janfebmaraprmayjunjulaugsepoctnovdec";
            for m in [0 as usize .. 12) {
                if (ascii.eql_ignore_case(w[0..3], names[m * 3 .. m * 3 + 3])) month = (m + 1) as u8;
            }
        } else if (year == null and w.len in [2..4] and w.all(ascii.is_digit)) {
            const y = fmt.parse_int(i32, w) catch return null;
            year = if (y < 70) y + 2000 else if (y < 100) y + 1900 else y;
        }
    }
    const t = clock ?? return null;
    const y = year ?? return null;
    const d = day ?? return null;
    if (d == 0 or d > 31 or y < 1601 or t[0] > 23 or t[1] > 59 or t[2] > 59) return null;
    return (DateTime{
        .year = y,
        .month = month ?? return null,
        .day = d,
        .hour = t[0],
        .minute = t[1],
        .second = t[2]
    }).to_unix();
}

import std.core.testing;
import .client.{parse_url};
import .local.{with_server};
import .server.{Request};

test "Jar：域名、路径、Secure、过期、替别人家设的" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var jar = Jar.init(testing.allocator());
    defer jar.deinit();
    const at = |s: []const u8| => parse_url(s) catch unreachable;
    const set = |url: []const u8, line: []const u8| => jar.take(at(url), &.{.{ .name = "Set-Cookie", .value = line }});
    const sent = |url: []const u8| => jar.header(a, at(url)) ?? "";
    set("https://shop.example.com/cart/add?x=1", "own=1");
    set("https://shop.example.com/", "all=2; Domain=.Example.com; Path=/; Secure; HttpOnly");
    set("https://shop.example.com/", "evil=3; Domain=other.com");
    set("https://shop.example.com/", "tld=4; Domain=com");
    set("https://shop.example.com/", "deep=5; Domain=a.shop.example.com");
    set("https://shop.example.com/", "=6; Path=/");
    set("https://shop.example.com/", "__Host-x=7; Secure; Path=/; Domain=example.com");
    try #expect(jar.items.items.len == 2);
    try #expect(sent("https://shop.example.com/cart/add") == "own=1; all=2"
        and sent("https://shop.example.com/cartoon") == "all=2");
    try #expect(sent("https://www.example.com/") == "all=2"
        and sent("https://badexample.com/") == ""
        and sent("http://www.example.com/") == "");
    set("https://shop.example.com/cart/", "own=new; Max-Age=60; Expires=Thu, 01 Jan 1970 00:00:00 GMT"); // Max-Age 说了算
    try #expect(sent("https://shop.example.com/cart/") == "own=new; all=2");
    set("https://shop.example.com/cart/", "own=; Max-Age=0");
    set("https://shop.example.com/", "all=x; Domain=example.com; Path=/; Expires=Wed, 21-Oct-15 07:28:00 GMT");
    try #expect(jar.items.items.len == 0);
    set("http://127.0.0.1:80/", "s=1; Secure"); // 本机的 http 也算
    try #expect(sent("http://127.0.0.1/x") == "s=1" and (jar.get(a, at("http://127.0.0.1/"), "s") ?? "") == "1");
}

test "Jar：存成 cookies.txt 再读回来一样；写坏的行跳过" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var jar = Jar.init(testing.allocator());
    defer jar.deinit();
    const text = "# Netscape HTTP Cookie File\n.example.com\tTRUE\t/\tTRUE\t4102444800\ta\tb=c d\n#HttpOnly_h.test\tFALSE\t/x\tFALSE\t0\tsid\tq\n";
    try #expect(jar.load(text ++ "# 注释\nnot a cookie\n.x.y\tTRUE\t/\tTRUE\tsoon\ta\tb\n") == 2
        and jar.to_text(a) == text);
}

test "Expires 的各种写法" {
    for s in [_][]const u8{
        "Wed, 21 Oct 2015 07:28:00 GMT", "Wednesday, 21-Oct-15 07:28:00 GMT", "Wed Oct 21 07:28:00 2015",
        "21 oct 2015, 07:28:00"
    } {
        try #expect(cookie_date(s) == 1445412480);
    }
    for s in [_][]const u8{ "", "soon", "32 Oct 2015 07:28:00", "21 Oct 2015", "21 Oct 2015 25:00:00" } {
        try #expect(cookie_date(s) == null);
    }
}

test "Client.jar：登录时重定向里给的也记着，后面的请求带上；换了主机不带；自己写了 Cookie 头的不掺" {
    const handle: Fn(*Request) !void = |req| => {
        if (req.path() == "/login") {
            try req.set_cookie(.{ .name = "sid", .value = "s 1" });
            return req.redirect("/me");
        }
        return req.respond_text(
            200, req.text($"{req.path()} {req.header("cookie") ?? "-"} {req.cookie("sid") ?? "-"}")
        );
    };
    try with_server(testing.allocator(), handle, |s| => {
        var jar = Jar.init(s.a);
        defer jar.deinit();
        var c = s.client();
        c.jar = &jar;
        const r = try c.send_form(s.url("/login"), .{ .user = "lin" });
        defer r.deinit();
        try #expect(try r.read_all(s.a) == "/me sid=s%201 s 1");
        try #expect(try c.get(s.url("/again")) == "/again sid=s%201 s 1");
        const own = try c.fetch(s.url("/own"), .{ .headers = &.{.{ .name = "Cookie", .value = "k=v" }} });
        defer own.deinit();
        try #expect(try own.read_all(s.a) == "/own k=v -");
        const other = s.url("/x").replace(s.a, "127.0.0.1", "localhost");
        try #expect(try c.get(other) == "/x - -");
        try #expect(try s.get("/x") == "/x - -"); // 没给 jar 的照旧
    });
}
