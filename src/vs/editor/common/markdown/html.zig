//! Tolerant raw-HTML fragment parser for the terminal Markdown renderer.
//!
//! VS Code renders raw HTML by handing the fragment to the browser: the
//! Markdown preview loads it into a webview and the hover sanitizer
//! (`src/vs/base/browser/domSanitize.ts`) allows a fixed tag/attribute subset
//! before inserting it into the DOM. The terminal has no DOM, HTML parser or
//! CSS engine, so `markdownTerminalRenderer.zig` parses the same raw slices
//! here and maps the elements onto its line/span projection.
//!
//! This is a deliberate browser substitution, not a portable VS Code layer:
//!
//!  * it builds a tree with a stack and the HTML "implied end tag" rules the
//!    Markdown subset needs (`p`, `li`, `dt`/`dd`, table rows/cells, options,
//!    nested anchors), not the full HTML5 tree-construction algorithm
//!    (no foster parenting, adoption agency, namespaces or templates);
//!  * character references are decoded from the pinned `markdown-zig`
//!    `entities` table, with the CommonMark/HTML5 U+FFFD replacement rules;
//!  * `script`/`style`/`textarea`/`title` are raw-text elements; the renderer
//!    decides which of them are visible;
//!  * nesting is capped instead of failing so a hostile fragment cannot
//!    exhaust the terminal stack;
//!  * positions are byte offsets into the fragment, so the renderer can map an
//!    element back to its source line for preview scroll synchronization.
//!
//! `ui/` still has no HTML parser; this module belongs to the editor's
//! Markdown renderer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const entities = @import("markdown_entities");

/// Nesting ceiling. The Markdown parser caps block nesting at 512; raw HTML
/// gets a tighter bound because the renderer also recurses per element.
pub const max_nesting: usize = 256;

/// Longest HTML5 entity name is 31 bytes; an entity reference cannot exceed
/// `&` + 31 + `;`. Kept local so a stray `&` is not copied into a new buffer.
const max_entity_len = 33;

pub const Tag = enum {
    // Inline markup.
    a,
    abbr,
    b,
    bdo,
    br,
    cite,
    code,
    del,
    dfn,
    em,
    i,
    img,
    ins,
    kbd,
    label,
    mark,
    q,
    rt,
    rp,
    ruby,
    s,
    samp,
    small,
    span,
    strike,
    strong,
    sub,
    sup,
    time,
    tt,
    u,
    @"var",
    wbr,
    // Block containers and semantic sections.
    address,
    article,
    aside,
    blockquote,
    center,
    dd,
    details,
    div,
    dl,
    dt,
    fieldset,
    figcaption,
    figure,
    footer,
    form,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    header,
    hgroup,
    hr,
    legend,
    li,
    option,
    main,
    menu,
    nav,
    ol,
    p,
    pre,
    section,
    summary,
    ul,
    // Tables.
    caption,
    col,
    colgroup,
    table,
    tbody,
    td,
    tfoot,
    th,
    thead,
    tr,
    // Form controls.
    input,
    // Media.
    source,
    video,
    // Raw text / content the renderer drops.
    embed,
    iframe,
    math,
    noscript,
    object,
    script,
    style,
    svg,
    template,
    textarea,
    title,
    // Anything outside the allowlist.
    unknown,
};

