//! A small, standalone terminal UI library.
//!
//! Styles are authored as declarations that cascade from parent computed
//! styles; class names are integer IDs into the document's array-backed
//! stylesheet. There is no CSS parser or selector engine. The renderer is a
//! whole-cell layout pass and a double-buffered ANSI delta. See
//! docs/terminal-ui.md and docs/css.md in the parent repository.

pub const ansi = @import("terminal/ansi.zig");
pub const box = @import("layout/box.zig");
pub const cell = @import("render/cell.zig");
pub const cell_border = @import("render/cell_border.zig");
pub const contextmenu = @import("widgets/contextmenu.zig");
pub const css = @import("style/css.zig");
pub const dialog = @import("widgets/dialog.zig");
pub const dom = @import("dom/dom.zig");
pub const drag_drop = @import("widgets/drag_drop.zig");
pub const event = @import("dom/event.zig");
pub const frame = @import("render/frame.zig");
pub const grapheme = @import("render/grapheme.zig");
pub const image = @import("terminal/image.zig");
pub const image_decode = @import("image/decode.zig");
pub const ImageStatus = @import("image/loader.zig").Status;
pub const ImageEntry = @import("image/loader.zig").Entry;
pub const ImageStore = @import("image/loader.zig").Store;
pub const ImageFetch = @import("image/loader.zig").Fetch;
pub const input = @import("terminal/input.zig");
pub const inputbox = @import("widgets/inputbox.zig");
pub const layout = @import("layout/layout.zig");
pub const linebreak = @import("layout/linebreak.zig");
pub const table = @import("layout/table.zig");
pub const list = @import("layout/list.zig");
pub const paint = @import("render/paint.zig");
pub const pointer = @import("terminal/pointer.zig");
pub const probe = @import("terminal/probe.zig");
pub const screen = @import("terminal/screen.zig");
pub const scroll = @import("widgets/scroll.zig");
pub const scroll_view = @import("widgets/scroll_view.zig");
pub const select = @import("widgets/select.zig");
pub const list_view_dom = @import("widgets/list_view_dom.zig");
pub const style = @import("style/style.zig");
const window = @import("window.zig");
pub const text = @import("render/text.zig");
pub const text_width = @import("text_width.zig");
pub const SelectionFlash = @import("dom/selection_flash.zig").SelectionFlash;
pub const text_selection = @import("dom/selection.zig");
pub const text_layout = @import("layout/text_layout.zig");

