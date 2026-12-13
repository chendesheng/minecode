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
        const exercise = vscode.workspace.getConfiguration('fixture').get('exerciseGitApi');
        if (found && exercise) {
            const file = path.join(root, 'lib', 'probe.rb');
            const head = repo.state.HEAD;
            const [tip] = await repo.log({ maxEntries: 1, path: file, shortStats: true });
            const commit = await repo.getCommit('HEAD');
            const refs = await repo.getRefs({ pattern: ['heads'] });
            const branches = await repo.getBranches({ remote: false });
            const current = await repo.getBranch(head.name);
            const base = await repo.getMergeBase('HEAD', tip.hash);
            if (tip.hash !== base || commit.hash !== tip.hash || current.commit !== tip.hash ||
                !(commit.authorDate instanceof Date) || tip.message.trim() !== 'Seed' ||
                !refs.some(r => r.name === head.name && r.type === 0) ||
                !branches.some(b => b.commit === tip.hash)) throw new Error('Unexpected Git history');
            const content = await repo.buffer('HEAD', file);
            if (content.toString() !== 'before\n' || await repo.show('HEAD', 'lib/probe.rb') !== content.toString() ||
                !(await repo.hashObject(content.toString())).match(/^[a-f0-9]{40,64}$/)) throw new Error('Unexpected Git blob');
            const changes = await repo.diffWithHEAD();
            const stats = await repo.diffBetweenWithStats2('HEAD', file);
            if (changes.length !== 1 || stats[0]?.insertions !== 1 || stats[0]?.deletions !== 1 ||
                !(await repo.diffWithHEAD(file)).includes('+after') ||
                (await repo.diffWithHEADShortStats(file)).files !== 1) throw new Error('Unexpected Git diff');
            if (!repo.state.indexChanges.length) {
                await repo.add([file]);
                if (!(await repo.diff(true)).includes('+after')) throw new Error('Missing staged edit');
                await repo.revert([file]);
                if (!(await repo.diff()).includes('+after')) throw new Error('Missing unstaged edit');
            }
        }
        if (exercise) repo.inputBox.value = 'ApiDraft';
        if (found) {
            const status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 1000);
            const render = () => { status.text = (exercise ? "Verified " : "") + "Git API " + api.repositories.length + "/" + repo.state.indexChanges.length; };
            context.subscriptions.push(status, repo.state.onDidChange(render));
            render();
            status.show();
        }
        return found;
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.git.operations', async () => {
        const api = vscode.extensions.getExtension('vscode.git').exports.getAPI(1);
        const repo = api.getRepository(vscode.workspace.workspaceFolders[0].uri);
        if (repo.inputBox.value !== 'UserEdit') throw new Error('SCM input did not reach Git API');
        const status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 1001);
        const checkout = new Promise(resolve => context.subscriptions.push(repo.onDidCheckout(resolve)));
        const committed = new Promise(resolve => context.subscriptions.push(repo.onDidCommit(resolve)));
        context.subscriptions.push(status);
        await repo.createBranch('fromapi', false);
        await repo.checkout('fromapi');
        await checkout;
        await repo.commit(repo.inputBox.value);
        await committed;
        if ((await repo.getCommit('HEAD')).message.trim() !== 'UserEdit') throw new Error('Git commit failed');
        status.text = 'API events received';
        status.show();
    }));
};
