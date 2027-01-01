//*
PNG 的读写（照 W3C 的 PNG 规范第三版自己写的）。读：全部颜色类型和位深（1、2、4、8、16 位的灰度，真彩，调色板，
带透明的），隔行的（Adam7）也行，出来都是 8 位的 RGBA（16 位的取高字节）；校验和、尺寸都查，坏文件是错误不是崩。
写：自己挑最小的存法——颜色不到 257 种的用调色板（按几种颜色用 1、2、4、8 位），全不透明的不存透明度，每行挑压得最小的滤法。
不管的：伽马和色彩配置（照 sRGB 看待）、动图（APNG 给第一帧）。
*//

import std.io;
import std.core.mem;
import std.core.hash.{crc32, crc32_update};
import std.core.collections.{HashMap, List};
import std.core.num;
import std.compress;
import std.thread.tasks.{Pool};
import .index.{Image, Pixel};

pub const DecodeOptions = struct {
    max_pixels: u64 = 1 << 28, // 比这还大的不读（error.too_big）：几十字节的文件能自称十万乘十万
};

pub const EncodeOptions = struct {
    level: u8 = 6, // 压缩：0 不压～9 最慢最小
    pool: ?*Pool = null, // 大图分段并行压
};

const magic = "\x89PNG\r\n\x1a\n";
const Color = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

const Head = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: Color,
    interlaced: bool,

    fn channels(self: Head) usize {
        return switch (self.color) { .gray, .palette => 1, .gray_alpha => 2, .rgb => 3, .rgba => 4 };
    }

    // 一行 w 个像素占几个字节（不算滤法那个）
    fn stride(self: Head, w: usize) usize { return (w * self.channels() * self.depth as usize + 7) / 8; }
};

/// 宽、高：只看文件头（不是 PNG 的是 null）。列目录、排版时用，不解整张
@also_called("dimensions", "info", "read_header")
pub fn size(bytes: []const u8) ?[2]u32 {
    if (bytes.len < 24 or !bytes.starts_with(magic) or bytes[12..16] != "IHDR") return null;
    return .{ mem.read(u32, bytes[16..], .big), mem.read(u32, bytes[20..], .big) };
}

/// 解一张（像素从 a 分配，用完 deinit）
@also_called("read", "load", "parse", "from_bytes")
pub fn decode(a: mem.Allocator, bytes: []const u8, o: DecodeOptions = .{}) !Image {
    if (!bytes.starts_with(magic)) return error.not_png;
    var r = io.BytesReader.init(bytes[magic.len..]);
    var head: ?Head = null;
    var palette: [256]Pixel = #splat(Pixel{ 0, 0, 0, 255 });
    var colors: usize = 0;
    var clear: ?[3]u16 = null; // 灰度、真彩里指定当透明的那一种颜色
    var data = List(u8).init(a);
    defer data.deinit();
    while (true) {
        const len = r.int(u32, .big) catch break; // 没有 IEND、后面断了的：数据够就行
        const kind = r.take(4) catch break;
        const body = r.take(len as usize) catch return error.truncated;
        const sum = r.int(u32, .big) catch return error.truncated;
        const needed = kind[0] & 0x20 == 0; // 大写开头的是看图离不开的
        if (needed and sum != crc32_update(crc32(kind), body)) return error.bad_checksum;
        switch (kind) {
            "IHDR" => head = try read_head(body, o),
            "PLTE" => {
                if (body.len % 3 != 0 or body.len > 768) return error.bad_png;
                colors = body.len / 3;
                for *p, i in palette[0..colors], [0..) {
                    p.* = .{ body[i * 3], body[i * 3 + 1], body[i * 3 + 2], 255 };
                }
            },
            "tRNS" => {
                const h = head ?? return error.bad_png;
                switch (h.color) {
                    .palette => for *p, x in palette[0..#min(body.len, 256)], body[0..#min(body.len, 256)] {
                        p.*[3] = x;
                    },
                    .gray => if (body.len >= 2) { clear = .{ mem.read(u16, body, .big), 0, 0 }; },
                    .rgb => if (body.len >= 6) { clear = mem.read([3]u16, body, .big); },
                    else => {}
                }
            },
            "IDAT" => data.append_slice(body),
            "IEND" => break,
            else => if (needed) return error.unsupported // 不认识又离不开的
        }
    }
    const h = head ?? return error.bad_png;
    if (h.color == .palette and colors == 0) return error.bad_png;
    const img = Image.init(a, h.width, h.height);
    errdefer img.deinit();
    var z = compress.Decompressor.from_bytes(a, data.items, .zlib);
    defer z.deinit();
    const from = Rows{ .h, .palette = &palette, .clear };
    if (!h.interlaced) {
        try from.pass(a, &z, &img, .{ 0, 0, 1, 1 });
    } else for p in adam7 { try from.pass(a, &z, &img, p); }
    return img;
}

