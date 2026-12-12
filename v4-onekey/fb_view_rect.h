#ifndef FB_VIEW_RECT_H
#define FB_VIEW_RECT_H
/* Visible source region of the live preview, shared from the camera daemon (FemBabePreviewFill) to SpringBoard
 * (FemBabeOneKey shutter) through one notify state value, so a zoomed/panned shutter photo can be cut from the
 * full-resolution original with exactly the preview's framing.
 *
 * Coordinates are fractions of the SOURCE image (the frame the preview draws), Core Image convention: origin at the
 * bottom-left, u to the right, v up. Packed as four 16-bit fixed-point fractions (0..65535); 0 means "none". */
#include <math.h>
#include <stdint.h>

#define FB_VIEW_NOTIFY "com.apple.avfcache.fbview"
/* Freshness: uptime (0.1 s units) of the last live preview frame that published, refreshed about once a second.
 * The shutter only uses the region if this is under FB_VIEW_MAX_AGE (stale region from another app/session -> no). */
#define FB_VIEW_STAMP_NOTIFY "com.apple.avfcache.fbviewt"
#define FB_VIEW_MAX_AGE 20
/* Still-photo pre-zoom: SpringBoard draws the zoomed/panned region of the full-resolution photo into the normal
 * preview frame and publishes the uptime stamp (0.1 s) of the last pre-zoomed frame here; while it is fresh the
 * camera daemon treats the panel transform as zoom 1 / pan 0 so the frame is not zoomed a second time. 0 = off. */
#define FB_PREZOOM_NOTIFY "com.apple.avfcache.fbprezoom"
#define FB_PREZOOM_MAX_AGE 10

typedef struct { double u0, v0, u1, v1; } FBViewRect;

/* Compose: r is a region of a frame that itself shows region outer of the original (all fractions, CI coords). */
static inline FBViewRect fb_view_compose(FBViewRect outer, FBViewRect r) {
    double w = outer.u1 - outer.u0, h = outer.v1 - outer.v0;
    FBViewRect o = { outer.u0 + r.u0 * w, outer.v0 + r.v0 * h, outer.u0 + r.u1 * w, outer.v0 + r.v1 * h };
    return o;
}

/* Region of the original shown at panel zoom z (> 1) and pan (px, py in -1..1; positive pan moves the picture
 * right/up, so the region moves left/down - the same direction the camera daemon's own pan used). */
static inline FBViewRect fb_prezoom_region(double z, double px, double py) {
    FBViewRect r = { 0, 0, 1, 1 };
    if (!(z > 1.0) || !isfinite(z)) return r;
    double w = 1.0 / z, cx = 0.5 - fmax(-1, fmin(1, px)) * (1 - w) * 0.5, cy = 0.5 - fmax(-1, fmin(1, py)) * (1 - w) * 0.5;
    r.u0 = cx - w * 0.5; r.u1 = cx + w * 0.5; r.v0 = cy - w * 0.5; r.v1 = cy + w * 0.5;
    return r;
}


static inline uint16_t fb_view_q(double f) {
    if (!(f > 0)) return 0;
    if (f >= 1) return 65535;
    return (uint16_t)lround(f * 65535.0);
}

static inline uint64_t fb_view_pack(FBViewRect r) {
    uint64_t v = ((uint64_t)fb_view_q(r.u0) << 48) | ((uint64_t)fb_view_q(r.v0) << 32) |
                 ((uint64_t)fb_view_q(r.u1) << 16) | (uint64_t)fb_view_q(r.v1);
    return v ? v : 1;   /* never 0 for a real rect */
}

static inline int fb_view_unpack(uint64_t v, FBViewRect *r) {
    if (v <= 1) return 0;
    r->u0 = ((v >> 48) & 0xffff) / 65535.0; r->v0 = ((v >> 32) & 0xffff) / 65535.0;
    r->u1 = ((v >> 16) & 0xffff) / 65535.0; r->v1 = (v & 0xffff) / 65535.0;
    return r->u1 > r->u0 && r->v1 > r->v0;
}

/* Source region visible in a dw x dh destination when the whole source is drawn into the rect (fx,fy,fw,fh)
 * (Core Image coordinates). mirrored: the source is drawn flipped left-right. Returns 0 if nothing sensible. */
static inline int fb_view_visible(double fx, double fy, double fw, double fh, double dw, double dh,
                                  int mirrored, FBViewRect *r) {
    if (!isfinite(fx) || !isfinite(fy) || !isfinite(fw) || !isfinite(fh) || fw < 2 || fh < 2 || dw < 2 || dh < 2)
        return 0;
    double u0 = (0 - fx) / fw, u1 = (dw - fx) / fw, v0 = (0 - fy) / fh, v1 = (dh - fy) / fh;
    u0 = fmax(u0, 0); v0 = fmax(v0, 0); u1 = fmin(u1, 1); v1 = fmin(v1, 1);
    if (!(u1 > u0) || !(v1 > v0)) return 0;
    if (mirrored) { double t = 1 - u1; u1 = 1 - u0; u0 = t; }
    r->u0 = u0; r->v0 = v0; r->u1 = u1; r->v1 = v1;
    return 1;
}

/* Photo crop in a W x H full-resolution source for a visible region r and photo aspect (width/height): the largest
 * photo-shaped rect centred on the visible region and inside it. Returns 0 (use the normal path) when it would not
 * be a real zoom (covers >= 98% of the width and height a plain centred photo crop would) or would leave the
 * image. Output in pixels, Core Image coordinates (origin bottom-left). */
static inline int fb_view_photo_crop(FBViewRect r, double W, double H, double aspect,
                                     double *x, double *y, double *w, double *h) {
    if (!(W >= 2 && H >= 2 && aspect > 0)) return 0;
    double rx0 = r.u0 * W, rx1 = r.u1 * W, ry0 = r.v0 * H, ry1 = r.v1 * H;
    double rw = rx1 - rx0, rh = ry1 - ry0;
    if (rw < 16 || rh < 16) return 0;
    double cw = rw, ch = rw / aspect;
    if (ch > rh) { ch = rh; cw = rh * aspect; }
    double cx = (rx0 + rx1) * 0.5, cy = (ry0 + ry1) * 0.5;
    double x0 = cx - cw * 0.5, y0 = cy - ch * 0.5;
    if (x0 < -0.5 || y0 < -0.5 || x0 + cw > W + 0.5 || y0 + ch > H + 0.5) return 0;
    /* what the unzoomed shutter would use: the largest centred photo-shaped rect of the whole image */
    double fw = W, fh = W / aspect;
    if (fh > H) { fh = H; fw = H * aspect; }
    if (cw >= fw * 0.98 && ch >= fh * 0.98) return 0;
    x0 = fmin(fmax(x0, 0), W - cw);
    y0 = fmin(fmax(y0, 0), H - ch);
    *x = floor(x0); *y = floor(y0); *w = floor(cw / 2) * 2; *h = floor(ch / 2) * 2;
    return *w >= 16 && *h >= 16;
}
#endif
