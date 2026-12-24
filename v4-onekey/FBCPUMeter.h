#pragma once
#include <mach/mach.h>
#include <stdint.h>
static int fbBusyPercent(host_cpu_load_info_data_t a, host_cpu_load_info_data_t b){
 uint64_t total=0,idle=0;
 for(int i=0;i<CPU_STATE_MAX;i++){
  uint32_t delta=(uint32_t)(b.cpu_ticks[i]-a.cpu_ticks[i]);
  total+=delta;
  if(i==CPU_STATE_IDLE)idle=delta;
 }
 return total?(int)(((total-idle)*100+total/2)/total):-1;
}
static int fbLoadBand(int pct){return pct>=80?2:pct>=50?1:0;}
static int fbReadLoad(host_cpu_load_info_data_t *out){
 mach_port_t host=mach_host_self();
 if(!MACH_PORT_VALID(host))return 0;
 mach_msg_type_number_t n=HOST_CPU_LOAD_INFO_COUNT;
 kern_return_t result=host_statistics(host,HOST_CPU_LOAD_INFO,(host_info_t)out,&n);
 mach_port_deallocate(mach_task_self(),host);
 return result==KERN_SUCCESS && n==HOST_CPU_LOAD_INFO_COUNT;
}
