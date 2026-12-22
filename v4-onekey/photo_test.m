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
 fbPressure();CGImageRelease(readImage(p,512,YES));assert(!fbBytes && !fbPhotos.count);
 assert(CGImageGetWidth(warm)==2048);CGImageRelease(warm);
 [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
 puts("PASS identical P3 RGBA pixels, ownership, options, invalidation, LRU, oversized bypass, pressure cooldown");
}}
