// Static SVG adapter for the terminal equivalent of HTMLImageElement.decode().
// LunaSVG resolves text with installed system fonts. Never let a nested image
// reference open a local file outside the UI image loader.
#include <lunasvg.h>
#include <cmath>
#include <mutex>
#include <new>

extern "C" plutovg_surface_t* minecode_svg_external_image(const char*) {
    return nullptr;
}

// Matches SvgResult in decode.zig. The callback copies PNG chunks before the
// bitmap and all native allocations for this document leave scope.
enum SvgResult : int { ok, invalid, too_large, out_of_memory };

extern "C" SvgResult minecode_svg_render(const char* data, size_t length,
    size_t max_dimension, size_t max_pixels, lunasvg_write_func_t write, void* context) noexcept {
    try {
        // PlutoVG's shared font and glyph caches have no internal lock on
        // platforms without C11 threads. Serialize access across image workers.
        static std::mutex mutex;
        std::lock_guard<std::mutex> lock(mutex);
        auto document = lunasvg::Document::loadFromData(data, length);
        if (!document) return invalid;
        const double width = std::ceil(document->width());
        const double height = std::ceil(document->height());
        if (!(width > 0 && height > 0)) return invalid;
        if (width > max_dimension || height > max_dimension || width * height > max_pixels)
            return too_large;
        auto bitmap = document->renderToBitmap(static_cast<int>(width), static_cast<int>(height));
        if (bitmap.isNull()) return out_of_memory;
        return bitmap.writeToPng(write, context) ? ok : invalid;
    } catch (const std::bad_alloc&) {
        return out_of_memory;
    } catch (...) {
        return invalid;
    }
}
