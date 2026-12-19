// basalt.mc：各架构的后端共用的目标文件和调试信息的写出：object（模块、ELF / COFF）、machine（随 CPU 变的编号）、
// debug（调试信息的类型表）、codeview（CodeView 的类型记录）、
// env（后端的外部环境）、data（编译期常量写进数据节）、unit（一个模块整个由自己的后端出）、backend（各架构接进来的口）、
// regalloc（寄存器分配：活跃区间 + 线性扫描，对寄存器的类型泛型）、divide（除以常量换成乘高位的魔数）。别的包经这里 import（basalt.mc.<模块>）

pub import .backend;
pub import .codeview;
pub import .data;
pub import .debug;
pub import .divide;
pub import .env;
pub import .machine;
pub import .object;
pub import .regalloc;
pub import .unit;
