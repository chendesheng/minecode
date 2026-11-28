const vscode = require('vscode');
const windows = process.platform === 'win32';

exports.activate = context => {
    context.subscriptions.push(vscode.window.registerTerminalProfileProvider('fixture.profile', {
        provideTerminalProfile() {
            return new vscode.TerminalProfile({
                name: 'Fixture contributed profile',
                shellPath: windows ? (process.env.ComSpec || 'C:\\Windows\\System32\\cmd.exe') : '/bin/sh',
                shellArgs: windows ? ['/d', '/q'] : []
            });
        }
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.terminal.storeCollection', () => {
        context.environmentVariableCollection.replace('MINECODE_TERMINAL_RESTART', 'retained');
        return true;
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.terminal.readCollection', () => {
        const value = context.environmentVariableCollection.get('MINECODE_TERMINAL_RESTART');
        context.environmentVariableCollection.clear();
        return value?.value === 'retained' && value.type === vscode.EnvironmentVariableMutatorType.Replace;
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.terminal.custom', async () => {
        const write = new vscode.EventEmitter();
        const exit = new vscode.EventEmitter();
        const title = new vscode.EventEmitter();
        let terminal;
        let dimensions;
        let open;
        let input;
        let output = '';
        const started = new Promise(resolve => open = resolve);
        const pty = {
            onDidWrite: write.event,
            onDidClose: exit.event,
            onDidChangeName: title.event,
            open(initialDimensions) {
                dimensions = initialDimensions;
                write.fire('custom-start\r\n');
                title.fire('Custom PTY ready');
                open();
            },
            close() {},
            handleInput(data) {
                input = data;
                write.fire('custom-input=' + data);
                exit.fire(9);
            }
        };
        const subscriptions = [
            vscode.window.onDidWriteTerminalData(event => {
                if (event.terminal === terminal) output += event.data;
            })
        ];
        try {
            const closed = new Promise(resolve => subscriptions.push(vscode.window.onDidCloseTerminal(event => {
                if (event === terminal) resolve(event.exitStatus);
            })));
            terminal = vscode.window.createTerminal({ name: 'Custom PTY', pty });
            terminal.show(true);
            await started;
            terminal.sendText('hello-pty', false);
            const status = await closed;
            return dimensions?.columns > 0 && dimensions?.rows > 0 && input === 'hello-pty' &&
                output.includes('custom-start') && output.includes('custom-input=hello-pty') &&
                status?.code === 9 && status.reason === vscode.TerminalExitReason.Process;
        } finally {
            subscriptions.forEach(disposable => disposable.dispose());
            write.dispose();
            exit.dispose();
            title.dispose();
        }
    }));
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
                shellPath: windows ? (process.env.ComSpec || process.env.COMSPEC || 'C:\\Windows\\System32\\cmd.exe') : '/bin/sh',
                shellArgs: windows ? ['/d', '/q'] : [],
                env: { MINECODE_TERMINAL_FIXTURE: 'base', MINECODE_TERMINAL_OTHER: 'present' }
            });
            const pid = await terminal.processId;
            terminal.show(true);
            terminal.sendText(windows ? 'echo value=%MINECODE_TERMINAL_FIXTURE% other=%MINECODE_TERMINAL_OTHER% & exit /b 7' : 'printf "value=%s other=%s\\n" "$MINECODE_TERMINAL_FIXTURE" "$MINECODE_TERMINAL_OTHER"; exit 7');
            const exit = await closed;
            return opened && pid > 0 && data.includes('value=prefix-base other=present') &&
                exit?.code === 7 && exit.reason === vscode.TerminalExitReason.Process;
        } finally {
            disposables.forEach(disposable => disposable.dispose());
            context.environmentVariableCollection.clear();
        }
    }));
};