const tag_names = std.StaticStringMap(Tag).initComptime(.{
    .{ "a", .a },
    .{ "abbr", .abbr },
    .{ "b", .b },
    .{ "bdo", .bdo },
    .{ "br", .br },
    .{ "cite", .cite },
    .{ "code", .code },
    .{ "del", .del },
    .{ "dfn", .dfn },
    .{ "em", .em },
    .{ "i", .i },
    .{ "img", .img },
    .{ "ins", .ins },
    .{ "kbd", .kbd },
    .{ "label", .label },
    .{ "mark", .mark },
    .{ "q", .q },
    .{ "rt", .rt },
    .{ "rp", .rp },
    .{ "ruby", .ruby },
    .{ "s", .s },
    .{ "samp", .samp },
    .{ "small", .small },
    .{ "span", .span },
    .{ "strike", .strike },
    .{ "strong", .strong },
    .{ "sub", .sub },
    .{ "sup", .sup },
    .{ "time", .time },
    .{ "tt", .tt },
    .{ "u", .u },
    .{ "var", .@"var" },
    .{ "wbr", .wbr },
    .{ "address", .address },
    .{ "article", .article },
    .{ "aside", .aside },
    .{ "blockquote", .blockquote },
    .{ "center", .center },
    .{ "dd", .dd },
    .{ "details", .details },
    .{ "div", .div },
    .{ "dl", .dl },
    .{ "dt", .dt },
    .{ "fieldset", .fieldset },
    .{ "figcaption", .figcaption },
    .{ "figure", .figure },
    .{ "footer", .footer },
    .{ "form", .form },
    .{ "h1", .h1 },
    .{ "h2", .h2 },
    .{ "h3", .h3 },
    .{ "h4", .h4 },
    .{ "h5", .h5 },
    .{ "h6", .h6 },
    .{ "header", .header },
    .{ "hgroup", .hgroup },
    .{ "hr", .hr },
    .{ "legend", .legend },
    .{ "li", .li },
    .{ "option", .option },
    .{ "main", .main },
    .{ "menu", .menu },
    .{ "nav", .nav },
    .{ "ol", .ol },
    .{ "p", .p },
    .{ "pre", .pre },
    .{ "section", .section },
    .{ "summary", .summary },
    .{ "ul", .ul },
    .{ "caption", .caption },
    .{ "col", .col },
    .{ "colgroup", .colgroup },
    .{ "table", .table },
    .{ "tbody", .tbody },
    .{ "td", .td },
    .{ "tfoot", .tfoot },
    .{ "th", .th },
    .{ "thead", .thead },
    .{ "tr", .tr },
    .{ "input", .input },
    .{ "source", .source },
    .{ "video", .video },
    .{ "embed", .embed },
    .{ "iframe", .iframe },
    .{ "math", .math },
    .{ "noscript", .noscript },
    .{ "object", .object },
    .{ "script", .script },
    .{ "style", .style },
    .{ "svg", .svg },
    .{ "template", .template },
    .{ "textarea", .textarea },
    .{ "title", .title },
});

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} },
    .{ "base", {} },
    .{ "br", {} },
    .{ "col", {} },
    .{ "embed", {} },
    .{ "hr", {} },
    .{ "img", {} },
    .{ "input", {} },
    .{ "link", {} },
    .{ "meta", {} },
    .{ "param", {} },
    .{ "source", {} },
    .{ "track", {} },
    .{ "wbr", {} },
});

pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

pub const Node = union(enum) {
    element: *Element,
    text: []const u8,
};

pub const Element = struct {
    tag: Tag,
    /// Lowercased source tag name. `unknown` tags keep it for diagnostics.
    name: []const u8,
    attributes: []const Attribute,
    children: std.ArrayListUnmanaged(Node) = .empty,
    /// `<tag/>` in the source. HTML ignores the slash for non-void elements;
    /// the flag is kept for callers that care about the spelling.
    self_closing: bool = false,
    /// Byte offsets of the whole element in the parsed fragment.
    start: usize = 0,
    end: usize = 0,

    pub fn attribute(self: *const Element, name: []const u8) ?[]const u8 {
        for (self.attributes) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        }
        return null;
    }

    pub fn hasAttribute(self: *const Element, name: []const u8) bool {
        return self.attribute(name) != null;
    }
};

pub const Fragment = struct {
    roots: []Node,
    /// Elements still open at the end of the fragment, outer to inner. The
    /// renderer uses this to carry block-container style across Markdown
    /// blocks (for example `<div align="center">` on its own line).
    open: []*Element,
    /// Closing tags with no matching open element, in source order.
    stray_end: []const []const u8,
};

pub fn parse(allocator: Allocator, source: []const u8) Allocator.Error!Fragment {
    var parser = Parser{
        .allocator = allocator,
        .source = source,
    };
    try parser.run();
    for (parser.stack.items) |element| element.end = source.len;
    return .{
        .roots = parser.roots.items,
        .open = parser.stack.items,
        .stray_end = parser.stray_end.items,
    };
}

