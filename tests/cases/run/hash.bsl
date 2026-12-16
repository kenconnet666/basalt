// std.core.hash：rapidhash、CRC32、BLAKE3（官方的测试向量：BLAKE3 仓库的 test_vectors/test_vectors.json，输入是 i % 251 的字节，
// 带密钥的密钥是 "whats the Elvish word for friend"，派生密钥的上下文是 "BLAKE3 2019-12-27 16:29:52 test vectors context"）；{s:x} 写十六进制
// #test
// #output: ok   rapidhash 和 crc32
// #output: ok   blake3 的官方向量
// #output: ok   分几次喂、任意长的输出、final 以后接着喂
// #output: ok   {s:x} 写字节的十六进制
// #output: 4 passed, 0 failed
// #o2-again: skip 自举的生成器在这里第二遍 O2 还能再省（SumTree.seek / Blake3.final，docs/plan.md 记着、原因还没找到）
import std.core.hash;
import std.core.fmt;
import std.core.mem;
import std.core.testing;

@derive(.hash)
const TextKey = struct { text: []const u8 };

test "rapidhash 和 crc32" {
    #expect(hash.crc32("123456789") == 0xcbf43926) catch |err| return err;
    #expect(hash.crc32_update(hash.crc32("1234"), "56789") == 0xcbf43926) catch |err| return err;
    #expect(hash.rapidhash("abc", 0) == 0xcb475beafa9c0da2) catch |err| return err;
    const key: []const u8 = "abc";
    const wrapped = TextKey{ .text = key };
    #expect(wrapped.hash() == #hash(key)) catch |err| return err;
    #expect(#hash(key) == hash.rapidhash(key, 0x2d358dccaa6c78a5)) catch |err| return err;
    #expect(hash.rapidhash("abc", 0) != hash.rapidhash("abc", 1)) catch |err| return err;
}

const Vector = struct { len: usize, hash: []const u8, keyed: []const u8, derive: []const u8 };

