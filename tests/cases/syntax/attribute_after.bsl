// 属性写到 = 后面去了（const P = @derive(…) struct）：说写在声明前面
const Point = @derive(.eq) struct { x: i32 }; // #error(P001): '@derive(…)' goes in front of the declaration: '@derive(…) const Name = struct { … };'
