//*
像素图（std.image，2027-01-01 自己定的；docs/std.md 第 6 节）：命令行小工具画张图、出缩略图、拼图、比截图用的。
一个像素四个字节 r、g、b、a（不预乘），一行挨一行；读写 PNG 在 png.bsl。别的格式、显卡上画在界面库里。

    var img = image.Image.init(a, 320, 200);                 // 全透明的
    img.fill(.{ 255, 255, 255, 255 });
    img.rect(20, 30, 100, 50, .{ 200, 40, 40, 255 });
    try io.write_file(fs, "a.png", try image.png.encode(a, &img, .{}));

    const photo = try image.png.decode(a, try io.read_file(fs, a, "photo.png"), .{});
    const small = photo.scaled(a, 200, 200 * photo.height / photo.width);
*//

import std.core.mem;

pub import .png;

/// r、g、b、a 各 0～255；a 是 0 全透明、255 不透明，颜色没有乘过 a
@also_called("Rgba", "Color", "Rgba8")
pub const Pixel = [4]u8;

@also_called("Bitmap", "Picture", "RgbaImage", "ImageBuffer", "Canvas")
pub const Image = struct {
    a: mem.Allocator,
    width: u32,
    height: u32,
    pixels: []Pixel, // 第 y 行第 x 个是 pixels[y * width + x]

    /// 全透明的一张
    @also_called("new", "create", "blank")
    pub fn init(a: mem.Allocator, width: u32, height: u32) Image {
        const pixels = mem.alloc(a, Pixel, width as usize * height as usize);
        for *p in pixels { p.* = .{ 0, 0, 0, 0 }; }
        return .{ .a, .width, .height, .pixels };
    }

    pub fn deinit(self: *const Image) void { mem.free(self.a, self.pixels); }

    /// 第 y 行
    pub fn row(self: *const Image, y: usize) []Pixel {
        return self.pixels[y * self.width as usize ..][0 .. self.width as usize];
    }

    /// (x, y) 的像素；出了图是全透明
    @also_called("get", "get_pixel", "pixel", "pixel_at")
    pub fn at(self: *const Image, x: usize, y: usize) Pixel {
        return if (x < self.width as usize and y < self.height as usize) self.pixels[y * self.width as usize + x]
            else .{ 0, 0, 0, 0 };
    }

    /// 改 (x, y) 的像素；出了图的不管
    @also_called("put", "set_pixel", "put_pixel")
    pub fn set(self: *const Image, x: usize, y: usize, p: Pixel) void {
        if (x < self.width as usize and y < self.height as usize) self.pixels[y * self.width as usize + x] = p;
    }

    @also_called("clear")
    pub fn fill(self: *const Image, p: Pixel) void { for *x in self.pixels { x.* = p; } }

    /// 涂满一块：左上角在 (x, y)，出了图的那部分不管；p 有透明度的叠上去
    @also_called("fill_rect", "draw_rect", "rectangle")
    pub fn rect(self: *const Image, x: i32, y: i32, w: u32, h: u32, p: Pixel) void {
        const on = self.clip(x, y, w, h) ?? return;
        for j in [on[1]..on[3]) { for *d in self.row(j)[on[0]..on[2]] { d.* = over(d.*, p); } }
    }

    /// 把另一张叠上来，左上角放在 (x, y)（可以是负的）：照透明度盖
    @also_called("blit", "paste", "overlay", "composite", "draw_image")
    pub fn draw(self: *const Image, other: *const Image, x: i32, y: i32) void {
        const on = self.clip(x, y, other.width, other.height) ?? return;
        for j in [on[1]..on[3]) {
            const from = other.row((j as i64 - y as i64) as usize)[(on[0] as i64 - x as i64) as usize ..];
            for *d, s in self.row(j)[on[0]..on[2]], from[0 .. on[2] - on[0]] { d.* = over(d.*, s); }
        }
    }

    // 一块落在图里的部分：左、上、右、下（不含）；整个在外面是 null
    fn clip(self: *const Image, x: i32, y: i32, w: u32, h: u32) ?[4]usize {
        const left = #max(x as i64, 0);
        const top = #max(y as i64, 0);
        const right = #min(x as i64 + w as i64, self.width as i64);
        const low = #min(y as i64 + h as i64, self.height as i64);
        return if (left < right and top < low) .{ left as usize, top as usize, right as usize, low as usize } else null;
    }

    /// 抠一块出来（从 a 分配新的一张）；出了图的那部分是透明的
    @also_called("sub_image", "cut", "region")
    pub fn crop(self: *const Image, a: mem.Allocator, x: i32, y: i32, w: u32, h: u32) Image {
        const out = Image.init(a, w, h);
        for j in [0 .. h as usize) {
            const from = j as i64 + y as i64;
            if (from < 0 or from >= self.height as i64) continue;
            for *d, i in out.row(j), [0..) {
                const at = i as i64 + x as i64;
                if (at >= 0 and at < self.width as i64) d.* = self.row(from as usize)[at as usize];
            }
        }
        return out;
    }

    /// 缩放成 w × h（新的一张）：缩小时每个像素把盖住的那一片都平均进去，不会有锯齿；放大是线性的
    @also_called("resize", "resized", "scale", "thumbnail", "resample")
    pub fn scaled(self: *const Image, a: mem.Allocator, w: u32, h: u32) Image {
        const out = Image.init(a, w, h);
        if (w == 0 or h == 0 or self.pixels.len == 0) return out;
        const Sum = #Vector(4, f32);
        const wide = mem.alloc(a, Sum, w as usize * self.height as usize); // 先横着缩，再竖着缩；颜色乘着透明度算
        defer mem.free(a, wide);
        const across = Share.all(a, self.width as usize, w as usize);
        defer across.deinit(a);
        const down = Share.all(a, self.height as usize, h as usize);
        defer down.deinit(a);
        const line = mem.alloc(a, Sum, self.width as usize);
        defer mem.free(a, line);
        for y in [0 .. self.height as usize) {
            for *l, p in line, self.row(y) {
                const k = p[3] as f32 / 255;
                l.* = .{ p[0] as f32 * k, p[1] as f32 * k, p[2] as f32 * k, p[3] as f32 };
            }
            for *d, s in wide[y * w as usize ..][0 .. w as usize], across.spans {
                var sum: Sum = #splat(0);
                for l, k in line[s.from..][0..s.n], across.parts[s.at..][0..s.n] { sum += l * #splat(Sum, k); }
                d.* = sum;
            }
        }
        for y in [0 .. h as usize) {
            const s = down.spans[y];
            for *d, x in out.row(y), [0..) {
                var sum: Sum = #splat(0);
                for k, j in down.parts[s.at..][0..s.n], [0..) {
                    sum += wide[(s.from + j) * w as usize + x] * #splat(Sum, k);
                }
                const k = if (sum[3] > 0) 255 / sum[3] else 0;
                for i in comptime [0 as usize .. 3) { d.*[i] = (sum[i] * k + 0.5).clamp(0, 255) as u8; }
                d.*[3] = (sum[3] + 0.5).clamp(0, 255) as u8;
            }
        }
        return out;
    }

    /// 顺时针转 quarters 个九十度（负的是逆时针）：照片按 EXIF 的方向摆正
    @also_called("rotate", "rotated", "rotate90")
    pub fn turned(self: *const Image, a: mem.Allocator, quarters: i32) Image {
        const q = quarters.wrap(4);
        const lying = q % 2 == 1;
        const out = Image.init(a, if (lying) self.height else self.width, if (lying) self.width else self.height);
        const w = self.width as usize;
        const h = self.height as usize;
        for y in [0..h) {
            for p, x in self.row(y), [0..) {
                const to: [2]usize = switch (q) {
                    0 => .{ x, y }, 1 => .{ h - 1 - y, x }, 2 => .{ w - 1 - x, h - 1 - y }, else => .{ y, w - 1 - x }
                };
                out.pixels[to[1] * out.width as usize + to[0]] = p;
            }
        }
        return out;
    }

    /// 左右翻（就地）
    @also_called("flip_horizontal", "flip_x", "mirror", "hflip")
    pub fn mirror(self: *const Image) void { for y in [0 .. self.height as usize) { self.row(y).reverse(); } }

    /// 上下翻（就地）：OpenGL 读出来的那种
    @also_called("flip_vertical", "flip_y", "vflip", "flip")
    pub fn upend(self: *const Image) void {
        for y in [0 .. self.height as usize / 2) {
            for *p, *q in self.row(y), self.row(self.height as usize - 1 - y) { .{ p.*, q.* } = .{ q.*, p.* }; }
        }
    }
};

/// 把 top 盖在 under 上面（都没有预乘）：平常的“后画的盖住先画的”
@also_called("blend", "alpha_blend", "source_over")
pub fn over(under: Pixel, top: Pixel) Pixel {
    if (top[3] == 255) return top;
    if (top[3] == 0) return under;
    const t = top[3] as u32;
    const u = under[3] as u32 * (255 - t); // 底下那层还剩多少，乘着 255
    const all = t * 255 + u;
    var out: Pixel = undefined;
    for i in comptime [0 as usize .. 3) {
        out[i] = ((top[i] as u32 * t * 255 + under[i] as u32 * u + all / 2) / all) as u8;
    }
    out[3] = ((all + 127) / 255) as u8;
    return out;
}

// 缩放时每个新像素从哪几个旧的来、各占几成：三角形的窗，缩小时跟着放宽
const Share = struct {
    spans: []Span,
    parts: []f32,

    const Span = struct { from: usize, n: usize, at: usize };

    fn all(a: mem.Allocator, old: usize, new: usize) Share {
        const step = old as f64 / new as f64;
        const reach = #max(step, 1);
        const most = #ceil(reach) as usize * 2 + 1;
        const spans = mem.alloc(a, Span, new);
        const parts = mem.alloc(a, f32, new * most);
        for *s, i in spans, [0..) {
            const mid = (i as f64 + 0.5) * step;
            const from = #max(mid - reach + 0.5, 0) as usize;
            const to = #min((mid + reach + 0.5) as usize, old);
            s.* = .{ .from, .n = to - from, .at = i * most };
            var sum: f64 = 0;
            for *p, k in parts[s.at..][0..s.n], [0..) {
                const w = #max(1 - #abs((from + k) as f64 + 0.5 - mid) / reach, 0);
                p.* = w as f32;
                sum += w;
            }
            for *p in parts[s.at..][0..s.n] { p.* /= sum as f32; }
        }
        return .{ .spans, .parts };
    }

    fn deinit(self: *const Share, a: mem.Allocator) void {
        mem.free(a, self.spans);
        mem.free(a, self.parts);
    }
};

// ---------------------------------------------------------------- 测试

import std.core.testing;

test "涂一块、叠一张：出了图的不管，半透明的照比例混" {
    const a = testing.allocator();
    const img = Image.init(a, 4, 3);
    defer img.deinit();
    img.fill(.{ 0, 0, 0, 255 });
    img.rect(-1, 1, 3, 9, .{ 200, 100, 0, 128 });
    try #expect(img.at(0, 0) == Pixel{ 0, 0, 0, 255 }
        and img.at(1, 2) == Pixel{ 100, 50, 0, 255 }
        and img.at(2, 1) == Pixel{ 0, 0, 0, 255 });
    const dot = Image.init(a, 2, 2);
    defer dot.deinit();
    dot.fill(.{ 9, 9, 9, 255 });
    img.draw(&dot, 3, -1);
    try #expect(img.at(3, 0) == Pixel{ 9, 9, 9, 255 }
        and img.at(3, 1) == Pixel{ 0, 0, 0, 255 }
        and img.at(99, 99) == Pixel{ 0, 0, 0, 0 });
    try #expect(over(.{ 10, 20, 30, 0 }, .{ 1, 2, 3, 77 }) == Pixel{ 1, 2, 3, 77 }); // 底下没有东西：就是上面那个
}

