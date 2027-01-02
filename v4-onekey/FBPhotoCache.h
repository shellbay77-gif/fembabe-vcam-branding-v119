#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <sys/stat.h>
#include <stdatomic.h>
#if TARGET_OS_IOS
#include <sys/sysctl.h>
#endif

// Store the exact ImageIO result, never the mutable output surface.
static const size_t fbPixelBudget=48*1024*1024;
static NSMutableArray *fbPhotos;
static size_t fbBytes, fbGeneration, fbHits, fbMisses;
// Aggregate diagnostics only. No image data or paths leave the cache.
static volatile struct {
 size_t level, cost, low, tooLarge, pressure, cooldown, changed, priority, stored, unsupported;
} fbCacheStats;
// Last eight decodes, no identifying metadata. Format 1 JPEG, 2 PNG, 3 HEIF, 4 WebP.
static volatile size_t fbDecodeSamples[8][5],fbDecodeCount;
static double fbResume, fbLast;
// Keep only the most costly rejected key, never a second image. A hit on
// the resident photo resets the comparison so alternating photos don't thrash.
static NSArray *fbChallenger;
static double fbChallengerTime;
static void fbResetDemand(void){
 fbChallenger=nil;fbChallengerTime=0;
}
static double fbNow(void){return NSProcessInfo.processInfo.systemUptime;}
// Reuse the existing Gallery heartbeat. Video/USB readiness alone must not
// keep an inactive Gallery cache alive. No work on the camera frame path.
static _Atomic uint64_t fbLastGallerySecond;
static void fbNoteGalleryReady(void){
 atomic_store(&fbLastGallerySecond,(uint64_t)fbNow());
}
static BOOL fbPhotoIdle(void){
 double now=fbNow();
 return now-fbLast>=30 && now-atomic_load(&fbLastGallerySecond)>=30;
}
static void fbDrop(void){
 [fbPhotos removeAllObjects]; fbResetDemand();fbBytes=0; ++fbGeneration;
}
static BOOL fbUnderPressure;
static unsigned fbNormalSamples;
static double fbLastNormalSample;
static volatile size_t fbPressureRechecks,fbPressureRecovered,fbPressureUnavailable;
static _Atomic unsigned fbLoadsActive;
static void fbPressure(BOOL active){
 @synchronized(fbPhotos){
  fbUnderPressure=active;
  fbNormalSamples=0;fbLastNormalSample=0;
  if(active){++fbCacheStats.pressure; fbDrop(); fbResume=fbNow()+30;}
 }
}
static NSArray *fbStamp(NSString *path){
 struct stat s;
 if(!path.isAbsolutePath || lstat(path.fileSystemRepresentation,&s) || !S_ISREG(s.st_mode))return nil;
 return @[path,@(s.st_dev),@(s.st_ino),@(s.st_size),@(s.st_mtimespec.tv_sec),
          @(s.st_mtimespec.tv_nsec),@(s.st_ctimespec.tv_sec),@(s.st_ctimespec.tv_nsec)];
}
#if !TARGET_OS_IOS
static int fbTestLevel=22;
static int fbTestPressure=0;
#endif
// System pressure indicator, not a per-process byte allowance. Fail closed on unknown levels.
static BOOL fbMemoryOK(void){
#if TARGET_OS_IOS
 int level=0;
 size_t size=sizeof level;
 if(sysctlbyname("kern.memorystatus_level",&level,&size,NULL,0)!=0 || size!=sizeof level)level=0;
#else
 int level=fbTestLevel;
#endif
 fbCacheStats.level=level>0?level:0;
 return level>=18 && level<=100;
}
// The event stream can leave a warning latched. Require positive evidence
// of recovery rather than treating an elapsed timer as a normal event.
static BOOL fbNormalPressure(void){
#if TARGET_OS_IOS
 uint32_t pressure=0;
 size_t size=sizeof pressure;
 if(sysctlbyname("kern.memorystatus_vm_pressure_level",&pressure,&size,NULL,0)!=0 ||
    size!=sizeof pressure){++fbPressureUnavailable;return NO;}
 return pressure==DISPATCH_MEMORYPRESSURE_NORMAL;
#else
 return fbTestPressure==1;
#endif
}
static volatile size_t fbRetainedHits;
// Called immediately after a failed admission check. Keep existing pixels
// through a narrow dip only if the kernel confirms normal pressure.
static BOOL fbKeepResident(void){
 return fbBytes && !fbUnderPressure && fbNow()>=fbResume &&
        fbCacheStats.level>=15 && fbCacheStats.level<18 && fbNormalPressure();
}
static void fbRecheckPressure(double now){
 if(!fbUnderPressure || now<fbResume || now-fbLastNormalSample<2)return;
 ++fbPressureRechecks;
 fbLastNormalSample=now;
 if(!fbNormalPressure() || !fbMemoryOK() || fbCacheStats.level<20){fbNormalSamples=0;return;}
 if(++fbNormalSamples>=2){fbUnderPressure=NO;fbNormalSamples=0;++fbPressureRecovered;}
}
static void fbTrimPhotos(void){
 @synchronized(fbPhotos){
  fbRecheckPressure(fbNow());
  if(fbBytes && (fbPhotoIdle() || (!fbMemoryOK() && !fbKeepResident())))fbDrop();
 }
}
static BOOL fbPrefer(double seconds){
 NSArray *old=fbPhotos.firstObject;
 return !old || fbPhotoIdle() || seconds>[old[3] doubleValue];
}
static BOOL fbAdmit(NSArray *key,double seconds,BOOL stale){
 if(stale || fbPrefer(seconds))return YES;
 if([fbChallenger isEqual:key])return YES;
 if(seconds>=fbChallengerTime){
  fbChallenger=key;fbChallengerTime=seconds;
 }
 return NO;
}
typedef CGImageRef (*FBDecode)(CGImageSourceRef,size_t,CFDictionaryRef);
static CGImageRef fbReadPhoto(NSArray *stamp,CGImageSourceRef source,size_t index,CFDictionaryRef opts,FBDecode decode){
 if(!stamp || !source || index || !opts || CGImageSourceGetCount(source)!=1){
  @synchronized(fbPhotos){++fbCacheStats.unsupported;}
  return decode(source,index,opts);
 }
 NSArray *key=@[stamp,[(__bridge NSDictionary *)opts copy]];
 NSArray *priorStamp=nil;
 size_t generation;
 CGImageRef hit=NULL;
 @synchronized(fbPhotos){
  generation=fbGeneration;
  fbRecheckPressure(fbNow());
  if(fbUnderPressure || fbNow()<fbResume){
   ++fbCacheStats.cooldown;generation=SIZE_MAX;
  }else if(!fbMemoryOK() && !fbKeepResident()){
   ++fbCacheStats.low;fbDrop();generation=SIZE_MAX;
  }else{
   NSArray *entry=fbPhotos.firstObject;
   if(entry && [entry[0] isEqual:key]){
    hit=CGImageRetain((__bridge CGImageRef)entry[1]);
    if(fbCacheStats.level<18)++fbRetainedHits;
    fbResetDemand();fbLast=fbNow();++fbHits;
   }else if(fbCacheStats.level<18){
    ++fbCacheStats.low;generation=SIZE_MAX;
   }else {
    priorStamp=entry[0][0];
    // A cheap still need not remain resident across a much larger JPEG decode.
    if(entry && [entry[3] doubleValue]<0.30 && fbBytes>fbPixelBudget/2 &&
       [stamp[3] doubleValue]>3*[priorStamp[3] doubleValue]){
     fbDrop();generation=fbGeneration;priorStamp=nil;
    }
    ++fbMisses;
   }
  }
 }
 if(hit)return hit;
 double start=fbNow();
 CGImageRef image=decode(source,index,opts);
 double elapsed=fbNow()-start;
 if(!image)return image;
 size_t row=CGImageGetBytesPerRow(image), height=CGImageGetHeight(image);
 NSString *uti=(__bridge NSString *)CGImageSourceGetType(source);
 size_t format=[uti isEqual:@"public.jpeg"]?1:[uti isEqual:@"public.png"]?2:
  ([uti isEqual:@"public.heic"]||[uti isEqual:@"public.heif"])?3:[uti isEqual:@"org.webmproject.webp"]?4:0;
 @synchronized(fbPhotos){
  volatile size_t *sample=fbDecodeSamples[fbDecodeCount%8];
  sample[0]=format;sample[1]=CGImageGetWidth(image);sample[2]=height;
  sample[3]=row*height;sample[4]=(size_t)(elapsed*1000);++fbDecodeCount;
 }
 if(generation==SIZE_MAX)return image;
 if(![stamp isEqual:fbStamp(stamp[0])]){
  @synchronized(fbPhotos){++fbCacheStats.changed;}
  return image;
 }
 if(!row || !height || row>fbPixelBudget/height){
  @synchronized(fbPhotos){++fbCacheStats.tooLarge;}
  return image;
 }
 size_t cost=row*height;
 // Check the prior file outside the cache lock, only on misses. Reimports
 // can move a photo to a new path. Never use a different key as a hit.
 BOOL stale=priorStamp && ![priorStamp isEqual:fbStamp(priorStamp[0])];
 @synchronized(fbPhotos){
  if(generation!=fbGeneration)return image;
  fbCacheStats.cost=cost;
  if(!fbMemoryOK()){++fbCacheStats.low;if(!fbKeepResident())fbDrop();return image;}
  if(fbPhotos.count && [fbPhotos.firstObject[0] isEqual:key])return image;
  if(!fbAdmit(key,elapsed,stale && fbPhotos.firstObject[0][0]==priorStamp)){
   ++fbCacheStats.priority;return image;
  }
  fbResetDemand();
  [fbPhotos removeAllObjects];
  fbBytes=0;
  [fbPhotos addObject:@[key,(__bridge id)image,@(cost),@(elapsed)]];
  ++fbCacheStats.stored;
  fbBytes+=cost; fbLast=fbNow();
 }
 return image;
}

