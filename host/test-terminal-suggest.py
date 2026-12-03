"""Complete a Git flag through the installed provider in a real Bash terminal."""
from smoke_install import add_e2e_driver, arguments, run_workflow


if __name__ == "__main__":
    args = arguments()
    add_e2e_driver()
    from terminal import Installation
    from dsl import run_case

    run_workflow(Installation(args.install_dir), "terminal-suggest",
                 lambda fixture: run_case("terminal-suggest", fixture))
    print("Accepted --version from the terminal provider and ran git version")
