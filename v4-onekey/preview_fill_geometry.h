#ifndef FB_PREVIEW_FILL_GEOMETRY_H
#define FB_PREVIEW_FILL_GEOMETRY_H
#include <math.h>

typedef struct {
    double scale, tx, ty;
    int apply;
} FBPreviewFill;

/* Only correct centered, contained aspect-fit output. Deliberate pan/zoom,
 * already-covering images, invalid extents and excessive enlargement pass
 * through. The existing renderer performs the single rasterization. */
static inline FBPreviewFill fb_preview_fill(double x, double y, double w,
                                           double h, double dw, double dh) {
    FBPreviewFill r = {1.0, 0.0, 0.0, 0};
    if (!isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) ||
        !isfinite(dw) || !isfinite(dh) || w < 2 || h < 2 || dw < 2 || dh < 2)
        return r;
    const double eps = fmax(2.0, fmax(dw, dh) * 0.002);
    if (x <= eps && y <= eps && x + w >= dw - eps && y + h >= dh - eps)
        return r;
    if (x < -eps || y < -eps || x + w > dw + eps || y + h > dh + eps)
        return r;
    if (fabs((x + w * 0.5) - dw * 0.5) > eps ||
        fabs((y + h * 0.5) - dh * 0.5) > eps)
        return r;
    /* One fitted dimension should already touch the output boundary. */
    if (fabs(w - dw) > eps && fabs(h - dh) > eps)
        return r;
    const double s = fmax(dw / w, dh / h);
    if (!isfinite(s) || s <= 1.002 || s > 2.0)
        return r;
    r.scale = s;
    r.tx = dw * 0.5 - (x + w * 0.5) * s;
    r.ty = dh * 0.5 - (y + h * 0.5) * s;
    r.apply = 1;
    return r;
}
#endif
