// Bun/Node launcher for the pinned VS Code extension host.
//
// This replaces `src/vs/workbench/api/node/extensionHostProcess.ts`: it owns
// the local IPC transport (with legacy fd 3/4 fallback), the handshake and the
// trimmed service registrations, then hands the RPC stream to the unmodified
// upstream `ExtensionHostMain`. It does not vendor VS Code sources.
//
// The upstream bootstrap guards are installed here: the `natives` module
// blocklist and the process.exit/process.crash protection. The launcher's own
// controlled exits use the captured nativeExit.

import * as fs from 'node:fs';
import * as net from 'node:net';
import * as path from 'node:path';
import nodeModule from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { ExtensionHostMain } from '../vscode/src/vs/workbench/api/common/extensionHostMain.js';
import type { IMessagePassingProtocol } from '../vscode/src/vs/base/parts/ipc/common/ipc.js';
import { ExtHostConnectionType, IPCExtHostConnection, readExtHostConnection } from '../vscode/src/vs/workbench/services/extensions/common/extensionHostEnv.js';
import type { IExtensionHostInitData } from '../vscode/src/vs/workbench/services/extensions/common/extensionHostProtocol.js';
import { Promises } from '../vscode/src/vs/base/node/pfs.js';
import '../vscode/src/vs/workbench/api/common/extHost.common.services.js';
import '../vscode/src/vs/workbench/api/node/extHost.node.services.js';
import { ExtHostLoggerService as RpcExtHostLoggerService } from '../vscode/src/vs/workbench/api/common/extHostLoggerService.js';
import { ILoggerService, type ILoggerResource } from '../vscode/src/vs/platform/log/common/log.js';
import { registerSingleton, InstantiationType } from '../vscode/src/vs/platform/instantiation/common/extensions.js';
import type { URI } from '../vscode/src/vs/base/common/uri.js';

