// std.core.fsm 的编译期检查（转移表在类型里的 comptime 块里查，附注指到造实例的地方）：同一个状态同一个事件两条、两个父状态、父状态成环、编译期就知道的转移不合法、写错的状态名
import std.core.fsm;

const S = enum { a, b, c };
const E = enum { go, back };

const Dup = fsm.Machine(S, E, &.{ .{ .a, .go, .b }, .{ .a, .go, .c } }); // #error(S029): state 'a' has two edges on event 'go'
const TwoParents = fsm.Machine(S, E, &.{.{ .a, .go, .b }}, &.{ .{ .a, .b }, .{ .a, .c } }); // #error(S029): state 'a' is given two parents
const Cycle = fsm.Machine(S, E, &.{.{ .a, .go, .b }}, &.{ .{ .a, .b }, .{ .b, .a } }); // #error(S029): go round in a cycle
const Typo = fsm.Machine(S, E, &.{.{ .a, .go, .d }}); // #error(S012): has no member 'd'
const Ok = fsm.Machine(S, E, &.{ .{ .a, .go, .b }, .{ .b, .back, .a } });

pub fn main() void {
    _ = Dup.init(.a);
    _ = TwoParents.init(.a);
    _ = Cycle.init(.a);
    _ = Typo.init(.a);
    _ = Ok.next(.a, .go);
    _ = Ok.next(.a, .back); // #error(S029): event 'back' can't happen in state 'a'
}
