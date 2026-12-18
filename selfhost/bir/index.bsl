// basalt.bir：中间表示 BIR：HIR 降低、校验、打印、内联、局部的公共子表达式消除。别的包经这里 import（basalt.bir.<模块>）

pub import .cse;
pub import .inline;
pub import .ir;
pub import .lower;
pub import .print;
pub import .verify;
