#ifndef FB_PREVIEW_FILL_GEOMETRY_H
#define FB_PREVIEW_FILL_GEOMETRY_H
#include <math.h>

typedef struct {
    double scale, tx, ty;
    int apply;
} FBPreviewFill;

/* Zoom-aware aspect fill. The engine draws the preview aspect-FIT and applies the panel's zoom/pan to that:
 * output = fit * zoom (+ pan). Filling only when the output was exactly the centred fit (zoom 1.00) made the
 * view jump: 0.99 -> letterboxed, 1.00 -> filled (~1.6x bigger), 1.01 -> letterboxed again, so "zoom in" looked
 * like zoom out and vice versa. Instead the fill factor is applied at EVERY zoom, about the destination centre:
 * the filled view is the new 1x and each zoom step scales smoothly from it (pan offsets scale with it).
 * The factor depends only on the aspect of the output (zoom changes size, not aspect), so it is constant across
 * zoom steps: s = fill/fit = max(a/D, D/a), a = w/h of the output, D = dw/dh of the destination.
 * Same-aspect output (nothing to fill), invalid extents and extreme factors pass through unchanged. */
static inline FBPreviewFill fb_preview_fill(double x, double y, double w,
                                           double h, double dw, double dh) {
    FBPreviewFill r = {1.0, 0.0, 0.0, 0};
    if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) ||
        !isfinite(dw) || !isfinite(dh) || w < 2 || h < 2 || dw < 2 || dh < 2)
        return r;
    const double a = w / h, d = dw / dh;
    const double s = fmax(a / d, d / a);
    if (!isfinite(s) || s <= 1.01 || s > 2.0)
        return r;
    r.scale = s;
    r.tx = dw * 0.5 * (1.0 - s);
    r.ty = dh * 0.5 * (1.0 - s);
    r.apply = 1;
    return r;
}
#endif
