#import "FBPhotoCache.h"
#import "FBSelection.h"
#include <assert.h>
static void generate(NSString *path,size_t side){
 CGColorSpaceRef cs=CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
 CGContextRef c=CGBitmapContextCreate(NULL,side,side,8,0,cs,kCGImageAlphaPremultipliedLast);
 CGContextSetRGBFillColor(c,.13,.78,.46,.85);
 CGContextFillRect(c,CGRectMake(0,0,side,side/2));
 CGImageRef img=CGBitmapContextCreateImage(c);
 CGImageDestinationRef d=CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],CFSTR("public.png"),1,NULL);
 CGImageDestinationAddImage(d,img,NULL);assert(CGImageDestinationFinalize(d));
 CFRelease(d);CGImageRelease(img);CGContextRelease(c);CGColorSpaceRelease(cs);
}
static CGImageRef readImage(NSString *path,int side,BOOL cached){
 CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],NULL);
 NSDictionary *opt=@{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
 (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES,
 (__bridge id)kCGImageSourceThumbnailMaxPixelSize:@(side)};
 CGImageRef img=cached?fbReadPhoto(fbStamp(path),src,0,(__bridge CFDictionaryRef)opt,CGImageSourceCreateThumbnailAtIndex):
 CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opt);
 CFRelease(src); assert(img);return img;
}
static NSData *zoom(CGImageRef img,int factor){
 NSMutableData *data=[NSMutableData dataWithLength:512*512*4];
 CGColorSpaceRef cs=CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
 CGContextRef ctx=CGBitmapContextCreate(data.mutableBytes,512,512,8,2048,cs,kCGImageAlphaPremultipliedLast);
 assert(ctx);
 CGFloat w=CGImageGetWidth(img)*factor,h=CGImageGetHeight(img)*factor;
 CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
 CGContextDrawImage(ctx,CGRectMake(256-w/2,256-h/2,w,h),img);
 CGContextRelease(ctx);CGColorSpaceRelease(cs);
 return data;
}
static CGImageRef videoDuringDecode(CGImageSourceRef src,size_t i,CFDictionaryRef opts){
 assert(fbBytes==0 && !fbPhotos.count);
 fbCancelWarm();
 return CGImageSourceCreateThumbnailAtIndex(src,i,opts);
}
static CGImageRef warningDuringDecode(CGImageSourceRef src,size_t i,CFDictionaryRef opts){
 fbPressure(YES);
 return CGImageSourceCreateThumbnailAtIndex(src,i,opts);
}
static void testImport(NSString *jpeg,NSString *p,CGImageRef direct){
 fbDrop();fbResume=0;fbTestLevel=22;
 BOOL (^idle)(void)=^BOOL{return NO;};
 BOOL (^video)(void)=^BOOL{return YES;};
 NSArray *paths=@[p,jpeg];
 uint64_t request=fbCancelWarm();
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,video,CGImageSourceCreateThumbnailAtIndex));
 assert(!fbWarmPhoto(paths,jpeg,request,fbGeneration,idle,CGImageSourceCreateThumbnailAtIndex));
 fbTestLevel=19;
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,idle,CGImageSourceCreateThumbnailAtIndex));
 fbTestLevel=22;
 atomic_store(&fbLoadsActive,1);
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,idle,CGImageSourceCreateThumbnailAtIndex));
 atomic_store(&fbLoadsActive,0);
 CGImageRelease(readImage(p,512,YES));assert(fbBytes);
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,idle,videoDuringDecode));
 assert(!fbBytes && !fbWarmStores);
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,idle,CGImageSourceCreateThumbnailAtIndex));
 request=fbCancelWarm();
 assert(!fbWarmPhoto(paths,p,request,fbGeneration,idle,warningDuringDecode));
 assert(!fbBytes && !fbWarmStores);
 double t=fbResume;
 fbTestPressure=1;fbRecheckPressure(t-1);assert(fbUnderPressure && !fbNormalSamples);
 fbTestPressure=2;fbRecheckPressure(t+1);assert(fbUnderPressure);
 fbTestPressure=1;fbRecheckPressure(t+4);assert(fbUnderPressure);
 fbTestPressure=0;fbRecheckPressure(t+7);assert(fbUnderPressure && !fbNormalSamples);
 fbTestPressure=1;fbTestLevel=17;fbRecheckPressure(t+10);assert(fbUnderPressure && !fbNormalSamples);
 fbTestLevel=22;fbRecheckPressure(t+13);fbRecheckPressure(t+14);assert(fbUnderPressure);
 fbRecheckPressure(t+16);assert(!fbUnderPressure && fbPressureRecovered==1);
 fbResume=0;
 puts("PASS no preload during foreground load, cleared previous photo, continued pressure/unknown blocked, confirmed normal recovery");
 size_t hits=fbHits,decodes=fbDecodeCount;
 assert(fbWarmPhoto(paths,p,request,fbGeneration,idle,CGImageSourceCreateThumbnailAtIndex));
 assert(fbWarmStores==1 && fbPhotos.count==1 && fbBytes<=fbPixelBudget);
 CGImageRef selected=readImage(jpeg,4032,YES);
 assert(fbHits==hits+1 && fbDecodeCount==decodes);
 for(int z=1;z<=8;z*=2)assert([zoom(direct,z) isEqual:zoom(selected,z)]);
 CGImageRelease(selected);
 CGImageRef changed=readImage(jpeg,1024,YES);
 assert(fbHits==hits+1 && fbDecodeCount==decodes+1);
 CGImageRelease(changed);
 puts("PASS preload before first switch, exact zoom crops, settings mismatch fallback, active video bypass, video start and pressure cancellation");
}
static void testRetention(NSString *jpeg,NSString *p){
 fbDrop();fbResume=0;fbTestLevel=21;fbTestPressure=1;
 CGImageRef first=readImage(jpeg,4032,YES);
 size_t n=fbDecodeCount,hits=fbHits,kept=fbRetainedHits,bytes=fbBytes;
 int levels[]={19,19,19,15,17,22,21};
 for(int i=0;i<7;i++){
  fbTestLevel=levels[i];fbTrimPhotos();
  CGImageRef next=readImage(jpeg,4032,YES);
  assert(first==next && fbBytes==bytes && fbDecodeCount==n);
  CGImageRelease(next);
 }
 assert(fbHits==hits+7 && fbRetainedHits==kept+2);
 fbTestLevel=16;
 CGImageRelease(readImage(p,512,YES));
 assert(fbBytes==bytes && fbPhotos.count==1 && fbDecodeCount==n+1);
 fbTestLevel=14;fbTrimPhotos();assert(!fbBytes);
 fbTestLevel=17;CGImageRelease(readImage(p,512,YES));assert(!fbBytes);
 for(int state=0;state<=4;state+=2){
  fbTestLevel=21;CGImageRelease(readImage(p,512,YES));assert(fbBytes);
  fbTestLevel=16;fbTestPressure=state;fbTrimPhotos();assert(!fbBytes);
 }
 fbTestLevel=21;fbTestPressure=1;
 CGImageRelease(first);
 puts("PASS Cache7 trace replay: 7/7 warm returns, no admission below 18, trim at 14 or unknown/warning/critical pressure");
}
int main(void){@autoreleasepool{
 fbPhotos=[NSMutableArray new];
 NSObject *overlay=[NSObject new];
 NSObject *aVisit=fbNewVisit(overlay), *bVisit=fbNewVisit(overlay), *again=fbNewVisit(overlay);
 assert(!fbStillVisiting(overlay,aVisit) && !fbStillVisiting(overlay,bVisit));
 assert(fbStillVisiting(overlay,again) && !fbStillVisiting(nil,again));
 NSString *p=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
 generate(p,2048);
 CGImageRef ref=readImage(p,2048,NO),cold=readImage(p,2048,YES),warm=readImage(p,2048,YES);
 assert(cold==warm && fbHits==1 && fbMisses==1);
 assert(CGImageGetWidth(ref)==CGImageGetWidth(warm) && CGImageGetHeight(ref)==CGImageGetHeight(warm));
 assert(CGImageGetBitmapInfo(ref)==CGImageGetBitmapInfo(warm) && CFEqual(CGImageGetColorSpace(ref),CGImageGetColorSpace(warm)));
 CFDataRef a=CGDataProviderCopyData(CGImageGetDataProvider(ref)),b=CGDataProviderCopyData(CGImageGetDataProvider(warm));
 assert(CFEqual(a,b));CFRelease(a);CFRelease(b);
 CGImageRelease(ref);CGImageRelease(cold);
 CGImageRelease(readImage(p,1280,YES));assert(fbHits==1 && fbPhotos.count==1);
 generate(p,512);CGImageRef changed=readImage(p,2048,YES);
 assert(CGImageGetWidth(changed)==512 && fbHits==1);CGImageRelease(changed);
 generate(p,3600);size_t n=fbBytes;CGImageRelease(readImage(p,3600,YES));assert(n==fbBytes);
 assert(fbCacheStats.tooLarge==1);
 fbNoteGalleryReady();fbLast=fbNow()-180;
 fbTestLevel=17;fbTrimPhotos();assert(!fbBytes);
 CGImageRelease(readImage(p,512,YES));assert(!fbBytes && fbCacheStats.low==1);
 fbTestLevel=0;
 CGImageRelease(readImage(p,512,YES));assert(!fbBytes && fbCacheStats.low==2);
 fbTestLevel=21;
 NSString *jpeg=[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"synthetic.jpg"];
 CGImageRef direct=readImage(jpeg,4032,NO);
 CGImageRef first=readImage(jpeg,4032,YES);
 assert(fbBytes>32*1024*1024 && fbBytes<=fbPixelBudget && fbPhotos.count==1);
 printf("Progressive JPEG %zux%zu, %zu retained pixel bytes\n",CGImageGetWidth(first),CGImageGetHeight(first),fbBytes);
 assert(!fbPrefer(0) && fbPrefer(100));
 fbLast=fbNow()-3600;
 fbNoteGalleryReady();fbTrimPhotos();
 assert(fbBytes && !fbPhotoIdle() && !fbPrefer(0));
 CGImageRelease(readImage(p,512,YES));
 CGImageRef repeat=readImage(jpeg,4032,YES);
 assert(first==repeat && fbHits==2 && fbPhotos.count==1);
 for(int z=1;z<=8;z*=2)assert([zoom(direct,z) isEqual:zoom(repeat,z)]);
 // Replay a live old entry that took longer than any of the new decodes.
 NSArray *resident=fbPhotos.firstObject;
 fbPhotos[0]=@[resident[0],resident[1],resident[2],@1.15];
 assert(!fbAdmit(@[@"new"],0.906,NO));
 assert(!fbAdmit(@[@"cheap"],0.145,NO));
 assert(fbAdmit(@[@"new"],0.912,NO));
 fbResetDemand();
 // A slow file at another path must earn a real hit, even with the original still present.
 NSString *other=[p stringByAppendingString:@".jpg"];
 assert([[NSFileManager defaultManager] copyItemAtPath:jpeg toPath:other error:NULL]);
 CGImageRef different=readImage(other,4032,YES);
 assert(different!=first && fbHits==2);
 CGImageRelease(different);
 CGImageRelease(readImage(p,512,YES));
 CGImageRef promoted=readImage(other,4032,YES);
 CGImageRef cached=readImage(other,4032,YES);
 assert(promoted==cached && fbHits>=3 && fbPhotos.count==1 && fbBytes<=fbPixelBudget);
 assert([zoom(direct,8) isEqual:zoom(cached,8)]);
 CGImageRelease(promoted);CGImageRelease(cached);
 assert([[NSFileManager defaultManager] removeItemAtPath:other error:NULL]);
 CGImageRef replacement=readImage(p,512,YES),reuse=readImage(p,512,YES);
 assert(replacement==reuse && CGImageGetWidth(reuse)==512);
 CGImageRelease(replacement);CGImageRelease(reuse);
 puts("PASS repeated slow misses, intervening cheap load, different paths, exact hit, deleted resident replacement");
 fbLast=fbNow()-60;
 atomic_store(&fbLastGallerySecond,0);
 fbTrimPhotos();assert(!fbBytes);
 CGImageRelease(readImage(p,512,YES));assert(fbBytes);
 puts("PASS active retention after simulated hour, idle eviction, low-memory eviction and A-B-A callback guard");
 fbPressure(YES);assert(!fbBytes);
 fbResume=0;
 CGImageRelease(readImage(p,512,YES));assert(!fbBytes && fbCacheStats.cooldown==1);
 fbPressure(NO);CGImageRelease(readImage(p,512,YES));assert(fbBytes);
 fbPressure(YES);fbPressure(NO);CGImageRelease(readImage(p,512,YES));assert(!fbBytes);
 assert([zoom(direct,4) isEqual:zoom(repeat,4)]);
 testImport(jpeg,p,direct);
 testRetention(jpeg,p);
 CGImageRelease(direct);CGImageRelease(first);CGImageRelease(repeat);
 assert(CGImageGetWidth(warm)==2048);CGImageRelease(warm);
 [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
 puts("PASS identical P3 RGBA pixels, ownership, options, invalidation, single-slot priority, oversized bypass, pressure lockout and cooldown, progressive JPEG crops 1x/2x/4x/8x");
}}
