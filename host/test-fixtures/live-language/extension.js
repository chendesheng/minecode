const vscode = require('vscode');
exports.activate = context => {
    const root = vscode.workspace.workspaceFolders[0].uri.fsPath;
    require('node:fs').writeFileSync(require('node:path').join(root, 'activated.txt'), context.extension.id);
    context.subscriptions.push(vscode.languages.registerHoverProvider('live-example', {
        provideHover() { return new vscode.Hover('Hover from live language extension'); }
    }));
};
