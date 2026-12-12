const vscode = require('vscode');

exports.activate = async function (context) {
    // Exercise the wait for activation as well as the provider promise.
    await new Promise(resolve => setTimeout(resolve, 20));
    context.subscriptions.push(vscode.tasks.registerTaskProvider('fixture', {
        async provideTasks() {
            await new Promise(resolve => setTimeout(resolve, 20));
            return [new vscode.Task({ type: 'fixture' }, vscode.TaskScope.Workspace,
                'Fixture task', 'fixture', new vscode.ProcessExecution('echo', ['fixture']))];
        },
        resolveTask() {}
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.task.custom', async () => {
        let opened = false;
        let processStarted = false;
        let processEnded = false;
        const emitter = new vscode.EventEmitter();
        const closed = new vscode.EventEmitter();
        const task = new vscode.Task({ type: 'fixture-custom', name: 'custom' }, vscode.TaskScope.Workspace, 'Custom task', 'fixture',
            new vscode.CustomExecution(async () => ({
                onDidWrite: emitter.event,
                onDidClose: closed.event,
                open(dimensions) {
                    opened = dimensions?.columns > 0 && dimensions?.rows > 0;
                    emitter.fire('actual custom task\r\n');
                    setTimeout(() => closed.fire(0), 30);
                },
                close() {}
            })));
        // The fixture checks teardown after the custom PTY closes.
        task.presentationOptions = { close: true };
        const subscriptions = [];
        try {
            const ended = new Promise(resolve => {
                subscriptions.push(vscode.tasks.onDidStartTaskProcess(event => {
                    if (event.execution.task.name === task.name && event.processId === -1) processStarted = true;
                }));
                subscriptions.push(vscode.tasks.onDidEndTaskProcess(event => {
                    if (event.execution.task.name === task.name && event.exitCode === 0) processEnded = true;
                }));
                subscriptions.push(vscode.tasks.onDidEndTask(event => {
                    if (event.execution.task.name === task.name) resolve(opened && processStarted && processEnded);
                }));
            });
            await vscode.tasks.executeTask(task);
            return await ended;
        } finally {
            subscriptions.forEach(disposable => disposable.dispose());
            emitter.dispose();
            closed.dispose();
        }
    }));
    context.subscriptions.push(vscode.commands.registerCommand('fixture.task.execute', async () => {
        const found = await vscode.tasks.fetchTasks({ type: 'fixture' });
        if (!found.some(task => task.name === 'Fixture task')) return false;
        const windows = process.platform === 'win32';
        const shell = windows ? (process.env.ComSpec || 'C:\\Windows\\System32\\cmd.exe') : '/bin/sh';
        const args = windows ? ['/d', '/c', 'echo fixture-task & exit /b 7'] : ['-c', 'printf "fixture-task\\n"; exit 7'];
        const task = new vscode.Task({ type: 'fixture-run' }, vscode.TaskScope.Workspace, 'Actual native task', 'fixture',
            new vscode.ProcessExecution(shell, args));
        const events = [];
        // This fixture checks terminal teardown, including the nonzero exit.
        task.presentationOptions = { close: true };
        const subscriptions = [];
        try {
            const ended = new Promise(resolve => {
                subscriptions.push(vscode.tasks.onDidStartTask(event => {
                    if (event.execution.task.name === task.name) events.push('start');
                }));
                subscriptions.push(vscode.tasks.onDidStartTaskProcess(event => {
                    if (event.execution.task.name === task.name && event.processId > 0) events.push('process-start');
                }));
                subscriptions.push(vscode.tasks.onDidEndTaskProcess(event => {
                    if (event.execution.task.name === task.name && event.exitCode === 7) events.push('process-end');
                }));
                subscriptions.push(vscode.tasks.onDidEndTask(event => {
                    if (event.execution.task.name === task.name) {
                        events.push('end');
                        resolve(events.join(',') === 'start,process-start,process-end,end');
                    }
                }));
            });
            await vscode.tasks.executeTask(task);
            return await ended;
        } finally {
            subscriptions.forEach(disposable => disposable.dispose());
        }
    }));
};
