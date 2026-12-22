#import "FBPhotoCache.h"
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
int main(void){@autoreleasepool{
 fbPhotos=[NSMutableArray new];
 NSString *p=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
 generate(p,2048);
 CGImageRef ref=readImage(p,2048,NO),cold=readImage(p,2048,YES),warm=readImage(p,2048,YES);
 assert(cold==warm && fbHits==1 && fbMisses==1);
 assert(CGImageGetWidth(ref)==CGImageGetWidth(warm) && CGImageGetHeight(ref)==CGImageGetHeight(warm));
 assert(CGImageGetBitmapInfo(ref)==CGImageGetBitmapInfo(warm) && CFEqual(CGImageGetColorSpace(ref),CGImageGetColorSpace(warm)));
 CFDataRef a=CGDataProviderCopyData(CGImageGetDataProvider(ref)),b=CGDataProviderCopyData(CGImageGetDataProvider(warm));
 assert(CFEqual(a,b));CFRelease(a);CFRelease(b);
 CGImageRelease(ref);CGImageRelease(cold);
 for(int i=1;i<=5;i++){CGImageRelease(readImage(p,256*i,YES));assert(fbBytes<=fbPixelBudget && fbPhotos.count<=3);}
 assert(fbHits==1 && fbPhotos.count==3);
 generate(p,512);CGImageRef changed=readImage(p,1280,YES);
 assert(CGImageGetWidth(changed)==512 && fbHits==1);CGImageRelease(changed);
 generate(p,3200);size_t n=fbBytes;CGImageRelease(readImage(p,3200,YES));assert(n==fbBytes);
 assert(fbCacheStats.tooLarge==1 && fbDecodeSamples[(fbDecodeCount-1)%8][0]==2);
 fbDrop();fbTestAvailable=fbReserve+1;
 CGImageRelease(readImage(p,512,YES));assert(!fbBytes && fbCacheStats.low==1);
 fbTestAvailable=48*1024*1024;
 CGImageRelease(readImage(p,512,YES));assert(fbBytes && fbPhotos.count==1);
 fbTestAvailable=0;
 CGImageRelease(readImage(p,512,YES));assert(!fbBytes && fbCacheStats.low==2);
 fbTestAvailable=64*1024*1024;
 [fbPhotos addObject:@[@"slow",@0,@(fbPixelBudget),@0.95,@(fbNow())]];fbBytes=fbPixelBudget;
 assert(!fbMakeSpace(1024,0.17) && fbBytes==fbPixelBudget);
 assert(fbMakeSpace(1024,1.1) && !fbBytes);
 CGImageRelease(readImage(p,512,YES));assert(fbBytes);
 fbPressure();CGImageRelease(readImage(p,512,YES));assert(!fbBytes && !fbPhotos.count && fbCacheStats.cooldown==1);
 assert(CGImageGetWidth(warm)==2048);CGImageRelease(warm);
 [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
 puts("PASS identical P3 RGBA pixels, ownership, options, invalidation, weighted eviction, oversized bypass, adaptive memory checks, pressure cooldown, format diagnostics");
}}
