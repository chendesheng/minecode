const vscode = require('vscode');
const path = require('path');

const commandCalls = [];
let watcherEvents = [];
let watcher;

function workspaceRoot(uri) {
  const folder = vscode.workspace.getWorkspaceFolder(uri);
  return folder ? folder.uri.fsPath : undefined;
}

function matchesExclude(name, exclude) {
  if (!exclude || typeof exclude !== 'object') return false;
  return Object.keys(exclude).some((pattern) => {
    if (!exclude[pattern]) return false;
    if (pattern === name) return true;
    if (pattern.startsWith('**/') && pattern.slice(3) === name) return true;
    if (pattern.endsWith('/*') && name.startsWith(pattern.slice(0, -1))) return true;
    return false;
  });
}

function pathTextBeforePosition(document, position) {
  const line = document.lineAt(position.line).text;
  const before = line.substring(0, position.character);
  const quote = Math.max(before.lastIndexOf('"'), before.lastIndexOf("'"), before.lastIndexOf('`'));
  return quote >= 0 ? before.substring(quote + 1) : null;
}

function resolveLookup(document, typed, config) {
  const slash = Math.max(typed.lastIndexOf('/'), typed.lastIndexOf('\\'));
  if (slash < 0) return null;
  const directoryText = typed.substring(0, slash + 1);
  const prefix = typed.substring(slash + 1);
  const documentDirectory = path.dirname(document.uri.fsPath);
  const mappings = config.get('mappings') || {};
  for (const key of Object.keys(mappings)) {
    if (!typed.startsWith(key)) continue;
    const remainder = typed.substring(key.length);
    const remainderSlash = Math.max(remainder.lastIndexOf('/'), remainder.lastIndexOf('\\'));
    const relativeDirectory = remainderSlash >= 0 ? remainder.substring(0, remainderSlash + 1) : '';
    const mapped = String(mappings[key]).replace(/\$\{workspaceFolder\}/g, workspaceRoot(document.uri) || '');
    return { directory: path.join(mapped, relativeDirectory), prefix };
  }
  let directory;
  if (path.isAbsolute(directoryText)) directory = directoryText;
  else if (directoryText.startsWith('~/') || directoryText === '~') {
    directory = path.join(require('os').homedir(), directoryText.substring(1));
  } else directory = path.join(documentDirectory, directoryText);
  return { directory, prefix };
}

async function providePathItems(document, position) {
  const config = vscode.workspace.getConfiguration('pathCompletionFixture', document.uri);
  const filesConfig = vscode.workspace.getConfiguration('files', document.uri);
  const typed = pathTextBeforePosition(document, position);
  if (typed === null) return [];
  const lookup = resolveLookup(document, typed, config);
  if (!lookup) return [];

  let entries;
  try {
    entries = await vscode.workspace.fs.readDirectory(vscode.Uri.file(lookup.directory));
  } catch {
    return [];
  }

  const showHidden = config.get('showHiddenFiles');
  const autoSlash = config.get('autoSlashAfterDirectory');
  const autoTrigger = config.get('autoTriggerNextSuggestion');
  const commandOnAccept = config.get('commandOnAccept');
  const exclude = filesConfig.get('exclude');
  const range = new vscode.Range(position.line, position.character - lookup.prefix.length, position.line, position.character);
  const items = [];
  for (const [name] of entries) {
    if (!showHidden && name.startsWith('.')) continue;
    if (matchesExclude(name, exclude)) continue;
    const stat = await vscode.workspace.fs.stat(vscode.Uri.file(path.join(lookup.directory, name)));
    const isDirectory = stat.type === vscode.FileType.Directory;
    const item = new vscode.CompletionItem(name, isDirectory ? vscode.CompletionItemKind.Folder : vscode.CompletionItemKind.File);
    item.range = range;
    item.sortText = `${isDirectory ? 'a' : 'b'}_${name}`;
    item.insertText = isDirectory && (autoSlash || autoTrigger) ? `${name}/` : name;
    if (commandOnAccept) {
      item.command = { title: 'Path command', command: 'fixture.pathCommand', arguments: [name] };
    } else if (isDirectory && autoTrigger) {
      item.command = { title: 'Trigger suggest', command: 'editor.action.triggerSuggest' };
    }
    items.push(item);
  }
  return items;
}

