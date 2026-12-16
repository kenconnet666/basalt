// rapidhash V3，普通乘法混合模式。参考 https://github.com/Nicoshev/rapidhash
// 1ae7842f59f25929a338e5a76e3fa350673e48e1，基于 Wang Yi 的 wyhash。上游许可如下。
// Copyright 2025 Nicolas De Carli
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import std.core.mem;

const secret = [8]u64{
    0x2d358dccaa6c78a5, 0x8bb84b93962eacc9, 0x4b33a62ed433d4a3, 0x4d5a2da51de1aa47,
    0xa0761d6478bd642f, 0xe7037ed1a0b428db, 0x90ed1765281c388c, 0xaaaaaaaaaaaaaaaa,
};

@inline(.always)
fn mix(a: u64, b: u64) u64 {
    const product = (a as u128) * (b as u128);
    return #trunc(u64, product) ^ #trunc(u64, product >> 64);
}

@inline(.always)
fn lane(data: [*]const u8, key: u64, state: u64) u64 {
    return mix(mem.read(u64, data, .little) ^ key, mem.read(u64, data + 8, .little) ^ state);
}

// 非密码学哈希，显式种子。短键只取首尾，长键每轮并行混合七对 64 位字。
pub fn rapidhash(data: []const u8, seed: u64) u64 {
    var state = seed ^ mix(seed ^ secret[2], secret[1]);
    var n = data.len;
    var a: u64 = 0;
    var b: u64 = 0;
    if (n <= 16) {
        if (n >= 8) {
            state ^= n;
            a = mem.read(u64, data.ptr, .little);
            b = mem.read(u64, data.ptr + (n - 8), .little);
        } else if (n >= 4) {
            state ^= n;
            a = mem.read(u32, data.ptr, .little);
            b = mem.read(u32, data.ptr + (n - 4), .little);
        } else if (n != 0) {
            a = ((data[0] as u64) << 45) | data[n - 1];
            b = data[n >> 1];
        }
    } else {
        var cursor = data.ptr;
        if (n > 112) {
            var lanes: [7]u64 = .{ state, state, state, state, state, state, state };
            while (n > 112) {
                for i in [0..7) { lanes[i] = lane(cursor + i * 16, secret[i], lanes[i]); }
                cursor = cursor + 112;
                n -= 112;
            }
            state = lanes[0] ^ lanes[1] ^ lanes[2] ^ lanes[3] ^ lanes[4] ^ lanes[5] ^ lanes[6];
        }
        const tail_keys = [6]u64{ secret[2], secret[2], secret[1], secret[1], secret[2], secret[1] };
        for i in [0..6) {
            if (n > (i + 1) * 16) state = lane(cursor + i * 16, tail_keys[i], state);
        }
        // 最后 16 字节可能跨越上一整块，必须相对原始输入的末尾取，n 仍为本轮余长。
        const end = cursor + n;
        a = mem.read(u64, end - 16, .little) ^ n;
        b = mem.read(u64, end - 8, .little);
    }
    const product = ((a ^ secret[1]) as u128) * ((b ^ state) as u128);
    return mix(#trunc(u64, product) ^ secret[7], #trunc(u64, product >> 64) ^ secret[1] ^ n);
}

// #hash 对字节串和很宽的整数调用同一入口。种子按进程选择，测试运行器固定它。
extern var bs_hash_seed: u64;

export fn bs_hash_bytes(p: [*]const u8, n: usize) u64 {
    return rapidhash(p[0..n], bs_hash_seed);
}

const step: u64 = 0x9e3779b97f4a7c15;

fn fill(data: []u8) void {
    for *b, i in data, [0..) { b.* = #trunc(u8, (i * 131 + 17) ^ (i >> 3)); }
}

fn long_sample() u64 {
    var data: [230]u8 = undefined;
    fill(&data);
    return rapidhash(data[5..230], step *% 29);
}

test "rapidhash V3：短键、长块余数、不同种子和非对齐输入" {
    // 用上面标注的上游版本 rapidhash_withSeed 生成，包含每个分支边界。
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 48, 49, 64, 65, 80, 81, 96, 97, 111, 112, 113, 127, 128, 223, 224, 225, 337, 4096 };
    const expected = [_]u64{
        0x0338dc4be2cecdae, 0x3df8cbfc73add0c1, 0xf76ac83a613a6e8e, 0x3ff2458642d0ee01,
        0xc2261f9153a0a5d5, 0xabb66d31f73dfdb5, 0x39928b1de5f0a98d, 0x913b287f9590718f,
        0x533c6129a1d401f3, 0x79c4c89ee319ae81, 0x760f77da10782c99, 0x849d72a14f552db0,
        0x37af951eef2f5371, 0xa1c50398d64e7511, 0x612ddf2623d23812, 0xbbd474b9772f4085,
        0xc43568f4c5d1476a, 0x3e2582f2f9f41638, 0x19ed340c53a327cc, 0x4e2dfeda6dd1814a,
        0xacbb771367fd8b29, 0x4cb94a1d99656f66, 0xaf0e530d954deb0f, 0x4533ed3961c1077d,
        0x11d3a91511d3186f, 0x2c2d19bce0d981e5, 0x91dca5ea2c453628, 0xa63e412ae4d80986,
        0x666cadfb321141ad, 0xe199d392f213883f, 0xcdeab5547de67d24, 0xd56cefe252b8941a,
    };
    var data: [4104]u8 = undefined;
    fill(&data);
    for n, i in lengths, [0..) {
        const off = i % 8;
        #expect(rapidhash(data[off .. off + n], step *% i) == expected[i]) catch |err| return err;
    }
    const abc = comptime rapidhash("abc", 0);
    #expect(abc == 0xcb475beafa9c0da2) catch |err| return err;
    const long = comptime long_sample();
    #expect(long == 0xe199d392f213883f) catch |err| return err;
}

@tag(.slow)
test "rapidhash V3：上游 0 到 4096 字节八种地址偏移的校验值" {
    const sums = [_]u64{
        0x2847b73b8f392c9f, 0xd6cb6a8211c607ea, 0xdf2a71d40db04a78, 0xe6fa6f59ed899ca0,
        0x2a3b228699ace951, 0x9c234faff6714886, 0x4f8758ab8bcb84c5, 0xa601e61195ccb0cb,
    };
    var data: [4104]u8 = undefined;
    fill(&data);
    for want, off in sums, [0..) {
        var sum: u64 = 0;
        for n in [0..4097) {
            const h = rapidhash(data[off .. off + n], step *% n +% off);
            sum = (sum *% 0x100000001b3) ^ h;
        }
        #expect(sum == want) catch |err| return err;
    }
}
