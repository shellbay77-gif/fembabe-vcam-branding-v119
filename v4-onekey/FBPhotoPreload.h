// Included after FBPhotoCache's single-entry storage and pressure checks.
#include <fcntl.h>
#include <unistd.h>
static _Atomic uint64_t fbImportTicket;
static volatile size_t fbImportCount,fbWarmStarts,fbWarmStores,fbWarmSkips;
static uint64_t fbCancelWarm(void){return atomic_fetch_add(&fbImportTicket,1)+1;}
static BOOL fbWarmAllowed(uint64_t ticket,size_t generation){
 // Called under the storage lock. More conservative than a normal cache hit.
 return !atomic_load(&fbLoadsActive) && ticket==atomic_load(&fbImportTicket) && generation==fbGeneration &&
  !fbUnderPressure && fbNow()>=fbResume && fbMemoryOK() && fbCacheStats.level>=20;
}
static NSArray *fbWarmCandidate(NSArray *paths){
 NSArray *best=nil;
 for(id path in paths){
  if(![path isKindOfClass:NSString.class])continue;
  NSArray *stamp=fbStamp(path);
  long long bytes=[stamp[3] longLongValue];
  if(bytes<=0 || bytes>32*1024*1024 || bytes<=[best[3] longLongValue])continue;
  // Gallery file extensions can be misleading. Never send a movie to the photo decoder.
  unsigned char magic[3];
  int fd=open([path fileSystemRepresentation],O_RDONLY|O_NOFOLLOW|O_NONBLOCK);
  if(fd<0)continue;
  ssize_t n=read(fd,magic,sizeof magic);
  close(fd);
  if(n==3 && magic[0]==0xff && magic[1]==0xd8 && magic[2]==0xff)best=stamp;
 }
 return best;
}
static NSDictionary *fbWarmOptions(void){
 return @{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
          (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES,
          (__bridge id)kCGImageSourceThumbnailMaxPixelSize:@4032};
}
static BOOL fbWarmSizeOK(CGImageSourceRef src){
 if(!src || CGImageSourceGetCount(src)!=1)return NO;
 NSDictionary *props=CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src,0,NULL));
 double w=[props[(__bridge id)kCGImagePropertyPixelWidth] doubleValue];
 double h=[props[(__bridge id)kCGImagePropertyPixelHeight] doubleValue];
 if(!(w>=1 && h>=1 && w*h<=32000000 && MAX(w,h)<=10000))return NO;
 double ratio=MIN(1.,4032./MAX(w,h));
 // Reserve alignment padding for both rotated and unrotated rows.
 return (ceil(w*ratio)+32)*(ceil(h*ratio)+32)*4<=fbPixelBudget;
}
static BOOL fbWarmPhoto(NSArray *paths,NSString *current,uint64_t ticket,size_t generation,
                        BOOL (^playing)(void),FBDecode decode){
 if(ticket!=atomic_load(&fbImportTicket) || playing())return NO;
 @synchronized(fbPhotos){if(!fbWarmAllowed(ticket,generation))return NO;}
 NSArray *stamp=fbWarmCandidate(paths);
 if(!stamp || [current isEqual:stamp[0]])return NO;
 NSDictionary *opts=fbWarmOptions();
 NSArray *key=@[stamp,opts];
 @synchronized(fbPhotos){
  if(!fbWarmAllowed(ticket,generation) || [fbPhotos.firstObject[0] isEqual:key])return NO;
 }
 NSURL *url=[NSURL fileURLWithPath:stamp[0]];
 CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
 if(!src)return NO;
 CGImageRef img=NULL;
 double elapsed=0;
 @try{
  if(!fbWarmSizeOK(src) || playing())return NO;
  @synchronized(fbPhotos){
   if(!fbWarmAllowed(ticket,generation))return NO;
   // Never begin speculative decoding while retaining another photo.
   // Leave a costly resident in this selection alone.
   NSArray *old=fbPhotos.firstObject;
   if(old){
    NSArray *prior=old[0][0];
    if([paths containsObject:prior[0]] &&
       ([old[3] doubleValue]>=0.30 || [prior[3] longLongValue]>=[stamp[3] longLongValue]))return NO;
    [fbPhotos removeAllObjects];fbBytes=0;fbResetDemand();
   }
   ++fbWarmStarts;
  }
  double start=fbNow();
  img=decode(src,0,(__bridge CFDictionaryRef)opts);
  elapsed=fbNow()-start;
  if(!img || ticket!=atomic_load(&fbImportTicket) || playing() ||
     ![stamp isEqual:fbStamp(stamp[0])])return NO;
  size_t row=CGImageGetBytesPerRow(img),height=CGImageGetHeight(img);
  if(!row || !height || row>fbPixelBudget/height)return NO;
  size_t cost=row*height;
  @synchronized(fbPhotos){
   if(!fbWarmAllowed(ticket,generation))return NO;
   NSArray *old=fbPhotos.firstObject;
   if([old[0] isEqual:key])return NO;
   // Keep a slower still from this same selection. A previous import gets no priority.
   if(old && [paths containsObject:old[0][0][0]] && !fbPrefer(elapsed))return NO;
   fbResetDemand();[fbPhotos removeAllObjects];
   [fbPhotos addObject:@[key,(__bridge id)img,@(cost),@(elapsed)]];
   fbBytes=cost;fbLast=fbNow();++fbWarmStores;
  }
  return YES;
 }@finally{
  if(img)CGImageRelease(img);
  CFRelease(src);
 }
}

