#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <sys/stat.h>
#if TARGET_OS_IOS
#include <os/proc.h>
#endif

// Store the exact ImageIO result, never the mutable output surface.
static const size_t fbPixelBudget=32*1024*1024;
static NSMutableArray *fbPhotos;
static size_t fbBytes, fbGeneration, fbHits, fbMisses;
static double fbResume, fbLast;
static double fbNow(void){return NSProcessInfo.processInfo.systemUptime;}
static void fbDrop(void){
 [fbPhotos removeAllObjects]; fbBytes=0; ++fbGeneration;
}
static void fbPressure(void){
 @synchronized(fbPhotos){fbDrop(); fbResume=fbNow()+30;}
}
static NSArray *fbStamp(NSString *path){
 struct stat s;
 if(!path.isAbsolutePath || lstat(path.fileSystemRepresentation,&s) || !S_ISREG(s.st_mode))return nil;
 return @[path,@(s.st_dev),@(s.st_ino),@(s.st_size),@(s.st_mtimespec.tv_sec),
          @(s.st_mtimespec.tv_nsec),@(s.st_ctimespec.tv_sec),@(s.st_ctimespec.tv_nsec)];
}
static BOOL fbRoom(void){
#if TARGET_OS_IOS
 return os_proc_available_memory()>128*1024*1024;
#else
 return YES;
#endif
}
typedef CGImageRef (*FBDecode)(CGImageSourceRef,size_t,CFDictionaryRef);
static CGImageRef fbReadPhoto(NSArray *stamp,CGImageSourceRef source,size_t index,CFDictionaryRef opts,FBDecode decode){
 if(!stamp || !source || index || !opts || CGImageSourceGetCount(source)!=1)
  return decode(source,index,opts);
 if(!fbRoom()){fbPressure();return decode(source,index,opts);}
 NSArray *key=@[stamp,[(__bridge NSDictionary *)opts copy]];
 size_t generation;
 CGImageRef hit=NULL;
 @synchronized(fbPhotos){
  generation=fbGeneration;
  if(fbNow()>=fbResume){
   NSUInteger i=[fbPhotos indexOfObjectPassingTest:^BOOL(NSArray *entry,NSUInteger n,BOOL *stop){
    return [entry[0] isEqual:key];
   }];
   if(i!=NSNotFound){
    NSArray *entry=fbPhotos[i];
    hit=CGImageRetain((__bridge CGImageRef)entry[1]);
    [fbPhotos removeObjectAtIndex:i]; [fbPhotos addObject:entry];
    fbLast=fbNow(); ++fbHits;
   }else ++fbMisses;
  }else generation=SIZE_MAX;
 }
 if(hit)return hit;
 CGImageRef image=decode(source,index,opts);
 if(!image || generation==SIZE_MAX)return image;
 size_t row=CGImageGetBytesPerRow(image), height=CGImageGetHeight(image);
 if(!row || !height || row>fbPixelBudget/height || ![stamp isEqual:fbStamp(stamp[0])])return image;
 if(!fbRoom()){fbPressure();return image;}
 size_t cost=row*height;
 @synchronized(fbPhotos){
  if(generation!=fbGeneration)return image;
  for(NSArray *e in fbPhotos)if([e[0] isEqual:key])return image;
  while(fbPhotos.count>=3 || fbBytes+cost>fbPixelBudget){
   fbBytes-=[fbPhotos.firstObject[2] unsignedLongLongValue];
   [fbPhotos removeObjectAtIndex:0];
  }
  [fbPhotos addObject:@[key,(__bridge id)image,@(cost)]];
  fbBytes+=cost; fbLast=fbNow();
 }
 return image;
}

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
 @try {fbOriginalLoad(obj,sel,path);}
 @finally {fbLoadStamp=previous;}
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
   DISPATCH_MEMORYPRESSURE_WARN|DISPATCH_MEMORYPRESSURE_CRITICAL,queue);
 expiry=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,queue);
 if(!pressure || !expiry)return;
 fbPhotos=[NSMutableArray new];
 dispatch_source_set_event_handler(pressure,^{fbPressure();});
 dispatch_source_set_timer(expiry,dispatch_time(DISPATCH_TIME_NOW,30ull*NSEC_PER_SEC),30ull*NSEC_PER_SEC,NSEC_PER_SEC);
 dispatch_source_set_event_handler(expiry,^{
  @synchronized(fbPhotos){if(fbBytes && fbNow()-fbLast>=60)fbDrop();}
 });
 dispatch_resume(pressure);dispatch_resume(expiry);
 fbPhotoCaller=(uintptr_t)site+20;
 hook(fn,(void *)fbThumbnail,(void **)&fbOriginalDecode);
 if(fbOriginalDecode){
  fbOriginalLoad=(void(*)(id,SEL,id))method_getImplementation(method);
  method_setImplementation(method,(IMP)fbLoadScoped);
 }
}
#endif
