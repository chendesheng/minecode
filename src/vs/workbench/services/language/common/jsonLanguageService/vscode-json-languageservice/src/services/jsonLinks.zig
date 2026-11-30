// Port of `vscode-json-languageservice/src/services/jsonLinks.ts`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../jsonLanguageTypes.zig");
const parser = @import("../parser/jsonParser.zig");
const TextDocument = @import("../textDocument.zig").TextDocument;

const ASTNode = types.ASTNode;
const DocumentLink = types.DocumentLink;
const Range = types.Range;

pub fn findLinks(allocator: Allocator, document: *TextDocument, doc: *const parser.JSONDocument) Allocator.Error![]DocumentLink {
    const State = struct {
        allocator: Allocator,
        document: *TextDocument,
        doc: *const parser.JSONDocument,
        links: std.ArrayListUnmanaged(DocumentLink) = .empty,
        oom: bool = false,

        fn visit(ctx: *anyopaque, node: *const ASTNode) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.oom) return false;
            if (node.type == .property and std.mem.eql(u8, node.keyNode().stringValue(), "$ref")) {
                if (node.valueNode()) |vn| {
                    if (vn.type == .string) {
                        const path = vn.stringValue();
                        const target_node = findTargetNode(self.allocator, self.doc, path) catch {
                            self.oom = true;
                            return false;
                        };
                        if (target_node) |tn| {
                            const target_pos = self.document.positionAt(tn.offset);
                            const target_uri = std.fmt.allocPrint(self.allocator, "{s}#{d},{d}", .{
                                self.document.uri,
                                target_pos.line + 1,
                                target_pos.character + 1,
                            }) catch {
                                self.oom = true;
                                return false;
                            };
                            self.links.append(self.allocator, .{
                                .target = target_uri,
                                .range = createRange(self.document, vn),
                            }) catch {
                                self.allocator.free(target_uri);
                                self.oom = true;
                                return false;
                            };
                        }
                    }
                }
            }
            return true;
        }
    };

    var state = State{
        .allocator = allocator,
        .document = document,
        .doc = doc,
    };
    errdefer {
        for (state.links.items) |*l| l.deinit(allocator);
        state.links.deinit(allocator);
    }
    doc.visit(&state, State.visit);
    if (state.oom) return error.OutOfMemory;
    return state.links.toOwnedSlice(allocator);
}

fn createRange(document: *TextDocument, node: *const ASTNode) Range {
    const start = if (node.length >= 2) node.offset + 1 else node.offset;
    const end = if (node.length >= 2) node.offset + node.length - 1 else node.offset + node.length;
    return Range.create(document.positionAt(start), document.positionAt(end));
}

fn findTargetNode(allocator: Allocator, doc: *const parser.JSONDocument, path: []const u8) Allocator.Error!?*const ASTNode {
    if (try parseJsonPointer(allocator, path)) |tokens| {
        defer {
            for (tokens) |t| allocator.free(t);
            allocator.free(tokens);
        }
        return findNode(tokens, doc.root);
    }

    if (path.len > 0 and path[0] == '#') {
        const anchor = path[1..];
        if (anchor.len > 0) return findAnchorInSubtree(doc.root, anchor);
        return null;
    }

    const hash_idx = std.mem.indexOfScalar(u8, path, '#');
    const uri = if (hash_idx) |i| path[0..i] else path;
    const fragment: ?[]const u8 = if (hash_idx) |i| path[i + 1 ..] else null;

    if (uri.len > 0) {
        if (findEmbeddedSchemaNode(doc, uri)) |embedded| {
            if (fragment == null or fragment.?.len == 0) return embedded;
            const frag = fragment.?;
            if (frag[0] == '/') {
                const ptr_tokens = try splitAndUnescape(allocator, frag[1..]);
                defer {
                    for (ptr_tokens) |t| allocator.free(t);
                    allocator.free(ptr_tokens);
                }
                return findNode(ptr_tokens, embedded);
            }
            return findAnchorInSubtree(embedded, frag);
        }
    }
    return null;
}

