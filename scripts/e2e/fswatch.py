"""Native filesystem event logging for a disposable E2E fixture."""
from pathlib import Path
import os
import shutil

from watchdog.events import FileSystemEventHandler
from watchdog.observers import Observer


class FileChanges(FileSystemEventHandler):
    def __init__(self, root, log, artifacts):
        self.root = root
        self.log = log
        self.artifacts = artifacts
        self.observer = Observer()
        self.observer.schedule(self, str(root), recursive=True)

    def start(self):
        self.log.parent.mkdir(parents=True, exist_ok=True)
        self.log.write_text("", encoding="utf-8")
        self.observer.start()

    def close(self):
        self.observer.stop()
        self.observer.join()
        self.artifacts.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(self.log, self.artifacts)

    def record(self, operation, raw_path):
        path = Path(os.fsdecode(raw_path))
        if path.is_relative_to(self.root):
            with self.log.open("a", encoding="utf-8") as stream:
                stream.write(f"{operation} file {path.relative_to(self.root).as_posix()}\n")

    def on_created(self, event):
        if not event.is_directory:
            self.record("create", event.src_path)

    def on_deleted(self, event):
        if not event.is_directory:
            self.record("delete", event.src_path)

    def on_moved(self, event):
        if not event.is_directory:
            # A rename removes the source name and creates the destination.
            self.record("delete", event.src_path)
            self.record("create", event.dest_path)
