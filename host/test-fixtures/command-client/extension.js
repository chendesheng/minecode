// A second installed extension calls the public command API, including commands
// contributed by other extensions. Results stay in the disposable workspace.
const vscode = require('vscode');
const fs = require('node:fs/promises');
const path = require('node:path');

exports.activate = context => {
  context.subscriptions.push(vscode.commands.registerCommand('fixture.invoke', async () => {
    const root = vscode.workspace.workspaceFolders[0].uri.fsPath;
    const request = JSON.parse(await fs.readFile(path.join(root, 'request.json'), 'utf8'));
    const result = path.join(root, 'result.json');
    try {
      if (request.extension) await vscode.extensions.getExtension(request.extension).activate();
      const args = (request.args || []).map(value =>
        value === '$document' ? vscode.window.activeTextEditor.document.uri.toString() :
        typeof value === 'string' && value.startsWith('$file:') ?
          vscode.Uri.joinPath(vscode.workspace.workspaceFolders[0].uri, value.slice(6)).toString() : value);
      // Exercise a large command argument. The integration suite also checks the RPC transport.
      if (request.largeEcho) args.push('x'.repeat(1024 * 1024));
      let value = request.command ? await vscode.commands.executeCommand(request.command, ...args) : true;
      if (request.largeEcho) {
        value = value.value === args[0] && value.background === 'background fixture' &&
          value.missingRejected && value.activeUnchanged && value.backgroundHidden && !value.missingMirrored;
      }
      await fs.writeFile(result, JSON.stringify(value ?? null));
    } catch (error) {
      await fs.writeFile(result, JSON.stringify({ error: error.message }));
      throw error;
    }
  }));
};
