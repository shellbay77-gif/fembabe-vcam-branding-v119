#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>
static _Atomic unsigned long long frames;
static _Atomic int width,height;
static unsigned long long nowMs(void){return (unsigned long long)(CACurrentMediaTime()*1000);}
static NSURL *logURL(void){
 return [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"FrameCheck.json"];
}
static NSMutableArray *events;
static void record(NSDictionary *row){
 @synchronized(events){
  [events addObject:row];
  if(events.count>100)[events removeObjectAtIndex:0];
  NSData *data=[NSJSONSerialization dataWithJSONObject:events options:0 error:nil];
  [data writeToURL:logURL() atomically:YES];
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
 UIButton *snap,*share;
 UIImageView *result;
 BOOL taking;
 unsigned long long last,changed;
 int live;
 double failedUntil;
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
 share=[UIButton buttonWithType:UIButtonTypeSystem];[share setTitle:@"Share log" forState:UIControlStateNormal];
 [share addTarget:self action:@selector(shareLog) forControlEvents:UIControlEventTouchUpInside];[self.view addSubview:share];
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
 status.frame=CGRectMake(8,y-43,w-16,42);snap.frame=CGRectMake(0,y+h,w*.6,64);share.frame=CGRectMake(w*.6,y+h,w*.4,64);
}
-(void)setup{
 status.text=@"Camera configuration failed";
 if(![self respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)] ||
    ![self respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)] ||
    ![self respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)]){
  status.text=@"Photo callbacks unavailable";return;
 }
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
 [self.view setNeedsLayout];status.text=@"Starting camera";
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{[self->session startRunning];});
 [NSTimer scheduledTimerWithTimeInterval:.25 target:self selector:@selector(refresh:) userInfo:nil repeats:YES];
}
-(void)captureOutput:(AVCaptureOutput*)o didOutputSampleBuffer:(CMSampleBufferRef)s fromConnection:(AVCaptureConnection*)c{
 CVPixelBufferRef pb=CMSampleBufferGetImageBuffer(s);if(!pb)return;
 atomic_store(&width,(int)CVPixelBufferGetWidth(pb));atomic_store(&height,(int)CVPixelBufferGetHeight(pb));atomic_fetch_add(&frames,1);
}
-(BOOL)ready{
 return live>=2 && nowMs()-changed<750 && session.running && [photos connectionWithMediaType:AVMediaTypeVideo].active;
}
-(void)refresh:(NSTimer*)t{
 unsigned long long f=atomic_load(&frames);
 if(f>last){live=MIN(3,live+1);last=f;changed=nowMs();}else if(nowMs()-changed>=750)live=0;
 if(!result.hidden||taking||CACurrentMediaTime()<failedUntil)return;
 snap.enabled=[self ready];status.text=snap.enabled?@"Ready • local capture":@"Waiting for camera";
}
-(void)shareLog{
 if(taking||![[NSFileManager defaultManager] fileExistsAtPath:logURL().path])return;
 UIActivityViewController *vc=[[UIActivityViewController alloc]initWithActivityItems:@[logURL()] applicationActivities:nil];
 vc.popoverPresentationController.sourceView=share;
 [self presentViewController:vc animated:YES completion:nil];
}
-(void)shoot{
 if(!result.hidden){result.image=nil;result.hidden=YES;[snap setTitle:@"Take photo" forState:UIControlStateNormal];[self refresh:nil];return;}
 if(taking||![self ready])return;
 taking=YES;snap.enabled=NO;status.text=@"Capturing";
 @try{
 AVCapturePhotoSettings *settings=[photos.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG] ?
  [AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey:AVVideoCodecTypeJPEG}] : [AVCapturePhotoSettings photoSettings];
 settings.photoQualityPrioritization=MIN(settings.photoQualityPrioritization,photos.maxPhotoQualityPrioritization);
 if([photos.supportedFlashModes containsObject:@(AVCaptureFlashModeOff)])settings.flashMode=AVCaptureFlashModeOff;
 CMVideoDimensions maximum=photos.maxPhotoDimensions;
 if(maximum.width>0 && maximum.height>0)settings.maxPhotoDimensions=maximum;
 CGRect r=[preview metadataOutputRectOfInterestForRect:preview.bounds];
 record(@{@"event":@"request",@"id":@(settings.uniqueID),@"ms":@(nowMs()),@"frames":@(atomic_load(&frames)),@"w":@(atomic_load(&width)),@"h":@(atomic_load(&height)),@"cameraZoom":@(device.videoZoomFactor),@"previewRect":@[@(r.origin.x),@(r.origin.y),@(r.size.width),@(r.size.height)],@"orientation":@(preview.connection.videoOrientation)});
 [photos capturePhotoWithSettings:settings delegate:self];
 }@catch(NSException *e){
  record(@{@"event":@"exception",@"name":e.name,@"reason":e.reason?:@"unknown",@"ms":@(nowMs())});
  taking=NO;failedUntil=CACurrentMediaTime()+3;status.text=@"Capture rejected � reason saved in log";
 }
}
-(void)captureOutput:(AVCapturePhotoOutput*)o willCapturePhotoForResolvedSettings:(AVCaptureResolvedPhotoSettings*)s{
 record(@{@"event":@"shutter",@"id":@(s.uniqueID),@"ms":@(nowMs()),@"frames":@(atomic_load(&frames))});
}
-(void)captureOutput:(AVCapturePhotoOutput*)o didFinishProcessingPhoto:(AVCapturePhoto*)p error:(NSError*)e{
 NSData *photo=nil; @try{if(!e)photo=p.fileDataRepresentation;}@catch(NSException *ex){record(@{@"event":@"processingError",@"name":ex.name});}
 UIImage *img=photo?[UIImage imageWithData:photo]:nil;
 record(@{@"event":@"result",@"id":@(p.resolvedSettings.uniqueID),@"ms":@(nowMs()),@"w":@(img?CGImageGetWidth(img.CGImage):0),@"h":@(img?CGImageGetHeight(img.CGImage):0),@"imageOrientation":@(img.imageOrientation),@"error":@(e.code)});
 dispatch_async(dispatch_get_main_queue(),^{
  self->result.image=img;self->result.hidden=!img;self->taking=NO;
  if(img){self->status.text=@"Captured • photo stays on this screen";[self->snap setTitle:@"Retake" forState:UIControlStateNormal];self->snap.enabled=YES;}
 });
}
-(void)captureOutput:(AVCapturePhotoOutput*)o didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings*)s error:(NSError*)e{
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

