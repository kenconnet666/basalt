// 库里的 #compile_error 报在用错的那一处，不报在库里；拆结构体时说出真的字段；测试的叫法
import std.core.collections.{HashMap};
import std.core.testing;

const Inner = HashMap(u32, u32);

const Outer = struct {
    all: HashMap(u32, Inner) = .{},

    fn find(self: *const Outer, k: u32) ?u32 {
        return self.all.get(k)?.get(k); // #error(S029): HashMap.get gives a copy
    }
};

pub fn main() void {
    const o = Outer{};
    _ = o.find(1);
    const .{ key, value } = "a=b".split_once("=").!; // #error(S002): found Pair: name the fields, '.{ .head = key, .tail = value }'
    _ = key; _ = value;
    testing.expect_equal(1, 1); // #error(S012): write the comparison itself, 'try #expect(a == b)'
}
