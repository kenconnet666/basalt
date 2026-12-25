// 全局的初值里的地址：哪些不是链接时就定了的（要报 S019）
const Pair = struct { a: i32, b: i32 };

var counter: i32 = 5;
var index: usize = 1;
var table = [_]i32{ 1, 2, 3 };
var pair = Pair{ .a = 1, .b = 2 };
var behind: *Pair = &pair; // 这个可以
threadlocal var mine: i32 = 0;

// 线程局部的：每个线程一份，地址运行时才有
const tls: *i32 = &mine; // #error(S019): compile-time constant

// 下标不是常量
const moving: *i32 = &table[index]; // #error(S019): compile-time constant

// 经过指针：要先读那个指针
const far: *i32 = &behind.a; // #error(S019): compile-time constant

// 整数不是常量
const from_var = #ptr_from_int(*anyopaque, index); // #error(S019): compile-time constant

// 读别的全局里放的地址：那是运行时的读
const copy: *i32 = behind_int; // #error(S019): compile-time constant
var behind_int: *i32 = &counter;

// 两个常量互相要对方的值（只取地址的可以：run/global_address.bsl）
const ring_a: i32 = ring_b + 1;
const ring_b: i32 = ring_a + 1; // #error(S015): depends on itself

// 没写类型的互相指：谁的类型都要先看对方的
const loop_a = &loop_b; // #error(S015): depends on itself
const loop_b = &loop_a;