// VS Code's Node extension host uses synchronous `module.registerHooks()` to
// redirect imports of `vscode` to a per-extension data URL. Bun 1.5.0 (the
// minimum supported version) implements runtime `Bun.plugin` onResolve hooks
// for bare specifiers but does not expose
// `module.registerHooks()`. Adapt the synchronous resolve hook to Bun's plugin
// API so the unmodified upstream extension host runs under Bun as well.
function installBunModuleHooksShim(): void {
	const bun = (globalThis as { Bun?: { plugin(plugin: unknown): unknown } }).Bun;
	if (!bun) {
		return;
	}
	const moduleApi = nodeModule as typeof nodeModule & {
		registerHooks?: unknown;
		_load?: unknown;
		prototype: { require: (this: unknown, request: string) => unknown };
	};

	interface ResolveContext {
		conditions: string[];
		importAttributes: Record<string, string>;
		parentURL: string;
	}
	interface ResolveResult {
		url: string;
		format?: string;
		shortCircuit?: boolean;
	}
	type ResolveHook = (specifier: string, context: ResolveContext, nextResolve: (specifier: string, context?: ResolveContext) => unknown) => unknown;
	interface Hook {
		active: boolean;
		resolve?: ResolveHook;
	}
	interface BunResolveArgs {
		path: string;
		importer?: string;
		resolveDir?: string;
		conditions?: string[];
	}
	interface BunOnResolveResult {
		path: string;
		namespace?: string;
	}
	interface BunBuild {
		onResolve(options: { filter: RegExp }, callback: (args: BunResolveArgs) => BunOnResolveResult | undefined): void;
		onLoad(options: { filter: RegExp; namespace?: string }, callback: (args: { path: string }) => { contents: string; loader: 'js' } | undefined): void;
	}

	if (typeof moduleApi.registerHooks !== 'function') {
		const hooks: Hook[] = [];
		const virtualSources = new Map<string, string>();
		const defaultResolution = {};
		const namespace = 'minecode-bun-module-hooks';
		let nextVirtualId = 0;
		let pluginRegistered = false;

		const ensurePlugin = (): void => {
			if (pluginRegistered) {
				return;
			}
			pluginRegistered = true;
			bun.plugin({
				name: namespace,
				setup(build: BunBuild) {
					build.onResolve({ filter: /.*/ }, (args) => {
						if (hooks.length === 0) {
							return undefined;
						}
						const importer = args.importer;
						const parentURL = importer
							? (importer.startsWith('file:') || importer.startsWith('data:') || importer.startsWith('node:')
								? importer
								: pathToFileURL(path.resolve(importer)).href)
							: pathToFileURL(path.resolve(args.resolveDir ?? process.cwd())).href;
						const context: ResolveContext = { conditions: args.conditions ?? [], importAttributes: {}, parentURL };
						for (let index = hooks.length - 1; index >= 0; index--) {
							const hook = hooks[index];
							if (!hook.active || !hook.resolve) {
								continue;
							}
							const result = hook.resolve(args.path, context, () => defaultResolution) as Partial<ResolveResult> | undefined;
							if (!result || result === defaultResolution || typeof result.url !== 'string') {
								continue;
							}
							const url = result.url;
							if (url.startsWith('data:')) {
								const comma = url.indexOf(',');
								if (comma >= 0) {
									const metadata = url.slice(5, comma);
									const payload = url.slice(comma + 1);
									const source = /;base64/i.test(metadata)
										? Buffer.from(payload, 'base64').toString('utf8')
										: decodeURIComponent(payload);
									const key = `virtual:${nextVirtualId++}`;
									virtualSources.set(key, source);
									return { path: key, namespace };
								}
							}
							if (url.startsWith('file:')) {
								return { path: fileURLToPath(url) };
							}
							return { path: url };
						}
						return undefined;
					});
					build.onLoad({ filter: /.*/, namespace }, (args) => {
						const contents = virtualSources.get(args.path);
						return contents === undefined ? undefined : { contents, loader: 'js' };
					});
				},
			});
		};

		moduleApi.registerHooks = (options: { resolve?: ResolveHook }) => {
			ensurePlugin();
			const hook: Hook = { active: true, resolve: options.resolve };
			hooks.push(hook);
			return {
				deregister() {
					hook.active = false;
				},
			};
		};
	}

	// Bun's module._load is a no-op, but VS Code patches it to provide
	// `@vscode/internal-github` and module aliases to CommonJS extensions.
	// Route Module.prototype.require through the installed override and make
	// its captured original loader call Bun's native require.
	const nativeRequire = moduleApi.prototype.require;
	if (typeof nativeRequire === 'function' && typeof moduleApi._load === 'function') {
		type LoadHook = (this: unknown, request: string, parent: unknown, isMain?: boolean) => unknown;
		let installedLoad: LoadHook | undefined;
		const nativeLoad: LoadHook = function(request, parent) {
			if (parent !== null && typeof parent === 'object' && typeof (parent as { filename?: unknown }).filename === 'string') {
				return nativeRequire.call(parent, request);
			}
			return nativeRequire.call(moduleApi, request);
		};
		Object.defineProperty(moduleApi, '_load', {
			configurable: true,
			enumerable: true,
			get() {
				return installedLoad ?? nativeLoad;
			},
			set(load: LoadHook) {
				installedLoad = load;
			},
		});
		moduleApi.prototype.require = function(this: unknown, request: string) {
			if (installedLoad && this !== null && typeof this === 'object' && typeof (this as { filename?: unknown }).filename === 'string') {
				return installedLoad.call(this, request, this, false);
			}
			return nativeRequire.call(this, request);
		};
	}
}

installBunModuleHooksShim();

// Upstream `extensionHostProcess.ts`: block the "natives" module in every
// extension, including nested NPM dependencies.
function installNativesBlocklist(): void {
	const moduleApi = nodeModule as unknown as { _load?: (...args: unknown[]) => unknown };
	const originalLoad = moduleApi._load;
	if (typeof originalLoad !== 'function') {
		return;
	}
	moduleApi._load = function (this: unknown, request: string): unknown {
		if (request === 'natives') {
			throw new Error('Either the extension or an NPM dependency is using the [unsupported "natives" node module](https://go.microsoft.com/fwlink/?linkid=871887).');
		}
		return originalLoad.apply(this, arguments as unknown as unknown[]);
	};
}
installNativesBlocklist();

// Upstream `extensionHostProcess.ts`: capture the native exit before patching
// process.exit so our own controlled exits keep working.
const nativeExit = process.exit.bind(process) as (code?: number) => never;
const nativeOn = process.on.bind(process) as unknown as (event: string, listener: (...args: any[]) => void) => unknown;

