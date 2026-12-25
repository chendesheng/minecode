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
import { VSBuffer } from '../vscode/src/vs/base/common/buffer.js';
import { isCancellationError, isSigPipeError, onUnexpectedError, onUnexpectedExternalError, PendingMigrationError } from '../vscode/src/vs/base/common/errors.js';
import type { IMessagePassingProtocol } from '../vscode/src/vs/base/parts/ipc/common/ipc.js';
import { BufferedEmitter, ChunkStream } from '../vscode/src/vs/base/parts/ipc/common/ipc.net.js';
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
		const virtualKeysByUrl = new Map<string, string>();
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
						let computedParentURL: string | undefined;
						const context: ResolveContext = {
							conditions: args.conditions ?? [],
							importAttributes: {},
							get parentURL(): string {
								if (computedParentURL === undefined) {
									const importer = args.importer;
									computedParentURL = importer
										? (importer.startsWith('file:') || importer.startsWith('data:') || importer.startsWith('node:')
											? importer
											: pathToFileURL(path.resolve(importer)).href)
										: pathToFileURL(path.resolve(args.resolveDir ?? process.cwd())).href;
								}
								return computedParentURL;
							},
						};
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
								let key = virtualKeysByUrl.get(url);
								if (key === undefined) {
									const comma = url.indexOf(',');
									if (comma < 0) {
										continue;
									}
									const metadata = url.slice(5, comma);
									const payload = url.slice(comma + 1);
									const source = /;base64/i.test(metadata)
										? Buffer.from(payload, 'base64').toString('utf8')
										: decodeURIComponent(payload);
									key = `virtual:${nextVirtualId++}`;
									virtualSources.set(key, source);
									virtualKeysByUrl.set(url, key);
								}
								return { path: key, namespace };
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
					const idx = hooks.indexOf(hook);
					if (idx >= 0) {
						hooks.splice(idx, 1);
					}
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

// Upstream `extensionHostProcess.ts`: Node 21+ defines `globalThis.navigator`,
// which breaks extensions that test `typeof navigator !== 'undefined'` to
// distinguish browser vs Node runtimes.
Object.defineProperty(globalThis, 'navigator', {
	configurable: true,
	get: () => {
		onUnexpectedExternalError(new PendingMigrationError('navigator is now a global in nodejs, please see https://aka.ms/vscode-extensions/navigator for additional info on this error.'));
		return undefined;
	}
});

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

interface WritableFrameStream {
	write(chunk: Uint8Array, callback?: (error?: Error | null) => void): boolean;
	on(event: string, listener: (...args: any[]) => void): unknown;
	once(event: string, listener: (...args: any[]) => void): unknown;
	cork?(): void;
	uncork?(): void;
}

class FrameWriter {
	private readonly _stream: WritableFrameStream;
	private _pending: Uint8Array[] = [];
	private _head = 0;
	private _waitingDrain = false;
	private _flushScheduled = false;
	private _drainResolvers: Array<() => void> = [];

	constructor(stream: WritableFrameStream) {
		this._stream = stream;
		this._stream.on('error', err => {
			log(`write error: ${String(err)}`);
			this._resolveDrain();
		});
		this._stream.on('drain', () => {
			this._waitingDrain = false;
			this._flush();
		});
	}

	send(payload: VSBuffer | Uint8Array | { buffer: Uint8Array; byteLength: number }): void {
		const bytes = payload instanceof Uint8Array ? payload : payload.buffer;
		if (bytes.byteLength > MAX_FRAME) {
			log(`refusing oversized frame (${bytes.byteLength} bytes)`);
			throw new Error(`Extension host frame exceeds maximum size (${bytes.byteLength} > ${MAX_FRAME})`);
		}
		const header = Buffer.allocUnsafe(4);
		header.writeUInt32BE(bytes.byteLength, 0);
		this._pending.push(header, bytes);
		if (!this._waitingDrain && !this._flushScheduled) {
			this._flushScheduled = true;
			queueMicrotask(() => {
				this._flushScheduled = false;
				this._flush();
			});
		}
	}

