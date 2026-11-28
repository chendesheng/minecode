const vscode = require('vscode');

exports.activate = context => {
    const changed = new vscode.EventEmitter();
    const events = [];
    let revision = 0;
    const provider = {
        onDidChangeTreeData: changed.event,
        getChildren: async element => {
            if (!element) return ['parent', 'leaf'];
            if (element === 'parent') return ['child'];
            return [];
        },
        getTreeItem: element => {
            const item = new vscode.TreeItem(element === 'parent' ? 'Parent' : element === 'child' ? 'Child' : 'Leaf ' + revision,
                element === 'parent' ? vscode.TreeItemCollapsibleState.Collapsed : vscode.TreeItemCollapsibleState.None);
            item.id = element;
            if (element === 'child') item.command = { command: 'fixture.tree.open', title: 'Open child', arguments: [element] };
            return item;
        },
        getParent: element => element === 'child' ? 'parent' : undefined,
    };
    const panel = vscode.window.createTreeView('fixture.panel', {
        treeDataProvider: {
            getChildren: async () => ['panel-row'],
            getTreeItem: element => new vscode.TreeItem(element === 'panel-row' ? 'Panel row' : element),
        },
    });
    panel.onDidChangeVisibility(event => events.push('panel-visible:' + event.visible));
    const view = vscode.window.createTreeView('fixture.tree', { treeDataProvider: provider, showCollapseAll: true });
    view.message = 'Fixture tree message';
    view.onDidChangeVisibility(event => events.push('visible:' + event.visible));
    view.onDidExpandElement(event => events.push('expanded:' + event.element));
    view.onDidChangeSelection(event => events.push('selection:' + event.selection.join(',')));
    context.subscriptions.push(changed, view, panel,
        vscode.commands.registerCommand('fixture.tree.open', element => events.push('open:' + element)),
        vscode.commands.registerCommand('fixture.tree.events', () => events.join('|')),
        vscode.commands.registerCommand('fixture.tree.reveal', async () => {
            await view.reveal('child', { select: true, focus: true });
            return view.selection[0];
        }),
        vscode.commands.registerCommand('fixture.tree.refresh', () => { revision++; changed.fire(undefined); }));
};
