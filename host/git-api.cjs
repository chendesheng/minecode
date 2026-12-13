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
        git: { env: Object.freeze({}) }, repositories: [], state: 'uninitialized', onDidChangeState: initialized.event,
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
    const ref = value => ({
        type: { head: 0, remote_head: 1, tag: 2 }[value.ref_type],
        name: value.name ?? undefined, commit: value.commit ?? undefined, remote: value.remote ?? undefined
    });
    const branch = value => value ? {
        ...ref(value.ref), ahead: value.ahead ?? undefined, behind: value.behind ?? undefined,
        upstream: value.upstream ?? undefined
    } : undefined;
    const date = seconds => seconds == null ? undefined : new Date(seconds * 1000);
    const commit = value => ({
        hash: value.hash, message: value.message, parents: value.parents,
        authorName: value.author_name, authorEmail: value.author_email,
        authorDate: date(value.author_date), commitDate: date(value.commit_date),
        shortStat: value.short_stat ?? undefined
    });
    function change(root, value) {
        const file = name => vscode.Uri.file(path.join(root, name));
        return {
            status: value.status, uri: file(value.path), originalUri: file(value.original ?? value.path),
            renameUri: value.original ? file(value.path) : undefined,
            ...(value.insertions === undefined ? {} : { insertions: value.insertions, deletions: value.deletions })
        };
    }
    function repository(root, changed) {
        const invoke = (method, options) => read(root, method, options);
        const run = (action, options) => invoke('operation', { ...options, action });
        const relative = name => name && path.relative(root, path.resolve(root, name)).split(path.sep).join('/');
        const diff = async (method, ref, other, file) => {
            const value = await invoke(method, { ref, other, path: relative(file) });
            return Array.isArray(value) ? value.map(entry => change(root, entry)) : value;
        };
        const refs = async (method, query = {}, token) => {
            if (token?.isCancellationRequested) throw new vscode.CancellationError();
            const { pattern, ...opts } = query;
            const values = await invoke(method, { ...opts, patterns: pattern ? [pattern].flat() : [] });
            if (token?.isCancellationRequested) throw new vscode.CancellationError();
            return values.map(ref);
        };
        return {
            rootUri: vscode.Uri.file(root), state: { refs: [], onDidChange: changed.event },
            isUsingVirtualFileSystem: false,
            async status() { await read(root); },
            getRefs: (query, token) => refs('getRefs', query, token),
            getBranches: (query, token) => refs('getBranches', query, token),
            async getBranch(ref) { return branch(await invoke('getBranch', { ref })); },
            async getBranchBase(ref) { return branch(await invoke('getBranchBase', { ref })); },
            async getMergeBase(ref, other) { return (await invoke('getMergeBase', { ref, other })) ?? undefined; },
            async getCommit(ref) { return commit(await invoke('getCommit', { ref })); },
            async log(opts = {}) { return (await invoke('log', { ...opts, path: relative(opts.path) })).map(commit); },
            async buffer(ref, file) { return Buffer.from(await invoke('buffer', { ref, path: relative(file) }), 'base64'); },
            async show(ref, file) { return Buffer.from(await invoke('show', { ref, path: relative(file) }), 'base64').toString(); },
            merge: ref => run('merge', { ref }),
            mergeAbort: () => run('mergeAbort'),
            rebase: (ref, options) => run('rebase', { ...options, ref }),
            rebaseAbort: () => run('rebaseAbort'),
            rebaseContinue: () => run('rebaseContinue'),
            checkout: ref => run('checkout', { ref }),
            createBranch: (name, checkout, ref) => run('createBranch', { name, checkout, ref }),
            createStash: options => run('createStash', options),
            applyStash: index => run('applyStash', { index }),
            popStash: index => run('popStash', { index }),
            dropStash: index => run('dropStash', { index }),
            commit: (message, options) => run('commit', { ...options, message }),
            hashObject: data => invoke('hashObject', { data }),
            async add(paths) { await invoke('add', { paths: paths.map(relative) }); },
            async revert(paths) { await invoke('revert', { paths: paths.map(relative) }); },
            diff: cached => invoke('diff', { cached }),
            diffWithHEAD: file => diff('diffWith', 'HEAD', undefined, file),
            diffWith: (ref, file) => diff('diffWith', ref, undefined, file),
            diffIndexWithHEAD: file => diff('diffIndexWith', 'HEAD', undefined, file),
            diffIndexWith: (ref, file) => diff('diffIndexWith', ref, undefined, file),
            diffWithHEADShortStats: file => diff('diffWithHEADShortStats', undefined, undefined, file),
            diffIndexWithHEADShortStats: file => diff('diffIndexWithHEADShortStats', undefined, undefined, file),
            diffBlobs: (ref, other) => diff('diffBlobs', ref, other),
            diffBetween: (ref, other, file) => diff('diffBetween', ref, other, file),
            diffBetweenPatch: (ref, other, file) => diff('diffBetweenPatch', ref, other, file),
            diffBetweenWithStats: (ref, other, file) => diff('diffBetweenWithStats', ref, other, file),
            diffBetweenWithStats2: (ref, file) => diff('diffBetweenWithStats2', ref, undefined, file)
        };
    }
    function update(data) {
        const id = key(data.root);
        let item = repos.get(id);
        const fresh = !item;
        if (!item) {
            const change = new vscode.EventEmitter();
            const repo = repository(data.root, change);
            const committed = new vscode.EventEmitter(), checkedOut = new vscode.EventEmitter();
            repo.onDidCommit = committed.event;
            repo.onDidCheckout = checkedOut.event;
            item = { repo, change, committed, checkedOut, dispose() {
                change.dispose();
                committed.dispose();
                checkedOut.dispose();
            } };
            repo.inputBox = {
                get value() { return item.input; },
                set value(data) {
                    item.input = data;
                    read(repo.rootUri.fsPath, 'setInput', { data }).catch(err => console.error(err));
                }
            };
            repos.set(id, item);
            api.repositories.push(repo);
        }
        const changes = values => values.map(entry => change(data.root, entry));
        item.input = data.input;
        item.repo.kind = data.isWorktree ? 'worktree' : 'repository';
        Object.assign(item.repo.state, {
            HEAD: branch(data.HEAD),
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
            item.dispose();
        }
        for (const repo of data.repositories) if (!repos.has(key(repo.root))) update(repo);
        if (api.state === 'uninitialized') {
            api.state = 'initialized';
            initialized.fire(api.state);
        }
    }
    context.subscriptions.push(vscode.commands.registerCommand('_minecode.git.changed', accept),
        vscode.commands.registerCommand('_minecode.git.input', (root, value) => {
            const item = repos.get(key(root));
            if (item) item.input = value;
        }),
        vscode.commands.registerCommand('_minecode.git.operation', (root, kind) => {
            const item = repos.get(key(root));
            if (item) (kind === 'commit' ? item.committed : item.checkedOut).fire();
        }),
        new vscode.Disposable(() => { for (const item of repos.values()) item.dispose(); }));
    accept(await read());
    return extension;
};