const Parser = struct {
    allocator: Allocator,
    source: []const u8,
    pos: usize = 0,
    roots: std.ArrayListUnmanaged(Node) = .empty,
    stack: std.ArrayListUnmanaged(*Element) = .empty,
    stray_end: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Tag names whose start tag was ignored by the nesting cap. Their end
    /// tags are consumed silently so they do not look like stray markup.
    ignored: std.ArrayListUnmanaged(Tag) = .empty,

    fn run(self: *Parser) Allocator.Error!void {
        const source = self.source;
        while (self.pos < source.len) {
            if (source[self.pos] == '<') {
                if (try self.tryMarkup()) continue;
                try self.appendTextSlice("<");
                self.pos += 1;
                continue;
            }
            const start = self.pos;
            while (self.pos < source.len and source[self.pos] != '<') self.pos += 1;
            try self.appendDecodedText(source[start..self.pos]);
        }
    }

    fn tryMarkup(self: *Parser) Allocator.Error!bool {
        const source = self.source;
        const rest = source[self.pos..];
        if (std.mem.startsWith(u8, rest, "<!--")) {
            const end = std.mem.indexOfPos(u8, source, self.pos + 4, "-->");
            self.pos = if (end) |index| index + 3 else source.len;
            return true;
        }
        if (std.mem.startsWith(u8, rest, "<!") or std.mem.startsWith(u8, rest, "<?")) {
            const end = std.mem.indexOfScalarPos(u8, source, self.pos + 2, '>');
            self.pos = if (end) |index| index + 1 else source.len;
            return true;
        }
        if (std.mem.startsWith(u8, rest, "</")) {
            if (rest.len > 2 and isNameStart(rest[2])) {
                try self.parseEndTag();
                return true;
            }
            return false;
        }
        if (rest.len > 1 and isNameStart(rest[1])) {
            try self.parseStartTag();
            return true;
        }
        return false;
    }

    fn parseStartTag(self: *Parser) Allocator.Error!void {
        const source = self.source;
        const start = self.pos;
        self.pos += 1;
        const name_start = self.pos;
        while (self.pos < source.len and isNameByte(source[self.pos])) self.pos += 1;
        const name = try lowercase(self.allocator, source[name_start..self.pos]);
        const tag = tag_names.get(name) orelse .unknown;

        var attributes: std.ArrayListUnmanaged(Attribute) = .empty;
        var self_closing = false;
        while (self.pos < source.len) {
            while (self.pos < source.len and std.ascii.isWhitespace(source[self.pos])) self.pos += 1;
            if (self.pos >= source.len) break;
            const byte = source[self.pos];
            if (byte == '>') {
                self.pos += 1;
                break;
            }
            if (byte == '/') {
                if (self.pos + 1 < source.len and source[self.pos + 1] == '>') {
                    self_closing = true;
                    self.pos += 2;
                    break;
                }
                self.pos += 1;
                continue;
            }
            const attr_start = self.pos;
            while (self.pos < source.len and isAttributeNameByte(source[self.pos])) self.pos += 1;
            if (self.pos == attr_start) {
                self.pos += 1;
                continue;
            }
            const attr_name = try lowercase(self.allocator, source[attr_start..self.pos]);
            while (self.pos < source.len and std.ascii.isWhitespace(source[self.pos])) self.pos += 1;
            var value: []const u8 = "";
            if (self.pos < source.len and source[self.pos] == '=') {
                self.pos += 1;
                while (self.pos < source.len and std.ascii.isWhitespace(source[self.pos])) self.pos += 1;
                if (self.pos < source.len and (source[self.pos] == '"' or source[self.pos] == '\'')) {
                    const quote = source[self.pos];
                    self.pos += 1;
                    const value_start = self.pos;
                    while (self.pos < source.len and source[self.pos] != quote) self.pos += 1;
                    value = try self.decodeEntities(source[value_start..self.pos]);
                    if (self.pos < source.len) self.pos += 1;
                } else {
                    const value_start = self.pos;
                    while (self.pos < source.len and !std.ascii.isWhitespace(source[self.pos]) and source[self.pos] != '>') self.pos += 1;
                    value = try self.decodeEntities(source[value_start..self.pos]);
                }
            }
            var duplicate = false;
            for (attributes.items) |existing| {
                if (std.mem.eql(u8, existing.name, attr_name)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                try attributes.append(self.allocator, .{ .name = attr_name, .value = value });
            }
        }

        const element = try self.allocator.create(Element);
        element.* = .{
            .tag = tag,
            .name = name,
            .attributes = try attributes.toOwnedSlice(self.allocator),
            .self_closing = self_closing,
            .start = start,
            .end = self.pos,
        };

        self.closeImplied(tag);
        try self.appendNode(.{ .element = element });

        if (void_tags.has(name)) return;
        if (tag == .script or tag == .style or tag == .textarea or tag == .title) {
            try self.parseRawText(element, name);
            return;
        }
        if (self.stack.items.len >= max_nesting) {
            try self.ignored.append(self.allocator, tag);
            return;
        }
        try self.stack.append(self.allocator, element);
    }

    /// HTML raw-text/RCDATA elements: everything up to the matching end tag is
    /// text. `script`/`style` do not decode character references, `textarea`
    /// and `title` do.
    fn parseRawText(self: *Parser, element: *Element, name: []const u8) Allocator.Error!void {
        const source = self.source;
        var search = self.pos;
        var close_start: usize = source.len;
        while (std.mem.indexOfPos(u8, source, search, "</")) |candidate| {
            const after = candidate + 2;
            if (after + name.len <= source.len and std.ascii.eqlIgnoreCase(source[after .. after + name.len], name)) {
                const terminator = after + name.len;
                if (terminator >= source.len or std.ascii.isWhitespace(source[terminator]) or source[terminator] == '>') {
                    close_start = candidate;
                    break;
                }
            }
            search = candidate + 2;
        }
        const raw = source[self.pos..close_start];
        const rcdata = element.tag == .textarea or element.tag == .title;
        if (rcdata) {
            try self.appendDecodedTextTo(element, raw);
        } else if (raw.len > 0) {
            try element.children.append(self.allocator, .{ .text = raw });
        }
        if (close_start >= source.len) {
            self.pos = source.len;
            element.end = source.len;
            return;
        }
        const close = std.mem.indexOfScalarPos(u8, source, close_start, '>');
        self.pos = if (close) |index| index + 1 else source.len;
        element.end = self.pos;
    }

    fn parseEndTag(self: *Parser) Allocator.Error!void {
        const source = self.source;
        self.pos += 2;
        const name_start = self.pos;
        while (self.pos < source.len and isNameByte(source[self.pos])) self.pos += 1;
        const name = try lowercase(self.allocator, source[name_start..self.pos]);
        const close = std.mem.indexOfScalarPos(u8, source, self.pos, '>');
        self.pos = if (close) |index| index + 1 else source.len;

        if (self.ignored.items.len > 0) {
            const last = self.ignored.items[self.ignored.items.len - 1];
            if (tag_names.get(name)) |tag| {
                if (tag == last) {
                    _ = self.ignored.pop();
                    return;
                }
            }
        }

        var index = self.stack.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, self.stack.items[index].name, name)) {
                self.stack.items[index].end = self.pos;
                self.stack.shrinkRetainingCapacity(index);
                return;
            }
        }
        try self.stray_end.append(self.allocator, name);
    }

    fn closeImplied(self: *Parser, tag: Tag) void {
        if (tag == .p or closesParagraph(tag)) self.popThroughTags(&.{.p});
        switch (tag) {
            .li => self.popThroughTags(&.{.li}),
            .dt, .dd => self.popThroughTags(&.{ .dt, .dd }),
            .tr => self.popThroughTags(&.{.tr}),
            .td, .th => self.popThroughTags(&.{ .td, .th }),
            .option => self.popThroughTags(&.{.option}),
            .thead, .tbody, .tfoot => self.popThroughTags(&.{ .thead, .tbody, .tfoot }),
            .colgroup => self.popThroughTags(&.{.colgroup}),
            .a => self.popThroughTags(&.{.a}),
            else => {},
        }
    }

    fn popThroughTags(self: *Parser, tags: []const Tag) void {
        var index = self.stack.items.len;
        while (index > 0) {
            index -= 1;
            // A new li only closes a sibling in the innermost list.
            const current = self.stack.items[index].tag;
            if (tags[0] == .li and (current == .ul or current == .ol)) return;
            for (tags) |tag| {
                if (current == tag) {
                    self.stack.items[index].end = self.pos;
                    self.stack.shrinkRetainingCapacity(index);
                    return;
                }
            }
        }
    }

    fn appendNode(self: *Parser, node: Node) Allocator.Error!void {
        if (self.stack.items.len == 0) {
            try self.roots.append(self.allocator, node);
        } else {
            try self.stack.items[self.stack.items.len - 1].children.append(self.allocator, node);
        }
    }

    fn appendTextSlice(self: *Parser, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        try self.appendNode(.{ .text = text });
    }

    fn appendDecodedText(self: *Parser, text: []const u8) Allocator.Error!void {
        const decoded = try self.decodeEntities(text);
        try self.appendTextSlice(decoded);
    }

    fn appendDecodedTextTo(self: *Parser, element: *Element, text: []const u8) Allocator.Error!void {
        const decoded = try self.decodeEntities(text);
        if (decoded.len == 0) return;
        try element.children.append(self.allocator, .{ .text = decoded });
    }

    fn decodeEntities(self: *Parser, text: []const u8) Allocator.Error![]const u8 {
        if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var index: usize = 0;
        while (index < text.len) {
            if (text[index] != '&') {
                try out.append(self.allocator, text[index]);
                index += 1;
                continue;
            }
            if (try decodeEntityAt(self.allocator, &out, text[index..])) |consumed| {
                index += consumed;
                continue;
            }
            try out.append(self.allocator, '&');
            index += 1;
        }
        return out.items;
    }
};