fn findNode(pointer: []const []u8, node_opt: ?*const ASTNode) ?*const ASTNode {
    const node = node_opt orelse return null;
    if (pointer.len == 0) return node;
    const token = pointer[0];
    const rest = pointer[1..];

    if (node.type == .object) {
        for (node.properties()) |prop| {
            if (std.mem.eql(u8, prop.keyNode().stringValue(), token)) {
                return findNode(rest, prop.valueNode());
            }
        }
        return null;
    } else if (node.type == .array) {
        if (isArrayIndexToken(token)) {
            const idx = std.fmt.parseInt(usize, token, 10) catch return null;
            const items = node.items();
            if (idx < items.len) return findNode(rest, items[idx]);
        }
    }
    return null;
}

fn isArrayIndexToken(token: []const u8) bool {
    if (token.len == 0) return false;
    if (token.len == 1) return token[0] >= '0' and token[0] <= '9';
    if (token[0] < '1' or token[0] > '9') return false;
    for (token[1..]) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn findAnchorInSubtree(root_opt: ?*const ASTNode, anchor: []const u8) ?*const ASTNode {
    const root = root_opt orelse return null;
    if (root.type == .object) {
        for (root.properties()) |prop| {
            const key = prop.keyNode().stringValue();
            if (prop.valueNode()) |vn| {
                if (vn.type == .string) {
                    const val = vn.stringValue();
                    if (std.mem.eql(u8, key, "$anchor") and std.mem.eql(u8, val, anchor)) {
                        return root;
                    }
                    if (std.mem.eql(u8, key, "$id") and val.len == anchor.len + 1 and val[0] == '#' and std.mem.eql(u8, val[1..], anchor)) {
                        return root;
                    }
                }
            }
        }
    }
    const count = root.childCount();
    for (0..count) |i| {
        if (findAnchorInSubtree(root.childAt(i), anchor)) |found| return found;
    }
    return null;
}

fn findEmbeddedSchemaNode(doc: *const parser.JSONDocument, uri: []const u8) ?*const ASTNode {
    const root = doc.root orelse return null;
    return findEmbeddedRecursive(root, uri, true);
}

fn findEmbeddedRecursive(node: *const ASTNode, uri: []const u8, is_root: bool) ?*const ASTNode {
    if (node.type == .object and !is_root) {
        for (node.properties()) |prop| {
            const key = prop.keyNode().stringValue();
            if (std.mem.eql(u8, key, "$id") or std.mem.eql(u8, key, "id")) {
                if (prop.valueNode()) |vn| {
                    if (vn.type == .string and std.mem.eql(u8, vn.stringValue(), uri)) {
                        return node;
                    }
                }
            }
        }
    }
    const count = node.childCount();
    for (0..count) |i| {
        if (findEmbeddedRecursive(node.childAt(i), uri, false)) |found| return found;
    }
    return null;
}

fn parseJsonPointer(allocator: Allocator, path: []const u8) Allocator.Error!?[][]u8 {
    if (std.mem.eql(u8, path, "#")) {
        return try allocator.alloc([]u8, 0);
    }
    if (path.len < 2 or path[0] != '#' or path[1] != '/') return null;
    return try splitAndUnescape(allocator, path[2..]);
}

fn splitAndUnescape(allocator: Allocator, s: []const u8) Allocator.Error![][]u8 {
    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        try out.append(allocator, try unescapeSegment(allocator, seg));
    }
    return out.toOwnedSlice(allocator);
}

fn unescapeSegment(allocator: Allocator, seg: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < seg.len) {
        if (seg[i] == '~' and i + 1 < seg.len) {
            if (seg[i + 1] == '1') {
                try out.append(allocator, '/');
                i += 2;
                continue;
            } else if (seg[i + 1] == '0') {
                try out.append(allocator, '~');
                i += 2;
                continue;
            }
        }
        try out.append(allocator, seg[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}
