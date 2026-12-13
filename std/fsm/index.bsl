//*
std.fsm：有限状态机（docs/std.md 第 6 节；第十六批，用户 2026-12-12 定做成官方包，样子自己定的）。只依赖 std.core。
状态、事件是两个枚举；转移表是编译期的常量，造类型时查（同一个状态同一个事件写了两条、父状态成环是编译错误），
查好是一张 [状态][事件] 的表，fire 就是查一次表——和手写的 switch 一样快，看得出转成什么。

    const Door = fsm.Machine(State, Event, &.{
        .{ .closed, .open, .opened },
        .{ .opened, .close, .closed },
        .{ .closed, .lock, .locked },
        .{ .locked, .unlock, .closed },
    }, &.{});
    var d = Door.init(.closed);
    _ = try d.fire(.open);              // 这个状态下不能发生的事件是 error.invalid_transition
    if (d.can(.lock)) …
    const s = Door.next(.closed, .open); // 编译期就知道的转移：不合法是编译错误

层次状态机：第四个参数是父状态 .{ 子, 父 }——子状态没写的事件交给父状态（一层层往上找），转到复合状态时落到它第一个写的子状态；
当前状态总是叶子，d.is_in(.moving) 问在不在某个复合状态里。d.fire_with(e, &h) 按 UML 的顺序调 h 的 exit(s) / enter(s)：
从当前状态往上退到和目标共同的祖先（不含），换状态，再往下进到目标；自己转到自己是退出再进入。h 没写哪个方法就不调。
- machine：Machine、Edge、Parent
*//

pub import .machine.{Machine, Edge, Parent};
