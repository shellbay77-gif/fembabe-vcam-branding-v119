#include <assert.h>
#include <stdio.h>
#include "../../v4-onekey/preview_fill_geometry.h"

static double scaleOf(double x, double y, double w, double h, double dw, double dh) {
    FBPreviewFill p = fb_preview_fill(x,y,w,h,dw,dh);
    return p.apply ? p.scale : 1.0;
}
/* Centred output at zoom z of a fit (fw x fh) inside dw x dh. */
static void centred(double fw, double fh, double dw, double dh, double z, double r[4]) {
    r[2]=fw*z; r[3]=fh*z; r[0]=(dw-r[2])*0.5; r[1]=(dh-r[3])*0.5;
}
static void check_cover_at_one(double fw, double fh, double dw, double dh) {
    double r[4]; centred(fw,fh,dw,dh,1.0,r);
    FBPreviewFill p = fb_preview_fill(r[0],r[1],r[2],r[3],dw,dh);
    assert(p.apply);
    double left=r[0]*p.scale+p.tx, bottom=r[1]*p.scale+p.ty;
    double right=(r[0]+r[2])*p.scale+p.tx, top=(r[1]+r[3])*p.scale+p.ty;
    assert(left <= 0.00001 && bottom <= 0.00001);
    assert(right >= dw-0.00001 && top >= dh-0.00001);
    assert(fabs((left+right)*0.5-dw*0.5)<0.00001);
    assert(fabs((bottom+top)*0.5-dh*0.5)<0.00001);
}
/* Visible size must grow monotonically with zoom: no jump at 1.00 (the old bug). */
static void check_monotonic(double fw, double fh, double dw, double dh) {
    double prev = 0;
    for (int i = 10; i <= 500; i++) {
        double z = i / 100.0, r[4]; centred(fw,fh,dw,dh,z,r);
        double shown = r[2] * scaleOf(r[0],r[1],r[2],r[3],dw,dh);
        assert(shown > prev);
        if (i > 10) assert(shown / prev < 1.12);   /* one 0.01 step never jumps */
        prev = shown;
    }
}
int main(void) {
    /* Live values from the phone: 480x640 gallery frame fitted into an 828x1792 preview. */
    check_cover_at_one(828,1104,828,1792);
    check_monotonic(828,1104,828,1792);
    /* 9:16 picture fitted into the app's upright 3:4 frame; landscape and square fixtures. */
    check_cover_at_one(310.5,552,414,552);
    check_cover_at_one(2268,4032,3024,4032);
    check_cover_at_one(400,225,400,400);
    check_monotonic(310.5,552,414,552);
    /* Same factor at every zoom (zoom changes size, not aspect). */
    double a=scaleOf(62,426,704,940,828,1792), b=scaleOf(0,344,828,1104,828,1792), c=scaleOf(-41,312,910,1214,828,1792);
    assert(fabs(a-b)<0.01 && fabs(b-c)<0.01);
    /* Same aspect as the destination, invalid and extreme inputs pass through. */
    assert(!fb_preview_fill(0,0,414,552,414,552).apply);
    assert(!fb_preview_fill(0,0,720,1280,720,1284).apply);
    assert(!fb_preview_fill(NAN,0,310.5,552,414,552).apply);
    assert(!fb_preview_fill(0,0,0,552,414,552).apply);
    assert(!fb_preview_fill(157,0,100,552,414,552).apply);
    puts("PASS: fill factor constant across zoom, centred cover at 1x, no jump between zoom steps.");
    return 0;
}