/// Decodes the character reference at `slice[0]` (which must be `&`). Appends
/// the replacement text and returns the consumed byte count, or null when the
/// text is not a complete reference. Mirrors `markdown-zig`'s
/// `escape.decodeEntityAt`, including the U+FFFD replacement rules.
fn decodeEntityAt(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), slice: []const u8) Allocator.Error!?usize {
    if (slice.len < 2 or slice[0] != '&') return null;
    var index: usize = 1;
    while (index < slice.len and index < max_entity_len) : (index += 1) {
        const byte = slice[index];
        if (byte == ';') break;
        if (std.ascii.isWhitespace(byte)) return null;
    }
    if (index >= slice.len or slice[index] != ';') return null;
    if (index == 1) return null;

    const name = slice[1..index];
    if (name[0] != '#') {
        const text = entities.named_entities.get(name) orelse return null;
        try out.appendSlice(allocator, text);
        return index + 1;
    }

    if (name.len == 1) return null;
    var codepoint: ?u32 = null;
    if (name.len >= 2 and (name[1] == 'x' or name[1] == 'X')) {
        const digits = name[2..];
        if (digits.len >= 1 and digits.len <= 6) codepoint = std.fmt.parseInt(u32, digits, 16) catch null;
    } else {
        const digits = name[1..];
        if (digits.len >= 1 and digits.len <= 7) codepoint = std.fmt.parseInt(u32, digits, 10) catch null;
    }
    var value = codepoint orelse return null;
    if (value == 0 or value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF)) value = 0xFFFD;

    var encoded: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(@intCast(value), &encoded) catch return null;
    try out.appendSlice(allocator, encoded[0..length]);
    return index + 1;
}

