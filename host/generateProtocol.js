#!/usr/bin/env node
// Generates src/vs/workbench/api/common/extHost.protocol.zig and
// extHost.protocol.manifest.zig from the pinned VS Code checkout.
//
// The generator reads the TypeScript source without dependencies
// and only extracts the static shape of the protocol (identifier order,
// sids, method names and the void/promise split). It never evaluates it.

'use strict';

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '..');
const vscodeRoot = path.resolve(repoRoot, 'vscode');
const protocolPath = path.join(vscodeRoot, 'src/vs/workbench/api/common/extHost.protocol.ts');
const outDir = path.join(repoRoot, 'src/vs/workbench/api/common');

const source = fs.readFileSync(protocolPath, 'utf8');

function fail(message) {
	console.error(`generateProtocol: ${message}`);
	process.exit(1);
}

// ---------------------------------------------------------------------------
// Context identifiers

function readContext(name) {
	const startMarker = `export const ${name} = {`;
	const start = source.indexOf(startMarker);
	if (start < 0) {
		fail(`missing ${name}`);
	}
	const end = source.indexOf('\n};', start);
	if (end < 0) {
		fail(`unterminated ${name}`);
	}
	const body = source.slice(start + startMarker.length, end);
	const entries = [];
	const re = /^\t(\w+): createProxyIdentifier<([\w.]+)>\('([^']*)'\),?$/gm;
	let match;
	while ((match = re.exec(body)) !== null) {
		entries.push({ key: match[1], shape: match[2], sid: match[3] });
	}
	if (entries.length === 0) {
		fail(`no identifiers in ${name}`);
	}
	return entries;
}

const mainContext = readContext('MainContext');
const extHostContext = readContext('ExtHostContext');
if (mainContext.length !== 89) {
	fail(`MainContext has ${mainContext.length} identifiers, expected 89`);
}
if (extHostContext.length !== 82) {
	fail(`ExtHostContext has ${extHostContext.length} identifiers, expected 82`);
}

const identifiers = [];
for (const entry of mainContext) {
	identifiers.push(entry);
}
for (const entry of extHostContext) {
	identifiers.push(entry);
}
if (identifiers.length !== 171) {
	fail(`total identifier count ${identifiers.length}, expected 171`);
}
if (identifiers.length > 255) {
	fail('identifier count does not fit in a u8');
}

const seenKeys = new Set();
const seenSids = new Set();
for (const entry of identifiers) {
	if (seenKeys.has(entry.key)) {
		fail(`duplicate key ${entry.key}`);
	}
	seenKeys.add(entry.key);
	if (!entry.sid) {
		fail(`empty sid for ${entry.key}`);
	}
	if (seenSids.has(entry.sid)) {
		// Upstream allows aliases only by sharing one identifier; distinct
		// identifiers with the same sid would make logging ambiguous.
		fail(`duplicate sid ${entry.sid}`);
	}
	seenSids.add(entry.sid);
}

// ---------------------------------------------------------------------------
// Shape interfaces

function collectInterfaces(text, targetMap) {
	for (let index = 0; index < text.length;) {
		const marker = 'export interface ';
		const start = text.indexOf(marker, index);
		if (start < 0) {
			break;
		}
		const nameStart = start + marker.length;
		let cursor = nameStart;
		while (cursor < text.length && /[\w]/.test(text[cursor])) {
			cursor++;
		}
		const name = text.slice(nameStart, cursor);
		// Skip the extends clause and the opening brace.
		const brace = text.indexOf('{', cursor);
		if (brace < 0) {
			fail(`unterminated interface ${name}`);
		}
		// Some interfaces extend a qualified name; make sure this brace belongs
		// to the declaration and not to a generic parameter.
		const extendsText = text.slice(cursor, brace);
		if (!/^(?:\s+extends\s+[\w.,\s]+)?\s*$/.test(extendsText)) {
			index = brace + 1;
			continue;
		}
		const bases = [];
		const extendsMatch = extendsText.match(/\bextends\s+(.+)$/s);
		if (extendsMatch) {
			for (const part of extendsMatch[1].split(',')) {
				const base = part.trim();
				if (base) bases.push(base);
			}
		}
		let depth = 1;
		let bodyStart = brace + 1;
		let pos = bodyStart;
		while (pos < text.length && depth > 0) {
			const ch = text[pos];
			if (ch === '{') {
				depth++;
			} else if (ch === '}') {
				depth--;
			}
			pos++;
		}
		if (depth !== 0) {
			fail(`unterminated interface body ${name}`);
		}
		const body = text.slice(bodyStart, pos - 1);
		if (!targetMap.has(name)) {
			targetMap.set(name, { body, bases });
		}
		index = pos;
	}
}

