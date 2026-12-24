#include "FBCPUMeter.h"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>
int main(void){
 host_cpu_load_info_data_t a={0},b={0};
 assert(fbBusyPercent(a,b)==-1);
 for(int i=0;i<=100;i++){
  b.cpu_ticks[CPU_STATE_USER]=i;
  b.cpu_ticks[CPU_STATE_IDLE]=100-i;
  assert(fbBusyPercent(a,b)==i);
 }
 a.cpu_ticks[CPU_STATE_USER]=UINT32_MAX-1;
 b.cpu_ticks[CPU_STATE_USER]=1;b.cpu_ticks[CPU_STATE_IDLE]=9;
 assert(fbBusyPercent(a,b)==25);
 assert(fbLoadBand(49)==0&&fbLoadBand(50)==1&&fbLoadBand(79)==1&&fbLoadBand(80)==2);
 assert(fbReadLoad(&a));sleep(1);assert(fbReadLoad(&b));
 int pct=fbBusyPercent(a,b);assert(pct>=0&&pct<=100);
 printf("CPU counter tests passed, Mac sample %d%%\n",pct);
}
