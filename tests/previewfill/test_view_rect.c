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
    /* still pre-zoom: zoom 2 centred -> middle half; pan right moves the region left, clamped at the edge */
    FBViewRect z = fb_prezoom_region(2, 0, 0);
    assert(near(z.u0, 0.25) && near(z.u1, 0.75) && near(z.v0, 0.25) && near(z.v1, 0.75));
    z = fb_prezoom_region(2, 1, 0);
    assert(near(z.u0, 0) && near(z.u1, 0.5));
    z = fb_prezoom_region(2, -5, 0);
    assert(near(z.u0, 0.5) && near(z.u1, 1));
    z = fb_prezoom_region(1, 0.3, 0.3);
    assert(near(z.u0, 0) && near(z.u1, 1));
    /* compose: the middle half of a frame that shows the middle half of the original = the middle quarter */
    FBViewRect inner = { 0.25, 0.25, 0.75, 0.75 };
    FBViewRect c = fb_view_compose(fb_prezoom_region(2, 0, 0), inner);
    assert(near(c.u0, 0.375) && near(c.u1, 0.625) && near(c.v0, 0.375) && near(c.v1, 0.625));
    puts("PASS: view rect visible region, photo crop, pack/unpack, pan, mirror, zoom-out fallback, pre-zoom region, compose.");
    return 0;
}