const vectors = [_]Vector{
    .{ .len = 0, .hash = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262", .keyed = "92b2b75604ed3c761f9d6f62392c8a9227ad0ea3f09573e783f1498a4ed60d26", .derive = "2cc39783c223154fea8dfb7c1b1660f2ac2dcbd1c1de8277b0b0dd39b7e50d7d" },
    .{ .len = 1, .hash = "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213", .keyed = "6d7878dfff2f485635d39013278ae14f1454b8c0a3a2d34bc1ab38228a80c95b", .derive = "b3e2e340a117a499c6cf2398a19ee0d29cca2bb7404c73063382693bf66cb06c" },
    .{ .len = 63, .hash = "e9bc37a594daad83be9470df7f7b3798297c3d834ce80ba85d6e207627b7db7b", .keyed = "bb1eb5d4afa793c1ebdd9fb08def6c36d10096986ae0cfe148cd101170ce37ae", .derive = "b6451e30b953c206e34644c6803724e9d2725e0893039cfc49584f991f451af3" },
    .{ .len = 64, .hash = "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98", .keyed = "ba8ced36f327700d213f120b1a207a3b8c04330528586f414d09f2f7d9ccb7e6", .derive = "a5c4a7053fa86b64746d4bb688d06ad1f02a18fce9afd3e818fefaa7126bf73e" },
    .{ .len = 65, .hash = "de1e5fa0be70df6d2be8fffd0e99ceaa8eb6e8c93a63f2d8d1c30ecb6b263dee", .keyed = "c0a4edefa2d2accb9277c371ac12fcdbb52988a86edc54f0716e1591b4326e72", .derive = "51fd05c3c1cfbc8ed67d139ad76f5cf8236cd2acd26627a30c104dfd9d3ff8a8" },
    .{ .len = 1023, .hash = "10108970eeda3eb932baac1428c7a2163b0e924c9a9e25b35bba72b28f70bd11", .keyed = "c951ecdf03288d0fcc96ee3413563d8a6d3589547f2c2fb36d9786470f1b9d6e", .derive = "74a16c1c3d44368a86e1ca6df64be6a2f64cce8f09220787450722d85725dea5" },
    .{ .len = 1024, .hash = "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7", .keyed = "75c46f6f3d9eb4f55ecaaee480db732e6c2105546f1e675003687c31719c7ba4", .derive = "7356cd7720d5b66b6d0697eb3177d9f8d73a4a5c5e968896eb6a689684302706" },
    .{ .len = 1025, .hash = "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444", .keyed = "357dc55de0c7e382c900fd6e320acc04146be01db6a8ce7210b7189bd664ea69", .derive = "effaa245f065fbf82ac186839a249707c3bddf6d3fdda22d1b95a3c970379bcb" },
    .{ .len = 2048, .hash = "e776b6028c7cd22a4d0ba182a8bf62205d2ef576467e838ed6f2529b85fba24a", .keyed = "879cf1fa2ea0e79126cb1063617a05b6ad9d0b696d0d757cf053439f60a99dd1", .derive = "7b2945cb4fef70885cc5d78a87bf6f6207dd901ff239201351ffac04e1088a23" },
    .{ .len = 2049, .hash = "5f4d72f40d7a5f82b15ca2b2e44b1de3c2ef86c426c95c1af0b6879522563030", .keyed = "9f29700902f7c86e514ddc4df1e3049f258b2472b6dd5267f61bf13983b78dd5", .derive = "2ea477c5515cc3dd606512ee72bb3e0e758cfae7232826f35fb98ca1bcbdf273" },
    .{ .len = 3072, .hash = "b98cb0ff3623be03326b373de6b9095218513e64f1ee2edd2525c7ad1e5cffd2", .keyed = "044a0e7b172a312dc02a4c9a818c036ffa2776368d7f528268d2e6b5df191770", .derive = "050df97f8c2ead654d9bb3ab8c9178edcd902a32f8495949feadcc1e0480c46b" },
    .{ .len = 3073, .hash = "7124b49501012f81cc7f11ca069ec9226cecb8a2c850cfe644e327d22d3e1cd3", .keyed = "68dede9bef00ba89e43f31a6825f4cf433389fedae75c04ee9f0cf16a427c95a", .derive = "72613c9ec9ff7e40f8f5c173784c532ad852e827dba2bf85b2ab4b76f7079081" },
    .{ .len = 4096, .hash = "015094013f57a5277b59d8475c0501042c0b642e531b0a1c8f58d2163229e969", .keyed = "befc660aea2f1718884cd8deb9902811d332f4fc4a38cf7c7300d597a081bfc0", .derive = "1e0d7f3db8c414c97c6307cbda6cd27ac3b030949da8e23be1a1a924ad2f25b9" },
    .{ .len = 4097, .hash = "9b4052b38f1c5fc8b1f9ff7ac7b27cd242487b3d890d15c96a1c25b8aa0fb995", .keyed = "00df940cd36bb9fa7cbbc3556744e0dbc8191401afe70520ba292ee3ca80abbc", .derive = "aca51029626b55fda7117b42a7c211f8c6e9ba4fe5b7a8ca922f34299500ead8" },
    .{ .len = 8193, .hash = "bab6c09cb8ce8cf459261398d2e7aef35700bf488116ceb94a36d0f5f1b7bc3b", .keyed = "954a2a75420c8d6547e3ba5b98d963e6fa6491addc8c023189cc519821b4a1f5", .derive = "af1e0346e389b17c23200270a64aa4e1ead98c61695d917de7d5b00491c9b0f1" },
    .{ .len = 16384, .hash = "f875d6646de28985646f34ee13be9a576fd515f76b5b0a26bb324735041ddde4", .keyed = "9e9fc4eb7cf081ea7c47d1807790ed211bfec56aa25bb7037784c13c4b707b0d", .derive = "160e18b5878cd0df1c3af85eb25a0db5344d43a6fbd7a8ef4ed98d0714c3f7e1" },
    .{ .len = 31744, .hash = "62b6960e1a44bcc1eb1a611a8d6235b6b4b78f32e7abc4fb4c6cdcce94895c47", .keyed = "efa53b389ab67c593dba624d898d0f7353ab99e4ac9d42302ee64cbf9939a419", .derive = "39772aef80e0ebe60596361e45b061e8f417429d529171b6764468c22928e28e" },
    .{ .len = 102400, .hash = "bc3e3d41a1146b069abffad3c0d44860cf664390afce4d9661f7902e7943e085", .keyed = "1c35d1a5811083fd7119f5d5d1ba027b4d01c0c6c49fb6ff2cf75393ea5db4a7", .derive = "4652cff7a3f385a6103b5c260fc1593e13c778dbe608efb092fe7ee69df6e9c6" },
};
// 1025 字节的完整 131 字节输出
const long_1025 = "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444f4c4a22b4b399155358a994e52bf255de60035742ec71bd08ac275a1b51cc6bfe332b0ef84b409108cda080e6269ed4b3e2c3f7d722aa4cdc98d16deb554e5627be8f955c98e1d5f9565a9194cad0c4285f93700062d9595adb992ae68ff12800ab67a";

// 官方向量的输入：第 i 个字节是 i % 251
fn input(a: mem.Allocator, n: usize) anyerror![]u8 {
    const buf = mem.alloc(a, u8, n) catch |err| return err;
    for (0..n) |i| buf[i] = #trunc(u8, i % 251);
    return buf;
}

fn expect_hex(got: []const u8, want: []const u8) anyerror!void {
    var buf: [512]u8 = undefined;
    const s = fmt.buf_print(&buf, $"{got:x}") catch |err| return err;
    #expect(s == want) catch |err| return err;
}

test "blake3 的官方向量" {
    const a = testing.allocator();
    const data = input(a, 102400) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        var key: [32]u8 = undefined;
        mem.copy(&key, "whats the Elvish word for friend");
        for (vectors) |v| {
            const d = hash.blake3(data[0..v.len]);
            expect_hex(&d, v.hash) catch |err| break :finish err;

            var k = hash.Blake3.init_keyed(&key);
            k.update(data[0..v.len]);
            var mac: [32]u8 = undefined;
            k.final(&mac);
            expect_hex(&mac, v.keyed) catch |err| break :finish err;

            var dk = hash.Blake3.init_derive_key("BLAKE3 2019-12-27 16:29:52 test vectors context");
            dk.update(data[0..v.len]);
            var derived: [32]u8 = undefined;
            dk.final(&derived);
            expect_hex(&derived, v.derive) catch |err| break :finish err;
        }
        break :finish null;
    };
    mem.free(a, data);
    if (failed_with) |failure| return failure;
}

