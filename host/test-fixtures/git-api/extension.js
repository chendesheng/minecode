const vscode = require('vscode');
const path = require('node:path');

exports.activate = context => {
    context.subscriptions.push(vscode.commands.registerCommand('fixture.git.repository', async () => {
        const git = vscode.extensions.getExtension('vscode.git');
        const api = (await git.activate()).getAPI(1);
        const root = vscode.workspace.workspaceFolders[0].uri.fsPath;
        const normalize = value => process.platform === "win32" ? path.resolve(value).toLowerCase() : path.resolve(value);
        const matches = repo => normalize(repo.rootUri.fsPath) === normalize(root);
        let repo = api.repositories.find(matches);
        if (!repo) {
            repo = await new Promise((resolve, reject) => {
                const sub = api.onDidOpenRepository(opened => {
                    if (!matches(opened)) return;
                    clearTimeout(timeout);
                    sub.dispose();
                    resolve(opened);
                });
                const timeout = setTimeout(() => {
                    sub.dispose();
                    reject(new Error('Git API did not open the actual workspace repository'));
                }, 10000);
            });
        }
        await repo.status();
        return repo.state.workingTreeChanges.some(change => change.uri.fsPath.endsWith(path.join('lib', 'probe.rb')));
    }));
};
