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
/* Preview destination size (live preview frames), published by FemBabePreviewFill: dw << 32 | dh. */
#define FB_DST_NOTIFY "com.apple.avfcache.fbdst"

typedef struct { double u0, v0, u1, v1; } FBViewRect;

/* Compose: r is a region of a frame that itself shows region outer of the original (all fractions, CI coords). */
static inline FBViewRect fb_view_compose(FBViewRect outer, FBViewRect r) {
    double w = outer.u1 - outer.u0, h = outer.v1 - outer.v0;
    FBViewRect o = { outer.u0 + r.u0 * w, outer.v0 + r.v0 * h, outer.u0 + r.u1 * w, outer.v0 + r.v1 * h };
    return o;
}

/* Map a region of the DISPLAYED (rotated) frame back to the unrotated source frame. rotation is clockwise degrees
 * (0/90/180/270; the engine's "rotate clockwise" = 90, measured with a chart). CI coordinates (v up) both sides. */
static inline FBViewRect fb_region_from_display(FBViewRect d, int rotation) {
    double cu[2] = { d.u0, d.u1 }, cv[2] = { d.v0, d.v1 }, su[4], sv[4];
    for (int i = 0; i < 4; i++) {
        double U = cu[i & 1], V = cv[i >> 1];
        switch (((rotation % 360) + 360) % 360) {
            case 90:  su[i] = 1 - V; sv[i] = U;     break;
            case 180: su[i] = 1 - U; sv[i] = 1 - V; break;
            case 270: su[i] = V;     sv[i] = 1 - U; break;
            default:  su[i] = U;     sv[i] = V;     break;
        }
    }
    FBViewRect r = { su[0], sv[0], su[0], sv[0] };
    for (int i = 1; i < 4; i++) {
        r.u0 = fmin(r.u0, su[i]); r.u1 = fmax(r.u1, su[i]);
        r.v0 = fmin(r.v0, sv[i]); r.v1 = fmax(r.v1, sv[i]);
    }
    return r;
}

/* Region of the source shown at panel zoom z (>= 1) and pan (px, py in -1..1). Positive pan moves the picture
 * right/up (the region moves left/down), the direction the camera daemon's own pan used. Pan +-1 reaches the edge. */
static inline FBViewRect fb_prezoom_region(double z, double px, double py) {
    FBViewRect r = { 0, 0, 1, 1 };
    if (!(z > 1.0) || !isfinite(z)) return r;
    double w = 1.0 / z, cx = 0.5 - fmax(-1, fmin(1, px)) * (1 - w) * 0.5, cy = 0.5 - fmax(-1, fmin(1, py)) * (1 - w) * 0.5;
    r.u0 = cx - w * 0.5; r.u1 = cx + w * 0.5; r.v0 = cy - w * 0.5; r.v1 = cy + w * 0.5;
    return r;
}

/* Camera "fill zoom" for a frame whose displayed shape (after rotation) is frameAspect (w/h) in a destination of
 * dstAspect: the zoom at which the letterboxed picture just covers the destination. 1 when PreviewFill already
 * fills it (factor <= 2, PreviewFill's own rule) or when it cannot be known. */
static inline double fb_fill_zoom(double frameAspect, double dstAspect) {
    if (!(frameAspect > 0) || !(dstAspect > 0)) return 1;
    double s = fmax(frameAspect / dstAspect, dstAspect / frameAspect);
    return (isfinite(s) && s > 2.0) ? s : 1;
}

/* Region of the displayed frame drawn into a pre-zoomed frame at panel zoom z when the camera itself still zooms by
 * cameraZoom (the fill zoom, so the picture covers the screen like before; 1 = no camera zoom). The camera shows the
 * centre 1/cameraZoom of the frame, so the region is s/z wide and tall (s = cameraZoom) and its visible centre part
 * (1/z wide) is panned across the whole picture; the region may overhang the picture edges outside that visible
 * part. Pan as fb_prezoom_region (screen space, +-1 reaches the edge). */
static inline FBViewRect fb_prezoom_window(double z, double px, double py, double cameraZoom, int wide) {
    if (!(cameraZoom > 1)) return fb_prezoom_region(z, px, py);
    FBViewRect r = { 0, 0, 1, 1 };
    if (!(z > cameraZoom) || !isfinite(z)) return r;
    /* wide: the picture is wider than the screen, so the camera trims the sides (only the centre 1/z of the width
     * shows) and the whole height of the region shows; otherwise top/bottom are trimmed. */
    double w = cameraZoom / z, vis = 1.0 / z;
    double cx = 0.5 - fmax(-1, fmin(1, px)) * (1 - (wide ? vis : w)) * 0.5;
    double cy = 0.5 - fmax(-1, fmin(1, py)) * (1 - (wide ? w : vis)) * 0.5;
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
