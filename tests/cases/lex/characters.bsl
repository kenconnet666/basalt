// 规格 L 1、L 3：源文件里的字符
const 变量 = 1; // #error(L001): identifiers are ASCII
	const x = 2; // #error(L001): tab characters
const `error` = 3;
const y = @; // #error(L002): must be followed directly by a name
