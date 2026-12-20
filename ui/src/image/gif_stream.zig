//! Streaming GIF decoder for the DOM image pipeline.
//!
//! The decoder keeps only the compressed GIF bytes (borrowed from the caller),
//! the current RGBA canvas and an optional previous-canvas snapshot for disposal
//! method 3. `nextFrame` parses and composites one frame at a time, so memory
//! does not scale with the number of frames. Frame delays, loop counts,
//! transparency, frame offsets, interlacing and disposal modes follow the GIF89a
//! semantics used by the image loader.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{ CorruptImage, ImageTooLarge };
pub const NextError = Allocator.Error || error{CorruptImage};

pub const Limits = struct {
    max_dimension: usize,
    max_pixels: usize,
    max_frames: usize,
    max_total_pixels: usize,
};

pub const Frame = struct {
    pixels: []const u8,
    delay_ms: u32,
};

const lzw_end: i32 = -1;
const lzw_corrupt: i32 = -2;
const lzw_dict_size = 4096;
const lzw_stack_size = 4097;

const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    width: usize = 0,
    height: usize = 0,
};

const LzwState = struct {
    block: [255]u8 = undefined,
    block_pos: usize = 0,
    block_len: usize = 0,
    ended: bool = false,
    terminator_seen: bool = false,
    bit_buf: u32 = 0,
    bit_count: i32 = 0,
    min_code: u5 = 2,
    code_size: i32 = 3,
    clear_code: i32 = 4,
    eoi_code: i32 = 5,
    next_code: i32 = 6,
    old_code: i32 = -1,
    first_char: u8 = 0,
    prefix: [lzw_dict_size]u16 = undefined,
    suffix: [lzw_dict_size]u8 = undefined,
    stack: [lzw_stack_size]u8 = undefined,
};