fn read_head(b: []const u8, o: DecodeOptions) !Head {
    if (b.len != 13) return error.bad_png;
    const color: Color = switch (b[9]) {
        0 => .gray,
        2 => .rgb,
        3 => .palette,
        4 => .gray_alpha,
        6 => .rgba,
        else => return error.bad_png
    };
    const h = Head{
        .width = mem.read(u32, b, .big), .height = mem.read(u32, b[4..], .big), .depth = b[8], .color,
        .interlaced = b[12] == 1
    };
    const fine = switch (color) {
        .gray => h.depth in .{ 1, 2, 4, 8, 16 }, .palette => h.depth in .{ 1, 2, 4, 8 }, else => h.depth in .{ 8, 16 }
    };
    if (!fine or b[10] != 0 or b[11] != 0 or b[12] > 1 or h.width == 0 or h.height == 0) return error.bad_png;
    if (h.width as u64 * h.height as u64 > o.max_pixels) return error.too_big;
    return h;
}

// 隔行的七遍：从哪一列、哪一行起，隔几列、几行
const adam7 = [7][4]usize{
    .{ 0, 0, 8, 8 },
    .{ 4, 0, 8, 8 },
    .{ 0, 4, 4, 8 },
    .{ 2, 0, 4, 4 },
    .{ 0, 2, 2, 4 },
    .{ 1, 0, 2, 2 },
    .{ 0, 1, 1, 2 }
};