#if TARGET_OS_IOS
static void (*fbOriginalPurge)(id,SEL,id,id);
static void (*fbOriginalVideoLoad)(id,SEL,id);
static void fbVideoStarting(id provider,SEL cmd,id url){
 fbCancelWarm();
 fbOriginalVideoLoad(provider,cmd,url);
}
static void fbAfterImport(id provider,SEL cmd,id removed,id kept){
 fbOriginalPurge(provider,cmd,removed,kept);
 uint64_t ticket=fbCancelWarm();
 if(![kept isKindOfClass:NSSet.class] && ![kept isKindOfClass:NSArray.class])return;
 if([kept count]<2 || [kept count]>64)return;
 NSMutableArray *paths=[NSMutableArray new];
 for(id p in kept)if([p isKindOfClass:NSString.class] && [p isAbsolutePath])[paths addObject:[p copy]];
 if(paths.count<2)return;
 static dispatch_queue_t queue;
 static dispatch_once_t once;
 dispatch_once(&once,^{
  queue=dispatch_queue_create("com.fembabe.gallery.preload",
    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_BACKGROUND,0));
 });
 __weak id weakProvider=provider;
 __block size_t generation;
 @synchronized(fbPhotos){generation=fbGeneration;++fbImportCount;}
 // Only the background queue waits. Give the initial photo time to finish
 // and its temporary decoder allocations time to drain.
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),queue,^{@autoreleasepool{
  for(unsigned i=0;i<15 && atomic_load(&fbLoadsActive);++i){
   if(ticket!=atomic_load(&fbImportTicket))return;
   [NSThread sleepForTimeInterval:0.1];
  }
  if(ticket!=atomic_load(&fbImportTicket))return;
  id obj=weakProvider;if(!obj)return;
  @try{
   BOOL (^playing)(void)=^BOOL{
    return ((BOOL(*)(id,SEL))objc_msgSend)(obj,sel_registerName("isVideo")) ||
      NSProcessInfo.processInfo.thermalState>=NSProcessInfoThermalStateFair;
   };
   NSString *current=((id(*)(id,SEL))objc_msgSend)(obj,sel_registerName("currentMediaPath"));
   if(!fbWarmPhoto(paths,current,ticket,generation,playing,CGImageSourceCreateThumbnailAtIndex))++fbWarmSkips;
  }@catch(__unused NSException *exception){++fbWarmSkips;}
 }});
}
static void fbInstallWarm(Class cls){
 Method purge=class_getInstanceMethod(cls,sel_registerName("purgeMediaPaths:keeping:"));
 Method video=class_getInstanceMethod(cls,sel_registerName("loadVideoFromURLImpl:"));
 Method state=class_getInstanceMethod(cls,sel_registerName("isVideo"));
 Method path=class_getInstanceMethod(cls,sel_registerName("currentMediaPath"));
 if(!purge || !video || !state || !path ||
    strcmp(method_getTypeEncoding(purge),"v32@0:8@16@24") ||
    strcmp(method_getTypeEncoding(video),"v24@0:8@16") ||
    strcmp(method_getTypeEncoding(state),"B16@0:8") ||
    strcmp(method_getTypeEncoding(path),"@16@0:8"))return;
 fbOriginalVideoLoad=(void(*)(id,SEL,id))method_getImplementation(video);
 fbOriginalPurge=(void(*)(id,SEL,id,id))method_getImplementation(purge);
 method_setImplementation(video,(IMP)fbVideoStarting);
 method_setImplementation(purge,(IMP)fbAfterImport);
}
#endif
