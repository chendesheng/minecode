//! Attribute bits shared by terminal cell renderers.
pub const Attr = struct {
    pub const bold: u16 = 1 << 0;
    pub const italic: u16 = 1 << 1;
    pub const underline: u16 = 1 << 2;
    pub const strikethrough: u16 = 1 << 3;
    pub const inverse: u16 = 1 << 4;
    pub const dim: u16 = 1 << 5;
    pub const blink: u16 = 1 << 6;
    pub const overline: u16 = 1 << 7;

    /// The underline shape lives in the three bits after `overline`; the
    /// presence bit stays `underline` so code that only wants a plain
    /// underline keeps setting a single flag.
    pub const underline_style_shift: u4 = 8;
    pub const underline_style_mask: u16 = 0b111 << underline_style_shift;

    pub const width_shift: u4 = 11;
    pub const width_mask: u16 = 0b11 << width_shift;
    pub const style_mask: u16 = 0x7ff;
};
