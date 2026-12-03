"""Installed task workflow; optionally include real Grunt, Gulp and Jake runners."""
from smoke_install import add_e2e_driver, arguments, run_workflow


if __name__ == "__main__":
    args = arguments(with_task_dependencies=True)
    add_e2e_driver()
    from terminal import Installation
    from dsl import run_case
    from optional_tasks import task_provider

    installation = Installation(args.install_dir)
    providers = ("npm", "grunt", "gulp", "jake") if args.dependencies else ("npm",)
    for provider in providers:
        if provider == "npm":
            run_workflow(installation, provider, lambda fixture: run_case("tasks", fixture))
        else:
            run_workflow(installation, provider,
                         lambda fixture: task_provider(fixture, provider, args.dependencies))
        print(f"{provider}: discovered and executed e2e-check", flush=True)