#import "FBPhotoPreload.h"
#if TARGET_OS_IOS
static FBDecode fbOriginalDecode;
static uintptr_t fbPhotoCaller;
static void (*fbOriginalLoad)(id,SEL,id);
static __thread void *fbLoadStamp;
static void fbLoadScoped(id obj,SEL sel,id path){
 void *previous=fbLoadStamp;
 __attribute__((objc_precise_lifetime)) NSArray *stamp=
  [path isKindOfClass:NSString.class]?fbStamp([path copy]):nil;
 fbLoadStamp=(__bridge void *)stamp;
 atomic_fetch_add(&fbLoadsActive,1);
#ifdef FB_STILL_VISIT
 uint64_t previousVisit=fbLoadingVisit;
 fbLoadingVisit=atomic_load(&fbStillVisit);
 @try {fbOriginalLoad(obj,sel,path);}
 @finally {fbLoadingVisit=previousVisit;atomic_fetch_sub(&fbLoadsActive,1);fbLoadStamp=previous;}
 if(path && !previousVisit)fbMediaLoaded();
#else
 @try {fbOriginalLoad(obj,sel,path);}
 @finally {atomic_fetch_sub(&fbLoadsActive,1);fbLoadStamp=previous;}
#endif
}
static CGImageRef fbThumbnail(CGImageSourceRef src,size_t index,CFDictionaryRef options){
 uintptr_t caller=(uintptr_t)ptrauth_strip(__builtin_return_address(0),ptrauth_key_return_address);
 if(caller!=fbPhotoCaller || !fbLoadStamp)return fbOriginalDecode(src,index,options);
 NSArray *stamp=(__bridge NSArray *)fbLoadStamp;
 if(![stamp isEqual:fbStamp(stamp[0])])return fbOriginalDecode(src,index,options);
 return fbReadPhoto(stamp,src,index,options,fbOriginalDecode);
}
static void fbInstallPhotoCache(const void *base, Class provider){
 if(!base || !provider || fbPhotos)return;
 Method method=class_getInstanceMethod(provider,sel_registerName("loadPhotoFromPathImpl:"));
 if(!method || strcmp(method_getTypeEncoding(method),"v24@0:8@16"))return;
 const uint8_t *imp=(const uint8_t *)ptrauth_strip(method_getImplementation(method),ptrauth_key_asia);
 // Only the two verified timing17 loaders, with their original call instructions.
 const uint32_t common[]={0xaa1603e0,0xd2800001,0xf90023f4,0xaa1403e2};
 uintptr_t offset=(uintptr_t)imp-(uintptr_t)base;
 if(offset!=0x36738 && offset!=0x35694)return;
 const uint8_t *site=(const uint8_t *)base+(offset==0x36738?0x37980:0x36918);
 uint32_t call=offset==0x36738?0x940605fe:0x9405c5c4;
 if(memcmp(site,common,sizeof common)||memcmp(site+16,&call,4))return;
 void (*hook)(void *,void *,void **)=(void(*)(void *,void *,void **))dlsym(RTLD_DEFAULT,"MSHookFunction");
 void *fn=dlsym(RTLD_DEFAULT,"CGImageSourceCreateThumbnailAtIndex");
 if(!hook || !fn)return;
 static dispatch_source_t pressure,expiry;
 dispatch_queue_t queue=dispatch_get_global_queue(QOS_CLASS_UTILITY,0);
 pressure=dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,0,
   DISPATCH_MEMORYPRESSURE_NORMAL|DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL,queue);
 expiry=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,queue);
 if(!pressure || !expiry)return;
 fbPhotos=[NSMutableArray new];
 dispatch_source_set_event_handler(pressure,^{
  unsigned long flags=dispatch_source_get_data(pressure);
  fbPressure((flags & (DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL))!=0);
 });
 dispatch_source_set_timer(expiry,dispatch_time(DISPATCH_TIME_NOW,10ull*NSEC_PER_SEC),10ull*NSEC_PER_SEC,NSEC_PER_SEC);
 dispatch_source_set_event_handler(expiry,^{
  fbTrimPhotos();
 });
 dispatch_resume(pressure);dispatch_resume(expiry);
 fbPhotoCaller=(uintptr_t)site+20;
 hook(fn,(void *)fbThumbnail,(void **)&fbOriginalDecode);
 if(fbOriginalDecode){
  fbOriginalLoad=(void(*)(id,SEL,id))method_getImplementation(method);
  method_setImplementation(method,(IMP)fbLoadScoped);
  fbInstallWarm(provider);
 }
}
#endif
