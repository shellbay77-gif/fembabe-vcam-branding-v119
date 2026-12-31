#include "FBStillVisit.h"
#include "fb_view_rect.h"
#include <assert.h>
#include <stdio.h>
int main(void){
 FBFraming video={1,0,0,0,0,200,true}, photo={2.5,.2,-.3,90,1,0x8001000000000001ull,true};
 FBSwap s={video,2,1100};
 assert(fbUsePrior(&s,0,110)); // early independent settings
 assert(fbUsePrior(&s,1,150)); // last video frame
 assert(!fbUsePrior(&s,2,200));
 fbPublished(&s,2,2,photo);
 assert(!fbUsePrior(&s,0,201) && s.last.angle==90 && s.last.z==2.5);
 s.target=3;
 assert(fbUsePrior(&s,2,300) && s.last.packed==photo.packed);
 s.target=4;
 fbPublished(&s,3,4,video);
 assert(s.target==4 && s.last.angle==90);
 assert(!fbUsePrior(&s,0,1100));
 fbPublished(&s,4,4,video);
 assert(!s.target && s.last.angle==0);
 puts("PASS early settings, trailing video, zoomed photo, reverse switch, late completion, timeout");
 for(int r=0;r<360;r+=90)for(int zoom=1;zoom<=5;zoom++){
  FBStillState photo={.visit=1},a={1,zoom,.15,-.23,r,true};
  assert(fbStillChoose(&photo,1,&a));
  FBStillState incoming={2,1,0,0,(r+90)%360,true};
  FBStillState old=incoming;
  assert(fbStillChoose(&photo,2,&old));
  assert(old.angle==r && old.x==a.x && old.y==a.y && old.z==a.z);
  FBStillState b={.visit=2};
  assert(fbStillChoose(&b,2,&incoming));
  uint64_t packed=0x800c2710271000c8ULL|((uint64_t)(r/90)<<48);
  uint64_t result=fbStillPackAngle(packed,incoming.angle);
  assert(((result>>48)&3)==incoming.angle/90 && ((result^packed)&~(3ull<<48))==0);
  incoming.angle=(r+180)%360;
  assert(fbStillChoose(&b,2,&incoming) && b.angle==incoming.angle);
  FBStillState again={3,2,.2,.1,r,true};
  assert(fbStillChoose(&b,3,&again) && again.angle==incoming.angle);
  FBStillState missing={.visit=1};
  assert(!fbStillChoose(&missing,3,&again));
  FBStillState unsupported={.visit=2};
  assert(!fbStillChoose(&b,2,&unsupported));
 }
 puts("PASS outgoing and incoming photo angles, 1-5x pan and zoom, manual rotation, A-B-A, missing data, packed fields");
}