const interfaceDefs = new Map();
collectInterfaces(source, interfaceDefs);

// Resolve named imports from relative TypeScript modules so base interfaces
// such as `IExtHostDocumentSaveDelegate` in `./extHostDocumentData.ts` are
// included when expanding `extends` clauses.
const importedModules = new Map();
const importRe = /^import\s+(?:type\s+)?\{([^}]+)\}\s+from\s+'(\.[^']+)';\s*$/gm;
let importMatch;
while ((importMatch = importRe.exec(source)) !== null) {
	const specifiers = importMatch[1].split(',');
	const relPath = importMatch[2].replace(/\.js$/, '.ts');
	const absPath = path.resolve(path.dirname(protocolPath), relPath);
	for (const raw of specifiers) {
		const cleaned = raw.replace(/\btype\s+/, '').trim();
		if (!cleaned) continue;
		const aliasMatch = cleaned.match(/^(\w+)\s+as\s+(\w+)$/);
		const exportedName = aliasMatch ? aliasMatch[1] : cleaned;
		const localName = aliasMatch ? aliasMatch[2] : cleaned;
		importedModules.set(localName, { absPath, exportedName });
	}
}

const loadedFiles = new Map();
function lookupInterface(name) {
	if (interfaceDefs.has(name)) return interfaceDefs.get(name);
	const imp = importedModules.get(name);
	if (!imp || !fs.existsSync(imp.absPath)) return null;
	let fileDefs = loadedFiles.get(imp.absPath);
	if (!fileDefs) {
		fileDefs = new Map();
		collectInterfaces(fs.readFileSync(imp.absPath, 'utf8'), fileDefs);
		loadedFiles.set(imp.absPath, fileDefs);
	}
	return fileDefs.get(imp.exportedName) ?? null;
}

function parseMethods(shape, body) {
	const methods = [];
	let pos = 0;
	while (pos < body.length) {
		const dollar = body.indexOf('\n\t$', pos);
		if (dollar < 0) {
			break;
		}
		let nameStart = dollar + 2;
		let nameEnd = nameStart;
		while (nameEnd < body.length && /[\w$]/.test(body[nameEnd])) {
			nameEnd++;
		}
		const name = body.slice(nameStart, nameEnd);
		let cursor = nameEnd;
		while (cursor < body.length && /\s/.test(body[cursor])) {
			cursor++;
		}
		if (body[cursor] !== '(') {
			// A property-like member; not a wire method.
			pos = nameEnd;
			continue;
		}
		let depth = 0;
		let parens = 0;
		let angle = 0;
		let close = -1;
		for (; cursor < body.length; cursor++) {
			const ch = body[cursor];
			if (ch === '(') {
				parens++;
			} else if (ch === ')') {
				parens--;
				if (parens === 0) {
					close = cursor;
					break;
				}
			}
		}
		if (close < 0) {
			fail(`unterminated parameter list for ${shape}.${name}`);
		}
		const colon = body.indexOf(':', close);
		if (colon < 0) {
			fail(`missing return type for ${shape}.${name}`);
		}
		let end = colon + 1;
		depth = 0;
		angle = 0;
		for (; end < body.length; end++) {
			const ch = body[end];
			if (ch === '<') {
				angle++;
			} else if (ch === '>') {
				angle--;
			} else if (ch === '(' || ch === '[') {
				depth++;
			} else if (ch === ')' || ch === ']') {
				depth--;
			} else if (ch === ';' && depth === 0 && angle === 0) {
				break;
			}
		}
		if (end >= body.length) {
			fail(`unterminated method ${shape}.${name}`);
		}
		const returnType = body.slice(colon + 1, end).replace(/\s+/g, ' ').trim();
		if (returnType.length === 0) {
			fail(`empty return type for ${shape}.${name}`);
		}
		methods.push({ name, notification: returnType === 'void' });
		pos = end + 1;
	}
	return methods;
}

