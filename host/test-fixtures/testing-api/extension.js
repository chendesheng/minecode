const vscode = require('vscode');

function descendants(items) {
    const result = [];
    function visit(item) {
        result.push(item);
        if (item.children) item.children.forEach(child => visit(child));
    }
    items.forEach(visit);
    return result;
}

exports.activate = context => {
    const controller = vscode.tests.createTestController('fixture-testing', 'Fixture testing');
    context.subscriptions.push(controller);
    const uri = vscode.Uri.joinPath(context.extensionUri, 'extension.js');
    const suite = controller.createTestItem('suite', 'Fixture suite', uri);
    const passed = controller.createTestItem('pass', 'Fixture passing', uri);
    const failed = controller.createTestItem('fail', 'Fixture failing', uri);
    failed.range = new vscode.Range(0, 0, 0, 1);
    suite.children.add(passed);
    suite.children.add(failed);
    controller.items.add(suite);
    let refreshCount = 0;
    controller.refreshHandler = async token => {
        const count = ++refreshCount;
        await vscode.commands.executeCommand('setContext', 'fixture.testing.refreshStarted', count);
        await new Promise(resolve => {
            let cancellation;
            const timer = setTimeout(() => {
                cancellation?.dispose();
                suite.label = 'Fixture suite refreshed ' + count;
                resolve();
            }, count === 1 ? 20 : 5000);
            cancellation = token.onCancellationRequested(() => {
                clearTimeout(timer);
                cancellation.dispose();
                void vscode.commands.executeCommand('setContext', 'fixture.testing.refreshCanceled', count);
                resolve();
            });
        });
    };
    let slow;
    context.subscriptions.push(vscode.commands.registerCommand('fixture.testing.addSlow', () => {
        slow = controller.createTestItem('slow', 'Fixture slow', uri);
        suite.children.add(slow);
    }));
    const profile = controller.createRunProfile('Run fixture', vscode.TestRunProfileKind.Run, async (request, token) => {
        const run = controller.createTestRun(request, 'Fixture test run');
        const includes = item => !request.include || request.include.includes(suite) || request.include.includes(item);
        if (slow && includes(slow)) {
            run.started(slow);
            await vscode.commands.executeCommand('setContext', 'fixture.testing.runStarted', true);
            await new Promise(resolve => {
                let cancellation;
                const timer = setTimeout(() => {
                    cancellation?.dispose();
                    run.failed(slow, new vscode.TestMessage('run handler token was not canceled'));
                    resolve();
                }, 30000);
                cancellation = token.onCancellationRequested(() => {
                    clearTimeout(timer);
                    cancellation.dispose();
                    void vscode.commands.executeCommand('setContext', 'fixture.testing.runHandlerCanceled', true);
                    run.skipped(slow);
                    resolve();
                });
            });
        }
        if (includes(passed)) {
            run.enqueued(passed);
            run.started(passed);
            run.passed(passed, 4);
            run.appendOutput('passed-only output\n', undefined, passed);
        }
        if (includes(failed)) {
            run.started(failed);
            const message = new vscode.TestMessage('fixture assertion failed');
            message.location = new vscode.Location(uri, failed.range);
            run.failed(failed, message, 9);
            run.appendOutput('failed-only output\n', new vscode.Location(uri, failed.range), failed);
        }
        run.appendOutput('fixture test output\r\n');
        run.appendOutput(Uint8Array.of(0, 255, 65));
        run.end();
    }, true);
    context.subscriptions.push(profile);
    context.subscriptions.push(vscode.commands.registerCommand('fixture.testing.run', async () => {
        const observer = vscode.tests.createTestObserver();
        try {
            await new Promise(resolve => {
                if (observer.tests.some(item => item.label === 'Fixture testing')) {
                    resolve();
                    return;
                }
                const subscription = observer.onDidChangeTest(event => {
                    if (event.added.some(item => item.label === 'Fixture failing') || observer.tests.some(item => item.label === 'Fixture testing')) {
                        subscription.dispose();
                        resolve();
                    }
                });
            });
            const published = new Promise(resolve => {
                const subscription = vscode.tests.onDidChangeTestResults(() => {
                    subscription.dispose();
                    resolve();
                });
            });
            await vscode.tests.runTests(new vscode.TestRunRequest([passed, failed], [], profile));
            await published;
            const snapshot = descendants(vscode.tests.testResults[0]?.results || []);
            const pass = snapshot.find(item => item.label === 'Fixture passing');
            const fail = snapshot.find(item => item.label === 'Fixture failing');
            return pass?.taskStates[0]?.state === vscode.TestResultState.Passed &&
                fail?.taskStates[0]?.state === vscode.TestResultState.Failed &&
                fail.taskStates[0].messages[0]?.message === 'fixture assertion failed';
        } finally {
            observer.dispose();
        }
    }));
};
