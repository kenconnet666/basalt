// basalt 的 VS Code 扩展：高亮靠 TextMate 语法（syntaxes/），诊断、悬停、跳转、引用、大纲、格式化来自 basalt lsp（client.ts），
// 运行、调试、测试的按钮、任务和调试类型在 run.ts。这里只把它们接起来。
import * as vscode from 'vscode';
import type { LanguageClient } from 'vscode-languageclient/node';
import { BasaltClient } from './client';
import { BasaltRunner } from './run';

/** 给测试和别的扩展用 */
export interface BasaltApi {
  readonly client: LanguageClient | undefined;
  readonly runner: BasaltRunner;
}

let client: BasaltClient | undefined;

export async function activate(context: vscode.ExtensionContext): Promise<BasaltApi> {
  const output = vscode.window.createOutputChannel('basalt', { log: true });
  const c = (client = new BasaltClient(output));
  const runner = new BasaltRunner(output);
  context.subscriptions.push(
    output,
    c,
    runner,
    vscode.commands.registerCommand('basalt.restartServer', () => c.restart()),
    vscode.commands.registerCommand('basalt.showOutput', () => output.show()),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration('basalt.path') || e.affectsConfiguration('basalt.languageServer')) void c.restart();
    }),
    // 受限模式（没信任的文件夹）不跑可执行文件；用户信任以后再启动语言服务
    vscode.workspace.onDidGrantWorkspaceTrust(() => void c.start()),
  );
  await c.start();
  return {
    get client() {
      return c.languageClient;
    },
    runner,
  };
}

export async function deactivate(): Promise<void> {
  await client?.stop();
}
