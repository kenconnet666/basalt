// basalt.abi：调用约定的分类（不碰 LLVM）：C 的（cconv），LLVM 那边照它生成。别的包经这里 import（basalt.abi.<模块>）

pub import .cconv;