function resolveMethods(shape, seen = new Set()) {
	if (seen.has(shape)) return [];
	seen.add(shape);
	const def = lookupInterface(shape);
	if (!def) return [];
	const methods = [];
	const seenNames = new Set();
	for (const method of parseMethods(shape, def.body)) {
		if (!seenNames.has(method.name)) {
			seenNames.add(method.name);
			methods.push(method);
		}
	}
	for (const base of def.bases) {
		for (const method of resolveMethods(base, seen)) {
			if (!seenNames.has(method.name)) {
				seenNames.add(method.name);
				methods.push(method);
			}
		}
	}
	return methods;
}

const shapeMethods = new Map();
for (const entry of identifiers) {
	if (!interfaceDefs.has(entry.shape)) {
		fail(`missing shape interface ${entry.shape} for ${entry.key}`);
	}
	if (!shapeMethods.has(entry.shape)) {
		shapeMethods.set(entry.shape, resolveMethods(entry.shape));
	}
}

// ---------------------------------------------------------------------------
// Zig output

const zigString = value => JSON.stringify(value);

function actorBlock(entry) {
	const methods = shapeMethods.get(entry.shape);
	const lines = [];
	lines.push(`pub const ${entry.key} = struct {`);
	lines.push(`\tpub const key = ${zigString(entry.key)};`);
	lines.push(`\tpub const sid = ${zigString(entry.sid)};`);
	lines.push(`\tpub const nid: u8 = ${identifiers.indexOf(entry) + 1};`);
	lines.push('\tpub const methods = [_]Method{');
	for (const method of methods) {
		lines.push(`\t\t.{ .name = ${zigString(method.name)}, .kind = .${method.notification ? 'notification' : 'request'} },`);
	}
	lines.push('\t};');
	lines.push('};');
	return lines.join('\n');
}

const header = `// Generated by host/generateProtocol.js from
// vscode/src/vs/workbench/api/common/extHost.protocol.ts.
// Do not edit by hand. Regenerate when the pinned host changes.
//
// Pinned host: VS Code 1.147.0. The identifier order and the void/promise
// split are part of the wire contract.
`;

