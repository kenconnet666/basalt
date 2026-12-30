// #test
// 插值字符串直接和文字比：不另外拼；#expect 没过时两边都打得出来
import std.io;

const Move = struct {
    from: u8, to: u8,

    pub fn format(self: *const Move, w: io.Writer) !void { try w.print($"{self.from:c}{self.to:c}"); }
};

var asked: u32 = 0;

fn ask(x: u32) u32 {
    asked += 1;
    return x;
}

fn is_seven(n: u32) bool { return $"{n}" == "7"; }

test "一样、不一样、一边长一边短" {
    const m = Move{ .from = 'e', .to = '4' };
    try #expect($"{m}" == "e4" and $"{m}" != "e5" and "e4" == $"{m}");
    try #expect(is_seven(7) and !is_seven(70) and !is_seven(17));
    const long: []const u8 = "e4e";
    const same = $"{m}" == long;
    const other = $"{m}{m}" != long;
    try #expect(!same and other);
    const a: u32 = 5;
    try #expect($"{a}{m}" == $"5{m:>2}" and $"{a}" != $"{a + 1}");
}

test "洞只算一回，不一样了后面的照样算" {
    asked = 0;
    const no = $"{ask(1)}{ask(2)}{ask(3)}" == "x";
    try #expect(!no and asked == 3);
    const yes = $"{ask(1)}{ask(2)}{ask(3)}" == "123";
    try #expect(yes and asked == 6);
}
