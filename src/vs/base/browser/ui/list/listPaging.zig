// Port of `src/vs/base/browser/ui/list/listPaging.ts`.
//
// Terminal adaptation: the list renderer contract is the DOM row renderer used
// by `ListView`, and upstream's `Promise<T>` resolve is represented by a
// completion callback plus a `CancellationToken`. The completion may run
// synchronously or later on the owning thread; the wrapper guarantees that
// `render_placeholder` runs before a synchronous result is rendered, like the
// promise continuation upstream. A model must invoke the completion at most
// once. It may report cancellation synchronously from a token listener, but
// must not invoke the completion asynchronously after cancellation or after
// the `PagedList` is disposed. `IPagedListOptions`, accessibility and the
// PagedList event mapping are not part of the terminal list contract; `init`
// requires the initial model that upstream assigns after construction.

const std = @import("std");
const ui = @import("ui");
const list = @import("./list.zig");
const list_widget = @import("./listWidget.zig");
const cancellation = @import("../../../common/cancellation.zig");
const event = @import("../../../common/event.zig");

pub const CancellationToken = cancellation.CancellationToken;

/// Terminal subset of `IPagedListOptions<T>`. Browser-only list options such
/// as shadows, row line height, mouse support and accessibility providers are
/// intentionally absent.
pub const Options = struct {
    /// Upstream `IListOptions.horizontalScrolling` is optional: null leaves
    /// the choice to the workbench configuration; the base paged list itself
    /// treats null as false.
    horizontal_scrolling: ?bool = null,
    support_dynamic_heights: bool = false,
    padding_bottom: f64 = 0,
    user_selection: bool = false,
    multiple_selection_support: bool = true,
    scroll_by_page: bool = false,
    smooth_scrolling: bool = false,
    mouse_wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
};

/// Terminal subset of `IListOptionsUpdate`.
pub const OptionsUpdate = struct {
    padding_bottom: ?f64 = null,
    horizontal_scrolling: ?bool = null,
    multiple_selection_support: ?bool = null,
    scroll_by_page: ?bool = null,
    smooth_scrolling: ?bool = null,
    mouse_wheel_scroll_sensitivity: ?f64 = null,
    fast_scroll_sensitivity: ?f64 = null,
};

pub fn ResolveResult(comptime T: type) type {
    return union(enum) {
        element: T,
        err: anyerror,
    };
}

pub fn ResolveCompletion(comptime T: type) type {
    return struct {
        context: *anyopaque,
        complete: *const fn (context: *anyopaque, result: ResolveResult(T)) void,
    };
}

/// Port of `IPagedModel<T>`. `on_did_increment_length == null` represents
/// upstream's `Event.None`.
pub fn IPagedModel(comptime T: type) type {
    return struct {
        context: *anyopaque,
        length: *const fn (context: *anyopaque) usize,
        is_resolved: *const fn (context: *anyopaque, index: usize) bool,
        get: *const fn (context: *anyopaque, index: usize) T,
        resolve: *const fn (
            context: *anyopaque,
            index: usize,
            token: CancellationToken,
            completion: ResolveCompletion(T),
        ) anyerror!void,
        on_did_increment_length: ?*event.Emitter(usize) = null,
    };
}

/// Port of `IPagedRenderer<TElement, TTemplateData>` adapted to the terminal
/// DOM row renderer shape.
pub fn IPagedRenderer(comptime T: type) type {
    return struct {
        context: *anyopaque,
        template_id: usize = 0,
        row_class: ?u16 = null,
        render_template: *const fn (context: *anyopaque, container: *ui.Node) anyerror!*anyopaque,
        render_element: *const fn (
            context: *anyopaque,
            element: T,
            index: usize,
            template: *anyopaque,
            details: ui.RowDetails,
        ) anyerror!void,
        render_placeholder: *const fn (context: *anyopaque, index: usize, template: *anyopaque) anyerror!void,
        dispose_template: ?*const fn (context: *anyopaque, template: *anyopaque) void = null,
    };
}