pub const Decoder = struct {
    allocator: Allocator,
    /// Borrowed for the decoder's lifetime.
    data: []const u8,
    pos: usize,
    width: usize,
    height: usize,
    frame_count: usize,
    iterations: u32,
    root_delay_ms: u32,
    canvas: []u8,
    previous_canvas: ?[]u8 = null,
    has_previous: bool = false,
    previous_dispose: u8 = 0,
    previous_rect: Rect = .{},
    global_palette: [256 * 3]u8 = undefined,
    global_palette_colors: usize = 0,
    local_palette: [256 * 3]u8 = undefined,
    row_order: []u32,

    pub fn init(allocator: Allocator, bytes: []const u8, limits: Limits) Error!Decoder {
        if (bytes.len < 13 or !isGif(bytes)) return error.CorruptImage;
        const width: usize = readU16(bytes[6..8]);
        const height: usize = readU16(bytes[8..10]);
        if (width == 0 or height == 0) return error.CorruptImage;
        if (width > limits.max_dimension or height > limits.max_dimension) return error.ImageTooLarge;

        const header_packed = bytes[10];
        var global_palette: [256 * 3]u8 = undefined;
        var global_palette_colors: usize = 0;
        var global_table_bytes: usize = 0;
        if (header_packed & 0x80 != 0) {
            global_palette_colors = @as(usize, 1) << @intCast((header_packed & 0x07) + 1);
            global_table_bytes = global_palette_colors * 3;
            if (13 + global_table_bytes > bytes.len) return error.CorruptImage;
            @memcpy(global_palette[0..global_table_bytes], bytes[13..][0..global_table_bytes]);
        }
        const first_frame_offset = 13 + global_table_bytes;

        var scan = first_frame_offset;
        var frame_count: usize = 0;
        var iterations: u32 = 1;
        var pending_delay: u32 = 0;
        var has_pending_gce = false;
        var root_delay_centiseconds: u32 = 0;
        var max_frame_height: usize = 0;
        while (scan < bytes.len) {
            const introducer = bytes[scan];
            scan += 1;
            if (introducer == 0x3B) break;
            if (introducer == 0x21) {
                if (scan >= bytes.len) return error.CorruptImage;
                const label = bytes[scan];
                scan += 1;
                if (label == 0xF9) {
                    if (scan >= bytes.len) return error.CorruptImage;
                    const size = bytes[scan];
                    scan += 1;
                    if (size < 4 or scan + size > bytes.len) return error.CorruptImage;
                    const block = bytes[scan..][0..size];
                    pending_delay = readU16(block[1..3]);
                    has_pending_gce = true;
                    scan += size;
                    if (!skipSubBlocks(bytes, &scan)) return error.CorruptImage;
                } else if (label == 0xFF) {
                    var netscape = false;
                    var first = true;
                    while (true) {
                        if (scan >= bytes.len) return error.CorruptImage;
                        const size = bytes[scan];
                        scan += 1;
                        if (size == 0) break;
                        if (scan + size > bytes.len) return error.CorruptImage;
                        const block = bytes[scan..][0..size];
                        if (first and size == 11 and std.mem.eql(u8, block, "NETSCAPE2.0")) {
                            netscape = true;
                        } else if (netscape and size >= 3 and block[0] == 1) {
                            const loops = readU16(block[1..3]);
                            iterations = if (loops == 0) 0 else @as(u32, loops) + 1;
                            netscape = false;
                        }
                        first = false;
                        scan += size;
                    }
                } else {
                    if (!skipSubBlocks(bytes, &scan)) return error.CorruptImage;
                }
            } else if (introducer == 0x2C) {
                if (scan + 9 > bytes.len) return error.CorruptImage;
                const frame_width = readU16(bytes[scan + 4 ..][0..2]);
                const frame_height = readU16(bytes[scan + 6 ..][0..2]);
                const image_packed = bytes[scan + 8];
                scan += 9;
                if (frame_width == 0 or frame_height == 0) return error.CorruptImage;
                if (image_packed & 0x80 != 0) {
                    const table_bytes = (@as(usize, 1) << @intCast((image_packed & 0x07) + 1)) * 3;
                    if (scan + table_bytes > bytes.len) return error.CorruptImage;
                    scan += table_bytes;
                } else if (global_palette_colors == 0) {
                    return error.CorruptImage;
                }
                if (frame_count == 0) {
                    root_delay_centiseconds = if (has_pending_gce) pending_delay else 0;
                }
                frame_count += 1;
                if (frame_height > max_frame_height) max_frame_height = frame_height;
                if (scan >= bytes.len) return error.CorruptImage;
                const min_code = bytes[scan];
                scan += 1;
                if (min_code < 2 or min_code > 8) return error.CorruptImage;
                if (!skipSubBlocks(bytes, &scan)) return error.CorruptImage;
                has_pending_gce = false;
                pending_delay = 0;
            } else {
                return error.CorruptImage;
            }
        }
        if (frame_count == 0) return error.CorruptImage;
        if (frame_count > limits.max_frames) return error.ImageTooLarge;
        const frame_pixels = std.math.mul(usize, width, height) catch return error.ImageTooLarge;
        if (frame_pixels > limits.max_pixels) return error.ImageTooLarge;
        const total_pixels = std.math.mul(usize, frame_pixels, frame_count) catch return error.ImageTooLarge;
        if (total_pixels > limits.max_total_pixels) return error.ImageTooLarge;
        if (max_frame_height == 0) max_frame_height = height;
        const canvas_bytes = std.math.mul(usize, frame_pixels, 4) catch return error.ImageTooLarge;
        const canvas = try allocator.alloc(u8, canvas_bytes);
        errdefer allocator.free(canvas);
        @memset(canvas, 0);
        const row_order = try allocator.alloc(u32, max_frame_height);
        errdefer allocator.free(row_order);

        return .{
            .allocator = allocator,
            .data = bytes,
            .pos = first_frame_offset,
            .width = width,
            .height = height,
            .frame_count = frame_count,
            .iterations = iterations,
            .root_delay_ms = delayMs(root_delay_centiseconds),
            .canvas = canvas,
            .global_palette = global_palette,
            .global_palette_colors = global_palette_colors,
            .row_order = row_order,
        };
    }

    pub fn deinit(self: *Decoder) void {
        self.allocator.free(self.canvas);
        if (self.previous_canvas) |buffer| self.allocator.free(buffer);
        self.allocator.free(self.row_order);
        self.* = undefined;
    }

    pub fn pixels(self: *const Decoder) []const u8 {
        return self.canvas;
    }

    pub fn nextFrame(self: *Decoder) NextError!?Frame {
        var pending_dispose: u8 = 0;
        var pending_delay: u32 = 0;
        var pending_transparent: i32 = -1;
        var frame_x: usize = 0;
        var frame_y: usize = 0;
        var frame_width: usize = 0;
        var frame_height: usize = 0;
        var interlaced = false;
        var palette: []const u8 = self.global_palette[0 .. self.global_palette_colors * 3];
        var palette_colors = self.global_palette_colors;

        while (true) {
            if (self.pos >= self.data.len) return error.CorruptImage;
            const introducer = self.data[self.pos];
            self.pos += 1;
            if (introducer == 0x3B) return null;
            if (introducer == 0x21) {
                if (self.pos >= self.data.len) return error.CorruptImage;
                const label = self.data[self.pos];
                self.pos += 1;
                if (label == 0xF9) {
                    if (self.pos >= self.data.len) return error.CorruptImage;
                    const size = self.data[self.pos];
                    self.pos += 1;
                    if (size < 4 or self.pos + size > self.data.len) return error.CorruptImage;
                    const block = self.data[self.pos..][0..size];
                    pending_dispose = (block[0] >> 2) & 0x07;
                    pending_delay = readU16(block[1..3]);
                    pending_transparent = if (block[0] & 0x01 != 0) @intCast(block[3]) else -1;
                    self.pos += size;
                    if (!skipSubBlocks(self.data, &self.pos)) return error.CorruptImage;
                } else {
                    if (!skipSubBlocks(self.data, &self.pos)) return error.CorruptImage;
                }
                continue;
            }
            if (introducer != 0x2C) return error.CorruptImage;
            if (self.pos + 9 > self.data.len) return error.CorruptImage;
            frame_x = readU16(self.data[self.pos..][0..2]);
            frame_y = readU16(self.data[self.pos + 2 ..][0..2]);
            frame_width = readU16(self.data[self.pos + 4 ..][0..2]);
            frame_height = readU16(self.data[self.pos + 6 ..][0..2]);
            const image_packed = self.data[self.pos + 8];
            self.pos += 9;
            if (frame_width == 0 or frame_height == 0) return error.CorruptImage;
            interlaced = image_packed & 0x40 != 0;
            if (image_packed & 0x80 != 0) {
                palette_colors = @as(usize, 1) << @intCast((image_packed & 0x07) + 1);
                const table_bytes = palette_colors * 3;
                if (self.pos + table_bytes > self.data.len) return error.CorruptImage;
                @memcpy(self.local_palette[0..table_bytes], self.data[self.pos..][0..table_bytes]);
                palette = self.local_palette[0..table_bytes];
                self.pos += table_bytes;
            } else if (self.global_palette_colors == 0) {
                return error.CorruptImage;
            }
            break;
        }

        if (self.has_previous) {
            if (self.previous_dispose == 2) {
                self.clearRect(self.previous_rect);
            } else if (self.previous_dispose == 3) {
                if (self.previous_canvas) |snapshot| @memcpy(self.canvas, snapshot);
            }
        }
        if (pending_dispose == 3) {
            if (self.previous_canvas == null) {
                self.previous_canvas = try self.allocator.alloc(u8, self.canvas.len);
            }
            @memcpy(self.previous_canvas.?, self.canvas);
        }

        if (self.pos >= self.data.len) return error.CorruptImage;
        const min_code_byte = self.data[self.pos];
        self.pos += 1;
        if (min_code_byte < 2 or min_code_byte > 8) return error.CorruptImage;
        if (frame_height > self.row_order.len) return error.CorruptImage;
        if (interlaced) buildInterlaceRows(self.row_order[0..frame_height]);

        var state: LzwState = .{};
        state.min_code = @intCast(min_code_byte);
        state.clear_code = @as(i32, 1) << state.min_code;
        state.eoi_code = state.clear_code + 1;
        state.code_size = @as(i32, state.min_code) + 1;
        state.next_code = state.clear_code + 2;
        state.old_code = -1;
        for (0..@intCast(state.clear_code)) |i| state.suffix[i] = @intCast(i);

        const frame_pixels = std.math.mul(usize, frame_width, frame_height) catch return error.CorruptImage;
        var output_count: usize = 0;
        var corrupt = false;
        while (!corrupt) {
            const code = lzwReadCode(&state, self);
            if (code == lzw_corrupt) {
                corrupt = true;
                break;
            }
            if (code == lzw_end) {
                if (output_count < frame_pixels) corrupt = true;
                break;
            }
            if (code == state.clear_code) {
                state.code_size = @as(i32, state.min_code) + 1;
                state.next_code = state.clear_code + 2;
                state.old_code = -1;
                continue;
            }
            if (code == state.eoi_code) break;
            if (code < 0 or code > state.next_code or (code == state.next_code and state.old_code < 0)) {
                corrupt = true;
                break;
            }
            const in_code = code;
            var current_code = code;
            var stack_len: usize = 0;
            if (current_code == state.next_code) {
                state.stack[stack_len] = state.first_char;
                stack_len += 1;
                current_code = state.old_code;
            }
            while (current_code >= state.clear_code) {
                if (current_code >= state.next_code or stack_len >= state.stack.len) {
                    corrupt = true;
                    break;
                }
                state.stack[stack_len] = state.suffix[@intCast(current_code)];
                stack_len += 1;
                current_code = state.prefix[@intCast(current_code)];
            }
            if (corrupt) break;
            state.first_char = @intCast(current_code);
            if (stack_len >= state.stack.len) {
                corrupt = true;
                break;
            }
            state.stack[stack_len] = state.first_char;
            stack_len += 1;

            while (stack_len > 0) {
                stack_len -= 1;
                const palette_index: usize = state.stack[stack_len];
                if (output_count < frame_pixels) {
                    const source_row_index = output_count / frame_width;
                    const source_col = output_count - source_row_index * frame_width;
                    const source_row: usize = if (interlaced) self.row_order[source_row_index] else source_row_index;
                    if (pending_transparent < 0 or palette_index != @as(usize, @intCast(pending_transparent))) {
                        if (palette_index >= palette_colors) {
                            corrupt = true;
                            break;
                        }
                        const dest_x = frame_x + source_col;
                        const dest_y = frame_y + source_row;
                        if (dest_x < self.width and dest_y < self.height) {
                            const dest = (dest_y * self.width + dest_x) * 4;
                            const source = palette_index * 3;
                            self.canvas[dest] = palette[source];
                            self.canvas[dest + 1] = palette[source + 1];
                            self.canvas[dest + 2] = palette[source + 2];
                            self.canvas[dest + 3] = 255;
                        }
                    }
                }
                output_count += 1;
            }
            if (corrupt) break;
            if (state.old_code >= 0 and state.next_code < lzw_dict_size) {
                state.prefix[@intCast(state.next_code)] = @intCast(state.old_code);
                state.suffix[@intCast(state.next_code)] = state.first_char;
                state.next_code += 1;
                if (state.next_code == (@as(i32, 1) << @intCast(state.code_size)) and state.code_size < 12) {
                    state.code_size += 1;
                }
            }
            state.old_code = in_code;
        }
        if (!corrupt and !lzwFinish(self, &state)) corrupt = true;
        if (corrupt or output_count != frame_pixels) return error.CorruptImage;

        self.previous_rect = .{
            .x = frame_x,
            .y = frame_y,
            .width = frame_width,
            .height = frame_height,
        };
        self.previous_dispose = pending_dispose;
        self.has_previous = true;
        return .{ .pixels = self.canvas, .delay_ms = delayMs(pending_delay) };
    }

    fn clearRect(self: *Decoder, rect: Rect) void {
        if (rect.x >= self.width or rect.y >= self.height) return;
        const visible_width = @min(rect.width, self.width - rect.x);
        const visible_height = @min(rect.height, self.height - rect.y);
        var row: usize = 0;
        while (row < visible_height) : (row += 1) {
            const start = ((rect.y + row) * self.width + rect.x) * 4;
            @memset(self.canvas[start .. start + visible_width * 4], 0);
        }
    }
};

