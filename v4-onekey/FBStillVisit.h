#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct {
 uint64_t visit;
 double z,x,y;
 int angle;
 bool valid;
} FBStillState;
static inline uint64_t fbStillPackAngle(uint64_t original,int angle){
 return (original&~(3ull<<48))|((uint64_t)((angle/90)&3)<<48);
}
// Once a visit ends, never draw that photo with another item's settings.
static inline bool fbStillChoose(FBStillState *saved,uint64_t current,FBStillState *live){
 if(saved->visit==current){
  if(!live->valid){saved->valid=false;return false;}
  *saved=*live;
 }else if(saved->valid)*live=*saved;
 else return false;
 return true;
}
// The two header representations must describe the same visible frame.
typedef struct {float z,x,y;int angle,flip;uint64_t packed;bool valid;} FBFraming;
typedef struct {FBFraming last;uint64_t target,until;} FBSwap;
static inline bool fbUsePrior(const FBSwap *s,uint64_t frameVisit,uint64_t now){
 return s->last.valid && s->target && now<s->until && frameVisit!=s->target;
}
static inline void fbPublished(FBSwap *s,uint64_t frameVisit,uint64_t current,FBFraming sent){
 if(frameVisit!=current || !sent.valid)return;
 s->last=sent;
 if(s->target==current)s->target=0;
}
#if defined(__OBJC__) && TARGET_OS_IOS
#define FB_STILL_VISIT 1
static _Atomic uint64_t fbStillVisit=1;
static __thread uint64_t fbLoadingVisit;
static os_unfair_lock fbStillLock=OS_UNFAIR_LOCK_INIT;
static CFStringRef const fbVisitTag=CFSTR("org.fembabe.preview.visit");
static void (*fbSetBufferOriginal)(id,SEL,CVPixelBufferRef);
static _Atomic uint64_t fbVideoVisit;
static FBSwap fbSwap;
static os_unfair_lock fbSwapLock=OS_UNFAIR_LOCK_INIT;
static CFStringRef const fbSmallVisit=CFSTR("org.fembabe.preview.smallVisit");
static uint64_t fbVideoNow(void){return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1000000ull;}
static void fbSetBuffer(id owner,SEL cmd,CVPixelBufferRef buffer){
 uint64_t visit=fbLoadingVisit?:atomic_load(&fbStillVisit);
 if(visit==atomic_load(&fbStillVisit))atomic_store(&fbVideoVisit,buffer?0:visit);
 if(buffer){
  NSMutableData *record=[NSMutableData dataWithLength:sizeof(FBStillState)];
  FBStillState *s=record.mutableBytes;
  if(s){
   s->visit=fbLoadingVisit?:atomic_load(&fbStillVisit);
   CVBufferSetAttachment(buffer,fbVisitTag,(__bridge CFDataRef)record,kCVAttachmentMode_ShouldNotPropagate);
  }
 }
 fbSetBufferOriginal(owner,cmd,buffer);
}
static void fbInstallStillVisit(Class provider){
 Method m=class_getInstanceMethod(provider,sel_registerName("setPhotoBuffer:"));
 if(!m || fbSetBufferOriginal || strcmp(method_getTypeEncoding(m),"v24@0:8^{__CVBuffer=}16"))return;
 fbSetBufferOriginal=(void(*)(id,SEL,CVPixelBufferRef))method_getImplementation(m);
 method_setImplementation(m,(IMP)fbSetBuffer);
}
static uint64_t fbSourceVisit(CVPixelBufferRef source){
 if(!source)return 0;
 NSData *record=(__bridge NSData *)CVBufferGetAttachment(source,fbVisitTag,NULL);
 if(![record isKindOfClass:NSData.class] || record.length!=sizeof(FBStillState))return 0;
 uint64_t visit=0;memcpy(&visit,record.bytes,sizeof visit);return visit;
}
static BOOL fbResolveStill(uint64_t sampledVisit,CVPixelBufferRef source,BOOL *supported,double *z,double *x,double *y,int *angle){
 if(!source)return NO;
 NSMutableData *record=(__bridge NSMutableData *)CVBufferGetAttachment(source,fbVisitTag,NULL);
 if(![record isKindOfClass:NSMutableData.class] || record.length!=sizeof(FBStillState))return NO;
 FBStillState *s=record.mutableBytes;
 if(!s)return NO;
 FBStillState live={sampledVisit,*z,*x,*y,*angle,*supported!=NO};
 os_unfair_lock_lock(&fbStillLock);
 uint64_t current=atomic_load(&fbStillVisit);
 bool valid=(sampledVisit==current || s->visit!=current) && fbStillChoose(s,current,&live);
 os_unfair_lock_unlock(&fbStillLock);
 if(valid){
  *supported=YES;*z=live.z;*x=live.x;*y=live.y;*angle=live.angle;
 }
 return valid;
}
#endif