/// Port of `PagedList<T>`. The list owns the index elements it passes to the
/// wrapped `ListWidget`; callers interact with the terminal list through
/// `widget()` and the model setter.
pub fn PagedList(comptime T: type) type {
    const Renderer = IPagedRenderer(T);
    const Model = IPagedModel(T);
    const Result = ResolveResult(T);

    return struct {
        const Self = @This();

        const IndexElement = struct {
            index: usize,
        };

        const Template = struct {
            state: *RendererState,
            data: *anyopaque,
            request: ?*Request = null,
        };

        const Request = struct {
            owner: *Self,
            template: *Template,
            index: usize,
            details: ui.RowDetails,
            source: cancellation.CancellationTokenSource,
            in_resolve: bool = false,
            done: bool = false,
            cancelled: bool = false,
            pending: ?Result = null,
        };

        const RendererState = struct {
            owner: *Self,
            renderer: Renderer,
        };

        allocator: std.mem.Allocator,
        list: list_widget.ListWidget,
        model: ?Model = null,
        renderers: []RendererState,
        index_elements: std.array_list.Managed(*IndexElement),
        templates: std.array_list.Managed(*Template),
        model_listener: ?event.SignalSubscription = null,

        pub fn init(
            allocator: std.mem.Allocator,
            delegate: list.VirtualDelegate,
            renderers: []const Renderer,
            model: Model,
        ) !*Self {
            return initWithOptions(allocator, delegate, renderers, model, .{});
        }

        pub fn initWithOptions(
            allocator: std.mem.Allocator,
            delegate: list.VirtualDelegate,
            renderers: []const Renderer,
            model: Model,
            options: Options,
        ) !*Self {
            const self = try allocator.create(Self);
            var state_owned = false;
            errdefer if (!state_owned) allocator.destroy(self);

            const states = try allocator.alloc(RendererState, renderers.len);
            errdefer if (!state_owned) allocator.free(states);
            for (renderers, 0..) |renderer, index| {
                states[index] = .{ .owner = self, .renderer = renderer };
            }

            self.* = .{
                .allocator = allocator,
                .list = try list_widget.ListWidget.initWithOptions(allocator, delegate, .{
                    .horizontal_scrolling = options.horizontal_scrolling orelse false,
                    .support_dynamic_heights = options.support_dynamic_heights,
                    .padding_bottom = options.padding_bottom,
                    .user_selection = options.user_selection,
                    .scroll_by_page = options.scroll_by_page,
                    .smooth_scrolling = options.smooth_scrolling,
                    .mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
                    .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
                }),
                .renderers = states,
                .index_elements = std.array_list.Managed(*IndexElement).init(allocator),
                .templates = std.array_list.Managed(*Template).init(allocator),
            };
            self.list.multiple_selection_support = options.multiple_selection_support;
            state_owned = true;
            errdefer self.deinit();

            const dom_renderers = try allocator.alloc(list.DomRenderer, states.len);
            defer allocator.free(dom_renderers);
            for (states, 0..) |*state, index| {
                dom_renderers[index] = domRendererFor(state);
            }
            try self.list.view.setDomRenderers(dom_renderers);
            try self.setModel(model);
            return self;
        }

        pub fn updateOptions(self: *Self, options: OptionsUpdate) !void {
            try self.list.updateOptions(.{
                .padding_bottom = options.padding_bottom,
                .horizontal_scrolling = options.horizontal_scrolling,
                .scroll_by_page = options.scroll_by_page,
                .smooth_scrolling = options.smooth_scrolling,
                .mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
                .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
            });
            if (options.multiple_selection_support) |value| {
                self.list.multiple_selection_support = value;
            }
        }

        pub fn deinit(self: *Self) void {
            if (self.model_listener) |listener| listener.dispose();
            self.model_listener = null;
            // ListView disposes live and pooled row templates, which cancels
            // their pending resolutions through our renderer callbacks.
            self.list.deinit();
            for (self.index_elements.items) |item| self.allocator.destroy(item);
            self.index_elements.deinit();
            // The list owns and disposes every template it created. Clean up
            // defensively if an error path left a wrapper unreferenced.
            for (self.templates.items) |template| {
                self.cancelRequest(template);
                if (template.state.renderer.dispose_template) |dispose| {
                    dispose(template.state.renderer.context, template.data);
                }
                self.allocator.destroy(template);
            }
            self.templates.deinit();
            self.allocator.free(self.renderers);
            self.allocator.destroy(self);
        }

        pub fn widget(self: *Self) *list_widget.ListWidget {
            return &self.list;
        }

        pub fn length(self: *const Self) usize {
            return self.list.count();
        }

        pub fn setModel(self: *Self, model: Model) !void {
            if (self.model_listener) |listener| listener.dispose();
            self.model_listener = null;
            for (self.templates.items) |template| self.cancelRequest(template);
            self.model = model;

            const model_length = model.length(model.context);
            try self.ensureIndexElements(model_length);
            const elements = try self.elementsForRange(0, model_length);
            defer self.allocator.free(elements);
            try self.list.splice(0, self.list.count(), elements);

            if (model.on_did_increment_length) |emitter| {
                self.model_listener = try emitter.listenDisposable(self, onDidIncrementLength);
            }
        }

        fn ensureIndexElements(self: *Self, count: usize) !void {
            while (self.index_elements.items.len < count) {
                const element = try self.allocator.create(IndexElement);
                element.* = .{ .index = self.index_elements.items.len };
                self.index_elements.append(element) catch |err| {
                    self.allocator.destroy(element);
                    return err;
                };
            }
        }

        fn elementsForRange(self: *Self, start: usize, end: usize) ![]list.Element {
            const elements = try self.allocator.alloc(list.Element, end - start);
            for (start..end) |index| {
                elements[index - start] = @ptrCast(self.index_elements.items[index]);
            }
            return elements;
        }

        fn onDidIncrementLength(new_length: usize, self: *Self) anyerror!void {
            const current = self.list.count();
            if (new_length <= current) return;
            try self.ensureIndexElements(new_length);
            const elements = try self.elementsForRange(current, new_length);
            defer self.allocator.free(elements);
            try self.list.splice(current, 0, elements);
        }

        fn domRendererFor(state: *RendererState) list.DomRenderer {
            return .{
                .context = @ptrCast(state),
                .template_id = state.renderer.template_id,
                .row_class = state.renderer.row_class,
                .render_template = renderTemplate,
                .render_element = renderElement,
                .dispose_template = disposeTemplate,
            };
        }

        fn renderTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
            const state: *RendererState = @ptrCast(@alignCast(context));
            const data = try state.renderer.render_template(state.renderer.context, container);
            const template = state.owner.allocator.create(Template) catch |err| {
                if (state.renderer.dispose_template) |dispose| {
                    dispose(state.renderer.context, data);
                }
                return err;
            };
            template.* = .{ .state = state, .data = data };
            state.owner.templates.append(template) catch |err| {
                state.owner.allocator.destroy(template);
                if (state.renderer.dispose_template) |dispose| {
                    dispose(state.renderer.context, data);
                }
                return err;
            };
            return @ptrCast(template);
        }

        fn renderElement(
            context: *anyopaque,
            _: list.Element,
            index: usize,
            raw_template: *anyopaque,
            details: ui.RowDetails,
        ) anyerror!void {
            const state: *RendererState = @ptrCast(@alignCast(context));
            const template: *Template = @ptrCast(@alignCast(raw_template));
            try state.owner.renderIndex(state, template, index, details);
        }

        fn disposeTemplate(context: *anyopaque, raw_template: *anyopaque) void {
            const state: *RendererState = @ptrCast(@alignCast(context));
            const template: *Template = @ptrCast(@alignCast(raw_template));
            state.owner.cancelRequest(template);
            if (std.mem.indexOfScalar(*Template, state.owner.templates.items, template)) |templates_index| {
                _ = state.owner.templates.swapRemove(templates_index);
            }
            if (state.renderer.dispose_template) |dispose| {
                dispose(state.renderer.context, template.data);
            }
            state.owner.allocator.destroy(template);
        }

        fn renderIndex(
            self: *Self,
            state: *RendererState,
            template: *Template,
            index: usize,
            details: ui.RowDetails,
        ) !void {
            self.cancelRequest(template);
            const model = self.model orelse return;

            if (model.is_resolved(model.context, index)) {
                return state.renderer.render_element(
                    state.renderer.context,
                    model.get(model.context, index),
                    index,
                    template.data,
                    details,
                );
            }

            var source = try cancellation.CancellationTokenSource.init(self.allocator);
            const token = source.token() catch |err| {
                source.deinit();
                return err;
            };
            const request = self.allocator.create(Request) catch |err| {
                source.deinit();
                return err;
            };
            request.* = .{
                .owner = self,
                .template = template,
                .index = index,
                .details = details,
                .source = source,
            };
            template.request = request;

            request.in_resolve = true;
            const started = model.resolve(
                model.context,
                index,
                token,
                .{ .context = @ptrCast(request), .complete = completeRequest },
            );
            request.in_resolve = false;
            if (started) |_| {} else |err| {
                if (template.request == request) template.request = null;
                request.source.deinit();
                self.allocator.destroy(request);
                return err;
            }

            try state.renderer.render_placeholder(state.renderer.context, index, template.data);

            if (request.pending) |result| {
                request.pending = null;
                self.finishRequest(request, result);
            }
        }

        fn completeRequest(context: *anyopaque, result: Result) void {
            const request: *Request = @ptrCast(@alignCast(context));
            if (request.cancelled or request.done) return;
            request.done = true;
            if (request.in_resolve) {
                request.pending = result;
                return;
            }
            request.owner.finishRequest(request, result);
        }

        fn finishRequest(self: *Self, request: *Request, result: Result) void {
            const template = request.template;
            if (template.request == request) template.request = null;
            const state = template.state;
            const index = request.index;
            const details = request.details;
            request.source.deinit();
            self.allocator.destroy(request);

            switch (result) {
                .element => |element| {
                    state.renderer.render_element(
                        state.renderer.context,
                        element,
                        index,
                        template.data,
                        details,
                    ) catch |err| {
                        std.log.err("listPaging renderElement: {s}", .{@errorName(err)});
                    };
                },
                .err => {},
            }
        }

        fn cancelRequest(self: *Self, template: *Template) void {
            const request = template.request orelse return;
            template.request = null;
            request.cancelled = true;
            request.source.cancel();
            request.source.deinit();
            self.allocator.destroy(request);
        }
    };
}
