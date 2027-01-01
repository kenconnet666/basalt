// 写国际象棋、键值存储时撞到的（2026-12-31）：算不出哈希时说是里头哪一种类型；哈希几样东西用 #hash；读写锁在别的语言里的名字
import std.core.hash;
import std.thread.sync;

const Plain = struct { a: u8 };
const Castle = packed struct(u8) { wk: bool, wq: bool, _: u6 };
const Own = packed struct(u8) { // 自己写了怎么算相等：哈希也要自己写
    a: u4, b: u4,
    pub fn operator==(self: Own, o: Own) bool { return self.a == o.a; }
};

fn hashes(p: Plain, c: Castle, o: Own) void {
    _ = #hash(.{ 1 as u8, c });
    _ = #hash(.{ 1 as u8, p }); // #error(S002): '#hash' can't hash Plain, a part of .{ u8, Plain } (give it a 'hash' method or '@derive(.hash)')
    _ = #hash([2]?Plain{ null, p }); // #error(S002): '#hash' can't hash Plain, a part of [2]?Plain
    _ = #hash(o); // #error(S002): '#hash' can't hash Own (give it
    var h = hash.Hasher.init(0); // #error(S012): hash with '#hash(.{ x, y })'
    _ = h;
}

fn locks(l: *sync.RwLock) void {
    l.lock(); // #error(S012): has no method 'lock'; did you mean 'write'?
    l.unlock(); // #error(S012): did you mean 'unlock_write'?
    l.lock_shared(); // #error(S012): did you mean 'read'?
    l.unlock_shared(); // #error(S012): did you mean 'unlock_read'?
}

fn setting(line: []const u8) bool {
    const name = line.before("=") ?? return false; // #error(S002): (the whole text when the separator isn't there); 'split_once' is null then
    return name.len != 0;
}
