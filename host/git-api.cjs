// Object identity, URI revival and VS Code events for JavaScript dependents.
// The window owns the Git process, repository lifecycle and all SCM providers.
const vscode = require('vscode');
const path = require('node:path');

exports.activate = async context => {
    const event = () => {
        const emitter = new vscode.EventEmitter();
        context.subscriptions.push(emitter);
        return emitter;
    };
    const opened = event(), closed = event(), enabled = event(), initialized = event();
    const repos = new Map();
    const read = (...args) => vscode.commands.executeCommand('_minecode.git.state', ...args);
    const key = value => process.platform === 'win32' ? path.resolve(value).toLowerCase() : path.resolve(value);
    const api = {
        git: {}, repositories: [], state: 'uninitialized', onDidChangeState: initialized.event,
        onDidOpenRepository: opened.event, onDidCloseRepository: closed.event,
        getRepository(uri) {
            const file = key(uri.fsPath);
            return api.repositories.filter(repo => {
                const relative = path.relative(key(repo.rootUri.fsPath), file);
                return !path.isAbsolute(relative) && relative !== '..' && !relative.startsWith('..' + path.sep);
            }).sort((a,b) => b.rootUri.fsPath.length - a.rootUri.fsPath.length)[0] ?? null;
        },
        async getRepositoryRoot(uri) { return api.getRepository(uri)?.rootUri ?? null; },
        toGitUri(uri, ref) { return uri.with({ scheme: 'git', query: JSON.stringify({ path: uri.fsPath, ref }) }); }
    };
    const extension = {
        enabled: false, onDidChangeEnablement: enabled.event,
        getAPI(version) {
            if (!extension.enabled) throw new Error('Git model not found');
            if (version !== 1) throw new Error('No API version ' + version + ' found.');
            return api;
        },
        async getGitPath() { return api.git.path; },
        async getRepositories() { return api.repositories; }
    };
    function update(data) {
        const id = key(data.root);
        let item = repos.get(id);
        const fresh = !item;
        if (!item) {
            const change = new vscode.EventEmitter();
            const repo = {
                rootUri: vscode.Uri.file(data.root),
                state: { onDidChange: change.event },
                isUsingVirtualFileSystem: false,
                async status() { await read(data.root); }
            };
            item = { repo, change };
            repos.set(id, item);
            api.repositories.push(repo);
        }
        const file = name => vscode.Uri.file(path.join(data.root, name));
        const changes = values => values.map(value => ({
            status: value.status, uri: file(value.path), originalUri: file(value.original ?? value.path),
            renameUri: value.original ? file(value.path) : undefined
        }));
        const head = data.HEAD;
        Object.assign(item.repo.state, {
            HEAD: head ? { ...head.ref, type: 0, ahead: head.ahead, behind: head.behind, upstream: head.upstream ?? undefined } : undefined,
            remotes: data.remotes.map(r => ({ name: r.name, fetchUrl: r.fetch_url, pushUrl: r.push_url, isReadOnly: r.is_read_only })),
            submodules: data.submodules, worktrees: data.worktrees,
            indexChanges: changes(data.indexChanges), workingTreeChanges: changes(data.workingTreeChanges),
            untrackedChanges: changes(data.untrackedChanges), mergeChanges: changes(data.mergeChanges)
        });
        if (fresh) opened.fire(item.repo);
        else item.change.fire();
    }
    function accept(data) {
        if (data.root) return update(data);
        api.git.path = data.path;
        if (extension.enabled !== data.enabled) {
            extension.enabled = data.enabled;
            enabled.fire(data.enabled);
        }
        const roots = new Set(data.repositories.map(repo => key(repo.root)));
        for (const [id, item] of repos) {
            if (roots.has(id)) continue;
            repos.delete(id);
            api.repositories.splice(api.repositories.indexOf(item.repo), 1);
            closed.fire(item.repo);
            item.change.dispose();
        }
        for (const repo of data.repositories) if (!repos.has(key(repo.root))) update(repo);
        if (api.state === 'uninitialized') {
            api.state = 'initialized';
            initialized.fire(api.state);
        }
    }
    context.subscriptions.push(vscode.commands.registerCommand('_minecode.git.changed', accept),
        new vscode.Disposable(() => { for (const item of repos.values()) item.change.dispose(); }));
    accept(await read());
    return extension;
};