	drain(): Promise<void> {
		this._flush();
		if (this._head >= this._pending.length && !this._waitingDrain) {
			return Promise.resolve();
		}
		return new Promise<void>(resolve => {
			this._drainResolvers.push(resolve);
		});
	}

	private _flush(): void {
		if (this._waitingDrain || this._head >= this._pending.length) {
			if (!this._waitingDrain) {
				this._resolveDrain();
			}
			return;
		}
		this._stream.cork?.();
		try {
			while (this._head < this._pending.length) {
				const chunk = this._pending[this._head++];
				const ok = this._stream.write(chunk);
				if (!ok) {
					this._waitingDrain = true;
					break;
				}
			}
		} finally {
			this._stream.uncork?.();
		}
		if (this._head >= this._pending.length) {
			this._pending.length = 0;
			this._head = 0;
			if (!this._waitingDrain) {
				this._resolveDrain();
			}
		} else if (this._head >= 64 && this._head * 2 >= this._pending.length) {
			this._pending = this._pending.slice(this._head);
			this._head = 0;
		}
	}

	private _resolveDrain(): void {
		if (this._drainResolvers.length === 0) {
			return;
		}
		const resolvers = this._drainResolvers;
		this._drainResolvers = [];
		for (const resolve of resolvers) {
			resolve();
		}
	}
}

// Port of upstream `ChunkStream`-based framing: avoids quadratic Buffer.concat
// reassembly and always dispatches exact `VSBuffer` slices (not raw Node
// `Buffer` slabs) into `RPCProtocol`.
class FrameReader {
	private readonly _chunks = new ChunkStream();
	private _expectedLength = -1;
	private readonly _onFrame: (payload: VSBuffer) => void;

	constructor(stream: { on(event: string, listener: (...args: any[]) => void): unknown }, onFrame: (payload: VSBuffer) => void) {
		this._onFrame = onFrame;
		stream.on('data', (chunk: Buffer | Uint8Array | string) => {
			const data = typeof chunk === 'string' ? VSBuffer.fromString(chunk) : VSBuffer.wrap(chunk);
			this._chunks.acceptChunk(data);
			this._drain();
		});
		stream.on('end', () => {
			log('input closed');
			onTerminate('renderer closed the connection');
		});
		stream.on('error', err => {
			log(`read error: ${String(err)}`);
			nativeExit(1);
		});
	}

	private _drain(): void {
		while (true) {
			if (this._expectedLength < 0) {
				if (this._chunks.byteLength < 4) {
					return;
				}
				this._expectedLength = this._chunks.read(4).readUInt32BE(0);
				if (this._expectedLength > MAX_FRAME) {
					log(`received oversized frame (${this._expectedLength} bytes)`);
					nativeExit(1);
				}
			}
			if (this._chunks.byteLength < this._expectedLength) {
				return;
			}
			const length = this._expectedLength;
			this._expectedLength = -1;
			const payload = this._chunks.read(length);
			this._onFrame(payload);
		}
	}
}

class HostProtocol implements IMessagePassingProtocol {
	private readonly _writer: FrameWriter;
	private readonly _onMessage = new BufferedEmitter<VSBuffer>();
	private _terminating = false;
	private _disposed = false;

	readonly onMessage = this._onMessage.event;

	constructor(writer: FrameWriter) {
		this._writer = writer;
	}

	send(message: VSBuffer): void {
		if (!this._disposed && !this._terminating) {
			this._writer.send(message);
		}
	}

	drain(): Promise<void> {
		return this._writer.drain();
	}

	beginTerminate(): void {
		this._terminating = true;
	}

	dispatch(message: VSBuffer): void {
		if (this._disposed || this._terminating) {
			return;
		}
		this._onMessage.fire(message);
	}

	dispose(): void {
		this._disposed = true;
		this._onMessage.dispose();
	}
}

let onTerminate = function (_reason: string): void {
	nativeExit(0);
};