function patchProcess(allowExit: boolean): void {
	process.exit = function (code?: number) {
		if (allowExit) {
			nativeExit(code);
		} else {
			const err = new Error('An extension called process.exit() and this was prevented.');
			console.warn(err.stack);
		}
	} as (code?: number) => never;

	(process as unknown as { crash?: () => void }).crash = function () {
		const err = new Error('An extension called process.crash() and this was prevented.');
		console.warn(err.stack);
	};

	// See upstream `extensionHostProcess.ts`: child_process.spawn using
	// process.execPath expects to run as a node process.
	process.env['ELECTRON_RUN_AS_NODE'] = '1';

	(process as unknown as { on: (event: string, listener: (...args: any[]) => void) => unknown }).on = function (event: string, listener: (...args: any[]) => void) {
		if (event === 'uncaughtException') {
			const actualListener = listener;
			listener = function (...args: any[]) {
				try {
					return actualListener.apply(undefined, args);
				} catch {
					// Do not handle or print errors here: error handling can
					// re-enter and overflow the stack. `extensionHostMain`
					// annotates uncaught errors instead.
				}
			};
		}
		return nativeOn(event, listener);
	};
}

// The standalone distribution can omit native spdlog (including CI's
// script-free dependency install). Use the upstream RPC logger implementation in
// that case, preserving the Node variant's logger registration notifications.
// Keep the upstream Node-local logger when its native module is available.
try {
	await import('@vscode/spdlog');
} catch {
	class RpcLoggerService extends RpcExtHostLoggerService {
		override registerLogger(resource: ILoggerResource): void {
			super.registerLogger(resource);
			this._proxy.$registerLogger(resource);
		}
		override deregisterLogger(resource: URI): void {
			super.deregisterLogger(resource);
			this._proxy.$deregisterLogger(resource);
		}
	}
	registerSingleton(ILoggerService, RpcLoggerService, InstantiationType.Delayed);
}

const PIPE_IN_FD = Number(process.env.VSCODE_EXTENSION_HOST_IN_FD ?? 3);
const PIPE_OUT_FD = Number(process.env.VSCODE_EXTENSION_HOST_OUT_FD ?? 4);
const MAX_FRAME = 64 * 1024 * 1024;

function log(message: string): void {
	// Use a raw write: ExtHostConsoleForwarder patches process.stderr.write
	// once the node extension service is constructed, and forwarding a log
	// would re-enter the RPC sender.
	try {
		fs.writeSync(2, `[extension-host] ${message}\n`);
	} catch {
		// stderr may be closed during shutdown.
	}
}

class FrameWriter {
	private readonly _stream: { write(chunk: Buffer, callback?: (error?: Error | null) => void): boolean };
	private readonly _pending: Buffer[] = [];
	private _writing = false;

	constructor(stream: { write(chunk: Buffer, callback?: (error?: Error | null) => void): boolean; on(event: 'error', listener: (err: Error) => void): unknown }) {
		this._stream = stream;
		this._stream.on('error', err => log(`write error: ${String(err)}`));
	}

	send(payload: Uint8Array | { buffer: Uint8Array; byteLength: number }): void {
		const bytes = payload instanceof Uint8Array ? payload : payload.buffer;
		if (bytes.byteLength > MAX_FRAME) {
			log(`refusing oversized frame (${bytes.byteLength} bytes)`);
			return;
		}
		const frame = Buffer.allocUnsafe(4 + bytes.byteLength);
		frame.writeUInt32BE(bytes.byteLength, 0);
		frame.set(bytes, 4);
		this._pending.push(frame);
		this._flush();
	}

	private _flush(): void {
		if (this._writing) {
			return;
		}
		const next = this._pending.shift();
		if (!next) {
			return;
		}
		this._writing = true;
		this._stream.write(next, () => {
			this._writing = false;
			this._flush();
		});
	}
}

class FrameReader {
	private _buffer: Buffer = Buffer.alloc(0);
	private readonly _onFrame: (payload: Uint8Array) => void;

	constructor(stream: { on(event: string, listener: (...args: any[]) => void): unknown }, onFrame: (payload: Uint8Array) => void) {
		this._onFrame = onFrame;
		stream.on('data', (chunk: Buffer | string) => {
			const data = typeof chunk === 'string' ? Buffer.from(chunk) : chunk;
			this._buffer = this._buffer.length === 0 ? data : Buffer.concat([this._buffer, data]);
			this._drain();
		});
		stream.on('end', () => {
			log('input closed');
			nativeExit(0);
		});
		stream.on('error', err => {
			log(`read error: ${String(err)}`);
			nativeExit(1);
		});
	}