const parts = [];
parts.push(header);
parts.push('');
parts.push('pub const pinned_version = "1.147.0";');
parts.push('pub const main_context_count = 89;');
parts.push('pub const ext_host_context_count = 82;');
parts.push('pub const max_nid: u8 = 171;');
parts.push('');
parts.push('pub const MethodKind = enum { notification, request };');
parts.push('');
parts.push('pub const Method = struct {');
parts.push('\tname: []const u8,');
parts.push('\tkind: MethodKind,');
parts.push('};');
parts.push('');
parts.push('pub const ProxyIdentifier = struct {');
parts.push('\tkey: []const u8,');
parts.push('\tsid: []const u8,');
parts.push('\tnid: u8,');
parts.push('};');
parts.push('');
parts.push('pub const identifier_table = [_]?ProxyIdentifier{');
parts.push('\tnull,');
for (let i = 0; i < identifiers.length; i++) {
	const entry = identifiers[i];
	parts.push(`\t.{ .key = ${zigString(entry.key)}, .sid = ${zigString(entry.sid)}, .nid = ${i + 1} },`);
}
parts.push('};');
parts.push('');
for (const entry of identifiers) {
	parts.push(actorBlock(entry));
	parts.push('');
}
parts.push(`pub const MainContext = enum(u8) {`);
for (let i = 0; i < mainContext.length; i++) {
	parts.push(`\t${mainContext[i].key} = ${i + 1},`);
}
parts.push('};');
parts.push('');
parts.push(`pub const ExtHostContext = enum(u8) {`);
for (let i = 0; i < extHostContext.length; i++) {
	parts.push(`\t${extHostContext[i].key} = ${mainContext.length + i + 1},`);
}
parts.push('};');
parts.push('');
parts.push('pub fn identifier(nid: u8) ?ProxyIdentifier {');
parts.push('\tif (nid == 0 or nid > max_nid) return null;');
parts.push('\treturn identifier_table[nid];');
parts.push('}');
parts.push('');
parts.push('pub fn actorForSid(sid: []const u8) ?ProxyIdentifier {');
parts.push('\tfor (identifier_table) |maybe_entry| {');
parts.push('\t\tconst entry = maybe_entry orelse continue;');
parts.push('\t\tif (std.mem.eql(u8, entry.sid, sid)) return entry;');
parts.push('\t}');
parts.push('\treturn null;');
parts.push('}');
parts.push('');
parts.push('pub fn methodFor(nid: u8, name: []const u8) ?Method {');
parts.push('\treturn switch (nid) {');
for (let i = 0; i < identifiers.length; i++) {
	const entry = identifiers[i];
	parts.push(`\t\t${i + 1} => find(&${entry.key}.methods, name),`);
}
parts.push('\t\telse => null,');
parts.push('\t};');
parts.push('}');
parts.push('');
parts.push('fn find(methods: []const Method, name: []const u8) ?Method {');
parts.push('\tfor (methods) |method| {');
parts.push('\t\tif (std.mem.eql(u8, method.name, name)) return method;');
parts.push('\t}');
parts.push('\treturn null;');
parts.push('}');
parts.push('');
parts.push('const std = @import("std");');
parts.push('');

// Emit Zig's canonical indentation and empty-array spelling so the
// checked-in protocol is reproducible and passes zig fmt --check.
const out = parts.join('\n')
	.replace(/\t/g, '    ')
	.replace(/\n\n\n/g, '\n\n')
	.replace(/pub const methods = \[_\]Method\{\n    \};/g, 'pub const methods = [_]Method{};');
fs.mkdirSync(outDir, { recursive: true });
fs.writeFileSync(path.join(outDir, 'extHost.protocol.zig'), out);

// A compact manifest for tests and tooling: one line per actor.
const manifest = [];
manifest.push('# Generated by host/generateProtocol.js. Do not edit.');
manifest.push(`# Pinned host: VS Code 1.147.0`);
for (let i = 0; i < identifiers.length; i++) {
	const entry = identifiers[i];
	const methods = shapeMethods.get(entry.shape);
	manifest.push(`${i + 1}\t${entry.key}\t${entry.sid}\t${methods.length}`);
}
fs.writeFileSync(path.join(outDir, 'extHost.protocol.manifest.txt'), manifest.join('\n') + '\n');

console.log(`wrote ${path.relative(repoRoot, outDir)}/extHost.protocol.zig (${identifiers.length} actors)`);

// Product authorization must validate against the same proposal inventory as
// extHost.api.impl. Generate the names from the pinned checkout, not a list
// of extensions currently being qualified.
const proposalsSource = fs.readFileSync(path.join(vscodeRoot, 'src/vs/platform/extensions/common/extensionsApiProposals.ts'), 'utf8');
const proposalNames = [...proposalsSource.matchAll(/^\t([A-Za-z0-9_]+): \{/gm)].map(match => match[1]);
if (proposalNames.length === 0) fail('missing API proposal inventory');
const proposalOut = path.join(repoRoot, 'src/vs/platform/extensions/common/extensionsApiProposals.zig');
fs.writeFileSync(proposalOut, [
	'// Generated by host/generateProtocol.js from the pinned upstream extensionsApiProposals.ts.',
	'// Do not edit directly.',
	'pub const names = [_][]const u8{',
	...proposalNames.map(name => '    "' + name + '",'),
	'};',
	'',
].join('\n'));