pub const AlignContent = style.AlignContent;
pub const AlignItems = style.AlignItems;
pub const AlignSelf = style.AlignSelf;
pub const BoxTree = box.BoxTree;
pub const BorderStyle = style.BorderStyle;
pub const CellGrid = cell.CellGrid;
pub const Color = style.Color;
pub const UserSelect = style.UserSelect;
pub const ColorDepth = cell.ColorDepth;
pub const ComputedDimension = style.ComputedDimension;
pub const ComputedStyle = style.ComputedStyle;
pub const ContextMenu = contextmenu.ContextMenu;
pub const ContextMenuAction = contextmenu.Action;
pub const ContextMenuClickHandler = contextmenu.ClickHandler;
pub const ContextMenuEvent = contextmenu.Event;
pub const ContextMenuItem = contextmenu.Item;
pub const ContextMenuItemType = contextmenu.ItemType;
pub const ContextMenuOnHide = contextmenu.OnHide;
pub const ContextMenuOptions = contextmenu.Options;
pub const ContextMenuTheme = contextmenu.Theme;
pub const Dimension = style.Dimension;
pub const EdgeDecl = style.EdgeDecl;
pub const Edges = style.Edges;
pub const Document = dom.Document;
pub const DragSession = drag_drop.DragSession;
pub const FlexDirection = style.FlexDirection;
pub const FlexWrap = style.FlexWrap;
pub const FocusDirection = event.FocusDirection;
pub const Gap = style.Gap;
pub const GapDecl = style.GapDecl;
pub const Dialog = dialog.Dialog;
pub const DialogTheme = dialog.Theme;
pub const DialogAction = dialog.Action;
pub const DialogButtonRect = dialog.ButtonRect;
pub const DialogLayout = dialog.Layout;
pub const InputBox = inputbox.InputBox;
pub const ScrollView = scroll_view.ScrollView;
pub const RowHost = list_view_dom.RowHost;
pub const RowRenderer = list_view_dom.Renderer;
pub const RowPlacement = list_view_dom.Placement;
pub const RowDetails = list_view_dom.RowDetails;
pub const RowSelection = list_view_dom.Selection;
pub const StickyRow = list_view_dom.StickyRow;
pub const Button = @import("widgets/button.zig").Button;
pub const Icon = @import("widgets/icon.zig").Icon;
pub const Select = select.Select;
pub const SelectOption = select.Option;
pub const ScrollCallback = scroll_view.ScrollCallback;
pub const ScrollWindow = scroll.ScrollWindow;
pub const FocusEvent = event.FocusEvent;
pub const Frame = frame.Frame;
pub const HoverStyle = style.HoverStyle;
pub const Image = dom.Image;
pub const JustifyContent = style.JustifyContent;
pub const Key = event.Key;
pub const KeyEvent = event.KeyEvent;
pub const LayoutBox = box.LayoutBox;
pub const Listener = event.Listener;
pub const ClickTracker = event.ClickTracker;
pub const Margin = style.Margin;
pub const MarginDecl = style.MarginDecl;
pub const MarginEdge = style.MarginEdge;
pub const Modifiers = event.Modifiers;
pub const MouseButton = event.MouseButton;
pub const MouseEvent = event.MouseEvent;
pub const MouseKind = event.MouseKind;
pub const Node = dom.Node;
pub const Overflow = style.Overflow;
pub const OverflowWrap = style.OverflowWrap;
pub const Overlay = window.Overlay;
pub const Pointer = style.Pointer;
pub const Position = style.Position;
pub const Display = style.Display;
pub const Visibility = style.Visibility;
pub const Rect = style.Rect;
pub const LayoutUnit = style.LayoutUnit;
pub const Style = style.Style;
pub const TextAlign = style.TextAlign;
pub const TextOverflow = style.TextOverflow;
pub const TextStyle = style.TextStyle;
pub const UnderlineStyle = style.UnderlineStyle;
pub const WhiteSpace = style.WhiteSpace;
pub const WordBreak = style.WordBreak;
pub const Window = window.Window;
pub const UiEvent = event.UiEvent;
pub const UiEventKind = event.UiEventKind;

/// Thread-affine cooperative fiber executor for event loops and worker threads.
pub const WorkerIo = @import("runtime/worker_io.zig").WorkerIo;

/// Cross-worker messaging primitives (Node.js-style `MessageChannel`,
/// `MessagePort`, `Worker`) plus zero-copy `Shared`/`Transfer` handles.
pub const message_channel = @import("runtime/message_channel.zig");
pub const Shared = message_channel.Shared;
pub const SharedSlice = message_channel.SharedSlice;
pub const SharedBytes = message_channel.SharedBytes;
pub const Transfer = message_channel.Transfer;
pub const OwnedBuffer = message_channel.OwnedBuffer;
pub const OwnedBytes = message_channel.OwnedBytes;
pub const ChannelOptions = message_channel.ChannelOptions;
pub const MessageChannel = message_channel.MessageChannel;
pub const SymmetricMessageChannel = message_channel.SymmetricMessageChannel;
pub const MessagePort = message_channel.MessagePort;
pub const Worker = message_channel.Worker;

/// HTTP response cache used by remote image sources (WebKit-derived policy).
pub const http_cache = @import("net/http_cache.zig");
pub const HttpCache = http_cache.Cache;
pub const HttpFetch = http_cache.Fetch;
pub const HttpHeader = http_cache.Header;
pub const HttpRequest = http_cache.Request;
pub const HttpResponse = http_cache.Response;
