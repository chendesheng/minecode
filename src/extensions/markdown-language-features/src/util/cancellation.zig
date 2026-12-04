// Port of the `noopToken` fixture from
// `extensions/markdown-language-features/src/util/cancellation.ts`.
//
// The extension host supplies the real `vscode.CancellationToken`; the pure
// port only needs the immutable flag its consumers read.

pub const CancellationToken = struct {
    cancelled: bool = false,
};

pub const noopToken: CancellationToken = .{};
