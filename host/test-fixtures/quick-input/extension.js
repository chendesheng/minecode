const vscode = require('vscode');

exports.activate = function (context) {
    function command(name, handler) {
        context.subscriptions.push(vscode.commands.registerCommand(name, handler));
    }
    command('fixture.quickPick', async () => {
        const picked = await vscode.window.showQuickPick([
            { label: 'Initial', picked: true },
            { label: 'Group', kind: vscode.QuickPickItemKind.Separator },
            { label: 'Second', description: 'search term' }
        ], { title: 'Fixture picker', placeHolder: 'Select entries', canPickMany: true, matchOnDescription: true });
        return picked?.map(item => item.label).join(',');
    });
    command('fixture.inputBox', async () => vscode.window.showInputBox({
        title: 'Fixture input', prompt: 'Enter a value', value: 'invalid',
        validateInput: async value => value === 'valid' ? undefined : 'Enter valid'
    }));
    command('fixture.persistentPick', () => new Promise(resolve => {
        const pick = vscode.window.createQuickPick();
        const events = [];
        pick.title = 'Persistent picker';
        pick.buttons = [vscode.QuickInputButtons.Back];
        pick.items = [{ label: 'Alpha' }, { label: 'Beta', buttons: [{ iconPath: new vscode.ThemeIcon('gear'), tooltip: 'Configure' }] }];
        pick.onDidTriggerButton(button => events.push('button:' + (button === vscode.QuickInputButtons.Back ? 'Back' : 'Other')));
        pick.onDidTriggerItemButton(event => events.push('itemButton:' + event.item.label));
        pick.onDidChangeValue(value => events.push('value:' + value));
        pick.onDidChangeActive(items => events.push('active:' + items.map(i => i.label).join(',')));
        pick.onDidChangeSelection(items => events.push('selection:' + items.map(i => i.label).join(',')));
        pick.onDidAccept(() => {
            events.push('accept');
            pick.hide();
        });
        pick.onDidHide(() => {
            events.push('hide');
            pick.dispose();
            resolve(events.join('|'));
        });
        pick.show();
    }));
    command('fixture.cancelPick', async () => {
        const source = new vscode.CancellationTokenSource();
        const result = vscode.window.showQuickPick(new Promise(() => {}), { title: 'Cancel pending pick' }, source.token);
        setTimeout(() => source.cancel(), 100);
        const chosen = await result;
        source.dispose();
        return chosen === undefined;
    });
};
