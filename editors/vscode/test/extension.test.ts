// 在真的 VS Code 里测：打开 .bsl → 语言是 basalt、basalt lsp 起来了，诊断、悬停、跳转、找引用、补全、改名、语义着色、格式化、大纲都通；
// CodeLens、任务、测试面板（跑出一过一挂、覆盖率）、basalt 调试类型（调试适配器停在 .bsl 的断点上、看得到变量）、调试时行尾的值（inlineValue）。
import * as assert from 'assert';
import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import * as vscode from 'vscode';

const fixtures = path.resolve(__dirname, '../../../test/fixtures');
const fixture = path.join(fixtures, 'sample.bsl');

// 服务是异步起来的：反复问到有结果或超时
async function waitFor<T>(what: string, poll: () => Thenable<T | undefined> | T | undefined, timeoutMs = 30000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const v = await poll();
    if (v !== undefined) return v;
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 200));
  }
}

suite('basalt', () => {
  let doc: vscode.TextDocument;

  suiteSetup(async () => {
    await vscode.workspace.getConfiguration('basalt').update('path', process.env['BASALT_TEST_EXE'], vscode.ConfigurationTarget.Global);
    doc = await vscode.workspace.openTextDocument(fixture);
    await vscode.window.showTextDocument(doc);
    await vscode.extensions.getExtension('basalt.basalt')!.activate();
  });

  test('.bsl 是 basalt 语言', () => {
    assert.strictEqual(doc.languageId, 'basalt');
  });

  test('诊断：类型错误标在那一行', async () => {
    const diags = await waitFor('diagnostics', () => {
      const d = vscode.languages.getDiagnostics(doc.uri);
      return d.length ? d : undefined;
    });
    assert.strictEqual(diags.length, 1);
    assert.strictEqual(diags[0]!.source, 'basalt');
    assert.strictEqual(diags[0]!.code, 'S002');
    assert.strictEqual(diags[0]!.range.start.line, 10);
  });

  test('悬停：名字的声明和类型', async () => {
    // 第 6 行 _ = twice(limit); ——光标在 limit 上
    const hovers = await waitFor('hover', async () => {
      const h = await vscode.commands.executeCommand<vscode.Hover[]>('vscode.executeHoverProvider', doc.uri, new vscode.Position(6, 16));
      return h.length ? h : undefined;
    });
    const text = hovers
      .flatMap((h) => h.contents)
      .map((c) => (typeof c === 'string' ? c : c.value))
      .join('\n');
    assert.match(text, /limit: u32/);
  });

  test('跳到定义', async () => {
    const defs = await vscode.commands.executeCommand<(vscode.Location | vscode.LocationLink)[]>('vscode.executeDefinitionProvider', doc.uri, new vscode.Position(6, 9));
    assert.strictEqual(defs.length, 1);
    const range = 'targetRange' in defs[0]! ? defs[0].targetRange : defs[0]!.range;
    assert.strictEqual(range.start.line, 1);
    assert.strictEqual(range.start.character, 3);
  });

  test('找引用：定义和使用', async () => {
    const refs = await vscode.commands.executeCommand<vscode.Location[]>('vscode.executeReferenceProvider', doc.uri, new vscode.Position(6, 16));
    assert.deepStrictEqual(refs.map((r) => r.range.start.line).sort(), [0, 6]);
  });

  test('补全：作用域里的名字和关键字，按打了的前缀', async () => {
    // 第 6 行 _ = twice(limit); ——光标在 twice 的 tw 后面
    const list = await vscode.commands.executeCommand<vscode.CompletionList>('vscode.executeCompletionItemProvider', doc.uri, new vscode.Position(6, 10));
    const labels = list.items.map((i) => (typeof i.label === 'string' ? i.label : i.label.label));
    assert.ok(labels.includes('twice'), labels.join(' '));
    assert.strictEqual(list.items.find((i) => i.label === 'twice')!.kind, vscode.CompletionItemKind.Function);
  });

  test('改名：不是 pub 的函数改定义和调用两处', async () => {
    const edit = await vscode.commands.executeCommand<vscode.WorkspaceEdit>('vscode.executeDocumentRenameProvider', doc.uri, new vscode.Position(6, 9), 'double');
    assert.deepStrictEqual(
      edit.get(doc.uri).map((e) => [e.range.start.line, e.range.start.character, e.newText]).sort(),
      [
        [1, 3, 'double'],
        [6, 8, 'double'],
      ],
    );
  });

  test('语义着色：参数、函数的声明和调用、readonly 的常量', async () => {
    const legend = await vscode.commands.executeCommand<vscode.SemanticTokensLegend>('vscode.provideDocumentSemanticTokensLegend', doc.uri);
    const tokens = await waitFor('semantic tokens', async () => {
      const t = await vscode.commands.executeCommand<vscode.SemanticTokens>('vscode.provideDocumentSemanticTokens', doc.uri);
      return t && t.data.length ? t : undefined;
    });
    // 相对的五元组解成 "行:列 种类 修饰"
    const shown: string[] = [];
    for (let i = 0, line = 0, col = 0; i < tokens.data.length; i += 5) {
      const [dl, dc, , type, mods] = tokens.data.slice(i, i + 5) as unknown as number[];
      line += dl!;
      col = dl ? dc! : col + dc!;
      const m = legend.tokenModifiers.filter((_, k) => mods! & (1 << k));
      shown.push(`${line}:${col} ${legend.tokenTypes[type!]} ${m.join(',')}`);
    }
    assert.ok(shown.includes('0:6 variable declaration,readonly,constant'), shown.join('\n')); // const limit：模块里的 const 带 constant
    assert.ok(shown.includes('1:3 function declaration'), shown.join('\n')); // fn twice
    assert.ok(shown.includes('2:11 parameter readonly'), shown.join('\n')); // return x * 2 的 x
    assert.ok(shown.includes('6:8 function '), shown.join('\n')); // twice(limit) 的 twice
  });

  test('大纲：顶层声明', async () => {
    const symbols = await vscode.commands.executeCommand<vscode.DocumentSymbol[]>('vscode.executeDocumentSymbolProvider', doc.uri);
    assert.deepStrictEqual(symbols.map((s) => s.name), ['limit', 'twice', 'main', 'bad']);
  });

  test('格式化：缩进和空格按唯一的格式改', async () => {
    const file = path.join(os.tmpdir(), `basalt_fmt_${process.pid}.bsl`);
    fs.writeFileSync(file, 'const a=1;\nfn f() u32 {\n  return a+1;\n}\n');
    try {
      const fdoc = await vscode.workspace.openTextDocument(file);
      const edits = await waitFor('formatting edits', async () => {
        const e = await vscode.commands.executeCommand<vscode.TextEdit[]>('vscode.executeFormatDocumentProvider', fdoc.uri, { tabSize: 2, insertSpaces: true });
        return e && e.length ? e : undefined;
      });
      const we = new vscode.WorkspaceEdit();
      we.set(fdoc.uri, edits);
      assert.ok(await vscode.workspace.applyEdit(we));
      assert.strictEqual(fdoc.getText(), 'const a = 1;\nfn f() u32 {\n    return a + 1;\n}\n');
    } finally {
      await vscode.commands.executeCommand('workbench.action.revertAndCloseActiveEditor');
      fs.rmSync(file, { force: true });
    }
  });

  test('CodeLens：pub fn main 上方有运行、调试、热重载', async () => {
    const lenses = await vscode.commands.executeCommand<vscode.CodeLens[]>('vscode.executeCodeLensProvider', doc.uri);
    assert.deepStrictEqual(lenses.map((l) => l.command?.command), ['basalt.run', 'basalt.debug', 'basalt.runHot']);
    assert.strictEqual(lenses[0]!.range.start.line, 5);
  });

  test('任务：当前文件的 build / run / run --hot，带 $basalt 问题匹配器', async () => {
    await vscode.window.showTextDocument(doc);
    const tasks = await vscode.tasks.fetchTasks({ type: 'basalt' });
    assert.deepStrictEqual(tasks.map((t) => t.name), ['build sample.bsl', 'run sample.bsl', 'run --hot sample.bsl']);
    assert.deepStrictEqual(tasks[0]!.problemMatchers, ['$basalt']);
  });

  test('测试面板：找到 test 块，跑出一过一挂，挂的标在 #expect 那行', async () => {
    const api = vscode.extensions.getExtension('basalt.basalt')!.exports;
    const testsUri = vscode.Uri.file(path.join(fixtures, 'tests.bsl'));
    await vscode.workspace.openTextDocument(testsUri);
    const fileItem = await waitFor('test items', () => api.runner.tests.items.get(testsUri.toString()));
    assert.deepStrictEqual([...fileItem.children].map(([, c]: [string, vscode.TestItem]) => c.label), ['addition works', 'this one fails']);
    const { results, output } = await api.runner.runFileTests(testsUri.fsPath);
    assert.deepStrictEqual(results.get('addition works'), { ok: true }, output);
    const failed = results.get('this one fails');
    assert.strictEqual(failed?.ok, false, output);
    assert.match(failed.message, /#expect\(1 \+ 1 == 3\) failed: left 2, right 3/);
    assert.strictEqual(failed.line, 6);
  });

  test('覆盖率：basalt test --coverage 的 lcov 按行读回来', async () => {
    const api = vscode.extensions.getExtension('basalt.basalt')!.exports;
    const { output } = await api.runner.runFileTests(path.join(fixtures, 'tests.bsl'), ['addition'], true);
    const lcov = /^coverage: lcov: (.+)$/m.exec(output)?.[1]?.trim();
    assert.ok(lcov && fs.existsSync(lcov), output);
    const text = fs.readFileSync(lcov, 'utf8');
    assert.match(text, /SF:.*tests\.bsl\n/);
    assert.ok(text.includes('DA:2,1\n') && text.includes('DA:6,0\n'), text); // 跑了的测试的行、筛掉的测试的行
    assert.match(text, /BRF:\d+\nBRH:\d+\n/); // 按分支的（条件的真、假两支）也写了，插件把它挂到行上
  });

  test('调试时行尾的值：停住那一行以前的局部变量按名字交给调试器找（inlineValue）', async () => {
    const dbg = await vscode.workspace.openTextDocument(path.join(fixtures, 'debug.bsl'));
    const whole = new vscode.Range(0, 0, dbg.lineCount, 0);
    const stopped = new vscode.Range(2, 4, 2, 4); // 停在 x += 1;
    const values = await waitFor('inline values', async () => {
      const v = await vscode.commands.executeCommand<vscode.InlineValue[]>('vscode.executeInlineValueProvider', dbg.uri, whole, { frameId: 0, stoppedLocation: stopped });
      return v && v.length ? v : undefined;
    });
    // 命令转回来的是普通对象（不是 InlineValueVariableLookup 的实例）：按字段认
    const lookups = values.filter((v): v is vscode.InlineValueVariableLookup => 'variableName' in v);
    assert.deepStrictEqual(lookups.map((v) => `${v.range.start.line}:${v.variableName}`), ['1:x', '2:x']);
  });

  test('调试：basalt 调试类型先编，停在 .bsl 的断点上，看得到局部变量', async () => {
    const file = path.join(fixtures, 'debug.bsl');
    const uri = vscode.Uri.file(file);
    const bp = new vscode.SourceBreakpoint(new vscode.Location(uri, new vscode.Position(2, 0)));
    vscode.debug.addBreakpoints([bp]);
    try {
      // 停下的是哪个线程看 stopped 事件（Windows 上进程里还有系统的线程池线程，第一个不一定是主线程）
      const stopped = new Promise<{ session: vscode.DebugSession; threadId: number }>((resolve) => {
        const sub = vscode.debug.registerDebugAdapterTrackerFactory('basalt', {
          createDebugAdapterTracker: (session) => ({
            onDidSendMessage: (m: { type?: string; event?: string; body?: { threadId?: number } }) => {
              if (m.type === 'event' && m.event === 'stopped') (sub.dispose(), resolve({ session, threadId: m.body?.threadId ?? 0 }));
            },
          }),
        });
      });
      assert.ok(await vscode.debug.startDebugging(vscode.workspace.workspaceFolders?.[0], { type: 'basalt', request: 'launch', name: 'basalt: debug.bsl', program: file }));
      const { session, threadId } = await Promise.race([stopped, new Promise<never>((_, reject) => setTimeout(() => reject(new Error('the program did not stop at the breakpoint')), 60000))]);
      if (process.arch === 'x64' && ['win32', 'linux'].includes(process.platform)) {
        assert.strictEqual(session.configuration['basaltNative'], true);
      }
      const trace = await session.customRequest('stackTrace', { threadId });
      const top = trace.stackFrames[0];
      assert.strictEqual(path.basename(top.source.path), 'debug.bsl');
      assert.strictEqual(top.line, 3);
      const value = await session.customRequest('evaluate', { expression: 'x', frameId: top.id, context: 'watch' });
      assert.strictEqual(value.result, '1');
      await vscode.debug.stopDebugging(session);
    } finally {
      vscode.debug.removeBreakpoints([bp]);
    }
  });
});
