//*
基准用的数据：固定种子的伪随机（xorshift64*），每样只生成一次（生成不算进计时——第一次用到时生成，预热那一遍就做了）。
*//
import std.core.mem;
import std.core.collections.{RawList};

var state: u64 = 0x9E3779B97F4A7C15;

pub fn next() u64 {
    state ^= state >> 12;
    state ^= state << 25;
    state ^= state >> 27;
    return state *% 0x2545F4914F6CDD1D;
}

pub fn alloc() mem.Allocator {
    return mem.c_allocator();
}

var noise_cache: ?[]u8 = null;

// 1 MiB 的随机字节（哈希用）
pub fn noise() []const u8 {
    if (noise_cache) |b| return b;
    const b = mem.alloc(alloc(), u8, 1 << 20);
    var i: usize = 0;
    while (i < b.len) : (i += 8) {
        const v = next();
        for k in [0..8) { b[i + k] = #trunc(u8, v >> (k * 8) as u6); }
    }
    noise_cache = b;
    return b;
}

const words = [_][]const u8{ "the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "basalt", "compiler", "register", "allocation", "value", "number", "error=42", "id:1234", "user@example.com", "2026-12-19" };

var text_cache: ?[]u8 = null;

// 约 1 MiB 的文本：单词、数字、邮箱、日期，空格和换行隔开（压缩、正则用）
pub fn text() []const u8 {
    if (text_cache) |t| return t;
    var out = RawList(u8){};
    var n: usize = 0;
    while (out.items.len < (1 << 20)) {
        out.append_slice(alloc(), words[(next() % words.len) as usize]);
        n += 1;
        out.append_slice(alloc(), if (n % 12 == 0) "\n" else " ");
    }
    const t = out.to_owned_slice(alloc());
    text_cache = t;
    return t;
}
