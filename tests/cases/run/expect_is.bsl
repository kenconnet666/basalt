// #expect(x is .v c and c == …)：名字在后面几段里用得上，按内容比的也行（2027-01-01 以前编译器崩）；没过的写出问的那个是什么
// #test
// #exit: 1
// #output: #expect(make(9) is .rgb c and c == [_]u8{ 1, 2, 3 }) failed
// #output:   left = 3 bytes: 01 02 09
// #output:   right = 3 bytes: 01 02 03
// #output:   make(0) is .rgb c = false
// #output:   make(0) = C{ .black }
// #output:   c[0] + c[1] = 3
// #output:   o is .rgb c = false
// #output:   o = null
// #output:   n = null
// #output: 1 passed, 5 failed
const C = union(enum) { black, rgb: [3]u8, at: struct { x: i32 } };

fn make(k: u8) C { return if (k == 0) .black else .{ .rgb = .{ 1, 2, k } }; }

test "都对" {
    const o: ?C = make(3);
    try #expect(make(3) is .rgb c and c == [_]u8{ 1, 2, 3 });
    try #expect(o is .rgb c and make(3) is .rgb d and c == d and c[2] == 3);
    try #expect(C{ .at = .{ .x = 1 } } is .at p and p.x == 1);
}

test "里面的不一样" { try #expect(make(9) is .rgb c and c == [_]u8{ 1, 2, 3 }); }
test "不是这一支" { try #expect(make(0) is .rgb c and c == [_]u8{ 1, 2, 3 }); }
test "三段" { try #expect(make(3) is .rgb c and c == [_]u8{ 1, 2, 3 } and c[0] + c[1] == 4); }

test "可空的联合" {
    const o: ?C = null;
    try #expect(o is .rgb c and c[0] == 1);
}

test "可空的数" {
    const n: ?i32 = null;
    try #expect(n is i32 v and v == 1);
}
