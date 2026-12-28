#include <assert.h>
#include <stdio.h>
#include "../../v4-onekey/fb_view_rect.h"
static int near(double a, double b) { return fabs(a - b) < 0.002; }
int main(void) {
    FBViewRect r, q;
    /* 1x: whole 3:4 source drawn exactly into a 3:4 destination -> whole source visible, no zoom crop */
    assert(fb_view_visible(0, 0, 1128, 1504, 1128, 1504, 0, &r));
    assert(near(r.u0, 0) && near(r.u1, 1) && near(r.v0, 0) && near(r.v1, 1));
    double x, y, w, h;
    assert(!fb_view_photo_crop(r, 3024, 4032, 0.75, &x, &y, &w, &h));
    /* 2x centred: source drawn twice as big around the centre -> middle half visible, crop = middle half */
    assert(fb_view_visible(-564, -752, 2256, 3008, 1128, 1504, 0, &r));
    assert(near(r.u0, 0.25) && near(r.u1, 0.75) && near(r.v0, 0.25) && near(r.v1, 0.75));
    assert(fb_view_photo_crop(r, 3024, 4032, 0.75, &x, &y, &w, &h));
    assert(fabs(x - 756) <= 1 && fabs(y - 1008) <= 1 && fabs(w - 1512) <= 2 && fabs(h - 2016) <= 2);
    /* pack/unpack round trip */
    assert(fb_view_unpack(fb_view_pack(r), &q));
    assert(near(q.u0, r.u0) && near(q.v0, r.v0) && near(q.u1, r.u1) && near(q.v1, r.v1));
    /* panned right: source moved left on screen -> visible region shifts right; mirrored flips it back */
    assert(fb_view_visible(-900, -752, 2256, 3008, 1128, 1504, 0, &r));
    assert(r.u0 > 0.25 && r.u1 > 0.75);
    assert(fb_view_visible(-900, -752, 2256, 3008, 1128, 1504, 1, &q));
    assert(near(q.u0, 1 - r.u1) && near(q.u1, 1 - r.u0));
    /* tall native preview (828x1792) of a 3:4 source with fill at 1x: visible region narrower than the image but
       the 3:4 photo crop inside it is smaller than the whole image -> counts as zoom only beyond the 2% margin */
    assert(fb_view_visible(-250, 0, 1328, 1792, 828, 1792, 0, &r));
    /* zoomed out (picture smaller than screen): whole image visible -> normal path */
    assert(fb_view_visible(100, 200, 600, 800, 828, 1792, 0, &r));
    assert(!fb_view_photo_crop(r, 3024, 4032, 0.75, &x, &y, &w, &h));
    /* invalid input */
    assert(!fb_view_visible(NAN, 0, 10, 10, 10, 10, 0, &r));
    assert(!fb_view_unpack(0, &r) && !fb_view_unpack(1, &r));
    /* crop-first region: zoom 2 centred -> middle half; pan right moves the region left, clamped at the edge */
    FBViewRect z = fb_prezoom_region(2, 0, 0);
    assert(near(z.u0, 0.25) && near(z.u1, 0.75) && near(z.v0, 0.25) && near(z.v1, 0.75));
    z = fb_prezoom_region(2, 1, 0);   assert(near(z.u0, 0) && near(z.u1, 0.5));
    z = fb_prezoom_region(2, -5, 0);  assert(near(z.u0, 0.5) && near(z.u1, 1));
    z = fb_prezoom_region(1, 0.3, 0.3); assert(near(z.u0, 0) && near(z.u1, 1));
    FBViewRect inner = { 0.25, 0.25, 0.75, 0.75 };
    FBViewRect c = fb_view_compose(fb_prezoom_region(2, 0, 0), inner);
    assert(near(c.u0, 0.375) && near(c.u1, 0.625) && near(c.v0, 0.375) && near(c.v1, 0.625));
    /* rotation: displayed region back to the source. Measured: rotate clockwise = 90; displayed left = source
       bottom (top-down), displayed bottom = source right. A region at the displayed left edge (U 0..0.25) is at the
       source's bottom (CI v 0..0.25 = bottom); at the displayed bottom (V 0..0.25) it is the source's right. */
    FBViewRect left = { 0, 0, 0.25, 1 }, bottom = { 0, 0, 1, 0.25 };
    FBViewRect m = fb_region_from_display(left, 90);
    assert(near(m.u0, 0) && near(m.u1, 1) && near(m.v0, 0) && near(m.v1, 0.25));
    m = fb_region_from_display(bottom, 90);
    assert(near(m.u0, 0.75) && near(m.u1, 1) && near(m.v0, 0) && near(m.v1, 1));
    m = fb_region_from_display(left, 180);  assert(near(m.u0, 0.75) && near(m.u1, 1));
    m = fb_region_from_display(left, 270);  assert(near(m.v0, 0.75) && near(m.v1, 1));
    m = fb_region_from_display(left, 0);    assert(near(m.u0, 0) && near(m.u1, 0.25));
    /* a centred zoom region is the same centred region for every rotation */
    for (int r = 0; r < 360; r += 90) { m = fb_region_from_display(fb_prezoom_region(2, 0, 0), r); assert(near(m.u0, 0.25) && near(m.u1, 0.75) && near(m.v0, 0.25) && near(m.v1, 0.75)); }
    /* measured screenshot: rotation 90, pan +x/+y moved the view centre to source x>centre, y(top-down)>centre */
    m = fb_region_from_display(fb_prezoom_region(3.68, 0.18, 0.18), 90);
    assert((m.u0 + m.u1) / 2 > 0.5 && (m.v0 + m.v1) / 2 < 0.5);
    /* split zoom: rotated 4:3 frame (displayed 1660x1246) on an 828x1792 screen -> fill zoom ~2.886 */
    double s = fb_fill_zoom(1660.0 / 1246.0, 828.0 / 1792.0);
    assert(s > 2.8 && s < 2.95);
    assert(fb_fill_zoom(1246.0 / 1660.0, 828.0 / 1792.0) == 1);        /* unrotated: PreviewFill fills it */
    FBViewRect pw = fb_prezoom_window(2.0, 0, 0, s, 1);                     /* below the fill zoom: camera only */
    assert(near(pw.u0, 0) && near(pw.u1, 1));
    pw = fb_prezoom_window(2 * s, 0, 0, s, 1);                              /* twice the fill zoom: half region */
    assert(near(pw.u1 - pw.u0, 0.5) && near(pw.v1 - pw.v0, 0.5) && near(pw.u0, 0.25));
    pw = fb_prezoom_window(2 * s, 1, 0, s, 1);                              /* full pan: visible part reaches the left edge */
    assert(near((pw.u0 + pw.u1) / 2 - 0.5 / (2 * s), 0));
    /* ---- rotated zoomed shutter crop (the gallery rotate+zoom fix) ----
       The shutter is served the unrotated full-res source; the published region is
       fb_region_from_display(fb_prezoom_region(z,px,py), rot) in that source's axes, and the crop is cut at 1/aspect
       because the camera turns the cut a quarter turn (w/h swap) so it ends photo-shaped. Source 3024x4032 (3:4),
       output photo aspect 0.75 (3:4). */
    double A = 0.75, invA = 1.0 / A;
    /* rotation 0, 2x centred: unchanged from the original 2x case -> middle-half crop at aspect A */
    r = fb_region_from_display(fb_prezoom_region(2, 0, 0), 0);
    assert(fb_view_photo_crop(r, 3024, 4032, A, &x, &y, &w, &h));
    assert(fabs(w - 1512) <= 2 && fabs(h - 2016) <= 2);
    /* rotation 90, 2x centred: region still the middle half; cut at 1/aspect so after the quarter turn it is 3:4.
       The crop is the tallest-or-widest 1/A (=4:3) rect inside the middle-half region of a 3:4 source. */
    r = fb_region_from_display(fb_prezoom_region(2, 0, 0), 90);
    assert(near(r.u0, 0.25) && near(r.u1, 0.75) && near(r.v0, 0.25) && near(r.v1, 0.75));
    assert(fb_view_photo_crop(r, 3024, 4032, invA, &x, &y, &w, &h));
    /* region is 1512x2016 px; a 4:3 rect inside it is limited by width: w=1512, h=1512/invA=1134, centred */
    assert(fabs(w - 1512) <= 2 && fabs(h - 1134) <= 2);
    assert(fabs((x + w / 2) - 1512) <= 2 && fabs((y + h / 2) - 2016) <= 2);
    /* 90 and 270 give the same centred crop shape */
    { double x2, y2, w2, h2; r = fb_region_from_display(fb_prezoom_region(2, 0, 0), 270);
      assert(fb_view_photo_crop(r, 3024, 4032, invA, &x2, &y2, &w2, &h2));
      assert(fabs(w2 - w) <= 2 && fabs(h2 - h) <= 2); }
    /* rotation 90, 1x (no zoom): region is the whole source -> no real zoom -> NULL (keeps the served-whole path) */
    r = fb_region_from_display(fb_prezoom_region(1, 0, 0), 90);
    assert(!fb_view_photo_crop(r, 3024, 4032, invA, &x, &y, &w, &h));
    /* rotation 90, zoomed + panned: crop stays inside the source and is a real zoom (not the whole frame) */
    r = fb_region_from_display(fb_prezoom_region(3.0, 0.4, -0.2), 90);
    assert(fb_view_photo_crop(r, 3024, 4032, invA, &x, &y, &w, &h));
    assert(x >= -0.5 && y >= -0.5 && x + w <= 3024 + 0.5 && y + h <= 4032 + 0.5);
    assert(w < 3024 * 0.98 || h < 4032 / invA * 0.98);
    /* ---- full rotated LETTERBOX pipeline (the real failing case) ----
       Portrait 3024x4032 photo rotated 90 -> displayed landscape 4:3 (1.333) on an 828x1792 screen (0.462):
       letterboxed, fill zoom s ~2.886, wide. Panel zoom z = 2s (sharp-crop regime), centred.
       1) baked window (display) = fb_prezoom_window(z,0,0,s,1); mapped to source = what the frame's pixels hold.
       2) the camera draws that frame with its own fill zoom s: it shows the centre 1/s of the width and the whole
          height -> measured visible region (display axes) = [0.5-1/(2s), 0, 0.5+1/(2s), 1].
       3) shutter: map the measured region back to source axes, compose with the baked window.
       Net visible must be 1/z wide and s/z tall in DISPLAY axes - the same as the analytic model. */
    {
        double s2 = fb_fill_zoom(4032.0 / 3024.0, 828.0 / 1792.0), z2 = 2 * s2;
        FBViewRect winD = fb_prezoom_window(z2, 0, 0, s2, 1);
        FBViewRect winS = fb_region_from_display(winD, 90);
        FBViewRect fvD = { 0.5 - 0.5 / s2, 0, 0.5 + 0.5 / s2, 1 };
        FBViewRect net = fb_view_compose(winS, fb_region_from_display(fvD, 90));
        /* display width = source v extent; display height = source u extent (90 degrees) */
        assert(near(net.v1 - net.v0, 1 / z2));
        assert(near(net.u1 - net.u0, s2 / z2));
        assert(near((net.u0 + net.u1) / 2, 0.5) && near((net.v0 + net.v1) / 2, 0.5));
        /* compose commutes with the rotation map (do it in display axes, then map): same region */
        FBViewRect netD = fb_region_from_display(fb_view_compose(winD, fvD), 90);
        assert(near(netD.u0, net.u0) && near(netD.u1, net.u1) && near(netD.v0, net.v0) && near(netD.v1, net.v1));
        /* the photo crop: native source pixels, cut at 1/aspect, real zoom, inside the source */
        double cx, cy, cw, ch;
        assert(fb_view_photo_crop(net, 3024, 4032, 1 / 0.75, &cx, &cy, &cw, &ch));
        assert(fabs(cw / ch - 1 / 0.75) < 0.01);                 /* photo-shaped after the quarter turn */
        assert(cw <= (net.u1 - net.u0) * 3024 + 1 && ch <= (net.v1 - net.v0) * 4032 + 1);   /* inside the visible part */
        assert(fabs(ch - (net.v1 - net.v0) * 4032) <= 2);          /* uses the whole visible width on screen */
        /* below the fill zoom (no pre-zoom; the engine zooms): the measured region alone gives the view.
           1.5x: the visible strip (2/3 of the width) is still wider than a portrait photo of the picture, so the
           photo is unchanged -> not a real zoom (normal path, same picture). */
        double z3 = 1.5;
        FBViewRect fvB = { 0.5 - 0.5 / z3, 0, 0.5 + 0.5 / z3, 1 };   /* wide: 1/z of the width, full height */
        FBViewRect netB = fb_region_from_display(fvB, 90);
        assert(near(netB.v1 - netB.v0, 1 / z3) && near(netB.u1 - netB.u0, 1));
        assert(!fb_view_photo_crop(netB, 3024, 4032, 1 / 0.75, &cx, &cy, &cw, &ch));
        /* 2.5x: the visible strip is narrower than the photo -> real zoom, cut to the visible width */
        double z4 = 2.5;
        FBViewRect fvC = { 0.5 - 0.5 / z4, 0, 0.5 + 0.5 / z4, 1 };
        FBViewRect netC = fb_region_from_display(fvC, 90);
        assert(fb_view_photo_crop(netC, 3024, 4032, 1 / 0.75, &cx, &cy, &cw, &ch));
        assert(fabs(ch - 4032 / z4) <= 2 && fabs(cw / ch - 1 / 0.75) < 0.01);
    }
    /* rotation 0: the map is the identity, so the shutter path is exactly the original */
    { FBViewRect a = { 0.1, 0.2, 0.7, 0.9 }, b = fb_region_from_display(a, 0);
      assert(b.u0 == a.u0 && b.v0 == a.v0 && b.u1 == a.u1 && b.v1 == a.v1); }
    puts("PASS: view rect visible region, photo crop, pack/unpack, pan, mirror, zoom-out fallback, crop-first region, compose, rotation, split zoom, rotated zoomed crop, rotated letterbox pipeline.");
    return 0;
}