fn isGif(bytes: []const u8) bool {
    return bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
}

fn readU16(data: []const u8) u16 {
    return @as(u16, data[0]) | (@as(u16, data[1]) << 8);
}

fn delayMs(centiseconds: u32) u32 {
    var ms = centiseconds * 10;
    if (ms < 20) ms = 100;
    return ms;
}

fn readSubBlockSize(data: []const u8, pos: *usize) ?usize {
    if (pos.* >= data.len) return null;
    const value = data[pos.*];
    pos.* += 1;
    if (value == 0) return 0;
    if (pos.* + value > data.len) return null;
    return value;
}

fn skipSubBlocks(data: []const u8, pos: *usize) bool {
    while (true) {
        const size = readSubBlockSize(data, pos) orelse return false;
        if (size == 0) return true;
        pos.* += size;
    }
}

fn lzwReadCode(state: *LzwState, decoder: *Decoder) i32 {
    while (state.bit_count < state.code_size) {
        if (state.block_pos >= state.block_len) {
            if (state.ended) return lzw_end;
            if (decoder.pos >= decoder.data.len) {
                state.ended = true;
                return lzw_end;
            }
            const size = decoder.data[decoder.pos];
            decoder.pos += 1;
            if (size == 0) {
                state.ended = true;
                state.terminator_seen = true;
                return lzw_end;
            }
            if (decoder.pos + size > decoder.data.len) return lzw_corrupt;
            @memcpy(state.block[0..size], decoder.data[decoder.pos..][0..size]);
            decoder.pos += size;
            state.block_pos = 0;
            state.block_len = size;
        }
        state.bit_buf |= @as(u32, state.block[state.block_pos]) << @intCast(state.bit_count);
        state.block_pos += 1;
        state.bit_count += 8;
    }
    const mask: u32 = (@as(u32, 1) << @intCast(state.code_size)) - 1;
    const code: i32 = @intCast(state.bit_buf & mask);
    state.bit_buf >>= @intCast(state.code_size);
    state.bit_count -= state.code_size;
    return code;
}

fn lzwFinish(decoder: *Decoder, state: *const LzwState) bool {
    if (state.terminator_seen) return true;
    while (decoder.pos < decoder.data.len) {
        const size = decoder.data[decoder.pos];
        decoder.pos += 1;
        if (size == 0) return true;
        if (decoder.pos + size > decoder.data.len) return false;
        decoder.pos += size;
    }
    return false;
}

fn buildInterlaceRows(rows: []u32) void {
    var count: usize = 0;
    var y: usize = 0;
    while (y < rows.len) : (y += 8) {
        rows[count] = @intCast(y);
        count += 1;
    }
    y = 4;
    while (y < rows.len) : (y += 8) {
        rows[count] = @intCast(y);
        count += 1;
    }
    y = 2;
    while (y < rows.len) : (y += 4) {
        rows[count] = @intCast(y);
        count += 1;
    }
    y = 1;
    while (y < rows.len) : (y += 2) {
        rows[count] = @intCast(y);
        count += 1;
    }
}