test "分几次喂、任意长的输出、final 以后接着喂" {
    const a = testing.allocator();
    const data = input(a, 102400) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        // 1025 字节按 1、63、64、897 几段喂：和一次喂的一样；131 字节的输出整段对上
        var h = hash.Blake3.init();
        h.update(data[0..1]);
        h.update(data[1..64]);
        h.update(data[64..128]);
        h.update(data[128..1025]);
        var long: [131]u8 = undefined;
        h.final(&long);
        expect_hex(&long, long_1025) catch |err| break :finish err;
        var short: [10]u8 = undefined; // 短的是长的前缀
        h.final(&short);
        expect_hex(&short, long_1025[0..20]) catch |err| break :finish err;
        // final 不改状态：接着喂到 102400 字节，等于一次算的
        var rest = h;
        var at: usize = 1025;
        while (at < data.len) : (at += 7000) rest.update(data[at..#min(at + 7000, data.len)]);
        var whole: [32]u8 = undefined;
        rest.final(&whole);
        expect_hex(&whole, vectors[^1].hash) catch |err| break :finish err;
        break :finish null;
    };
    mem.free(a, data);
    if (failed_with) |failure| return failure;
}

test "{s:x} 写字节的十六进制" {
    var buf: [64]u8 = undefined;
    const bytes = [4]u8{ 0x00, 0xab, 0x7f, 0x10 };
    #expect((fmt.buf_print(&buf, $"{bytes:x}") catch |err| return err) == "00ab7f10") catch |err| return err;
    #expect((fmt.buf_print(&buf, $"{bytes:X}") catch |err| return err) == "00AB7F10") catch |err| return err;
    #expect((fmt.buf_print(&buf, $"[{bytes:>10x}]") catch |err| return err) == "[  00ab7f10]") catch |err| return err;
    #expect((fmt.buf_print(&buf, $"{bytes[0..2]:x}|{"hi":x}|{bytes:.1x}") catch |err| return err) == "00ab|6869|00") catch |err| return err;
}
