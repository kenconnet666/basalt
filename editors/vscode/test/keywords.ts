// 保留关键字以编译器为准（basalt 写的词法器 selfhost/syntax/lexer.bsl 的 keywords 表）：语法里每个都要着色。只要 node，不起 VS Code。
import * as fs from 'fs';
import * as path from 'path';

const root = path.resolve(__dirname, '../../..');
const lexer = fs.readFileSync(path.resolve(root, '../../selfhost/syntax/lexer.bsl'), 'utf8');
const keywords = [...lexer.matchAll(/\.text = "(\w+)", \.kind = \.kw_\w+/g)].map((m) => m[1]!);
const grammar = JSON.parse(fs.readFileSync(path.join(root, 'syntaxes/basalt.tmLanguage.json'), 'utf8'));
const patterns: RegExp[] = [...grammar.repository.keywords.patterns, ...grammar.repository.types.patterns].map(
  (p: { match: string }) => new RegExp(`^(?:${p.match})$`),
);
const missing = keywords.filter((k) => !patterns.some((r) => r.test(k)));
if (keywords.length < 40 || missing.length) {
  console.error(`keywords not highlighted by the grammar: ${missing.join(', ')} (found ${keywords.length} in lexer.bsl)`);
  process.exit(1);
}
console.log(`ok: all ${keywords.length} keywords of the compiler are highlighted`);
