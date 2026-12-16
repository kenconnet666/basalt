// L7：engine.selection（移植自 C++ 引擎的 src/text/buffer/selection.cpp），测试照那边的两个搬：
// 排序、重叠和相接的合并、主选区跟着合并走；经补丁变换（多光标打字、替换选中的文字、删掉两个光标之间的文字）
// #test
// #output: ok   排序、重叠和相接的合并、主选区跟着合并走
// #output: ok   经补丁变换（多光标打字、替换选中的文字）
// #output: 2 passed, 0 failed
import std.core.testing;
import engine.patch.{Patch, Edit};
import engine.selection.{Selection, SelectionSet};

test "排序、重叠和相接的合并、主选区跟着合并走" {
    const a = testing.allocator();
    const start = [_]Selection{ Selection.cursor(10), Selection{ .anchor = 3, .head = 1 }, Selection{ .anchor = 2, .head = 6 }, Selection.cursor(10) };
    var s = SelectionSet.of(a, start[0..]) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        #expect(s.len() == 2) catch |err| break :finish err;
        #expect(s.at(0) == Selection{ .anchor = 6, .head = 1 }) catch |err| break :finish err; // 反向的 [1,3) 和 [2,6) 合并：方向跟着排在前面的那个
        #expect(s.at(1) == Selection.cursor(10)) catch |err| break :finish err;
        #expect(s.primary == 1) catch |err| break :finish err; // 最后加的光标 10
        s.add(a, Selection{ .anchor = 12, .head = 9 }) catch |err| break :finish err; // 和光标 10 重叠：合并成反向的 [9,12)，它是主选区
        #expect(s.len() == 2) catch |err| break :finish err;
        #expect(s.at(1) == Selection{ .anchor = 12, .head = 9 }) catch |err| break :finish err;
        #expect(s.primary == 1) catch |err| break :finish err;
        s.add(a, Selection.cursor(6)) catch |err| break :finish err; // 和 [1,6) 相接：合并
        #expect(s.len() == 2) catch |err| break :finish err;
        #expect(s.primary == 0) catch |err| break :finish err;
        break :finish null;
    };
    s.deinit(a);
    if (failed_with) |failure| return failure;
}

test "经补丁变换（多光标打字、替换选中的文字）" {
    const a = testing.allocator();
    // 两个光标在 2、5 各打一个字
    const cursors = [_]Selection{ Selection.cursor(2), Selection.cursor(5) };
    var s = SelectionSet.of(a, cursors[0..]) catch |err| return err;
    var typed = Patch.init(a, &.{ Edit{ .old_start = 2, .old_end = 2, .new_start = 2, .new_end = 3 }, Edit{ .old_start = 5, .old_end = 5, .new_start = 6, .new_end = 7 } }) catch |err| { s.deinit(a); return err; };
    s.transform(a, &typed, .right) catch |err| { typed.deinit(a); s.deinit(a); return err; };
    #expect(s.at(0) == Selection.cursor(3)) catch |err| { typed.deinit(a); s.deinit(a); return err; };
    #expect(s.at(1) == Selection.cursor(7)) catch |err| { typed.deinit(a); s.deinit(a); return err; };
    // 选中 [1,4) 打一个字：缩成替换文字之后的光标
    var r = SelectionSet.one(a, Selection{ .anchor = 1, .head = 4 }) catch |err| { typed.deinit(a); s.deinit(a); return err; };
    var replaced = Patch.init(a, &.{Edit{ .old_start = 1, .old_end = 4, .new_start = 1, .new_end = 2 }}) catch |err| { r.deinit(a); typed.deinit(a); s.deinit(a); return err; };
    r.transform(a, &replaced, .right) catch |err| { replaced.deinit(a); r.deinit(a); typed.deinit(a); s.deinit(a); return err; };
    #expect(r.at(0) == Selection.cursor(2)) catch |err| { replaced.deinit(a); r.deinit(a); typed.deinit(a); s.deinit(a); return err; };
    // 删掉两个光标之间的文字：合成一个
    const two = [_]Selection{ Selection.cursor(2), Selection.cursor(6) };
    var m = SelectionSet.of(a, two[0..]) catch |err| { replaced.deinit(a); r.deinit(a); typed.deinit(a); s.deinit(a); return err; };
    var removed = Patch.init(a, &.{Edit{ .old_start = 2, .old_end = 6, .new_start = 2, .new_end = 2 }}) catch |err| { m.deinit(a); replaced.deinit(a); r.deinit(a); typed.deinit(a); s.deinit(a); return err; };
    const failed_with: ?anyerror = finish: {
        m.transform(a, &removed, .right) catch |err| break :finish err;
        #expect(m.len() == 1) catch |err| break :finish err;
        break :finish null;
    };
    removed.deinit(a);
    m.deinit(a);
    replaced.deinit(a);
    r.deinit(a);
    typed.deinit(a);
    s.deinit(a);
    if (failed_with) |failure| return failure;
}
