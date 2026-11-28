const vscode = require('vscode');

exports.activate = context => {
    context.subscriptions.push(vscode.commands.registerCommand('fixture.terminal.run', async () => {
        context.environmentVariableCollection.persistent = false;
        context.environmentVariableCollection.prepend('MINECODE_TERMINAL_FIXTURE', 'prefix-');
        let terminal;
        let opened = false;
        let data = '';
        const disposables = [
            vscode.window.onDidOpenTerminal(event => {
                if (event === terminal) opened = true;
            }),
            vscode.window.onDidWriteTerminalData(event => {
                if (event.terminal === terminal) data += event.data;
            })
        ];
        try {
            const closed = new Promise(resolve => disposables.push(vscode.window.onDidCloseTerminal(event => {
                if (event === terminal) resolve(event.exitStatus);
            })));
            terminal = vscode.window.createTerminal({
                name: 'Fixture shell',
                shellPath: '/bin/sh',
                shellArgs: [],
                env: { MINECODE_TERMINAL_FIXTURE: 'base', MINECODE_TERMINAL_OTHER: 'present' }
            });
            const pid = await terminal.processId;
            terminal.show(true);
            terminal.sendText('printf "value=%s other=%s\\n" "$MINECODE_TERMINAL_FIXTURE" "$MINECODE_TERMINAL_OTHER"; exit 7');
            const exit = await closed;
            return opened && pid > 0 && data.includes('value=prefix-base other=present') &&
                exit?.code === 7 && exit.reason === vscode.TerminalExitReason.Process;
        } finally {
            disposables.forEach(disposable => disposable.dispose());
            context.environmentVariableCollection.clear();
        }
    }));
};
