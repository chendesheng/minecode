const vscode = require('vscode');
exports.activate = context => {
    const root = vscode.workspace.workspaceFolders[0].uri.fsPath;
    require('node:fs').writeFileSync(require('node:path').join(root, 'activated.txt'), context.extension.id);
};
