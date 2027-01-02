#pragma once
#include <stdbool.h>
#include <stdint.h>
// Small, fixed-size per-context state. Ignore duplicate draws within the same tick.
typedef struct {
 uintptr_t context;
 double last,start,window;
 unsigned frames,late;
 bool ready;
} FBStartup;
static inline bool fbStartupTick(FBStartup *s,uintptr_t context,double now,double delay){
 if(s->context!=context || now-s->last>1.0){
  *s=(FBStartup){.context=context,.last=now,.start=now,.window=now};
  return false;
 }
 double dt=now-s->last;
 if(dt<0.008)return s->ready;
 s->last=now;
 if(s->ready)return true;
 if(dt>0.100){
  s->frames=s->late=0;s->window=now;
  return false;
 }
 s->frames++;
 if(dt>0.050)s->late++;
 double span=now-s->window;
 if(span>=0.75){
  // Accept regular 24/25/30+ fps streams. Avoid loading an already struggling preview.
  if(now-s->start>=delay && s->frames>=23.0*span && s->late<=2)s->ready=true;
  s->frames=s->late=0;s->window=now;
 }
 return s->ready;
}
