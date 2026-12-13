//*
std.ecs：实体组件系统（docs/std.md 第 6 节；第十六批，用户 2026-12-12 定做成官方包，样子自己定的）。只依赖 std.core。
组件的种类在造类型时给（一个类型的元组），每种组件一个稀疏集合（密的组件数组 + 实体下标到位置的表，同 EnTT）；
查询是编译期展开的循环：先挑查的几种里最少的那列走，别的几种按表查有没有，一行是和查询一样样子的元组。

    const World = ecs.World(.{ Position, Velocity, Health });
    var w = World{};
    defer w.deinit(a);
    const e = try w.spawn(a, .{ Position{ .x = 0 }, Velocity{ .dx = 1 } });
    try w.add(a, e, Health{ .hp = 3 });
    for (w.query(.{ *Position, Velocity })) |.{ p, v }| p.x += v.dx;   // *C 给指针（能改），C 给一份拷贝
    for (w.query(.{ ecs.Entity, Health })) |.{ id, h }| …              // ecs.Entity 给实体的句柄
    for (w.query_without(.{*Position}, .{Frozen})) |.{p}| …            // 排除有 Frozen 的

实体是下标加代数：despawn 以后下标重用、代数加一，旧的句柄 alive() 是 false，在它上面 add / get 报错或者给 null。
遍历时别增删正在查的那几种组件（删一个会把最后一个挪到它的位置上）：要删的先记下来，遍历完再删。只给一个线程用。
- world：World、Entity、Store
*//

pub import .world.{World, Entity, Store};
