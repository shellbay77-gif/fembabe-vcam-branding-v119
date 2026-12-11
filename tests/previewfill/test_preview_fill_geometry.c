#include <assert.h>
#include <stdio.h>
#include "../../v4-onekey/preview_fill_geometry.h"

static void check_cover(double x, double y, double w, double h,
                        double dw, double dh) {
    FBPreviewFill p = fb_preview_fill(x,y,w,h,dw,dh);
    assert(p.apply);
    double left=x*p.scale+p.tx, bottom=y*p.scale+p.ty;
    double right=(x+w)*p.scale+p.tx, top=(y+h)*p.scale+p.ty;
    assert(left <= 0.00001 && bottom <= 0.00001);
    assert(right >= dw-0.00001 && top >= dh-0.00001);
    assert(fabs((left+right)*0.5-dw*0.5)<0.00001);
    assert(fabs((bottom+top)*0.5-dh*0.5)<0.00001);
}
int main(void) {
    /* 9:16 picture fitted into the app's upright 3:4 frame. */
    check_cover(51.75,0,310.5,552,414,552);
    check_cover(378,0,2268,4032,3024,4032);
    /* Landscape and square destination fixtures. */
    check_cover(0,87.5,400,225,400,400);
    check_cover(0,0.0,720,1280,720,1280.0+4.0);
    assert(!fb_preview_fill(0,0,414,552,414,552).apply);
    assert(!fb_preview_fill(-20,-20,454,592,414,552).apply);
    assert(!fb_preview_fill(30,0,310.5,552,414,552).apply);
    assert(!fb_preview_fill(60,60,294,432,414,552).apply);
    assert(!fb_preview_fill(NAN,0,310.5,552,414,552).apply);
    assert(!fb_preview_fill(0,0,0,552,414,552).apply);
    assert(!fb_preview_fill(157,0,100,552,414,552).apply);
    puts("PASS: centered fill covers the target; filled/panned/invalid/extreme inputs pass through.");
    return 0;
}
