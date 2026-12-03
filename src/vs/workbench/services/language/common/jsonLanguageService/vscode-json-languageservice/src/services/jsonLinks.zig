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
    var index_arena = std.heap.ArenaAllocator.init(allocator);
    defer index_arena.deinit();

    const PropIndex = std.AutoHashMapUnmanaged(*const ASTNode, std.StringHashMapUnmanaged(?*const ASTNode));

    const State = struct {
        allocator: Allocator,
        index_arena: Allocator,
        prop_index: PropIndex = .empty,
        document: *TextDocument,
        doc: *const parser.JSONDocument,
        links: std.ArrayListUnmanaged(DocumentLink) = .empty,
        oom: bool = false,

        fn lookupObjectProperty(self: *@This(), obj: *const ASTNode, key: []const u8) Allocator.Error!?*const ASTNode {
            const props = obj.properties();
            if (props.len <= 8) {
                for (props) |prop| {
                    if (std.mem.eql(u8, prop.keyNode().stringValue(), key)) {
                        return prop.valueNode();
                    }
                }
                return null;
            }
            const gop = try self.prop_index.getOrPut(self.index_arena, obj);
            if (!gop.found_existing) {
                var map: std.StringHashMapUnmanaged(?*const ASTNode) = .empty;
                try map.ensureTotalCapacity(self.index_arena, @intCast(props.len));
                for (props) |prop| {
                    const k = prop.keyNode().stringValue();
                    // First property wins (matches linear scan `for (node.properties())`).
                    if (!map.contains(k)) {
                        map.putAssumeCapacity(k, prop.valueNode());
                    }
                }
                gop.value_ptr.* = map;
            }
            return gop.value_ptr.get(key) orelse null;
        }

        fn findNodeByPointer(self: *@This(), pointer_body: []const u8, root_opt: ?*const ASTNode) Allocator.Error!?*const ASTNode {
            var current = root_opt orelse return null;
            var it = std.mem.splitScalar(u8, pointer_body, '/');
            var unescape_buf: [256]u8 = undefined;
            while (it.next()) |raw_seg| {
                const token = try unescapeSegmentFast(self.index_arena, &unescape_buf, raw_seg);
                if (current.type == .object) {
                    current = (try self.lookupObjectProperty(current, token)) orelse return null;
                } else if (current.type == .array) {
                    if (isArrayIndexToken(token)) {
                        const idx = std.fmt.parseInt(usize, token, 10) catch return null;
                        const items = current.items();
                        if (idx < items.len) {
                            current = items[idx];
                        } else {
                            return null;
                        }
                    } else {
                        return null;
                    }
                } else {
                    return null;
                }
            }
            return current;
        }

        fn findTargetNode(self: *@This(), path: []const u8) Allocator.Error!?*const ASTNode {
            if (std.mem.eql(u8, path, "#")) {
                return self.doc.root;
            }
            if (path.len >= 2 and path[0] == '#' and path[1] == '/') {
                return self.findNodeByPointer(path[2..], self.doc.root);
            }

            if (path.len > 0 and path[0] == '#') {
                const anchor = path[1..];
                if (anchor.len > 0) return findAnchorInSubtree(self.doc.root, anchor);
                return null;
            }

            const hash_idx = std.mem.indexOfScalar(u8, path, '#');
            const uri = if (hash_idx) |i| path[0..i] else path;
            const fragment: ?[]const u8 = if (hash_idx) |i| path[i + 1 ..] else null;

            if (uri.len > 0) {
                if (findEmbeddedSchemaNode(self.doc, uri)) |embedded| {
                    if (fragment == null or fragment.?.len == 0) return embedded;
                    const frag = fragment.?;
                    if (frag[0] == '/') {
                        return self.findNodeByPointer(frag[1..], embedded);
                    }
                    return findAnchorInSubtree(embedded, frag);
                }
            }
            return null;
        }

        fn visit(ctx: *anyopaque, node: *const ASTNode) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.oom) return false;
            if (node.type == .property and std.mem.eql(u8, node.keyNode().stringValue(), "$ref")) {
                if (node.valueNode()) |vn| {
                    if (vn.type == .string) {
                        const path = vn.stringValue();
                        const target_node = self.findTargetNode(path) catch {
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
        .index_arena = index_arena.allocator(),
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

fn unescapeSegmentFast(arena: Allocator, stack_buf: []u8, seg: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, seg, '~') == null) return seg;
    if (seg.len <= stack_buf.len) {
        var out_len: usize = 0;
        var i: usize = 0;
        while (i < seg.len) {
            if (seg[i] == '~' and i + 1 < seg.len) {
                if (seg[i + 1] == '1') {
                    stack_buf[out_len] = '/';
                    out_len += 1;
                    i += 2;
                    continue;
                } else if (seg[i + 1] == '0') {
                    stack_buf[out_len] = '~';
                    out_len += 1;
                    i += 2;
                    continue;
                }
            }
            stack_buf[out_len] = seg[i];
            out_len += 1;
            i += 1;
        }
        return stack_buf[0..out_len];
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(arena, seg.len);
    var i: usize = 0;
    while (i < seg.len) {
        if (seg[i] == '~' and i + 1 < seg.len) {
            if (seg[i + 1] == '1') {
                out.appendAssumeCapacity('/');
                i += 2;
                continue;
            } else if (seg[i + 1] == '0') {
                out.appendAssumeCapacity('~');
                i += 2;
                continue;
            }
        }
        out.appendAssumeCapacity(seg[i]);
        i += 1;
    }
    return out.items;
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
