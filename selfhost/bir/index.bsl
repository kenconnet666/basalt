// basalt.bir：中间表示 BIR：HIR 降低、校验、打印、换号，release 档的优化（内联、常量折叠、读窄、跳转穿透、局部的公共子表达式消除、删死值）。别的包经这里 import（basalt.bir.<模块>）

pub import .cse;
pub import .dce;
pub import .fold;
pub import .inline;
pub import .ir;
pub import .licm;
pub import .lower;
pub import .narrow;
pub import .print;
pub import .remap;
pub import .scalarize;
pub import .sroa;
pub import .thread;
pub import .unroll;
pub import .verify;