const Rows = struct {
    h: Head,
    palette: *const [256]Pixel,
    clear: ?[3]u16,

    // 一遍：一行行解出来、去掉滤法、换成 RGBA 放到该在的地方
    fn pass(self: *const Rows, a: mem.Allocator, z: *compress.Decompressor, img: *const Image, p: [4]usize) !void {
        const w = (self.h.width as usize + p[2] - 1 - #min(p[0], self.h.width as usize + p[2] - 1)) / p[2];
        const rows = (self.h.height as usize + p[3] - 1 - #min(p[1], self.h.height as usize + p[3] - 1)) / p[3];
        if (w == 0 or rows == 0) return;
        const n = self.h.stride(w);
        const unit = #max(self.h.channels() * self.h.depth as usize / 8, 1); // 左边那个像素隔几个字节
        const buf = mem.alloc(a, u8, 2 * (n + 1));
        defer mem.free(a, buf);
        for *b in buf { b.* = 0; }
        var now = buf[0 .. n + 1];
        var before = buf[n + 1 ..];
        for y in [0..rows) {
            z.reader().read_exact(now) catch |e| return if (e == error.end_of_stream) error.truncated
                else error.bad_png;
            try unfilter(now[0], now[1..], before[1..], unit);
            const line = img.row(p[1] + y * p[3]);
            if (p[2] == 1) self.expand(now[1..], line) else {
                for x in [0..w) { line[p[0] + x * p[2]] = self.one(now[1..], x); }
            }
            .{ now, before } = .{ before, now };
        }
    }

    // 一行里第 x 个
    fn one(self: *const Rows, b: []const u8, x: usize) Pixel {
        const d = self.h.depth;
        if (d < 8) {
            const bit = x * d as usize;
            const v = b[bit / 8] >> ((8 - d as usize - bit % 8) as u3) & ((1 as u32 << d as u5) - 1) as u8;
            if (self.h.color == .palette) return self.palette.*[v as usize];
            const g = (v as u32 * 255 / ((1 as u32 << d as u5) - 1)) as u8;
            return .{ g, g, g, if (self.clear) |c| (if (c[0] == v as u16) 0 else 255) else 255 };
        }
        const wide: usize = d as usize / 8; // 16 位的取高字节
        const at = b[x * self.h.channels() * wide ..];
        switch (self.h.color) {
            .palette => return self.palette.*[at[0] as usize],
            .gray => return .{ at[0], at[0], at[0], self.seen(at, 1) },
            .gray_alpha => return .{ at[0], at[0], at[0], at[wide] },
            .rgb => return .{ at[0], at[wide], at[2 * wide], self.seen(at, 3) },
            .rgba => return .{ at[0], at[wide], at[2 * wide], at[3 * wide] }
        }
    }

    // 是不是指定当透明的那种颜色：按原来的位深比
    fn seen(self: *const Rows, at: []const u8, n: usize) u8 {
        const c = self.clear ?? return 255;
        for i in [0..n) {
            const v = if (self.h.depth == 16) mem.read(u16, at[2 * i ..], .big) else at[i] as u16;
            if (v != c[i]) return 255;
        }
        return 0;
    }

    fn expand(self: *const Rows, b: []const u8, line: []Pixel) void {
        if (self.h.depth == 8 and self.h.color == .rgba) return mem.copy(mem.as_bytes(line), b);
        if (self.h.depth == 8 and self.h.color == .rgb and self.clear == null) {
            for *p, x in line, [0..) { p.* = .{ b[3 * x], b[3 * x + 1], b[3 * x + 2], 255 }; }
            return;
        }
        for *p, x in line, [0..) { p.* = self.one(b, x); }
    }
};

@inline(.always)
fn paeth(a: i32, b: i32, c: i32) u8 { // 左、上、左上里离 a + b - c 最近的
    const pa = #abs(b - c);
    const pb = #abs(a - c);
    const pc = #abs(a + b - 2 * c);
    return (if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c) as u8;
}

fn unfilter(kind: u8, line: []u8, up: []const u8, unit: usize) !void {
    switch (kind) {
        0 => {},
        1 => for i in [unit..line.len) { line[i] +%= line[i - unit]; },
        2 => for *x, u in line, up { x.* +%= u; },
        3 => for *x, i in line, [0..) {
            const left = if (i >= unit) line[i - unit] as u32 else 0;
            x.* +%= ((left + up[i] as u32) / 2) as u8;
        },
        4 => for *x, i in line, [0..) {
            x.* +%= if (i < unit) up[i] else paeth(line[i - unit] as i32, up[i] as i32, up[i - unit] as i32);
        },
        else => return error.bad_png
    }
}

// ---------------------------------------------------------------- 写

/// 编成一个 PNG 文件的字节（从 a 分配）
@also_called("write", "save", "to_bytes")
pub fn encode(a: mem.Allocator, img: *const Image, o: EncodeOptions = .{}) ![]u8 {
    if (img.width == 0 or img.height == 0) return error.empty_image;
    var kinds: HashMap(Pixel, u8) = .{}; // 有几种颜色：257 种以上就不数了
    defer kinds.deinit(a);
    var order = List(Pixel).init(a);
    defer order.deinit();
    var few = true;
    var solid = true;
    var last: ?Pixel = null;
    for p in img.pixels {
        if (last) |l| if (l == p) continue;
        last = p;
        solid = solid and p[3] == 255;
        if (!few) { if (!solid) break; continue; }
        if (kinds.contains(p)) continue;
        if (order.items.len == 256) { few = false; continue; }
        kinds.put(a, p, order.items.len as u8);
        order.push(p);
    }
    const n = order.items.len;
    const h = Head{
        .width = img.width, .height = img.height, .interlaced = false,
        .color = if (few) .palette else if (solid) .rgb else .rgba,
        .depth = if (!few or n > 16) 8 else if (n > 4) 4 else if (n > 2) 2 else 1
    };
    var out = List(u8).init(a);
    errdefer out.deinit();
    out.append_slice(magic);
    var b: [13]u8 = undefined;
    mem.write(u32, b[0..], h.width, .big);
    mem.write(u32, b[4..], h.height, .big);
    mem.copy(b[8..], &.{ h.depth, h.color as u8, 0, 0, 0 });
    chunk(&out, "IHDR", &b);
    if (few) {
        var rgb: [768]u8 = undefined;
        var alpha: [256]u8 = undefined;
        for p, i in order.items, [0..) {
            mem.copy(rgb[3 * i ..][0..3], p[0..3]);
            alpha[i] = p[3];
        }
        chunk(&out, "PLTE", rgb[0 .. 3 * n]);
        if (!solid) chunk(&out, "tRNS", alpha[0..n]);
    }
    const raw = try lines(a, img, h, &kinds);
    defer mem.free(a, raw);
    const small = try compress.compress(a, raw, .{ .container = .zlib, .level = o.level, .pool = o.pool });
    defer mem.free(a, small);
    chunk(&out, "IDAT", small);
    chunk(&out, "IEND", "");
    return out.to_owned_slice();
}

fn chunk(out: *List(u8), kind: []const u8, body: []const u8) void {
    out.append_int(u32, body.len as u32, .big);
    out.append_slice(kind);
    out.append_slice(body);
    out.append_int(u32, crc32_update(crc32(kind), body), .big);
}

// 一行减掉预测的值：每种各是一个循环，编译器才能一次算一排
fn filter(kind: usize, noalias to: []u8, noalias now: []const u8, noalias up: []const u8, unit: usize) void {
    switch (kind) {
        0 => mem.copy(to, now),
        2 => for *d, x, u in to, now, up { d.* = x -% u; },
        else => {
            for *d, x, u in to[0..unit], now[0..unit], up[0..unit] { // 左边没有像素的那几个
                d.* = x -% switch (kind) { 1 => 0 as u8, 3 => u / 2, else => u };
            }
            const d = to[unit..];
            const x = now[unit..];
            const left = now[0 .. now.len - unit];
            const u = up[unit..];
            const corner = up[0 .. up.len - unit];
            switch (kind) {
                1 => for *o, v, l in d, x, left { o.* = v -% l; },
                3 => for *o, v, l, t in d, x, left, u { o.* = v -% ((l as u16 + t as u16) / 2) as u8; },
                else => for *o, v, l, t, c in d, x, left, u, corner { o.* = v -% paeth(l as i32, t as i32, c as i32); }
            }
        }
    }
}

// 每行前面一个字节是滤法；真彩的五种都试，留绝对值之和最小的（libpng 的老办法，多半就是压出来最小的）
fn lines(a: mem.Allocator, img: *const Image, h: Head, kinds: *const HashMap(Pixel, u8)) ![]u8 {
    const w = h.width as usize;
    const n = h.stride(w);
    const out = mem.alloc(a, u8, (n + 1) * h.height as usize);
    errdefer mem.free(a, out);
    if (h.color == .palette) {
        for *x in out { x.* = 0; }
        var last = img.pixels[0];
        var index = kinds.get(last).!;
        for y in [0 .. h.height as usize) {
            const line = out[y * (n + 1) + 1 ..][0..n];
            for p, x in img.row(y), [0..) {
                if (p != last) { last = p; index = kinds.get(p).!; }
                const bit = x * h.depth as usize;
                line[bit / 8] |= index << ((8 - h.depth as usize - bit % 8) as u3);
            }
        }
        return out;
    }
    const unit = h.channels();
    const work = mem.alloc(a, u8, 7 * n);
    defer mem.free(a, work);
    for *x in work { x.* = 0; }
    var now = work[0..n];
    var up = work[n .. 2 * n];
    for y in [0 .. h.height as usize) {
        if (unit == 4) mem.copy(now, mem.as_bytes(img.row(y)))
        else for p, x in img.row(y), [0..) { mem.copy(now[3 * x ..][0..3], p[0..3]); }
        var best: usize = 0;
        var least: u32 = num.max_of(u32);
        for kind in [0 as usize .. 5) {
            const to = work[(2 + kind) * n ..][0..n];
            filter(kind, to, now, up, unit);
            var sum: u32 = 0; // 一行最多 2^31 / 128 个字节，装得下
            for d in to { sum += #abs(#bit_cast(i8, d) as i32) as u32; }
            if (sum < least) { least = sum; best = kind; }
        }
        out[y * (n + 1)] = best as u8;
        mem.copy(out[y * (n + 1) + 1 ..][0..n], work[(2 + best) * n ..][0..n]);
        .{ now, up } = .{ up, now };
    }
    return out;
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import std.core.random.{Random};

fn noisy(a: mem.Allocator, w: u32, h: u32, seed: u64, colors: u32, clear: bool) Image {
    var r = Random.init(seed);
    const img = Image.init(a, w, h);
    var some: [300]Pixel = undefined;
    for *p in &some {
        p.* = .{ r.below(256) as u8, r.below(256) as u8, r.below(256) as u8, if (clear) r.below(256) as u8 else 255 };
    }
    for *p, i in img.pixels, [0..) {
        p.* = if (colors != 0) some[r.range(usize, 0, colors as usize)]
            else .{
                (i % w as usize) as u8 *% 3, (i / w as usize) as u8 *% 2, r.below(16) as u8,
                if (clear) r.below(256) as u8 else 255
            };
    }
    return img;
}

test "写了读回来一样：各种大小、颜色几种、有没有透明；颜色少的用调色板" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    for w in [_]u32{ 1, 2, 3, 7, 8, 9, 33 } {
        for colors in [_]u32{ 1, 2, 3, 5, 17, 250, 0 } {
            for clear in [_]bool{ false, true } {
                const img = noisy(a, w, 41, w as u64 * 31 + colors as u64, colors, clear);
                const bytes = try encode(a, &img, .{ .level = 3 });
                const back = try decode(a, bytes, .{});
                try #expect(back.width == w
                    and back.height == 41
                    and mem.as_bytes(back.pixels) == mem.as_bytes(img.pixels));
                try #expect(size(bytes).! == [_]u32{ w, 41 });
                if (colors != 0) try #expect(bytes.contains("PLTE"));
            }
        }
    }
}

test "坏的文件是错误不是崩：改掉一个字节、切短、自称特别大" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const img = noisy(a, 40, 30, 5, 0, true);
    const good = try encode(a, &img, .{});
    try #expect_error(error.not_png, decode(a, "GIF89a", .{}));
    try #expect_error(error.too_big, decode(a, good, .{ .max_pixels = 1000 }));
    var r = Random.init(8);
    for _ in [0..400) {
        const bad = mem.dupe(a, u8, good);
        bad[r.range(usize, 8, bad.len)] ^= (1 as u32 << r.below(8) as u5) as u8;
        const got = decode(a, bad[0..r.range(usize, 8, bad.len + 1)], .{}) catch continue;
        got.deinit();
    }
    const cut = decode(a, good[0 .. good.len / 2], .{});
    try #expect_error(error.truncated, cut);
}