test "裁、转、翻" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const img = Image.init(a, 3, 2);
    for *p, i in img.pixels, [0..) { p.* = .{ i as u8, 0, 0, 255 }; }
    const red: Fn(*const Image) []const u8 = |x| => {
        const out = mem.alloc(a, u8, x.pixels.len);
        for *o, p in out, x.pixels { o.* = p[0]; }
        return out;
    };
    const right = img.turned(a, 1);
    try #expect(right.width == 2 and right.height == 3 and red(&right) == &[_]u8{ 3, 0, 4, 1, 5, 2 });
    const same = img.turned(a, -3);
    try #expect(red(&same) == red(&right));
    const back = right.turned(a, 1).turned(a, 2);
    try #expect(red(&back) == red(&img));
    const cut = img.crop(a, 2, -1, 2, 2);
    try #expect(cut.at(0, 1) == Pixel{ 2, 0, 0, 255 } and cut.at(0, 0) == Pixel{ 0, 0, 0, 0 } and cut.at(1, 1)[3] == 0);
    img.mirror();
    img.upend();
    try #expect(red(&img) == &[_]u8{ 5, 4, 3, 2, 1, 0 });
}

test "缩放：一色的还是一色；缩一半是平均；透明的不把颜色带进来" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const flat = Image.init(a, 7, 5);
    flat.fill(.{ 12, 200, 77, 255 });
    for s in [_][2]u32{ .{ 1, 1 }, .{ 3, 9 }, .{ 20, 2 } } {
        for p in flat.scaled(a, s[0], s[1]).pixels { try #expect(p == Pixel{ 12, 200, 77, 255 }); }
    }
    const half = Image.init(a, 2, 1);
    half.set(0, 0, .{ 255, 0, 0, 255 });
    half.set(1, 0, .{ 0, 255, 0, 0 }); // 全透明的绿：缩到一起不该发绿
    const one = half.scaled(a, 1, 1).at(0, 0);
    try #expect(one[0] == 255 and one[1] == 0 and one[3] in .{ 127, 128 });
}
