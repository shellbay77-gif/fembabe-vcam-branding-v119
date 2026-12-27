#import "FBCPUMeter.h"
// One readout in the space beside the GPS button. All state is main-thread owned.
@interface FBPanelCPU : NSObject
@property(nonatomic,weak) UIButton *anchor;
@property(nonatomic,strong) CATextLayer *text;
@property(nonatomic,strong) UIFont *font;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic) NSInteger shown;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) BOOL busy;
@property(nonatomic) host_cpu_load_info_data_t previous;
@property(nonatomic) NSTimeInterval sampledAt;
@end
static FBPanelCPU *fbPanelCPU;
@implementation FBPanelCPU
-(void)stop{
 [_timer invalidate];_timer=nil;
 [_text removeFromSuperlayer];_text=nil;_font=nil;_anchor=nil;
 _sampledAt=0;_shown=-1;_generation++;
}
-(BOOL)position{
 UIButton *b=_anchor;
 if(!b.window || !b.superview)return NO;
 for(UIView *v=b;v;v=v.superview)if(v.hidden||v.alpha<.01)return NO;
 CGRect bounds=b.window.bounds;
 if(!CGRectIntersectsRect(bounds,[b convertRect:b.bounds toView:b.window]))return NO;
 CGFloat width=MIN(112,CGRectGetMinX(b.frame)-24);
 if(width<75)return NO;
 if(!_text){
  _text=[CATextLayer layer];_text.contentsScale=b.window.screen.scale;
  _text.alignmentMode=kCAAlignmentCenter;
  _text.wrapped=NO;
 }
 if(!_font || width!=_text.frame.size.width){
  UIFont *base=b.titleLabel.font ?: [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  _font=[base fontWithSize:16];
  CGFloat needed=ceil([@"CPU 100%" sizeWithAttributes:@{NSFontAttributeName:_font}].width)+2;
  if(needed>width)_font=[base fontWithSize:16*width/needed];
  _shown=-1;
 }
 CGFloat height=ceil(_font.lineHeight)+1;
 CGRect f=CGRectMake(14,round(CGRectGetMidY(b.frame)-height/2),width,height);
 if(_text.superlayer!=b.superview.layer || !CGRectEqualToRect(_text.frame,f)){
  [CATransaction begin];[CATransaction setDisableActions:YES];
  if(_text.superlayer!=b.superview.layer)[b.superview.layer addSublayer:_text];
  _text.frame=f;[CATransaction commit];
 }
 return YES;
}
-(void)tick{
 if(![self position]){[self stop];return;}
 if(_busy)return;
 _busy=YES;
 NSUInteger token=_generation;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
  host_cpu_load_info_data_t sample={0};
  BOOL ok=fbReadLoad(&sample);
  double now=CACurrentMediaTime();
  dispatch_async(dispatch_get_main_queue(),^{
   self.busy=NO;
   if(self.generation!=token)return;
   if(![self position]){[self stop];return;}
   int pct=ok && self.sampledAt && now-self.sampledAt<5?fbBusyPercent(self.previous,sample):-1;
   self.previous=sample;self.sampledAt=ok?now:0;
   if(pct>=0 && self.shown==pct)return;
   self.shown=pct;
   int band=fbLoadBand(pct);
   UIColor *color=pct<0?UIColor.whiteColor:band==2?[UIColor colorWithRed:1 green:.44 blue:.43 alpha:1]:
    band==1?[UIColor colorWithRed:1 green:.84 blue:.29 alpha:1]:
    [UIColor colorWithRed:.38 green:1 blue:.57 alpha:1];
   [CATransaction begin];[CATransaction setDisableActions:YES];
   self.text.string=pct<0?nil:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"CPU %d%%",pct]
    attributes:@{NSFontAttributeName:self.font,NSForegroundColorAttributeName:color}];
   [CATransaction commit];
  });
 });
}
-(void)follow:(UIButton *)b{
 if(b==_anchor && _timer)return;
 [self stop];_anchor=b;
 NSUInteger token=_generation;
 _timer=[NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *timer){
  if(token==self.generation)[self tick];else [timer invalidate];
 }];
 _timer.tolerance=.25;
 dispatch_async(dispatch_get_main_queue(),^{
  if(token==self.generation && b.window && [self position])[self tick];
 });
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
  if(token!=self.generation)return;
  [self tick];
  if(token==self.generation && !self.sampledAt){
   dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
    if(token==self.generation && self.shown<0)[self tick];
   });
  }
 });
}
@end
static void fbFindGPS(UIButton *b){
 if(!NSThread.isMainThread || b==fbPanelCPU.anchor)return;
 NSString *title=[b titleForState:UIControlStateNormal];
 if([title rangeOfString:@"GPS" options:NSCaseInsensitiveSearch].location==NSNotFound || !title.length)return;
 for(id target in b.allTargets){
  NSArray *actions=[b actionsForTarget:target forControlEvent:UIControlEventTouchUpInside];
  if([actions containsObject:@"gpsVirtualTapped"] || [actions containsObject:@"gpsVirtualTapped:"]){
   if(!fbPanelCPU)fbPanelCPU=[FBPanelCPU new];
   [fbPanelCPU follow:b];break;
  }
 }
}