const socketArg = process.argv.indexOf('--socket');
const connection = process.env[IPCExtHostConnection.ENV_KEY] ? readExtHostConnection(process.env) : undefined;
const socketPath = connection?.type === ExtHostConnectionType.IPC
	? connection.pipeName
	: socketArg >= 0 ? process.argv[socketArg + 1] : process.env.VSCODE_EXTENSION_HOST_SOCKET;
let writer: FrameWriter;
let inputStream: { on(event: string, listener: (...args: any[]) => void): unknown };
if (socketPath) {
	const socket = net.createConnection(socketPath);
	writer = new FrameWriter(socket);
	inputStream = socket;
} else {
	writer = new FrameWriter(fs.createWriteStream('', { fd: PIPE_OUT_FD, autoClose: false }));
	inputStream = fs.createReadStream('', { fd: PIPE_IN_FD, autoClose: false });
}
const protocol = new HostProtocol(writer);
let main: ExtensionHostMain | null = null;
let initialized = false;

const reader = new FrameReader(inputStream, payload => {
	if (!initialized) {
		initialized = true;
		let initData: IExtensionHostInitData;
		try {
			initData = JSON.parse(payload.toString());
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
	if (payload.byteLength === 1 && payload.buffer[0] === 3) {
		protocol.beginTerminate();
		onTerminate('Extension host terminated by the workbench');
		return;
	}
	protocol.dispatch(payload);
});

// Ready is sent before the init data is read, and Initialized afterwards.
writer.send(VSBuffer.wrap(Uint8Array.of(2)));

function start(initData: IExtensionHostInitData): void {
	// Match upstream `extensionHostProcess.ts`: only extension tests may call
	// process.exit; ordinary extensions get a warning instead.
	patchProcess(!!initData.environment.extensionTestsLocationURI);

	if (initData.parentPid) {
		let epermErrors = 0;
		const watchdog = setInterval(() => {
			try {
				process.kill(initData.parentPid, 0);
				epermErrors = 0;
			} catch (err: any) {
				if (err && err.code === 'EPERM') {
					epermErrors++;
					if (epermErrors >= 3) {
						onTerminate(`parent process ${initData.parentPid} does not exist anymore (3 x EPERM): ${err.message}`);
					}
				} else {
					onTerminate(`parent process ${initData.parentPid} does not exist anymore: ${err?.message ?? String(err)}`);
				}
			}
		}, 1000);
		watchdog.unref?.();
	}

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
		onTerminate = (reason: string) => main?.terminate(reason);
	} catch (err) {
		log(`failed to create extension host: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
		nativeExit(1);
		return;
	}

	log(`initialized pid=${process.pid}`);
	writer.send(VSBuffer.wrap(Uint8Array.of(1)));
}

// Upstream `extensionHostProcess.ts`: forward unhandled rejections (after a 1s
// grace window for late `.catch()`) and uncaught exceptions through
// `onUnexpectedError` so `ExtensionHostMain`'s ErrorHandler attributes them.
const unhandledPromises: Promise<unknown>[] = [];
nativeOn('unhandledRejection', (reason: unknown, promise: Promise<unknown>) => {
	unhandledPromises.push(promise);
	setTimeout(() => {
		const idx = unhandledPromises.indexOf(promise);
		if (idx >= 0) {
			promise.catch(e => {
				const currentIdx = unhandledPromises.indexOf(promise);
				if (currentIdx >= 0) {
					unhandledPromises.splice(currentIdx, 1);
				}
				if (!isCancellationError(e)) {
					log(`unhandled rejection: ${e instanceof Error ? e.stack ?? e.message : String(e)}`);
					if (reason) {
						onUnexpectedError(reason);
					}
				}
			});
		}
	}, 1000);
});
nativeOn('rejectionHandled', (promise: Promise<unknown>) => {
	const idx = unhandledPromises.indexOf(promise);
	if (idx >= 0) {
		unhandledPromises.splice(idx, 1);
	}
});
nativeOn('uncaughtException', (err: unknown) => {
	if (!isSigPipeError(err)) {
		log(`uncaught exception: ${err instanceof Error ? err.stack ?? err.message : String(err)}`);
		onUnexpectedError(err);
	}
});

void reader;
