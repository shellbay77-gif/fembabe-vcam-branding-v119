#include "PreviewStartup.h"
#include <assert.h>
#include <stdio.h>
int main(void){
 FBStartup s={0};
 for(int i=0;i<200;i++)assert(!fbStartupTick(&s,1,i/20.,2));
 for(int i=0;i<90;i++)fbStartupTick(&s,1,10+i/30.,2);
 assert(s.ready);
 assert(!fbStartupTick(&s,1,15,2));
 assert(!fbStartupTick(&s,2,15.1,2));
 for(int hz=24;hz<=60;hz+=6){
  s=(FBStartup){0};
  for(int i=0;i<4*hz;i++){
   bool ready=fbStartupTick(&s,1,(double)i/hz,2);
   if(i<2*hz)assert(!ready);
  }
  assert(s.ready);
 }
 printf("PASS cadence recovery, idle restart, independent sessions and steady streams\n");
 double t; s=(FBStartup){0};
 while(scanf("%lf",&t)==1)if(fbStartupTick(&s,1,t,2)){printf("ready %.3f\n",t);break;}
 return 0;
}
