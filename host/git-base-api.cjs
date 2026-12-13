// JavaScript callback ownership stays with the host for JS remote providers.
const vscode = require('vscode');
exports.activate = context => {
    const providers = new Set();
    const enablement = new vscode.EventEmitter();
    context.subscriptions.push(enablement, new vscode.Disposable(() => providers.clear()));
    const api = {
        registerRemoteSourceProvider(provider) {
            providers.add(provider);
            return new vscode.Disposable(() => providers.delete(provider));
        },
        async getRemoteSourceActions(url) {
            const actions = await Promise.all([...providers].map(p => p.getRemoteSourceActions?.(url)));
            return actions.filter(Boolean).flat();
        },
        async pickRemoteSource(options = {}) {
            const candidates = [...providers].filter(p => !options.providerName || p.name === options.providerName);
            const items = (await Promise.all(candidates.map(async provider =>
                (await provider.getRemoteSources() ?? []).map(source => ({ label: source.name, description: source.description, source, provider }))
            ))).flat();
            const selected = await vscode.window.showQuickPick(items, { title: options.title, placeHolder: options.placeholder });
            if (!selected) return;
            const value = selected.source.url;
            const url = Array.isArray(value) ? await vscode.window.showQuickPick(value) : value;
            if (!url || !options.branch) return url;
            const branches = await selected.provider.getBranches?.(url);
            return { url, branch: branches?.length ? await vscode.window.showQuickPick(branches) : undefined };
        }
    };
    context.subscriptions.push(vscode.commands.registerCommand('git-base.api.getRemoteSources', api.pickRemoteSource));
    return { enabled: true, onDidChangeEnablement: enablement.event, getAPI(version) {
        if (version !== 1) throw new Error('No API version ' + version + ' found.');
        return api;
    } };
};
