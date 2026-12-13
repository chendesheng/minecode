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
        const found = [...repo.state.workingTreeChanges, ...repo.state.indexChanges].some(change => change.uri.fsPath.endsWith(path.join('lib', 'probe.rb')));
        if (found) {
            const status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 1000);
            const render = () => { status.text = "Git API " + api.repositories.length + "/" + repo.state.indexChanges.length; };
            context.subscriptions.push(status, repo.state.onDidChange(render));
            render();
            status.show();
        }
        return found;
    }));
};