function activate(context) {
  context.subscriptions.push(vscode.languages.registerCompletionItemProvider('*', {
    provideCompletionItems(document, position) {
      return providePathItems(document, position);
    }
  }, '/', '"', "'"));

  context.subscriptions.push(vscode.languages.registerCompletionItemProvider({
    language: 'javascript',
    scheme: 'file'
  }, {
    provideCompletionItems(document) {
      if (!document.lineAt(0).text.includes('/*js-probe*/')) return [];
      const item = new vscode.CompletionItem('js-selector-item', vscode.CompletionItemKind.Text);
      item.command = {
        title: 'Path command',
        command: 'fixture.pathCommand',
        arguments: ['js-probe', 7]
      };
      return [item];
    }
  }, '/', '"', "'"));

  context.subscriptions.push(vscode.languages.registerCompletionItemProvider({
    pattern: '**/*.nix',
    scheme: 'file'
  }, {
    provideCompletionItems() {
      return [new vscode.CompletionItem('nix-selector-item', vscode.CompletionItemKind.Text)];
    }
  }, '/'));

  context.subscriptions.push(vscode.commands.registerCommand('fixture.pathCommand', (...args) => {
    commandCalls.push(args.map(arg => {
      if (arg && typeof arg === 'object' && arg.fsPath) return arg.fsPath;
      if (Buffer.isBuffer(arg) || arg instanceof Uint8Array) return Buffer.from(arg).toString();
      try { return JSON.parse(JSON.stringify(arg)); } catch { return String(arg); }
    }));
    return args.length > 0 ? String(args[0]) : null;
  }));

  context.subscriptions.push(vscode.commands.registerCommand('fixture.pathCommandCalls', () => commandCalls));

  context.subscriptions.push(vscode.commands.registerCommand('fixture.pathProbe', async (folderString) => {
    const folder = vscode.Uri.parse(folderString);
    const entries = await vscode.workspace.fs.readDirectory(folder);
    const stats = [];
    for (const [name, type] of entries) {
      const stat = await vscode.workspace.fs.stat(vscode.Uri.joinPath(folder, name));
      stats.push({ name, type, statType: stat.type, size: stat.size });
    }
    let tsconfig = null;
    try {
      tsconfig = Buffer.from(await vscode.workspace.fs.readFile(vscode.Uri.joinPath(folder, 'tsconfig.json'))).toString();
    } catch {}
    const found = await vscode.workspace.findFiles(
      new vscode.RelativePattern(folder, '**/*.json'),
      new vscode.RelativePattern(folder, '**/skip/**')
    );
    const config = vscode.workspace.getConfiguration('pathCompletionFixture', folder);
    const filesConfig = vscode.workspace.getConfiguration('files', folder);
    const workspaceFolder = vscode.workspace.getWorkspaceFolder(folder);
    if (!watcher) {
      watcher = vscode.workspace.createFileSystemWatcher(new vscode.RelativePattern(folder, '*.watch'));
      watcher.onDidCreate(uri => watcherEvents.push(`created:${path.basename(uri.fsPath)}`));
      watcher.onDidChange(uri => watcherEvents.push(`changed:${path.basename(uri.fsPath)}`));
      watcher.onDidDelete(uri => watcherEvents.push(`deleted:${path.basename(uri.fsPath)}`));
    }
    return {
      entries: entries.map(([name, type]) => ({ name, type })),
      stats,
      tsconfig,
      found: found.map(uri => path.relative(folder.fsPath, uri.fsPath).split(path.sep).join('/')).sort(),
      showHiddenFiles: config.get('showHiddenFiles'),
      mappings: config.get('mappings'),
      exclude: filesConfig.get('exclude'),
      workspaceFolder: workspaceFolder ? workspaceFolder.uri.fsPath : null
    };
  }));

  context.subscriptions.push(vscode.commands.registerCommand('fixture.pathWatcherEvents', () => watcherEvents));
}

function deactivate() {
  if (watcher) watcher.dispose();
}

module.exports = { activate, deactivate };
