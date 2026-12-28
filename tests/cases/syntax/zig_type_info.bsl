// @typeInfo：说一样一样地问
const T = struct { x: u32 };
const info = @typeInfo(T); // #error(P001): '@typeInfo(…)' is written asked a piece at a time
