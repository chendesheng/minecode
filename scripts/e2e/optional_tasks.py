"""Opt-in task runners requiring an existing external node_modules tree."""
import json

from terminal import CTRL_P, ENTER


def task_provider(fixture, kind, dependencies):
    source = fixture.file("task.txt", "TaskFixtureText\n")
    fixture.settings({kind + ".autoDetect": "on", "npm.packageManager": "npm", "npm.scriptRunner": "npm"})
    js = "require('node:fs').writeFileSync('task-output','done')"
    fixture.file("package.json", json.dumps({"scripts": {"e2e-check": f'node -e "{js}"'}}))
    if kind != "npm":
        # The optional providers need their real local task runners installed.
        (fixture.workspace / "node_modules").symlink_to(dependencies.resolve() / "node_modules",
                                                       target_is_directory=True)
        fixture.file("Gruntfile.js", "module.exports = g => g.registerTask('e2e-check', 'Check', () => {" + js + "})")
        fixture.file("gulpfile.js", "exports['e2e-check'] = done => {" + js + "; done()}")
        fixture.file("Jakefile", "desc('Check'); task('e2e-check', () => {" + js + "})")
    with fixture.launch(source) as app:
        app.expect("TaskFixtureText")
        app.wait_host()
        app.send(CTRL_P, ">Tasks: Run Task")
        app.pick_result("Tasks: Run Task")
        app.send(ENTER)
        app.expect("Select a task type")
        app.send(kind)
        app.pick_result(kind)
        app.send(ENTER)
        app.pick_result("e2e-check", timeout=40)
        app.send("e2e-check")
        app.pick_result("e2e-check")
        app.send(ENTER)
        output = fixture.workspace / "task-output"
        app.wait(lambda: output.exists() and output.read_text() == "done", f"{kind} task output", timeout=40)