	private _drain(): void {
		while (this._buffer.length >= 4) {
			const length = this._buffer.readUInt32BE(0);
			if (length > MAX_FRAME) {
				log(`received oversized frame (${length} bytes)`);
				nativeExit(1);
			}
			if (this._buffer.length < 4 + length) {
				return;
			}
			const payload = this._buffer.subarray(4, 4 + length);
			this._buffer = this._buffer.subarray(4 + length);
			this._onFrame(payload);
		}
	}
}

class HostProtocol implements IMessagePassingProtocol {
	private readonly _writer: FrameWriter;
	private readonly _listeners = new Set<(message: Uint8Array) => void>();
	private _disposed = false;

	constructor(writer: FrameWriter) {
		this._writer = writer;
	}

	send(message: Uint8Array): void {
		if (!this._disposed) {
			this._writer.send(message);
		}
	}

	onMessage(listener: (message: Uint8Array) => void): { dispose(): void } {
		this._listeners.add(listener);
		return {
			dispose: () => {
				this._listeners.delete(listener);
			}
		};
	}

	dispatch(message: Uint8Array): void {
		if (this._disposed) {
			return;
		}
		for (const listener of this._listeners) {
			listener(message);
		}
	}

	dispose(): void {
		this._disposed = true;
		this._listeners.clear();
	}
}

const socketArg = process.argv.indexOf('--socket');
const connection = process.env[IPCExtHostConnection.ENV_KEY] ? readExtHostConnection(process.env) : undefined;
const socketPath = connection?.type === ExtHostConnectionType.IPC
	? connection.pipeName
	: socketArg >= 0 ? process.argv[socketArg + 1] : process.env.VSCODE_EXTENSION_HOST_SOCKET;
let writer: FrameWriter;
let inputStream: { on(event: string, listener: (...args: any[]) => void): unknown; on(event: 'end', listener: () => void): unknown };
if (socketPath) {
	const socket = net.createConnection(socketPath);
	socket.on('error', err => log(`socket error: ${String(err)}`));
	writer = new FrameWriter(socket);
	inputStream = socket;
} else {
	writer = new FrameWriter(fs.createWriteStream('', { fd: PIPE_OUT_FD, autoClose: false }));
	inputStream = fs.createReadStream('', { fd: PIPE_IN_FD, autoClose: false });
	inputStream.on('end', () => {
		log('input closed');
		nativeExit(0);
	});
	inputStream.on('error', (err: Error) => {
		log(`read error: ${String(err)}`);
		nativeExit(1);
	});
}
const protocol = new HostProtocol(writer);
let main: ExtensionHostMain | null = null;
let initialized = false;

const reader = new FrameReader(inputStream, payload => {
	if (!initialized) {
		initialized = true;
		let initData: IExtensionHostInitData;
		try {
			initData = JSON.parse(Buffer.from(payload).toString('utf8'));
		} catch (err) {
			log(`invalid init data: ${String(err)}`);
			nativeExit(1);
			return;
		}
		start(initData);
		return;
	}

	// The bootstrap filters Terminate before the RPC layer sees it. A
	// Terminate payload is a single byte with value 3.
	if (payload.length === 1 && payload[0] === 3) {
		main?.terminate('Extension host terminated by the workbench');
		return;
	}
	protocol.dispatch(payload);
});

// Ready is sent before the init data is read, and Initialized afterwards.
writer.send(Uint8Array.of(2));

function start(initData: IExtensionHostInitData): void {
	// Match upstream `extensionHostProcess.ts`: only extension tests may call
	// process.exit; ordinary extensions get a warning instead.
	patchProcess(!!initData.environment.extensionTestsLocationURI);
	const hostUtils = {
		_serviceBrand: undefined,
		pid: process.pid,
		exit(code: number) {
			nativeExit(code);
		},
		fsExists(path: string) {
			return Promises.exists(path);
		},
		fsRealpath(path: string) {
			return Promises.realpath(path);
		}
	};

	try {
		main = new ExtensionHostMain(protocol, initData, hostUtils, null);
	} catch (err) {
		log(`failed to create extension host: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
		nativeExit(1);
		return;
	}

	log(`initialized pid=${process.pid}`);
	writer.send(Uint8Array.of(1));
}

process.on('unhandledRejection', err => {
	log(`unhandled rejection: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
});
process.on('uncaughtException', err => {
	log(`uncaught exception: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
});

void reader;
