// basalt.bir：中间表示 BIR：HIR 降低、校验、打印、内联。别的包经这里 import（basalt.bir.<模块>）

pub import .inline;
pub import .ir;
pub import .lower;
pub import .print;
pub import .verify;
