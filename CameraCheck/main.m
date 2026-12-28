#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>
static NSMutableArray *events;
static _Atomic unsigned long long frames,heartbeat;
static _Atomic int width,height;
static unsigned long long nowMs(void){return (unsigned long long)(CACurrentMediaTime()*1000);}
static void record(NSDictionary *row){
 @synchronized(events){ [events addObject:row]; }
}
// Only exposes the demo's measurements. No image bytes or user identifiers.
__attribute__((used,visibility("default"))) int FrameCheckPoll(char *out,int cap,int cursor){
 @autoreleasepool{
  if(!events||!out||cursor<0)return -1;
  NSArray *delta;
  @synchronized(events){
   if(cursor>events.count)return -1;
   delta=[events subarrayWithRange:NSMakeRange(cursor,events.count-cursor)];
  }
  NSData *blob=[NSJSONSerialization dataWithJSONObject:@{@"rows":delta,@"frames":@(atomic_load(&frames)),@"ms":@(nowMs())} options:0 error:nil];
  if(!blob.length || blob.length>=cap)return -1;
  memcpy(out,blob.bytes,blob.length);
  atomic_store(&heartbeat,nowMs());
  return (int)blob.length;
 }
}
@interface CheckVC:UIViewController<AVCaptureVideoDataOutputSampleBufferDelegate,AVCapturePhotoCaptureDelegate>
@end
@implementation CheckVC {
 AVCaptureSession *session;
 AVCapturePhotoOutput *photos;
 AVCaptureVideoPreviewLayer *preview;
 AVCaptureDevice *device;
 UILabel *status;
 UIButton *snap;
 UIImageView *result;
 BOOL taking;
 unsigned long long last,changed;
 int live;
}
-(void)viewDidLoad{
 [super viewDidLoad];
 self.view.backgroundColor=UIColor.blackColor;
 status=[UILabel new];status.textColor=UIColor.whiteColor;status.textAlignment=NSTextAlignmentCenter;
 status.adjustsFontSizeToFitWidth=YES;status.text=@"Allow camera access";
 [self.view addSubview:status];
 result=[UIImageView new];result.contentMode=UIViewContentModeScaleAspectFit;result.backgroundColor=UIColor.blackColor;result.hidden=YES;
 [self.view addSubview:result];
 snap=[UIButton buttonWithType:UIButtonTypeSystem];[snap setTitle:@"Take photo" forState:UIControlStateNormal];snap.enabled=NO;
 [snap addTarget:self action:@selector(shoot) forControlEvents:UIControlEventTouchUpInside];[self.view addSubview:snap];
 [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL yes){
  dispatch_async(dispatch_get_main_queue(),^{if(yes)[self setup];else self->status.text=@"Camera access denied";});
 }];
}
-(void)viewDidLayoutSubviews{
 [super viewDidLayoutSubviews];
 CGRect b=self.view.bounds;CGFloat w=b.size.width,y=self.view.safeAreaInsets.top+44;
 CGFloat h=MIN(w*4/3,b.size.height-y-self.view.safeAreaInsets.bottom-76);
 CGRect box=CGRectMake((w-h*.75)/2,y,h*.75,h);
 preview.frame=box; result.frame=box;
 status.frame=CGRectMake(8,y-43,w-16,42);snap.frame=CGRectMake(0,y+h,w,64);
}
-(void)setup{
 status.text=@"Camera configuration failed";
 session=[AVCaptureSession new];session.sessionPreset=AVCaptureSessionPresetPhoto;
 device=[AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionFront];
 AVCaptureDeviceInput *input=device?[AVCaptureDeviceInput deviceInputWithDevice:device error:nil]:nil;
 if(!input||![session canAddInput:input])return;
 [session addInput:input]; photos=[AVCapturePhotoOutput new];
 if(![session canAddOutput:photos])return;
 [session addOutput:photos];
 AVCaptureVideoDataOutput *video=[AVCaptureVideoDataOutput new];
 video.alwaysDiscardsLateVideoFrames=YES;
 [video setSampleBufferDelegate:self queue:dispatch_queue_create("FrameCheck.samples",DISPATCH_QUEUE_SERIAL)];
 if(![session canAddOutput:video])return;
 [session addOutput:video];
 preview=[AVCaptureVideoPreviewLayer layerWithSession:session];
 preview.videoGravity=AVLayerVideoGravityResizeAspectFill;
 [self.view.layer insertSublayer:preview atIndex:0];
 for(AVCaptureConnection *c in @[preview.connection,[photos connectionWithMediaType:AVMediaTypeVideo],[video connectionWithMediaType:AVMediaTypeVideo]]){
  if(c.isVideoOrientationSupported)c.videoOrientation=AVCaptureVideoOrientationPortrait;
  if(c.isVideoMirroringSupported){c.automaticallyAdjustsVideoMirroring=NO;c.videoMirrored=NO;}
 }
 [self.view setNeedsLayout];status.text=@"Waiting for trace";
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{[self->session startRunning];});
 [NSTimer scheduledTimerWithTimeInterval:.25 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
}
-(void)captureOutput:(AVCaptureOutput*)o didOutputSampleBuffer:(CMSampleBufferRef)s fromConnection:(AVCaptureConnection*)c{
 CVPixelBufferRef pb=CMSampleBufferGetImageBuffer(s);if(!pb)return;
 atomic_store(&width,(int)CVPixelBufferGetWidth(pb));atomic_store(&height,(int)CVPixelBufferGetHeight(pb));atomic_fetch_add(&frames,1);
}
-(BOOL)ready{
 return live>=2 && nowMs()-changed<750 && nowMs()-atomic_load(&heartbeat)<1500 && session.running && [photos connectionWithMediaType:AVMediaTypeVideo].active;
}
-(void)refresh:(NSTimer*)t{
 unsigned long long f=atomic_load(&frames);
 if(f>last){live=MIN(3,live+1);last=f;changed=nowMs();}else if(nowMs()-changed>=750)live=0;
 if(!result.hidden||taking)return;
 snap.enabled=[self ready];status.text=snap.enabled?@"Ready • live preview and trace":@"Waiting for live preview and trace";
}
-(void)shoot{
 if(!result.hidden){result.image=nil;result.hidden=YES;[snap setTitle:@"Take photo" forState:UIControlStateNormal];[self refresh:nil];return;}
 if(taking||![self ready])return;
 taking=YES;snap.enabled=NO;status.text=@"Capturing";
 AVCapturePhotoSettings *settings=[AVCapturePhotoSettings photoSettings];
 CGRect r=[preview metadataOutputRectConvertedFromLayerRect:preview.bounds];
 record(@{@"event":@"request",@"id":@(settings.uniqueID),@"ms":@(nowMs()),@"frames":@(atomic_load(&frames)),@"w":@(atomic_load(&width)),@"h":@(atomic_load(&height)),@"cameraZoom":@(device.videoZoomFactor),@"previewRect":@[@(r.origin.x),@(r.origin.y),@(r.size.width),@(r.size.height)],@"orientation":@(preview.connection.videoOrientation)});
 [photos capturePhotoWithSettings:settings delegate:self];
}
-(void)photoOutput:(AVCapturePhotoOutput*)o willCapturePhotoForResolvedSettings:(AVCaptureResolvedPhotoSettings*)s{
 record(@{@"event":@"shutter",@"id":@(s.uniqueID),@"ms":@(nowMs()),@"frames":@(atomic_load(&frames))});
}
-(void)photoOutput:(AVCapturePhotoOutput*)o didFinishProcessingPhoto:(AVCapturePhoto*)p error:(NSError*)e{
 NSData *photo=e?nil:p.fileDataRepresentation;
 UIImage *img=photo?[UIImage imageWithData:photo]:nil;
 record(@{@"event":@"result",@"id":@(p.resolvedSettings.uniqueID),@"ms":@(nowMs()),@"w":@(img?CGImageGetWidth(img.CGImage):0),@"h":@(img?CGImageGetHeight(img.CGImage):0),@"imageOrientation":@(img.imageOrientation),@"error":@(e.code)});
 dispatch_async(dispatch_get_main_queue(),^{
  self->result.image=img;self->result.hidden=!img;self->taking=NO;
  if(img){self->status.text=@"Captured • photo stays on this screen";[self->snap setTitle:@"Retake" forState:UIControlStateNormal];self->snap.enabled=YES;}
 });
}
-(void)photoOutput:(AVCapturePhotoOutput*)o didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings*)s error:(NSError*)e{
 record(@{@"event":@"finish",@"id":@(s.uniqueID),@"ms":@(nowMs()),@"error":@(e.code)});
 if(e)dispatch_async(dispatch_get_main_queue(),^{self->taking=NO;});
}
@end
@interface App:UIResponder<UIApplicationDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation App
-(BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)options{
 self.window=[[UIWindow alloc]initWithFrame:UIScreen.mainScreen.bounds];
 self.window.rootViewController=[CheckVC new];[self.window makeKeyAndVisible];return YES;
}
@end
int main(int argc,char **argv){@autoreleasepool{events=[NSMutableArray array];return UIApplicationMain(argc,argv,nil,NSStringFromClass(App.class));}}
