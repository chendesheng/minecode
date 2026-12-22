// Port of the presentation rules in `src/vs/workbench/contrib/extensions/browser/extensionsWidgets.ts`.
// Terminal adaptation: compact install/rating labels, the pre-release bookmark
// and publisher verification marker use cell text. Full counts use English
// grouping in the absence of Intl.NumberFormat. The extension icon uses the
// pane image store and the terminal's cell aspect ratio for its square box.
const std = @import("std");
const ui = @import("ui");
const icons_mod = @import("../../../../platform/theme/common/iconPresentation.zig");
const Codicon = @import("../../../../base/common/codicons.zig").Codicon;
const model = @import("../common/extensions.zig");

pub const ExtensionIconWidget = struct {
    image: *ui.Node,

    pub fn init(container: *ui.Node) !ExtensionIconWidget {
        const image = try container.ownerDocument().createElement(.img);
        try image.setAttribute("alt", "");
        _ = try container.appendChild(image);
        return .{ .image = image };
    }

    /// A missing, pending or failed source leaves the default codicon visible.
    pub fn render(self: ExtensionIconWidget, store: ?*ui.ImageStore, src: ?[]const u8, available: usize) !?ui.image.FittedCells {
        const size = if (store) |images| try self.showImage(images, src, available) else null;
        if (size == null and self.image.style().display != .none) {
            try self.image.setImage(null);
            try self.image.setStyle(.{ .display = .none });
        }
        return size;
    }

    fn showImage(self: ExtensionIconWidget, store: *ui.ImageStore, src: ?[]const u8, available: usize) !?ui.image.FittedCells {
        const output = store.imageRuntime() orelse return null;
        if (!output.enabled() or available == 0) return null;
        const entry = store.entryForSrc(src orelse return null) orelse return null;
        const id = try store.ensureUploaded(entry);
        if (id == 0) return null;
        const cell = output.cellSize();
        const side = 4 * cell.height_px;
        const size = ui.image.fitCells(side, side, cell.width_px, cell.height_px, available);
        try store.ensurePlaced(entry, size.width, size.height);
        try self.image.setStyle(.{
            .position = .absolute,
            .width = .{ .cells = @floatFromInt(size.width) },
            .height = .{ .cells = @floatFromInt(size.height) },
        });
        try self.image.setImage(.{ .image_id = id, .width = size.width, .height = size.height });
        return size;
    }
};

pub const InstallCountWidget = struct {
    pub fn getInstallLabel(extension: model.IExtension, small: bool, buffer: []u8) ?[]const u8 {
        const count = extension.install_count orelse return null;
        if (!std.math.isFinite(count) or count <= 0) return null;
        if (small) {
            if (count > 1_000_000) {
                const millions = @floor(count / 100_000) / 10;
                return if (millions == @floor(millions)) std.fmt.bufPrint(buffer, "{d:.0}M", .{millions}) catch null else std.fmt.bufPrint(buffer, "{d:.1}M", .{millions}) catch null;
            }
            if (count > 1000) return std.fmt.bufPrint(buffer, "{d:.0}K", .{@floor(count / 1000)}) catch null;
        }
        const digits = std.fmt.bufPrint(buffer, "{d:.0}", .{count}) catch return null;
        if (small) return digits;
        const len = digits.len + (digits.len - 1) / 3;
        if (len > buffer.len) return null;
        var i = digits.len;
        var end = len;
        while (i > 0) {
            const group = @min(3, i);
            i -= group;
            end -= group;
            std.mem.copyBackwards(u8, buffer[end..][0..group], digits[i..][0..group]);
            if (i != 0) {
                end -= 1;
                buffer[end] = ',';
            }
        }
        return buffer[0..len];
    }
};

pub const RatingsWidget = struct {
    pub fn getRatingLabel(extension: model.IExtension, small: bool, buffer: []u8) ?[]const u8 {
        return getRatingLabelWith(extension, small, buffer, null);
    }

    pub fn getRatingLabelWith(extension: model.IExtension, small: bool, buffer: []u8, icons: ?icons_mod.IIconPresenter) ?[]const u8 {
        const rating = extension.rating orelse return null;
        if (!std.math.isFinite(rating) or rating < 0 or rating > 5) return null;
        if (small and (extension.rating_count orelse 0) <= 0) return null;
        const rounded = @round(rating * 2) / 2;
        const star_icon = icons_mod.codicon(Codicon.starFull, "★");
        if (!small) {
            var out: std.Io.Writer = .fixed(buffer);
            for (1..6) |i| {
                const level: f64 = @floatFromInt(i);
                const icon = if (rounded >= level) star_icon else if (rounded >= level - 0.5)
                    icons_mod.codicon(Codicon.starHalf, "⯪")
                else
                    icons_mod.codicon(Codicon.starEmpty, "☆");
                out.writeAll(if (icons) |presenter| presenter.resolveIcon(icon) else icon.fallback) catch return null;
            }
            return out.buffered();
        }
        const star = if (icons) |presenter| presenter.resolveIcon(star_icon) else star_icon.fallback;
        return if (rounded == @floor(rounded)) std.fmt.bufPrint(buffer, "{s} {d:.0}", .{ star, rounded }) catch null else std.fmt.bufPrint(buffer, "{s} {d:.1}", .{ star, rounded }) catch null;
    }
};

/// Port of PreReleaseBookmarkWidget: installed extensions show the bookmark
/// only when they opt into pre-release versions, while Marketplace entries
/// show it when a pre-release version is available.
pub const PreReleaseBookmarkWidget = struct {
    // Codicon.versions (extensions-pre-release).
    pub const glyph: u21 = 0xEB78;

    pub fn shouldShow(extension: model.IExtension) bool {
        return if (extension.state == .Installed) extension.is_pre_release else extension.has_pre_release;
    }
};

test "InstallCountWidget: truncates compact metrics like upstream" {
    var buffer: [32]u8 = undefined;
    var extension: model.IExtension = .{ .identifier = "pub.ext", .name = "ext", .display_name = "Ext", .description = "", .version = "1.0.0", .location = "", .publisher = "pub", .categories = &.{}, .is_builtin = false, .install_count = 1_299_999 };
    try std.testing.expectEqualStrings("1.2M", InstallCountWidget.getInstallLabel(extension, true, &buffer).?);
    try std.testing.expectEqualStrings("1,299,999", InstallCountWidget.getInstallLabel(extension, false, &buffer).?);
    try std.testing.expect(InstallCountWidget.getInstallLabel(extension, false, buffer[0..7]) == null);
    extension.install_count = 1999;
    try std.testing.expectEqualStrings("1K", InstallCountWidget.getInstallLabel(extension, true, &buffer).?);
    extension.install_count = 1000;
    try std.testing.expectEqualStrings("1000", InstallCountWidget.getInstallLabel(extension, true, &buffer).?);
    extension.rating = 4.76;
    try std.testing.expect(RatingsWidget.getRatingLabel(extension, true, &buffer) == null);
    try std.testing.expectEqualStrings("★★★★★", RatingsWidget.getRatingLabel(extension, false, &buffer).?);
    extension.rating = 3.4;
    try std.testing.expectEqualStrings("★★★⯪☆", RatingsWidget.getRatingLabel(extension, false, &buffer).?);
    extension.rating = 4.76;
    extension.rating_count = 10;
    try std.testing.expectEqualStrings("★ 5", RatingsWidget.getRatingLabel(extension, true, &buffer).?);
}