fn lowercase(allocator: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var lowered: [64]u8 = undefined;
    if (name.len <= lowered.len) {
        for (name, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
        return allocator.dupe(u8, lowered[0..name.len]);
    }
    const copy = try allocator.dupe(u8, name);
    for (copy) |*byte| byte.* = std.ascii.toLower(byte.*);
    return copy;
}

fn isNameStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte);
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == ':' or byte == '_';
}

fn isAttributeNameByte(byte: u8) bool {
    return !std.ascii.isWhitespace(byte) and byte != '=' and byte != '>' and byte != '/';
}

/// Start tags that close an open `p`, per the HTML content model.
fn closesParagraph(tag: Tag) bool {
    return switch (tag) {
        .address,
        .article,
        .aside,
        .blockquote,
        .center,
        .dd,
        .details,
        .div,
        .dl,
        .dt,
        .fieldset,
        .figcaption,
        .figure,
        .footer,
        .form,
        .h1,
        .h2,
        .h3,
        .h4,
        .h5,
        .h6,
        .header,
        .hgroup,
        .hr,
        .li,
        .main,
        .menu,
        .nav,
        .ol,
        .p,
        .pre,
        .section,
        .summary,
        .table,
        .ul,
        => true,
        else => false,
    };
}

test "markdown html: parses elements, attributes and text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(),
        \\<div class=hero id="top"><b>Bold</b> text</div>
    );
    try std.testing.expectEqual(@as(usize, 1), fragment.roots.len);
    const div = fragment.roots[0].element;
    try std.testing.expectEqual(Tag.div, div.tag);
    try std.testing.expectEqualStrings("top", div.attribute("id").?);
    try std.testing.expectEqualStrings("hero", div.attribute("CLASS").?);
    try std.testing.expectEqual(@as(usize, 2), div.children.items.len);
    try std.testing.expectEqual(Tag.b, div.children.items[0].element.tag);
    try std.testing.expectEqualStrings(" text", div.children.items[1].text);
}

