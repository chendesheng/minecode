// Port of the mime constants used by `src/vs/base/common/mime.ts`.
//
// The terminal port has no text-mate/mime registry dependency; only the
// constants consumed by the editor paste/drop contracts are ported.
pub const Mimes = struct {
    pub const text = "text/plain";
    pub const binary = "application/octet-stream";
    pub const uriList = "text/uri-list";
    pub const html = "text/html";
    pub const json = "application/json";
    pub const ipynb = "application/x-ipynb+json";
    pub const markdown = "text/markdown";
};

test "Mimes: values match base/common/mime.ts" {
    try @import("std").testing.expectEqualStrings("text/plain", Mimes.text);
    try @import("std").testing.expectEqualStrings("text/uri-list", Mimes.uriList);
}