test "markdown html: decodes named and numeric character references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<p>a &amp; b &#65; &#x2192; &copy;</p>");
    const p = fragment.roots[0].element;
    try std.testing.expectEqualStrings("a & b A \xe2\x86\x92 \xc2\xa9", p.children.items[0].text);

    const invalid = try parse(arena.allocator(), "<p>&#0; &bogus; &</p>");
    try std.testing.expectEqualStrings("\xef\xbf\xbd &bogus; &", invalid.roots[0].element.children.items[0].text);
}

test "markdown html: attribute values decode entities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<a href=\"a&amp;b\" title='x&#65;'>l</a>");
    const anchor = fragment.roots[0].element;
    try std.testing.expectEqualStrings("a&b", anchor.attribute("href").?);
    try std.testing.expectEqualStrings("xA", anchor.attribute("title").?);
}

test "markdown html: void elements and self closing tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "a<br>b<img src=\"x\"/>c");
    try std.testing.expectEqual(@as(usize, 5), fragment.roots.len);
    try std.testing.expectEqualStrings("a", fragment.roots[0].text);
    try std.testing.expectEqual(Tag.br, fragment.roots[1].element.tag);
    try std.testing.expectEqualStrings("b", fragment.roots[2].text);
    try std.testing.expectEqual(Tag.img, fragment.roots[3].element.tag);
    try std.testing.expectEqualStrings("x", fragment.roots[3].element.attribute("src").?);
}

test "markdown html: comments and doctype are dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<!-- note --><!DOCTYPE html><p>x</p><?pi?>");
    try std.testing.expectEqual(@as(usize, 1), fragment.roots.len);
    try std.testing.expectEqual(Tag.p, fragment.roots[0].element.tag);
}

test "markdown html: raw text elements keep their content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<style>a > b { color: red; }</style><p>x</p>");
    try std.testing.expectEqual(Tag.style, fragment.roots[0].element.tag);
    try std.testing.expectEqualStrings("a > b { color: red; }", fragment.roots[0].element.children.items[0].text);
    try std.testing.expectEqual(Tag.p, fragment.roots[1].element.tag);
}

test "markdown html: implicit closes p, li and table cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<p>one<p>two<ul><li>a<li>b</ul><table><tr><td>1<td>2</tr></table>");
    try std.testing.expectEqual(@as(usize, 4), fragment.roots.len);
    try std.testing.expectEqual(Tag.p, fragment.roots[0].element.tag);
    try std.testing.expectEqual(Tag.p, fragment.roots[1].element.tag);
    const list = fragment.roots[2].element;
    try std.testing.expectEqual(@as(usize, 2), list.children.items.len);
    const table = fragment.roots[3].element;
    try std.testing.expectEqual(Tag.table, table.tag);
    const row = table.children.items[0].element;
    try std.testing.expectEqual(@as(usize, 2), row.children.items.len);
}

test "markdown html: unclosed elements are reported as open" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<div align=\"center\">");
    try std.testing.expectEqual(@as(usize, 1), fragment.open.len);
    try std.testing.expectEqual(Tag.div, fragment.open[0].tag);
    try std.testing.expectEqualStrings("center", fragment.open[0].attribute("align").?);

    const closing = try parse(arena.allocator(), "</div>");
    try std.testing.expectEqual(@as(usize, 1), closing.stray_end.len);
    try std.testing.expectEqualStrings("div", closing.stray_end[0]);
}

test "markdown html: duplicate attributes keep the first value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "<span class=a class=b>x</span>");
    try std.testing.expectEqualStrings("a", fragment.roots[0].element.attribute("class").?);
}

test "markdown html: malformed markup degrades to text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fragment = try parse(arena.allocator(), "a < b, <3 and </>");
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (fragment.roots) |node| switch (node) {
        .text => |slice| try text.appendSlice(arena.allocator(), slice),
        .element => return error.UnexpectedElement,
    };
    try std.testing.expectEqualStrings("a < b, <3 and </>", text.items);
}

test "markdown html: nesting cap keeps the document renderable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const depth = max_nesting + 16;
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    var index: usize = 0;
    while (index < depth) : (index += 1) try source.appendSlice(std.testing.allocator, "<div>");
    try source.appendSlice(std.testing.allocator, "text");
    index = 0;
    while (index < depth) : (index += 1) try source.appendSlice(std.testing.allocator, "</div>");
    const fragment = try parse(arena.allocator(), source.items);
    try std.testing.expectEqual(@as(usize, 1), fragment.roots.len);
    try std.testing.expectEqual(@as(usize, 0), fragment.stray_end.len);
}
