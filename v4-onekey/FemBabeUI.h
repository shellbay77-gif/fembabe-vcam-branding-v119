#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#include <sys/sysctl.h>
#include <stdatomic.h>
#include <time.h>
#include <ptrauth.h>
#include <notify.h>
#include <os/lock.h>
#include "fb_view_rect.h"
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurfaceRef.h>
#import "FBStillVisit.h"
#import "FBPhotoCache.h"
#import "FBSelection.h"
static IMP original,originalLogin;
static IMP originalExpired;
static char busyKey, inputKey, themeQueuedKey, themeRefreshingKey;
// Bright violet palette sampled visually from the user's FemBabe icon reference.
static UIColor *purple(void){return [UIColor colorWithRed:139.0/255 green:76.0/255 blue:246.0/255 alpha:1];}
static UIColor *purpleSurface(void){return [UIColor colorWithRed:132.0/255 green:70.0/255 blue:232.0/255 alpha:1];}
static UIColor *purpleHighlight(void){return [UIColor colorWithRed:127.0/255 green:66.0/255 blue:219.0/255 alpha:1];}
static UIColor *panelSurface(void){return [UIColor colorWithRed:112.0/255 green:54.0/255 blue:201.0/255 alpha:1];}
// Selected / active bubbles (and Connected): lime green. Kept the old name; it is the "selected" fill.
static UIColor *actionBlue(void){return [UIColor colorWithDisplayP3Red:0.14 green:0.78 blue:0.25 alpha:1];}   // neon green in Display P3 (wide colour), toned down from 4.0.45
// Unselected bubbles: light sky blue, deep enough for white bold text (~3:1).
static UIColor *neutralButton(void){return [UIColor colorWithDisplayP3Red:0.30 green:0.70 blue:1.0 alpha:1];}   // vibrant baby blue, Display P3 like the green
// Logout / stop / reset: pink, white text stays readable (~3.9:1).
static UIColor *resetButton(void){return [UIColor colorWithDisplayP3Red:0.95 green:0.30 blue:0.62 alpha:1];}   // vibrant pink, Display P3 like the green
// "Open FemBabe bot": lime green, white text stays readable (~3:1).
static UIColor *limeButton(void){return actionBlue();}
static UIColor *bubbleOutline(void){return [UIColor colorWithDisplayP3Red:0.35 green:0.95 blue:1.0 alpha:1];}   // bright neon baby blue (wide gamut): panel outer border, avatar ring, fields
static UIColor *bubblePurple(void){return [UIColor colorWithDisplayP3Red:0.72 green:0.28 blue:1.0 alpha:1];}   // bright neon purple: the bubble-button outlines
__attribute__((unused)) static UIColor *buttonOutline(void){return [UIColor colorWithDisplayP3Red:0.70 green:0.52 blue:1.0 alpha:1];}   // light purple (legacy, superseded by light-blue/green bubble borders)
// Bubble borders: light blue on every bubble, neon green on the pink (Disable / Logout) bubbles.
__attribute__((unused)) static UIColor *neonGreenOutline(void){return [UIColor colorWithDisplayP3Red:0.22 green:1.0 blue:0.35 alpha:1];}
__attribute__((unused)) static BOOL fillIsPink(UIColor *fill){
 if(!fill)return NO;
 CGFloat r=0,g=0,b=0,a=0;
 if(![fill getRed:&r green:&g blue:&b alpha:&a])return NO;
 return r>0.80&&g<0.50&&b>0.45&&b<0.82;   // the vibrant pink of resetButton
}
static UIColor *mediumBlueOutline(void){return [UIColor colorWithDisplayP3Red:0.15 green:0.50 blue:1.0 alpha:1];}   // medium blue: the pink (Disable/Logout) button outlines
static CGColorRef pillBorderColor(UIColor *fill){
 // Pink-filled buttons (Disable/Logout) get a medium-blue outline; every other bubble gets neon purple.
 return fillIsPink(fill)?mediumBlueOutline().CGColor:bubblePurple().CGColor;
}
// Draw the bubble outline as a stroked ring on TOP of the fill so it never blends with the
// fill colour underneath (a 1-2px layer border antialiases into the fill, which turned pink
// buttons magenta). The ring is a crisp, uniform purple on every button regardless of fill.
// A button can pin its own ring colour (the activation screen's Activate key: medium blue); every repaint path then
// keeps it instead of the default purple.
static char ringColorKey;
static void applyOutlineRing(UIButton *b,CGColorRef color,CGFloat width){
 if(b.bounds.size.width<2||b.bounds.size.height<2)return;
 UIColor *pinned=objc_getAssociatedObject(b,&ringColorKey);if(pinned)color=pinned.CGColor;
 CAShapeLayer *ring=nil;
 for(CALayer *l in b.layer.sublayers)if([l.name isEqualToString:@"FemBabeOutlineRing"]&&[l isKindOfClass:CAShapeLayer.class]){ring=(id)l;break;}
 if(!ring){ring=[CAShapeLayer layer];ring.name=@"FemBabeOutlineRing";[b.layer addSublayer:ring];}
 [CATransaction begin];[CATransaction setDisableActions:YES];
 CGFloat r=b.layer.cornerRadius;if(r<=0)r=MIN(b.bounds.size.width,b.bounds.size.height)/2;
 CGRect inset=CGRectInset(b.bounds,width/2.0,width/2.0);
 ring.frame=b.bounds;
 ring.path=[UIBezierPath bezierPathWithRoundedRect:inset cornerRadius:MAX(0,r-width/2.0)].CGPath;
 ring.fillColor=UIColor.clearColor.CGColor;ring.strokeColor=color;ring.lineWidth=width;
 [b.layer addSublayer:ring];   // keep it the topmost sublayer, above the fill gradient
 [CATransaction commit];
 b.layer.borderWidth=0;        // drop the native blended border
}
// Floating bubble fill while Gallery mode is active (light blue instead of purple).
static UIColor *galleryBubble(void){return [UIColor colorWithRed:96.0/255 green:178.0/255 blue:245.0/255 alpha:1];}
// Native AVSPreferencePanel.menuMode: 1 = USB (isUSBMode), 2 = Gallery (switchToGallery).
// Never call +[AVSPreferencePanel shared] from painting code (it could create the panel during the
// overlay's own setup); use the panel instance seen by our hooks, and the floating button last painted.
static void lockHidden(UIView *view);
static void queueOutline(UIButton *button);
static __weak id seenPanel;
static __weak UIButton *seenFloatingButton;
static void notePanel(id panel);
static BOOL galleryModeActive(void){
 id p=seenPanel;SEL mode=sel_registerName("menuMode");
 if(!p||![p respondsToSelector:mode])return NO;
 return ((int(*)(id,SEL))objc_msgSend)(p,mode)==2;
}
static UIColor *bubbleFill(void){return galleryModeActive()?galleryBubble():purple();}
static UIImage *avatarImage(void){
 static UIImage *image;
 // A failed early lookup must not permanently cache a missing avatar.
 if(!image){Dl_info info;if(dladdr((const void *)&avatarImage,&info)&&info.dli_fname){
  NSString *directory=[@(info.dli_fname) stringByDeletingLastPathComponent];
  image=[[UIImage imageWithContentsOfFile:[directory stringByAppendingPathComponent:@"FemBabeAvatar.png"]] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
 }}return image;
}
static UIImage *sizedAvatar(CGFloat side){
 UIImage *source=avatarImage();if(!source)return nil;
 // Text attachments must never retain the source image's 256-point natural size.
 UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc]initWithSize:CGSizeMake(side,side)];
 return [[renderer imageWithActions:^(UIGraphicsImageRendererContext *context){[source drawInRect:CGRectMake(0,0,side,side)];}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}
static UIImage *headerHeart(void){
 static UIImage *image;static dispatch_once_t once;
 dispatch_once(&once,^{UIGraphicsImageRenderer *r=[[UIGraphicsImageRenderer alloc]initWithSize:CGSizeMake(24,24)];
  image=[[r imageWithActions:^(UIGraphicsImageRendererContext *context){[@"🤍" drawInRect:CGRectMake(0,0,24,24) withAttributes:@{NSFontAttributeName:[UIFont systemFontOfSize:21]}];}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
 });return image;
}
@interface FemBabeAvatarView : UIView
@end
@implementation FemBabeAvatarView
- (void)layoutSubviews{
 [super layoutSubviews];
 if(!self.superview)return;
 CGRect bounds=self.superview.bounds;CGFloat side=MIN(bounds.size.width,bounds.size.height)-6;
 side=MAX(0,MIN(64,side));
 CGRect frame=CGRectMake((bounds.size.width-side)/2,(bounds.size.height-side)/2,side,side);
 if(!CGRectEqualToRect(self.frame,frame))self.frame=frame;
 self.layer.cornerRadius=side/2;self.layer.masksToBounds=YES;
}
@end
static void avatarButton(UIButton *button){
 seenFloatingButton=button;
 UIImage *image=avatarImage();if(!image)return;
 const NSInteger tag=0x46424156;
 UIView *view=[button viewWithTag:tag];
 if(view&&![view isKindOfClass:FemBabeAvatarView.class]){[view removeFromSuperview];view=nil;}
 CGFloat side=MIN(button.bounds.size.width,button.bounds.size.height)-6;
  if(side<8)return;
 side=MIN(64,side);
 if(!view){view=[[FemBabeAvatarView alloc]initWithFrame:CGRectMake(3,3,side,side)];view.tag=tag;view.userInteractionEnabled=NO;
  view.layer.contents=(id)sizedAvatar(side).CGImage;view.layer.contentsGravity=kCAGravityResizeAspectFill;
  view.clipsToBounds=YES;view.layer.cornerRadius=side/2;[button addSubview:view];}
 view.frame=CGRectMake((button.bounds.size.width-side)/2,(button.bounds.size.height-side)/2,side,side);
 view.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin|UIViewAutoresizingFlexibleTopMargin|UIViewAutoresizingFlexibleBottomMargin;
 view.clipsToBounds=YES;view.layer.cornerRadius=side/2;
 UIColor *bubble=bubbleFill();
 view.layer.borderColor=bubbleOutline().CGColor;view.layer.borderWidth=1;   // avatar ring: baby blue
  button.backgroundColor=bubble;button.tintColor=bubble;
  // A native button background layer can cover backgroundColor. Paint the
  // exposed annulus explicitly immediately underneath the avatar instead.
  CAShapeLayer *ring=nil;
  for(CALayer *layer in button.layer.sublayers)if([layer.name isEqualToString:@"FemBabeAvatarRing"]&&[layer isKindOfClass:CAShapeLayer.class]){ring=(id)layer;break;}
  if(!ring){ring=[CAShapeLayer layer];ring.name=@"FemBabeAvatarRing";[button.layer addSublayer:ring];}
  [CATransaction begin];[CATransaction setDisableActions:YES];
  if(!ring.path || !CGRectEqualToRect(ring.frame,button.bounds)){
   ring.frame=button.bounds;
   CGRect outer=CGRectInset(button.bounds,1.25,1.25);
   ring.path=[UIBezierPath bezierPathWithOvalInRect:outer].CGPath;
  }
  if(!ring.fillColor || !CGColorEqualToColor(ring.fillColor,bubble.CGColor))ring.fillColor=bubble.CGColor;
  [button.layer insertSublayer:ring below:view.layer];
  [CATransaction commit];
 button.layer.cornerRadius=MIN(button.bounds.size.width,button.bounds.size.height)/2;
 button.layer.borderColor=bubbleOutline().CGColor;button.layer.borderWidth=1.25;   // avatar ring: baby blue
 button.clipsToBounds=YES;
 for(NSNumber *state in @[@0,@1,@2,@4,@5]){[button setImage:nil forState:state.unsignedIntegerValue];[button setBackgroundImage:nil forState:state.unsignedIntegerValue];}
 button.imageView.hidden=YES;
  [button bringSubviewToFront:view];
}
static BOOL crownImage(UIImage *image){return image&&[[image.description lowercaseString] containsString:@"crown"];}
static void openExternal(id self,NSString *url){
 // SpringBoard-owned windows survive app switches. Dismiss through the native
 // lifecycle first, without its fade leaving a purple window over Telegram.
 Class presentation=NSClassFromString(@"AVSPresentationController");
 SEL shared=sel_registerName("shared"),dismiss=sel_registerName("dismiss"),windowSelector=sel_registerName("window");
 id owner=[self isKindOfClass:presentation]?self:([presentation respondsToSelector:shared]?((id(*)(id,SEL))objc_msgSend)(presentation,shared):nil);
 if([owner respondsToSelector:windowSelector]){
  UIWindow *window=((id(*)(id,SEL))objc_msgSend)(owner,windowSelector);
  if([window isKindOfClass:UIWindow.class]){[window endEditing:YES];window.hidden=YES;}
 }
 if([owner respondsToSelector:dismiss])((void(*)(id,SEL))objc_msgSend)(owner,dismiss);
 Class panel=NSClassFromString(@"AVSPreferencePanel");
 if([self isKindOfClass:panel]&&[self respondsToSelector:sel_registerName("hide")])((void(*)(id,SEL))objc_msgSend)(self,sel_registerName("hide"));
 [[UIApplication sharedApplication] openURL:[NSURL URLWithString:url] options:@{} completionHandler:nil];
}
static void openBot(id self,SEL cmd){openExternal(self,@"https://t.me/FemBabeVCAM_bot");}
static void openSupport(id self,SEL cmd){openExternal(self,@"https://t.me/riontrades");}
// Accept the two common paste shapes. Never guess substitutions like 0 -> O.
static BOOL wireFormat(NSString *value){
 if(value.length!=19)return NO;
 for(NSUInteger i=0;i<19;i++){unichar c=[value characterAtIndex:i];
  if(i==4||i==9||i==14){if(c!='-')return NO;}
  else if(!(('A'<=c&&c<='Z')||('2'<=c&&c<='9')))return NO;
 }return YES;
}
static NSString *canonicalKey(NSString *raw){
 if(raw.length>128)return nil;
 if(raw.length && [raw characterAtIndex:raw.length-1]==0)raw=[raw substringToIndex:raw.length-1];
 if(wireFormat(raw))return [raw copy]; // Already matches the server: preserve exactly.
 if(!raw.length || raw.length>128)return nil;
 NSString *s=[[raw componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsJoinedByString:@""];
 for(NSString *dash in @[@"‐",@"‑",@"‒",@"–",@"—",@"―",@"−",@"－"])s=[s stringByReplacingOccurrencesOfString:dash withString:@"-"];
 for(NSString *zero in @[@"\u200b",@"\ufeff"])s=[s stringByReplacingOccurrencesOfString:zero withString:@""];
 s=s.uppercaseString;
 if(s.length==16&&![s containsString:@"-"])return [NSString stringWithFormat:@"%@-%@-%@-%@",[s substringToIndex:4],[s substringWithRange:NSMakeRange(4,4)],[s substringWithRange:NSMakeRange(8,4)],[s substringFromIndex:12]];
 return s;
}
static UITextField *visibleInput(UIView *v){
 if(!v||v.hidden||v.alpha<0.01)return nil;
 if([v isKindOfClass:UITextField.class]&&[v.accessibilityLabel isEqualToString:@"Activation key"])return (UITextField*)v;
 for(UIView *child in v.subviews){UITextField*f=visibleInput(child);if(f)return f;}return nil;
}
static id get(id o,const char *s){SEL sel=sel_registerName(s);return [o respondsToSelector:sel]?((id(*)(id,SEL))objc_msgSend)(o,sel):nil;}
static NSInteger integerValue(id o,const char *s){SEL sel=sel_registerName(s);return [o respondsToSelector:sel]?((NSInteger(*)(id,SEL))objc_msgSend)(o,sel):0;}
static BOOL keyExpired(void){
 Class c=NSClassFromString(@"AVSServiceConfiguration");
 return c&&integerValue(get(c,"shared"),"_avs_cfg_st")==2;
}
static NSString *brandText(NSString *text){
 if(!text)return nil;
 // Scope text changes to views in the v4 overlay, not global UIKit methods.
 // Construct legacy matching patterns from fragments; do not retain old URLs.
 NSString *legacy=[@"lord" stringByAppendingString:@"vcam"];
 for(NSString *prefix in @[@"https://www.",@"https://",@"www.",@""]){
  NSString *host=[NSString stringWithFormat:@"%@%@.com",prefix,legacy];
  text=[text stringByReplacingOccurrencesOfString:host withString:([prefix hasPrefix:@"https"]?@"https://v.fembabe.org":@"v.fembabe.org") options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
 }
 text=[text stringByReplacingOccurrencesOfString:legacy withString:@"FemBabe" options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
 text=[text stringByReplacingOccurrencesOfString:@"@activation.invalid" withString:@""];
 for(NSString *glyph in @[@"👑",@"♛",@"♕"])text=[text stringByReplacingOccurrencesOfString:glyph withString:@"🤍"];
 static NSRegularExpression *codes;static dispatch_once_t once;
 dispatch_once(&once,^{codes=[NSRegularExpression regularExpressionWithPattern:@"[ \\t]*\\[?0[xX][A-Za-z0-9]+\\]?" options:0 error:NULL];});
 text=[codes stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0,text.length) withTemplate:@""];
 text=[text stringByReplacingOccurrencesOfString:@"v4.0.0" withString:@"v4.0.27"];
 return text;
}
static BOOL paymentText(NSString *text){
 NSString *s=text.lowercaseString;
 for(NSString *word in @[@"wallet",@"recharge",@"buy plan",@"purchase plan",@"balance",@"pix",@"crypto",@"choose your currency"])if([s containsString:word])return YES;
 return NO;
}
@interface FemBabeStatusLabel : UILabel
@end
@implementation FemBabeStatusLabel
- (void)setText:(NSString *)text{[super setText:brandText(text)];}
- (void)setAttributedText:(NSAttributedString *)text{
 if(!text){[super setAttributedText:nil];return;}
 NSMutableAttributedString *clean=[text mutableCopy];NSString *updated=brandText(text.string);
 if(![updated isEqualToString:text.string])[clean replaceCharactersInRange:NSMakeRange(0,clean.length) withString:updated];
 [super setAttributedText:clean];
}
@end
// Header title label: the native panel re-sets "<name> [camera] [crown]" on it after every mode change.
// Overriding drawTextInRect: makes UIKit route this label's drawing through us, so the title is cleaned
// right before it is drawn, however the native code set it.
static NSAttributedString *legacyFreeAttributed(NSAttributedString *text);
@interface FemBabeTitleLabel : UILabel
@end
@implementation FemBabeTitleLabel
- (void)drawTextInRect:(CGRect)rect{
 NSAttributedString *a=self.attributedText;NSAttributedString *clean=legacyFreeAttributed(a);
 if(a&&clean!=a)[self setAttributedText:clean];
 [super drawTextInRect:rect];
}
@end
static void protectStatusLabel(UILabel *label){
 if(![label isKindOfClass:UILabel.class])return;
 // Only replace the exact plain UILabel instance used by the native menu.
 if(object_getClass(label)==UILabel.class)object_setClass(label,FemBabeStatusLabel.class);
 if(label.attributedText)label.attributedText=label.attributedText;else label.text=label.text;
 label.adjustsFontSizeToFitWidth=YES;label.minimumScaleFactor=0.65;
}
static void themeLayers(CALayer *layer,unsigned depth){
 // Only decorate the view's own gradient, never UIKit's control internals.
 if(depth>1)return;
 if(layer.borderWidth>0)layer.borderColor=bubbleOutline().CGColor;
 if([layer isKindOfClass:CAGradientLayer.class])((CAGradientLayer*)layer).colors=@[(id)purpleHighlight().CGColor,(id)panelSurface().CGColor];
 for(CALayer *child in layer.sublayers)themeLayers(child,depth+1);
}
static char buttonFillKey;
static BOOL isDisableButton(UIButton *button);
static UIColor *modeFill(UIButton *button);
static UIColor *buttonRoleFill(UIButton *button){
 UIColor *mode=modeFill(button);if(mode)return mode;
 UIColor *saved=objc_getAssociatedObject(button,&buttonFillKey);if(saved)return saved;
 UIColor *fill=neutralButton();CGFloat r=0,g=0,b=0,a=0;
 if([button.backgroundColor getRed:&r green:&g blue:&b alpha:&a]){
  if(r>g*1.4&&r>b*1.25)fill=resetButton();
  else if(b>r*1.3&&b>g*1.15)fill=actionBlue();
 }
 for(id target in button.allTargets)for(NSString *action in [button actionsForTarget:target forControlEvent:UIControlEventTouchUpInside]){
  NSString *s=action.lowercaseString;
  if([s containsString:@"reset"]||[s containsString:@"stopvideo"]){fill=resetButton();break;}
  if([s containsString:@"zoom"]||[s containsString:@"pan"]||[s containsString:@"rotate"]||[s containsString:@"playvideo"]||[s containsString:@"connect"]||[s containsString:@"gallery"])fill=actionBlue();
 }
 if(isDisableButton(button))fill=resetButton();
 objc_setAssociatedObject(button,&buttonFillKey,fill,OBJC_ASSOCIATION_RETAIN_NONATOMIC);return fill;
}
static char fixedFillKey;   // buttons with a fixed colour and no outline (activation screen)
static void applyButtonFill(UIButton *button,UIColor *fill){
 UIColor *fixed=objc_getAssociatedObject(button,&fixedFillKey);if(fixed)fill=fixed;
 button.backgroundColor=fill;button.tintColor=UIColor.whiteColor;
 [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
 [button setTitleColor:[UIColor colorWithWhite:0.78 alpha:1] forState:UIControlStateDisabled];
 for(NSNumber *state in @[@0,@1,@2,@4]){NSAttributedString *title=[button attributedTitleForState:state.unsignedIntegerValue];if(title.length){
  NSMutableAttributedString *readable=[title mutableCopy];
  [readable addAttribute:NSForegroundColorAttributeName value:(state.unsignedIntegerValue==UIControlStateDisabled?[UIColor colorWithWhite:0.78 alpha:1]:UIColor.whiteColor) range:NSMakeRange(0,readable.length)];
  [button setAttributedTitle:readable forState:state.unsignedIntegerValue];
 }}
 applyOutlineRing(button,pillBorderColor(fill),2);   // crisp purple ring on top of the fill (never blends with pink/blue/green)
 // No title shadow (removed at user request); clears any shadow set by 4.0.38.

 button.titleLabel.layer.shadowColor=UIColor.blackColor.CGColor;button.titleLabel.layer.shadowOffset=CGSizeMake(0,1);
 button.titleLabel.layer.shadowRadius=1.5;button.titleLabel.layer.shadowOpacity=0;
 for(CALayer *layer in button.layer.sublayers)if([layer isKindOfClass:CAGradientLayer.class])((CAGradientLayer*)layer).colors=@[(id)fill.CGColor,(id)fill.CGColor];
}
// Native state updates repaint controls without calling the menu's show method.
// Intercept only individual FemBabe buttons, leaving actions and UIKit intact.
static char persistentClassKey,persistentFillKey,persistentBusyKey,persistentFillEnabledKey,connectButtonKey;
// The native panel paints connectButton red while connected ("tap to disconnect"). Keep it the same
// dark blue as the Gallery button instead of the maroon reset colour used for real stop/reset buttons.
static BOOL isConnectButton(UIButton *button){
 NSNumber *cached=objc_getAssociatedObject(button,&connectButtonKey);if(cached)return cached.boolValue;
 BOOL found=NO;
 for(id target in button.allTargets)for(NSString *action in [button actionsForTarget:target forControlEvent:UIControlEventTouchUpInside])if([action isEqualToString:@"connectTapped"])found=YES;
 objc_setAssociatedObject(button,&connectButtonKey,@(found),OBJC_ASSOCIATION_RETAIN_NONATOMIC);return found;
}
static Class persistentBase(id button){return objc_getAssociatedObject(button,&persistentClassKey);}
// Stream / USB / Gallery: colour comes from the panel's menuMode (1 = USB, 2 = Gallery, else Stream),
// never from a remembered colour, so tapping a mode always turns that one lime and the others light blue.
static NSHashTable *modeButtons;
static NSInteger modeIndexForButton(UIButton *button){
 NSString *t=(button.currentTitle?:button.currentAttributedTitle.string).lowercaseString;
 if(!t.length||t.length>24)return -1;
 if([t containsString:@"gallery"])return 2;
 if([t containsString:@"usb"])return 1;
 if([t containsString:@"stream"])return 0;
 return -1;
}
static UIColor *modeFill(UIButton *button){
 NSInteger index=modeIndexForButton(button);if(index<0)return nil;
 if(!modeButtons)modeButtons=[NSHashTable weakObjectsHashTable];
 [modeButtons addObject:button];
 id panel=seenPanel;SEL sel=sel_registerName("menuMode");
 if(!panel||![panel respondsToSelector:sel])return nil;
 NSInteger mode=((NSInteger(*)(id,SEL))objc_msgSend)(panel,sel);
 NSInteger current=(mode==1||mode==2)?mode:0;
 return index==current?actionBlue():neutralButton();
}
static BOOL isDisableButton(UIButton *button){
 NSString *t=(button.currentTitle?:button.currentAttributedTitle.string).lowercaseString;
 return [t containsString:@"disable"];
}
// The native panel drops the outline (and fades Connected) on selected buttons; keep both on every button.
static void keepOutline(UIButton *button){
 applyOutlineRing(button,pillBorderColor(button.backgroundColor),2);
 if(isConnectButton(button)&&button.alpha<1)button.alpha=1;
}
static void persistentBackground(UIButton *self,SEL cmd,UIColor *color){
 if(![objc_getAssociatedObject(self,&persistentFillEnabledKey) boolValue]){
  ((void(*)(id,SEL,id))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,color);return;
 }
 UIColor *fixed=objc_getAssociatedObject(self,&fixedFillKey);
 if(fixed){((void(*)(id,SEL,id))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,fixed);return;}
 UIColor *fill=objc_getAssociatedObject(self,&persistentFillKey)?:neutralButton();
 if(![objc_getAssociatedObject(self,&persistentBusyKey) boolValue]){
  CGFloat r=0,g=0,b=0,a=0;
  if([color getRed:&r green:&g blue:&b alpha:&a]){
   BOOL neutral=fabs(r-g)<0.12&&fabs(g-b)<0.12;
   if(neutral)fill=neutralButton();
   else if(r>g*1.4&&r>b*1.25)fill=isConnectButton(self)?actionBlue():resetButton();
   else if(b>r*1.3&&b>g*1.15)fill=actionBlue();
  }
  if(isDisableButton(self))fill=resetButton();
  UIColor *mode=modeFill(self);if(mode)fill=mode;
  objc_setAssociatedObject(self,&persistentFillKey,fill,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 }
 ((void(*)(id,SEL,id))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,fill);
 keepOutline(self);
 queueOutline(self);   // again just before the frame is committed, after the native update finishes
}
static void persistentTitle(id self,SEL cmd,NSString *title,UIControlState state){
 ((void(*)(id,SEL,id,UIControlState))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,brandText(title),state);
}
static void persistentTitleColor(id self,SEL cmd,UIColor *color,UIControlState state){
 UIColor *readable=(state&UIControlStateDisabled)&&!isConnectButton(self)?[UIColor colorWithWhite:0.78 alpha:1]:UIColor.whiteColor;
 ((void(*)(id,SEL,id,UIControlState))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,readable,state);
}
static void persistentTint(id self,SEL cmd,UIColor *color){
 ((void(*)(id,SEL,id))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,UIColor.whiteColor);
}
static void persistentAttributedTitle(id self,SEL cmd,NSAttributedString *title,UIControlState state){
 NSMutableAttributedString *clean=[title mutableCopy];
 if(clean){NSString *text=brandText(clean.string);if(![text isEqualToString:clean.string])[clean replaceCharactersInRange:NSMakeRange(0,clean.length) withString:text];
  [clean addAttribute:NSForegroundColorAttributeName value:(state&UIControlStateDisabled?[UIColor colorWithWhite:0.78 alpha:1]:UIColor.whiteColor) range:NSMakeRange(0,clean.length)];}
 ((void(*)(id,SEL,id,UIControlState))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd,clean,state);
}
static void persistentLayout(UIButton *self,SEL cmd){
 ((void(*)(id,SEL))class_getMethodImplementation(persistentBase(self),cmd))(self,cmd);
 if(![objc_getAssociatedObject(self,&persistentFillEnabledKey) boolValue])return;
 UIColor *fill=objc_getAssociatedObject(self,&persistentFillKey)?:neutralButton();
 // Do not mutate titles/backgrounds from layoutSubviews: that would schedule
 // another layout indefinitely. Native state changes already pass the setters.
 [CATransaction begin];[CATransaction setDisableActions:YES];
 for(CALayer *layer in self.layer.sublayers)if([layer isKindOfClass:CAGradientLayer.class]){
  NSArray *colors=@[(id)fill.CGColor,(id)fill.CGColor];
  if(![((CAGradientLayer*)layer).colors isEqualToArray:colors])((CAGradientLayer*)layer).colors=colors;
 }
 keepOutline(self);
 [CATransaction commit];
}
static void protectButtonUpdates(UIButton *button,BOOL fill){
 if(objc_getAssociatedObject(button,&persistentClassKey))return;
 Class base=object_getClass(button);
 NSString *name=[@"FemBabeReadable_" stringByAppendingString:NSStringFromClass(base)];Class c=NSClassFromString(name);
 if(!c){c=objc_allocateClassPair(base,name.UTF8String,0);if(!c)return;
  for(NSString *name in @[@"setBackgroundColor:",@"layoutSubviews",@"setTitle:forState:",@"setAttributedTitle:forState:",@"setTitleColor:forState:",@"setTintColor:"]){
   SEL sel=NSSelectorFromString(name);Method m=class_getInstanceMethod(base,sel);
   IMP imp=[name isEqualToString:@"setBackgroundColor:"]?(IMP)persistentBackground:[name isEqualToString:@"layoutSubviews"]?(IMP)persistentLayout:[name isEqualToString:@"setTitle:forState:"]?(IMP)persistentTitle:[name isEqualToString:@"setTitleColor:forState:"]?(IMP)persistentTitleColor:[name isEqualToString:@"setTintColor:"]?(IMP)persistentTint:(IMP)persistentAttributedTitle;
   if(m)class_addMethod(c,sel,imp,method_getTypeEncoding(m));
  }objc_registerClassPair(c);
 }
 objc_setAssociatedObject(button,&persistentClassKey,base,OBJC_ASSOCIATION_ASSIGN);
 objc_setAssociatedObject(button,&persistentFillEnabledKey,@(fill),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 objc_setAssociatedObject(button,&persistentFillKey,button.backgroundColor?:neutralButton(),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 object_setClass(button,c);
}
#import "FBPanelCPU.h"
static void themeView(UIView *v){
 if(![v isKindOfClass:UIView.class])return;
 if([v isKindOfClass:UISwitch.class]){
  UISwitch *control=(id)v;control.onTintColor=[UIColor colorWithRed:0.16 green:0.78 blue:0.35 alpha:1];
  control.thumbTintColor=UIColor.whiteColor;control.tintColor=[UIColor colorWithWhite:0.78 alpha:1];
  control.backgroundColor=UIColor.clearColor;return;
 }
 if([v isKindOfClass:FemBabeAvatarView.class])return;
 v.tintColor=bubbleOutline();
 BOOL panel=v.layer.cornerRadius>=20&&v.bounds.size.width>=180&&v.bounds.size.height>=100&&![v isKindOfClass:UIControl.class];
 if(panel){v.backgroundColor=panelSurface();v.alpha=1;v.layer.opacity=1;v.opaque=YES;v.clipsToBounds=YES;themeLayers(v.layer,0);
  v.layer.borderColor=bubbleOutline().CGColor;v.layer.borderWidth=2;}   // baby-blue outer border on every big rectangle panel
 if(panel&&[v isKindOfClass:UIVisualEffectView.class]){
   UIVisualEffectView *blur=(id)v;
   blur.effect=nil;
     blur.contentView.backgroundColor=panelSurface();
   blur.layer.borderColor=bubbleOutline().CGColor;
  blur.layer.borderWidth=2;   // match the 2px purple bubble outlines
 }
 if([v isKindOfClass:UILabel.class]){
    UILabel *label=(id)v;NSString *old=label.text;
    if([old.lowercaseString hasPrefix:@"remaining:"])protectStatusLabel(label);
    NSString *versionText=label.attributedText.string?:label.text;
     if([versionText hasPrefix:@"v4.0."]&&versionText.length<16){
      protectStatusLabel(label);
       label.attributedText=nil;label.text=@"v4.0.27";old=label.text;
     CGRect frame=label.frame;CGFloat parentWidth=label.superview.bounds.size.width;
     // Version and website sit together, centred as one group with a small gap (not pushed to the edges).
     CGFloat versionWidth=ceil([label sizeThatFits:CGSizeMake(200,frame.size.height)].width)+2;
     frame.size.width=versionWidth;frame.origin.x=(parentWidth-versionWidth)/2;
     for(UIView *sibling in label.superview.subviews)if([sibling isKindOfClass:UIButton.class]){
      UIButton *link=(id)sibling;NSString *text=[link titleForState:UIControlStateNormal];
      if([text containsString:@"v.fembabe.org"]&&fabs(CGRectGetMidY(link.frame)-CGRectGetMidY(frame))<18){
       CGRect linkFrame=link.frame;
       CGFloat linkWidth=ceil([link.titleLabel sizeThatFits:CGSizeMake(260,linkFrame.size.height)].width)+4;
       CGFloat gap=12,total=versionWidth+gap+linkWidth,start=MAX(8,(parentWidth-total)/2);
       frame.origin.x=start;
       linkFrame.size.width=linkWidth;linkFrame.origin.x=start+versionWidth+gap;
       link.contentHorizontalAlignment=UIControlContentHorizontalAlignmentLeft;link.frame=linkFrame;break;
      }
     }
     label.frame=frame;
     label.numberOfLines=1;label.adjustsFontSizeToFitWidth=YES;label.minimumScaleFactor=0.7;
     label.lineBreakMode=NSLineBreakByClipping;
    }
   // The branded title uses a separate attributed/symbol rendering path in
   // some native screens. Replace the complete title rather than searching
   // only for an emoji crown in its text.
   NSString *title=[brandText(label.attributedText.string?:old) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
   if([title.lowercaseString hasPrefix:@"fembabe"]&&title.length<36&&CGRectGetMinY(label.frame)<50){
    if(object_getClass(label)==UILabel.class)object_setClass(label,FemBabeTitleLabel.class);
    NSAttributedString *a=label.attributedText,*clean=legacyFreeAttributed(a);
    if(a&&clean!=a)label.attributedText=clean;
    old=label.text;
   }
   if(old){NSString *updated=brandText(old);if(![old isEqualToString:updated])label.text=updated;
   if(paymentText(updated))label.hidden=YES;}
   if(label.attributedText.length){
    NSMutableAttributedString *a=[label.attributedText mutableCopy];
    NSString *updated=brandText(a.string);
    if(![updated isEqualToString:a.string]){[a replaceCharactersInRange:NSMakeRange(0,a.length) withString:updated];label.attributedText=a;}
   }
   // Neutral secondary text stays bright against violet. Preserve colored
   // warnings/status values and disabled alpha owned by the native UI.
   CGFloat r=0,g=0,b=0,alpha=0;
   if([label.textColor getRed:&r green:&g blue:&b alpha:&alpha]&&fabs(r-g)<0.12&&fabs(g-b)<0.12&&r<0.85){
    UIColor *readable=[UIColor colorWithRed:0.94 green:0.92 blue:0.98 alpha:1];
    label.textColor=readable;
    if(label.attributedText.length){NSMutableAttributedString *a=[label.attributedText mutableCopy];
     [a enumerateAttribute:NSForegroundColorAttributeName inRange:NSMakeRange(0,a.length) options:0 usingBlock:^(id value,NSRange range,BOOL *stop){
      CGFloat ar=0,ag=0,ab=0,aa=0;
      if(!value||([value isKindOfClass:UIColor.class]&&[value getRed:&ar green:&ag blue:&ab alpha:&aa]&&fabs(ar-ag)<0.12&&fabs(ag-ab)<0.12))
       [a addAttribute:NSForegroundColorAttributeName value:readable range:range];
     }];label.attributedText=a;
    }
   }
 }
 if([v isKindOfClass:UIButton.class]){
  UIButton *b=(id)v;
  fbFindGPS(b);
  for(NSNumber *state in @[@0,@1,@2,@4]){NSString *old=[b titleForState:state.unsignedIntegerValue];if(old){NSString *updated=brandText(old);if(![updated isEqualToString:old])[b setTitle:updated forState:state.unsignedIntegerValue];if(paymentText(updated))b.hidden=YES;}}
  if([[b titleForState:UIControlStateNormal].lowercaseString containsString:@"contact support"]){
   [b removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
   // Route only this tweak-owned button; no global URL interception.
   Class c=NSClassFromString(@"AVSPresentationController");id target=get(c,"shared");
   if(target)[b addTarget:target action:sel_registerName("fembabeOpenSupport") forControlEvents:UIControlEventTouchUpInside];
  }
  CGFloat w=CGRectGetWidth(b.bounds),h=CGRectGetHeight(b.bounds);
     if([b viewWithTag:0x46424156]){avatarButton(b);return;}
     CGFloat red=0,green=0,blue=0,alpha=0;
     BOOL swatch=w<=30&&h<=30&&[b.backgroundColor getRed:&red green:&green blue:&blue alpha:&alpha]&&alpha>=0.99&&(green>0.8||blue>0.8)&&red<0.15;
      if(w>=28&&h>=27&&!swatch){
       UIColor *fill=modeFill(b)?:objc_getAssociatedObject(b,&persistentFillKey)?:buttonRoleFill(b);
       objc_setAssociatedObject(b,&persistentBusyKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
       applyButtonFill(b,fill);protectButtonUpdates(b,YES);
       objc_setAssociatedObject(b,&persistentBusyKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      }
      else b.tintColor=UIColor.whiteColor;
      if([[b titleForState:UIControlStateNormal] containsString:@"v.fembabe.org"]){
       // The footer link is text-only: protect its text without changing its fill.
       for(NSNumber *state in @[@0,@1,@2,@4]){NSString *text=[b titleForState:state.unsignedIntegerValue];if(text)[b setTitle:brandText(text) forState:state.unsignedIntegerValue];}
       protectButtonUpdates(b,NO);
      }
     if(crownImage([b imageForState:UIControlStateNormal]))[b setImage:headerHeart() forState:UIControlStateNormal];
  }
  if([v isKindOfClass:UIImageView.class]&&v.tag!=0x46424156){UIImageView *image=(id)v;if(crownImage(image.image)){
   image.image=headerHeart();image.contentMode=UIViewContentModeScaleAspectFit;image.clipsToBounds=YES;
 }}
 if([v isKindOfClass:UISlider.class])((UISlider*)v).minimumTrackTintColor=purple();
 // Stop at leaf controls. Their private background/track views are not panels.
 if([v isKindOfClass:UIButton.class]||[v isKindOfClass:UITextField.class]||[v isKindOfClass:UISlider.class])return;
 for(UIView *child in v.subviews)themeView(child);
}
// The floating window must be branded before UIKit can expose its first frame.
// Own-class overrides avoid changing UIKit behavior for other apps/windows.
static IMP floatingSetHidden,floatingMakeVisible,floatingAddSubview;
static void prepareFloatingChildren(UIView *view){
 if([view isKindOfClass:UIButton.class]){avatarButton((id)view);return;}
 for(UIView *child in view.subviews)prepareFloatingChildren(child);
}
static void prepareFloatingWindow(UIWindow *window){
 [CATransaction begin];[CATransaction setDisableActions:YES];
 prepareFloatingChildren(window);
 [CATransaction commit];
}
static void floatingHidden(UIWindow *self,SEL cmd,BOOL hidden){
 if(!hidden)prepareFloatingWindow(self);
 ((void(*)(id,SEL,BOOL))floatingSetHidden)(self,cmd,hidden);
}
static void floatingVisible(UIWindow *self,SEL cmd){
 prepareFloatingWindow(self);
 ((void(*)(id,SEL))floatingMakeVisible)(self,cmd);
}
static void floatingSubview(UIWindow *self,SEL cmd,UIView *view){
 // Decorate before attaching the button to a possibly already-visible window.
 prepareFloatingChildren(view);
 ((void(*)(id,SEL,id))floatingAddSubview)(self,cmd,view);
}
static BOOL installFloatingFirstFrame(void){
 static BOOL installed;
 if(installed)return YES;
 Class c=NSClassFromString(@"AVSPassthroughWindow");if(!c)return NO;
 Method hidden=class_getInstanceMethod(c,@selector(setHidden:));
 Method visible=class_getInstanceMethod(c,@selector(makeKeyAndVisible));
 Method add=class_getInstanceMethod(c,@selector(addSubview:));
 if(!hidden||!visible||!add)return NO;
 floatingSetHidden=method_getImplementation(hidden);floatingMakeVisible=method_getImplementation(visible);floatingAddSubview=method_getImplementation(add);
 // AVSPassthroughWindow inherits these methods; add overrides on that class only.
 if(!class_addMethod(c,@selector(setHidden:),(IMP)floatingHidden,method_getTypeEncoding(hidden)))return NO;
 class_addMethod(c,@selector(makeKeyAndVisible),(IMP)floatingVisible,method_getTypeEncoding(visible));
 class_addMethod(c,@selector(addSubview:),(IMP)floatingSubview,method_getTypeEncoding(add));
 installed=YES;return YES;
}
typedef struct {Class cls;SEL sel;IMP original;} ThemeHook;
static ThemeHook themeHooks[48];static unsigned themeHookCount;
static IMP savedThemeIMP(id self,SEL cmd){for(unsigned i=0;i<themeHookCount;i++)if(themeHooks[i].sel==cmd&&[self isKindOfClass:themeHooks[i].cls])return themeHooks[i].original;return NULL;}
static void clearWindowBackdrop(UIView *view,CGSize windowSize,unsigned depth){
 if(depth>2||[view isKindOfClass:UIControl.class]||[view isKindOfClass:UIVisualEffectView.class])return;
 BOOL fullSize=view.bounds.size.width>=windowSize.width-2&&view.bounds.size.height>=windowSize.height-2&&view.layer.cornerRadius<10;
 if(!fullSize)return;
 view.backgroundColor=UIColor.clearColor;
 for(UIView *child in view.subviews)clearWindowBackdrop(child,windowSize,depth+1);
}
static void themeGPSView(UIView *view){
 if(![view isKindOfClass:UIView.class])return;
 // MapKit owns its rendering, annotations and legal/attribution controls.
 Class map=NSClassFromString(@"MKMapView");if(map&&[view isKindOfClass:map])return;
 if([view isKindOfClass:UIVisualEffectView.class]){
  UIVisualEffectView *blur=(id)view;blur.effect=nil;
  blur.backgroundColor=panelSurface();blur.contentView.backgroundColor=panelSurface();
  blur.layer.borderColor=bubbleOutline().CGColor;blur.layer.borderWidth=2;   // match the 2px purple bubble outlines
 }
 if([view isKindOfClass:UITextField.class]){
  UITextField *field=(id)view;field.backgroundColor=purpleHighlight();field.textColor=UIColor.whiteColor;
  field.tintColor=UIColor.whiteColor;field.layer.borderColor=bubbleOutline().CGColor;field.layer.borderWidth=1;
  NSString *placeholder=field.attributedPlaceholder.string?:field.placeholder;
  if(placeholder.length)field.attributedPlaceholder=[[NSAttributedString alloc]initWithString:placeholder attributes:@{NSForegroundColorAttributeName:[UIColor colorWithWhite:1 alpha:0.8]}];
  return;
 }
 if([view isKindOfClass:UISegmentedControl.class]){
  UISegmentedControl *segments=(id)view;segments.backgroundColor=purpleHighlight();segments.selectedSegmentTintColor=actionBlue();
  for(NSNumber *state in @[@(UIControlStateNormal),@(UIControlStateSelected)])[segments setTitleTextAttributes:@{NSForegroundColorAttributeName:UIColor.whiteColor} forState:state.unsignedIntegerValue];
  return;
 }
 if([view isKindOfClass:UIControl.class]||[view isKindOfClass:UILabel.class]){themeView(view);return;}
 // Paint only the GPS-owned surface layers, then walk its own controls.
 for(CALayer *layer in view.layer.sublayers)if([layer isKindOfClass:CAGradientLayer.class])((CAGradientLayer*)layer).colors=@[(id)panelSurface().CGColor,(id)purpleHighlight().CGColor];
 for(UIView *child in view.subviews)themeGPSView(child);
}
static void themeGPSController(id owner){
 for(const char **p=(const char*[]){"panelView","miniView",NULL};*p;p++){
  UIView *surface=get(owner,*p);if(![surface isKindOfClass:UIView.class])continue;
  surface.backgroundColor=panelSurface();themeGPSView(surface);
 }
}
static void themeOwnedWindows(id self){
 if([self isKindOfClass:NSClassFromString(@"AVSMapController")]){themeGPSController(self);return;}
 if([objc_getAssociatedObject(self,&themeRefreshingKey) boolValue])return;
 objc_setAssociatedObject(self,&themeRefreshingKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 NSMutableSet *visited=[NSMutableSet set];
 for(const char **p=(const char*[]){"window","menuWindow","panelWindow","buttonWindow","mediaListWindow","alertHostWindow",NULL};*p;p++){
  UIWindow *window=get(self,*p);if(![window isKindOfClass:UIWindow.class])continue;
  if([window isKindOfClass:NSClassFromString(@"AVSPassthroughWindow")]){prepareFloatingWindow(window);continue;}
   clearWindowBackdrop(window,window.bounds.size,0);themeView(window);
   [visited addObject:window];
  }
 for(const char **p=(const char*[]){"blurView","panelBlur",NULL};*p;p++){
  UIView *surface=get(self,*p);if(![surface isKindOfClass:UIView.class])continue;
  // Window traversal already visited panels attached to that window.
  if(!surface.window||![visited containsObject:surface.window])themeView(surface);
 }
 protectStatusLabel(get(self,"_avs_cfg_statusLabel"));
 lockHidden(get(self,"walletButton"));
   UIButton *floating=get(self,"floatingButton");if([floating isKindOfClass:UIButton.class]){avatarButton(floating);}
 objc_setAssociatedObject(self,&themeRefreshingKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static NSHashTable *preCommitOwners,*preCommitButtons;
static void themeOwnedWindows(id self);
static void keepOutline(UIButton *button);
static void preCommitFlush(CFRunLoopObserverRef observer,CFRunLoopActivity activity,void *info){
 if(preCommitButtons.count){NSArray *buttons=preCommitButtons.allObjects;[preCommitButtons removeAllObjects];for(UIButton *b in buttons)keepOutline(b);}
 if(preCommitOwners.count){NSArray *owners=preCommitOwners.allObjects;[preCommitOwners removeAllObjects];
  for(id owner in owners){objc_setAssociatedObject(owner,&themeQueuedKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);themeOwnedWindows(owner);}}
}
static void ensurePreCommitObserver(void){
 static CFRunLoopObserverRef observer;if(observer)return;
 preCommitOwners=[NSHashTable weakObjectsHashTable];preCommitButtons=[NSHashTable weakObjectsHashTable];
 observer=CFRunLoopObserverCreate(NULL,kCFRunLoopBeforeWaiting|kCFRunLoopExit,YES,1999000,preCommitFlush,NULL);
 CFRunLoopAddObserver(CFRunLoopGetMain(),observer,kCFRunLoopCommonModes);
}
static void queueOutline(UIButton *button){
 if(![NSThread isMainThread]){__weak UIButton *w=button;dispatch_async(dispatch_get_main_queue(),^{UIButton *b=w;if(b)keepOutline(b);});return;}
 ensurePreCommitObserver();[preCommitButtons addObject:button];
}
static void queueThemeRefresh(id owner){
 if(!owner||[objc_getAssociatedObject(owner,&themeQueuedKey) boolValue]||[objc_getAssociatedObject(owner,&themeRefreshingKey) boolValue])return;
 if(![NSThread isMainThread]){dispatch_async(dispatch_get_main_queue(),^{queueThemeRefresh(owner);});return;}
 objc_setAssociatedObject(owner,&themeQueuedKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 ensurePreCommitObserver();[preCommitOwners addObject:owner];
}
static void layoutActivationButtons(id owner){
 if(![owner respondsToSelector:sel_registerName("currentMode")]||integerValue(owner,"currentMode")!=0)return;
 UIButton *activate=get(owner,"accessButton"),*bot=get(owner,"loginForgotButton");
 UITextField *input=objc_getAssociatedObject(owner,&inputKey);
 if(![activate isKindOfClass:UIButton.class]||![bot isKindOfClass:UIButton.class])return;
 for(UIButton *button in @[activate,bot]){
  UIView *parent=button.superview;if(!parent)continue;
  CGFloat width=MIN(200,MAX(0,parent.bounds.size.width-40));
  CGRect frame=button.frame;frame.size=CGSizeMake(width,44);
  frame.origin.x=CGRectGetMidX(parent.bounds)-width/2;
  if(button==activate&&input.superview==parent)frame.origin.y=CGRectGetMaxY(input.frame)+14;
  if(button==bot)frame.origin.y=CGRectGetMaxY(parent.bounds)-frame.size.height-12;
  button.frame=frame;
  button.configuration=nil;
  for(NSNumber *state in @[@0,@1,@2,@4]){[button setAttributedTitle:nil forState:state.unsignedIntegerValue];[button setImage:nil forState:state.unsignedIntegerValue];}
  button.contentHorizontalAlignment=UIControlContentHorizontalAlignmentCenter;
  button.contentVerticalAlignment=UIControlContentVerticalAlignmentCenter;
  button.contentEdgeInsets=UIEdgeInsetsZero;button.titleEdgeInsets=UIEdgeInsetsZero;
  button.titleLabel.textAlignment=NSTextAlignmentCenter;
  button.titleLabel.font=[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  // Activate key: lime green with a medium blue ring; Open FemBabe bot: light blue with the default ring.
  UIColor *fill=button==activate?limeButton():neutralButton();
  objc_setAssociatedObject(button,&fixedFillKey,fill,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if(button==activate)objc_setAssociatedObject(button,&ringColorKey,mediumBlueOutline(),OBJC_ASSOCIATION_RETAIN_NONATOMIC);   // same medium blue as the Disable/Logout outlines
  applyButtonFill(button,fill);
  button.layer.cornerRadius=22;button.clipsToBounds=YES;applyOutlineRing(button,pillBorderColor(fill),2);
  for(CALayer *layer in button.layer.sublayers)if([layer isKindOfClass:CAGradientLayer.class]){layer.frame=button.bounds;layer.cornerRadius=22;}
  [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  [button setTitle:button==activate?@"Activate key":@"Open FemBabe bot" forState:UIControlStateNormal];
 }
 UIView *message=[activate.superview viewWithTag:0x46424558];
 if(message){CGRect frame=message.frame;frame.origin.x=20;frame.size.width=activate.superview.bounds.size.width-40;
  frame.origin.y=CGRectGetMaxY(activate.frame)+10;frame.size.height=MAX(32,MIN(54,CGRectGetMinY(bot.frame)-frame.origin.y-8));message.frame=frame;}
}
static void themeNoArgs(id self,SEL cmd){IMP imp=savedThemeIMP(self,cmd);if(imp)((void(*)(id,SEL))imp)(self,cmd);notePanel(self);themeOwnedWindows(self);}
// The wallet/balance button is hidden in FemBabe. Hiding it after the native draw let it flash for a
// frame (and the native redraw timer re-shows it), so lock it hidden from the moment it is assigned.
static char hiddenBaseKey;
static void lockedSetHidden(UIView *self,SEL cmd,BOOL hidden){
 Class base=objc_getAssociatedObject(self,&hiddenBaseKey);
 ((void(*)(id,SEL,BOOL))class_getMethodImplementation(base,cmd))(self,cmd,YES);
}
static void lockedSetAlpha(UIView *self,SEL cmd,CGFloat alpha){
 Class base=objc_getAssociatedObject(self,&hiddenBaseKey);
 ((void(*)(id,SEL,CGFloat))class_getMethodImplementation(base,cmd))(self,cmd,0);
}
static void lockHidden(UIView *view){
 if(![view isKindOfClass:UIView.class])return;
 view.hidden=YES;view.alpha=0;
 if(objc_getAssociatedObject(view,&hiddenBaseKey))return;
 Class base=object_getClass(view);
 NSString *name=[@"FemBabeHidden_" stringByAppendingString:NSStringFromClass(base)];Class c=NSClassFromString(name);
 if(!c){c=objc_allocateClassPair(base,name.UTF8String,0);if(!c)return;
  Method h=class_getInstanceMethod(base,@selector(setHidden:)),a=class_getInstanceMethod(base,@selector(setAlpha:));
  if(h)class_addMethod(c,@selector(setHidden:),(IMP)lockedSetHidden,method_getTypeEncoding(h));
  if(a)class_addMethod(c,@selector(setAlpha:),(IMP)lockedSetAlpha,method_getTypeEncoding(a));
  objc_registerClassPair(c);}
 objc_setAssociatedObject(view,&hiddenBaseKey,base,OBJC_ASSOCIATION_ASSIGN);
 object_setClass(view,c);
}
static void themeObjectArg(id self,SEL cmd,id value){
 notePanel(self);
 if(cmd==sel_registerName("setWalletButton:"))lockHidden(value);
 if(cmd==sel_registerName("set_avs_cfg_statusLabel:"))protectStatusLabel(value);
 if(cmd==sel_registerName("setFloatingButton:")&&[value isKindOfClass:UIButton.class])avatarButton(value);
 if([value isKindOfClass:UIWindow.class])clearWindowBackdrop(value,[(UIWindow*)value bounds].size,0);
 if(cmd==sel_registerName("showWindow:"))layoutActivationButtons(self);
  IMP imp=savedThemeIMP(self,cmd);if(imp)((void(*)(id,SEL,id))imp)(self,cmd,value);
  if([self isKindOfClass:NSClassFromString(@"AVSMapController")]){themeGPSController(self);return;}
 if([value isKindOfClass:NSClassFromString(@"AVSPassthroughWindow")])prepareFloatingWindow(value);else themeView(value);
  // Setters are called repeatedly while a menu is assembled. Theme the newly
  // supplied view immediately and coalesce the remaining owner traversal.
  queueThemeRefresh(self);
 if(cmd==sel_registerName("showWindow:"))layoutActivationButtons(self);
}
static void addThemeHook(Class c,const char *name,BOOL objectArg){
 Method m=c?class_getInstanceMethod(c,sel_registerName(name)):NULL;
  if(!m||themeHookCount>=sizeof(themeHooks)/sizeof(themeHooks[0])||method_getNumberOfArguments(m)!=(objectArg?3:2))return;
 themeHooks[themeHookCount++]=(ThemeHook){c,sel_registerName(name),method_getImplementation(m)};
 method_setImplementation(m,objectArg?(IMP)themeObjectArg:(IMP)themeNoArgs);
}
static void labels(UIView *v){
 if([v isKindOfClass:UILabel.class]){UILabel*l=(id)v;NSString*t=l.text.lowercaseString;
  if([t isEqual:@"email"]||[t isEqual:@"e-mail"]||[t isEqual:@"activation key"]){l.text=@"ACTIVATION KEY";l.textAlignment=NSTextAlignmentCenter;}
 if([t isEqual:@"password"]||[t isEqual:@"save login & password"])l.hidden=YES;
 NSString *updated=brandText(l.text);if(![updated isEqualToString:l.text])l.text=updated;
 }
 if([v isKindOfClass:UITextField.class]){
  UITextField *field=(id)v;NSString *value=field.text;
  if([value hasSuffix:@"@activation.invalid"])field.text=[value substringToIndex:value.length-@"@activation.invalid".length];
  NSString *placeholder=field.placeholder;if([placeholder hasSuffix:@"@activation.invalid"])field.placeholder=[placeholder substringToIndex:placeholder.length-@"@activation.invalid".length];
 }
 if([v isKindOfClass:UIButton.class]){UIButton*b=(id)v;NSString*t=[b titleForState:UIControlStateNormal].lowercaseString;
   if([t containsString:@"login"]||[t containsString:@"log in"])[b setTitle:@"Activate key" forState:UIControlStateNormal];
 if([t containsString:@"create"]||[t containsString:@"register"])b.hidden=YES;
 for(NSNumber *state in @[@(UIControlStateNormal),@(UIControlStateHighlighted),@(UIControlStateSelected),@(UIControlStateDisabled)]){
  NSString *old=[b titleForState:state.unsignedIntegerValue];NSString *updated=brandText(old);
  if(old&&![old isEqualToString:updated])[b setTitle:updated forState:state.unsignedIntegerValue];
 }
 }
 for(UIView*c in v.subviews)labels(c);
}
static void openWebsite(id self,SEL cmd){
 [[UIApplication sharedApplication] openURL:[NSURL URLWithString:@"https://v.fembabe.org/"] options:@{} completionHandler:nil];
}
static void build(id self,SEL cmd){
  ((void(*)(id,SEL))original)(self,cmd);
  // buildAndShow dispatches multiple screen modes. Transform only the login UI.
  if(integerValue(self,"currentMode")!=0)return;
 UITextField *email=get(self,"_avs_cfg_emailFld"),*pass=get(self,"_avs_cfg_passFld");
  if(![email isKindOfClass:UITextField.class]||![pass isKindOfClass:UITextField.class])return;
  if([email.text hasSuffix:@"@activation.invalid"])email.text=[email.text substringToIndex:email.text.length-@"@activation.invalid".length];
  // The native engine owns an email field and mutates it asynchronously. Keep
  // that credential adapter hidden; the user edits a separate key-only field.
  UITextField *internalEmail=email;
  UITextField *visible=objc_getAssociatedObject(self,&inputKey);
  if(![visible isKindOfClass:UITextField.class]||visible.superview!=internalEmail.superview){
   visible=[[UITextField alloc]initWithFrame:internalEmail.frame];
   visible.font=internalEmail.font;visible.textColor=internalEmail.textColor;
   visible.backgroundColor=internalEmail.backgroundColor;visible.borderStyle=internalEmail.borderStyle;
   visible.layer.cornerRadius=internalEmail.layer.cornerRadius;visible.layer.borderWidth=internalEmail.layer.borderWidth;
   visible.layer.borderColor=bubbleOutline().CGColor;visible.clipsToBounds=YES;
   UIView *padding=[[UIView alloc]initWithFrame:CGRectMake(0,0,12,1)];visible.leftView=padding;visible.leftViewMode=UITextFieldViewModeAlways;
   visible.text=internalEmail.text;
   [internalEmail.superview addSubview:visible];
   objc_setAssociatedObject(self,&inputKey,visible,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  internalEmail.hidden=YES;internalEmail.accessibilityLabel=nil;
  email=visible;email.hidden=NO;email.frame=internalEmail.frame;
  email.placeholder=@"Paste activation key";email.accessibilityLabel=@"Activation key";
 email.keyboardType=UIKeyboardTypeASCIICapable;email.autocorrectionType=UITextAutocorrectionTypeNo;
 email.smartDashesType=UITextSmartDashesTypeNo;email.spellCheckingType=UITextSpellCheckingTypeNo;
 email.autocapitalizationType=UITextAutocapitalizationTypeAllCharacters;
 pass.hidden=YES;
  for(const char **p=(const char*[]){"saveCredsCheckbox","loginToggleButton","loginEmailNotice",NULL};*p;p++){UIView*v=get(self,*p);if([v isKindOfClass:UIView.class])v.hidden=YES;}
 UIButton *bot=get(self,"loginForgotButton");
 if([bot isKindOfClass:UIButton.class]){bot.hidden=NO;[bot setTitle:@"Open FemBabe bot" forState:UIControlStateNormal];[bot removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];[bot addTarget:self action:sel_registerName("fembabeOpenBot") forControlEvents:UIControlEventTouchUpInside];}
 UIButton*b=get(self,"accessButton");if([b isKindOfClass:UIButton.class])[b setTitle:@"Activate key" forState:UIControlStateNormal];
 UIView *parent=pass.superview;
 if(parent){
  const NSInteger tag=0x46424558;
  UILabel *message=(id)[parent viewWithTag:tag];
  if(!message){message=[[UILabel alloc]initWithFrame:pass.frame];message.tag=tag;message.numberOfLines=0;message.font=[UIFont systemFontOfSize:13 weight:UIFontWeightMedium];message.textAlignment=NSTextAlignmentCenter;message.adjustsFontSizeToFitWidth=YES;message.minimumScaleFactor=0.85;[parent addSubview:message];}
  message.frame=pass.frame;message.textColor=UIColor.systemOrangeColor;
  message.text=@"Key expired. Renew in the FemBabe bot,\nthen enter your activation key.";
  message.accessibilityLabel=@"Activation key expired. Enter a new key to continue.";
  message.hidden=!keyExpired();
 }
 // Do not expose an internal credential alias as a second credential to users.
 NSString *suffix=@"@activation.invalid";
 if([email.text hasSuffix:suffix])email.text=[email.text substringToIndex:email.text.length-suffix.length];
  UIView*top=email;while(top.superview)top=top.superview;labels(top);themeView(top);layoutActivationButtons(self);
}
static void expiredLogin(id self){
 // A periodic validation must not rebuild a visible form while the user types.
 UIWindow *window=get(self,"window");
 if(integerValue(self,"currentMode")==0&&[window isKindOfClass:UIWindow.class]&&!window.hidden)return;
 SEL sel=sel_registerName("showLogin");
 if([self respondsToSelector:sel])((void(*)(id,SEL))objc_msgSend)(self,sel);
}
static void expiredScreen(id self,SEL cmd){
 if(keyExpired()){expiredLogin(self);return;}
 ((void(*)(id,SEL))originalExpired)(self,cmd);
}
static void walletScreen(id self,SEL cmd){expiredLogin(self);}
static void currencyScreen(id self,SEL cmd){expiredLogin(self);}
static void walletBuild(id self,SEL cmd){expiredLogin(self);}
static void currencyBuild(id self,SEL cmd){expiredLogin(self);}
static void botOnly(id self,SEL cmd){expiredLogin(self);}
static void notice(id owner,NSString*message){
 SEL sel=sel_registerName("showError:");if([owner respondsToSelector:sel])((void(*)(id,SEL,id))objc_msgSend)(owner,sel,message);
}
static NSString *customerError(NSString *message,NSString *lastError){
 NSString *prefix=@"FEMBABE: ";
 if([message hasPrefix:prefix])return [message substringFromIndex:prefix.length];
 NSString *lower=message.lowercaseString;
 if([lastError hasPrefix:prefix]&&(!message.length||[lower containsString:@"unknown error"]||[lower containsString:@"authentication failed"]||[lower containsString:@"0xe09"]))return [lastError substringFromIndex:prefix.length];
 if([lower containsString:@"0xe09"])return @"Invalid activation key. Check the key and try again.";
 return message;
}
typedef struct {Class cls;IMP original;} ErrorMapper;
static ErrorMapper errorMappers[8];static unsigned errorMapperCount;
static NSString *readableCustomerError(id self,SEL cmd,NSString *message){
 NSString *display=customerError(message,nil);if(![display isEqualToString:message])return display;
 for(Class current=object_getClass(self);current;current=class_getSuperclass(current))for(unsigned i=0;i<errorMapperCount;i++)if(current==errorMappers[i].cls)return ((id(*)(id,SEL,id))errorMappers[i].original)(self,cmd,message);
 return @"Activation could not be completed. Please try again.";
}
static void installErrorMappers(void){
  static BOOL installed;if(installed)return;installed=YES;
 // Only FemBabe's own image: objc_copyClassList walked (and realized) every class in SpringBoard.
 Class presentation=NSClassFromString(@"AVSPresentationController");
 const char *image=presentation?class_getImageName(presentation):NULL;
 unsigned count=0;const char **names=image?objc_copyClassNamesForImage(image,&count):NULL;
 for(unsigned i=0;i<count&&errorMapperCount<8;i++){
  Class c=objc_getClass(names[i]);if(!c||strncmp(names[i],"AVS",3)!=0)continue;
  for(unsigned kind=0;kind<2;kind++){
   Class target=kind?object_getClass(c):c;unsigned n=0;Method *methods=class_copyMethodList(target,&n);
   for(unsigned j=0;j<n;j++)if(method_getName(methods[j])==sel_registerName("readableErrorMessage:")&&method_getNumberOfArguments(methods[j])==3){
    if(errorMapperCount<8)errorMappers[errorMapperCount++]=(ErrorMapper){target,method_setImplementation(methods[j],(IMP)readableCustomerError)};break;
   }free(methods);
  }
 }free(names);
}
static IMP originalShowError;
static void cleanError(id self,SEL cmd,NSString *message){
 Class c=NSClassFromString(@"AVSServiceConfiguration");NSString *last=get(get(c,"shared"),"_avs_cfg_lastErr");
 NSString *display=customerError(message,last);
 ((void(*)(id,SEL,id))originalShowError)(self,cmd,brandText(display));
 themeOwnedWindows(self);
}
static void noChannelInvite(id self,SEL cmd){}
static void skipChannelScreen(id self,SEL cmd){
 // Preserve the original continuation when a caller is already in a welcome
 // flow, but never create the promotional channel window.
 SEL next=sel_registerName("welcomeDismissAndContinue");
 if([self respondsToSelector:next])((void(*)(id,SEL))objc_msgSend)(self,next);
}
static void skipChannelBuilder(id self,SEL cmd,id title,id body){
 NSInteger mode=integerValue(self,"currentMode");
 if(mode==13){skipChannelScreen(self,cmd);return;}
 SEL next=sel_registerName("_finishTelegramWindowOpenScreen:");
 if([self respondsToSelector:next])((void(*)(id,SEL,BOOL))objc_msgSend)(self,next,NO);
}
static void login(id self,SEL cmd){
 installErrorMappers();
 if([objc_getAssociatedObject(self,&busyKey) boolValue])return;
 UITextField *visible=visibleInput(get(self,"window"));
 UITextField *email=get(self,"_avs_cfg_emailFld"),*password=get(self,"_avs_cfg_passFld");
 if(!visible||![email isKindOfClass:UITextField.class]||![password isKindOfClass:UITextField.class]){notice(self,@"Reopen the activation overlay and try again.");return;}
 NSString *raw=[visible.text copy];NSString *suffix=@"@activation.invalid";
 if([raw hasSuffix:suffix])raw=[raw substringToIndex:raw.length-suffix.length];
 NSString *key=canonicalKey(raw);
 if(!wireFormat(key)){notice(self,@"Paste an activation key in XXXX-XXXX-XXXX-XXXX format.");return;}
 SEL inflight=sel_registerName("authInFlight");
 if([self respondsToSelector:inflight]&&((BOOL(*)(id,SEL))objc_msgSend)(self,inflight))return;
 // Preserve the original request builder, device proof, response handler,
 // session persistence and original camera authorization checks.
 // The .invalid alias is only an adapter for the original email validation.
 email.text=[key stringByAppendingString:suffix];password.text=key;
 objc_setAssociatedObject(self,&busyKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 ((void(*)(id,SEL))originalLogin)(self,cmd);
 objc_setAssociatedObject(self,&busyKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
// --- Gallery: skip the "Select media / Use saved media / Import new" prompt -----------------------
// Native flow (AVServicesd): galleryTapped -> (saved media exist) -> presentAlertTopmost:alert what:@"gallery_saved".
// "Import new" then runs: [panel hide]; after 0.3 s -> [[AVSLocalDataProvider shared] _avs_dat_picker].
// The 0.3 s matters: opening the picker before the panel finished hiding made imports fail
// ("Import incomplete", 4.0.29). So run the alert's own "Import new" action (exact native path and
// timing); only if that is unavailable, replay the same steps with the same 0.3 s. Else show the alert.
static IMP originalPresentAlertTopmost,originalSetMenuMode;
static BOOL openGalleryPickerDirect(id panel,id alert){
 if([alert isKindOfClass:UIAlertController.class]){
  NSArray *actions=((UIAlertController*)alert).actions;     // built order: use saved, import new, cancel
  if(actions.count==3){
   UIAlertAction *importNew=actions[1];id handler=nil;
   @try{handler=[importNew valueForKey:@"handler"];}@catch(__unused NSException *e){}
   if(handler){void(^run)(UIAlertAction*)=handler;dispatch_async(dispatch_get_main_queue(),^{run(importNew);});return YES;}
  }
 }
 Class provider=NSClassFromString(@"AVSLocalDataProvider");
 SEL hide=sel_registerName("hide"),shared=sel_registerName("shared"),picker=sel_registerName("_avs_dat_picker");
 if(provider&&[panel respondsToSelector:hide]&&[provider respondsToSelector:shared]&&[provider instancesRespondToSelector:picker]){
  ((void(*)(id,SEL))objc_msgSend)(panel,hide);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
   id p=((id(*)(id,SEL))objc_msgSend)(provider,shared);
   if(p)((void(*)(id,SEL))objc_msgSend)(p,picker);
  });
  return YES;
 }
 return NO;
}
static void notePanel(id panel);
static void presentAlertTopmostHook(id self,SEL cmd,id alert,id what){
 notePanel(self);
 if([what isKindOfClass:NSString.class]&&[what isEqualToString:@"gallery_saved"]&&openGalleryPickerDirect(self,alert))return;
 ((void(*)(id,SEL,id,id))originalPresentAlertTopmost)(self,cmd,alert,what);
}
// --- Gallery import: Live Photos ------------------------------------------------------------------
// AVServicesd's importer asks canLoadObjectOfClass:PHLivePhoto first; for camera photos that says YES,
// but loading then fails on iOS 18 ("No loader block available for type com.apple.live-photo-bundle")
// and the importer has no fallback -> "Import incomplete". Answer NO for that one question from
// AVServicesd only, so the photo takes the importer's normal public.image path (verified live).
static IMP originalCanLoadObjectOfClass;
static const void *avsImageBase;
static BOOL canLoadObjectOfClassHook(id self,SEL cmd,Class cls){
 BOOL result=((BOOL(*)(id,SEL,Class))originalCanLoadObjectOfClass)(self,cmd,cls);
 if(!result||!avsImageBase)return result;
 static Class livePhoto;if(!livePhoto)livePhoto=NSClassFromString(@"PHLivePhoto");
 if(!livePhoto||cls!=livePhoto)return result;
 Dl_info info;
 if(dladdr(__builtin_return_address(0),&info)&&info.dli_fbase==avsImageBase)return NO;
 return result;
}
// --- Gallery: repaint the floating bubble when the mode changes -----------------------------------
static void refreshFloatingAvatar(void){
 UIButton *floating=seenFloatingButton;
 if([floating isKindOfClass:UIButton.class])avatarButton(floating);
}
static void notePanel(id panel){
 Class cls=NSClassFromString(@"AVSPreferencePanel");
 if(!cls||![panel isKindOfClass:cls]||seenPanel==panel)return;
 seenPanel=panel;
 dispatch_async(dispatch_get_main_queue(),^{refreshFloatingAvatar();});   // first sighting: paint the current mode
}
// Version footer (website link): brand its text synchronously as it is built, so the legacy text is
// never drawn. Supports both a void and a CGFloat (next y) return.
static IMP originalFooterVoid,originalFooterDouble;
static void brandFooterDepth(UIView *content,unsigned depth);
static void brandFooter(UIView *content){brandFooterDepth(content,0);}
static void brandFooterDepth(UIView *content,unsigned depth){
 if(![content isKindOfClass:UIView.class]||depth>4)return;
 for(UIView *v in content.subviews){
  if(![v isKindOfClass:UIButton.class]&&![v isKindOfClass:UILabel.class]){brandFooterDepth(v,depth+1);continue;}
  if([v isKindOfClass:UIButton.class]){UIButton *b=(id)v;
   for(NSNumber *state in @[@0,@1,@2,@4]){UIControlState st=state.unsignedIntegerValue;
    NSString *t=[b titleForState:st];NSString *n=brandText(t);if(t&&![n isEqualToString:t])[b setTitle:n forState:st];
    NSAttributedString *at=[b attributedTitleForState:st];
    if(at.length){NSString *an=brandText(at.string);if(![an isEqualToString:at.string]){NSMutableAttributedString *m=[at mutableCopy];[m replaceCharactersInRange:NSMakeRange(0,m.length) withString:an];[b setAttributedTitle:m forState:st];}}}
  }else if([v isKindOfClass:UILabel.class]){UILabel *l=(id)v;
   if(l.attributedText.length){NSString *an=brandText(l.attributedText.string);if(![an isEqualToString:l.attributedText.string]){NSMutableAttributedString *m=[l.attributedText mutableCopy];[m replaceCharactersInRange:NSMakeRange(0,m.length) withString:an];l.attributedText=m;}}
   else if(l.text){NSString *n=brandText(l.text);if(![n isEqualToString:l.text])l.text=n;}
  }
 }
}
static void footerVoid(id self,SEL cmd,UIView *content,double y,double width){
 ((void(*)(id,SEL,id,double,double))originalFooterVoid)(self,cmd,content,y,width);brandFooter(content);
}
static double footerDouble(id self,SEL cmd,UIView *content,double y,double width){
 double next=((double(*)(id,SEL,id,double,double))originalFooterDouble)(self,cmd,content,y,width);brandFooter(content);return next;
}
static NSString *legacyFree(NSString *text){
 if(![text isKindOfClass:NSString.class]||text.length<4)return text;
 if([text rangeOfString:@"vcam" options:NSCaseInsensitiveSearch].location==NSNotFound)return text;
 NSString *legacy=[@"lord" stringByAppendingString:@"vcam"];
 for(NSString *prefix in @[@"https://www.",@"https://",@"http://www.",@"http://",@"www.",@""]){
  NSString *host=[NSString stringWithFormat:@"%@%@.com",prefix,legacy];
  text=[text stringByReplacingOccurrencesOfString:host withString:([prefix hasPrefix:@"http"]?@"https://v.fembabe.org":@"v.fembabe.org") options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
 }
 return [text stringByReplacingOccurrencesOfString:legacy withString:@"FemBabe" options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
}
static BOOL crownSymbol(UIImage *image){
 if(!image||![image respondsToSelector:@selector(isSymbolImage)]||!image.isSymbolImage)return NO;
 return [[image.description lowercaseString] containsString:@"crown"];
}
static NSAttributedString *legacyFreeAttributed(NSAttributedString *text){
 if(![text isKindOfClass:NSAttributedString.class]||text.length<4)return text;
 NSString *raw=text.string;
 BOOL legacyName=[raw rangeOfString:@"vcam" options:NSCaseInsensitiveSearch].location!=NSNotFound;
 BOOL symbols=[raw rangeOfString:@"\uFFFC"].location!=NSNotFound;
 if(!legacyName&&!symbols)return text;
 NSMutableAttributedString *m=[text mutableCopy];
 // Native panel header: "<name> [camera symbol] [crown symbol]". Keep it as the native code draws it
 // (font + camera symbol) so a native rebuild looks identical; only normalise the name here, the crown
 // attachment becomes the heart below.
 if(symbols&&text.length<36)
  [m.mutableString replaceOccurrencesOfString:@"fembabe" withString:@"FemBabe" options:NSCaseInsensitiveSearch range:NSMakeRange(0,m.length)];
 NSString *legacy=[@"lord" stringByAppendingString:@"vcam"];
 for(NSString *prefix in @[@"https://www.",@"https://",@"http://www.",@"http://",@"www.",@""]){
  NSString *host=[NSString stringWithFormat:@"%@%@.com",prefix,legacy];
  [m.mutableString replaceOccurrencesOfString:host withString:([prefix hasPrefix:@"http"]?@"https://v.fembabe.org":@"v.fembabe.org") options:NSCaseInsensitiveSearch range:NSMakeRange(0,m.length)];
 }
 [m.mutableString replaceOccurrencesOfString:legacy withString:@"FemBabe" options:NSCaseInsensitiveSearch range:NSMakeRange(0,m.length)];
 [m enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0,m.length) options:0 usingBlock:^(id value,NSRange range,BOOL *stop){
  if([value isKindOfClass:NSTextAttachment.class]&&crownSymbol(((NSTextAttachment*)value).image)){
   NSTextAttachment *heart=[NSTextAttachment new];heart.image=headerHeart();heart.bounds=((NSTextAttachment*)value).bounds;
   if(CGRectIsEmpty(heart.bounds))heart.bounds=CGRectMake(0,-3,18,18);
   [m addAttribute:NSAttachmentAttributeName value:heart range:range];
  }
 }];
 return [m isEqualToAttributedString:text]?text:m;
}
static IMP origLabelText,origLabelAttr,origButtonTitle,origButtonAttr;
static void labelSetText(UILabel *self,SEL cmd,NSString *t){((void(*)(id,SEL,id))origLabelText)(self,cmd,legacyFree(t));}
static void labelSetAttr(UILabel *self,SEL cmd,NSAttributedString *t){((void(*)(id,SEL,id))origLabelAttr)(self,cmd,legacyFreeAttributed(t));}
static void buttonSetTitle(UIButton *self,SEL cmd,NSString *t,UIControlState st){((void(*)(id,SEL,id,UIControlState))origButtonTitle)(self,cmd,legacyFree(t),st);}
static void buttonSetAttr(UIButton *self,SEL cmd,NSAttributedString *t,UIControlState st){((void(*)(id,SEL,id,UIControlState))origButtonAttr)(self,cmd,legacyFreeAttributed(t),st);}
static IMP origLabelDraw,origImageSet;
static void labelDraw(UILabel *self,SEL cmd,CGRect rect){
 NSAttributedString *a=self.attributedText;
 if(a.length>=4&&[a.string rangeOfString:@"vcam" options:NSCaseInsensitiveSearch].location!=NSNotFound){
  NSAttributedString *clean=legacyFreeAttributed(a);
  // Header title (name + camera + crown symbols): use the same final title the theme pass sets,
  // so there is no second change afterwards.
  if(a.length<36&&[a.string containsString:@"\uFFFC"]&&[[clean.string.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] hasPrefix:@"fembabe"])
   ((void(*)(id,SEL,id))origLabelText)(self,@selector(setText:),@"FemBabe 📷 🤍");
  else ((void(*)(id,SEL,id))origLabelAttr)(self,@selector(setAttributedText:),clean);
 }
 ((void(*)(id,SEL,CGRect))origLabelDraw)(self,cmd,rect);
}
static void imageSet(UIImageView *self,SEL cmd,UIImage *image){
 if(crownSymbol(image))image=headerHeart();
 ((void(*)(id,SEL,id))origImageSet)(self,cmd,image);
}
static void installLegacyTextFilter(void){
 static BOOL done;if(done)return;done=YES;
 Method m;
 if((m=class_getInstanceMethod(UIImageView.class,@selector(setImage:))))origImageSet=method_setImplementation(m,(IMP)imageSet);
 if((m=class_getInstanceMethod(UILabel.class,@selector(setText:))))origLabelText=method_setImplementation(m,(IMP)labelSetText);
 if((m=class_getInstanceMethod(UILabel.class,@selector(setAttributedText:))))origLabelAttr=method_setImplementation(m,(IMP)labelSetAttr);
 if((m=class_getInstanceMethod(UIButton.class,@selector(setTitle:forState:))))origButtonTitle=method_setImplementation(m,(IMP)buttonSetTitle);
 if((m=class_getInstanceMethod(UIButton.class,@selector(setAttributedTitle:forState:))))origButtonAttr=method_setImplementation(m,(IMP)buttonSetAttr);
}
static void installFooterHook(Class cls){
 if(!cls)return;
 Method m=class_getInstanceMethod(cls,sel_registerName("addVersionFooterToContent:atY:innerWidth:"));if(!m)return;
 const char *t=method_getTypeEncoding(m);if(!t||method_getNumberOfArguments(m)!=5)return;
 if(t[0]==118&&!originalFooterVoid)originalFooterVoid=method_setImplementation(m,(IMP)footerVoid);          // 'v'
 else if(t[0]==100&&!originalFooterDouble)originalFooterDouble=method_setImplementation(m,(IMP)footerDouble); // 'd'
}
static void setMenuModeHook(id self,SEL cmd,NSInteger mode){
 [CATransaction begin];
 ((void(*)(id,SEL,NSInteger))originalSetMenuMode)(self,cmd,mode);
 notePanel(self);
 themeOwnedWindows(self);
 for(UIButton *b in modeButtons.allObjects){UIColor *fill=modeFill(b);if(!fill)continue;
  objc_setAssociatedObject(b,&persistentFillKey,fill,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(b,&persistentBusyKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  applyButtonFill(b,fill);
  objc_setAssociatedObject(b,&persistentBusyKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  keepOutline(b);}
 [CATransaction commit];
 queueThemeRefresh(self);   // catch anything the native code changes later in this run-loop turn
 dispatch_async(dispatch_get_main_queue(),^{refreshFloatingAvatar();});
}
// Shutter photo with a rotated gallery source (Rotate left/right = 90/270 degrees).
// AVServicesd serves the raw, unrotated source frame for the shutter (AVServicesd+0xa5e8c, only caller is the
// photo-request handler). The camera side rotates it inside a box of the frame's own shape, so a non-square frame
// turned 90 degrees keeps only its middle square. Serving it centred on a black square canvas keeps it whole.
static __weak id rotationOwner;
static volatile int lastGalleryRotation;
static IMP origCurrentRotation,origSetCurrentRotation;
static int currentRotationHook(id self,SEL cmd){
 rotationOwner=self;
 int r=((int(*)(id,SEL))origCurrentRotation)(self,cmd);lastGalleryRotation=r;return r;
}
static void setCurrentRotationHook(id self,SEL cmd,int r){
 rotationOwner=self;lastGalleryRotation=r;
 ((void(*)(id,SEL,int))origSetCurrentRotation)(self,cmd,r);
}
static int galleryRotation(void){
 id owner=rotationOwner;
 int r=owner?((int(*)(id,SEL))objc_msgSend)(owner,sel_registerName("currentRotation")):lastGalleryRotation;
 return ((r%360)+360)%360;
}
// Render into a pixel buffer and WAIT until the GPU has finished writing it before the buffer is handed to the
// engine/camera. -render:toCVPixelBuffer: can return while the GPU work is still in flight; a zoomed shutter crop
// handed over that early came out with its 1-2 px detail turned to moire in most shots, and pixel-perfect in the
// one shot where a probe happened to lock the buffer right after rendering (which forces completion).
static BOOL renderAndWait(CIContext *context,CIImage *image,CVPixelBufferRef dst,CGRect bounds){
 BOOL done=NO;
 if(@available(iOS 11.0,*)){
  CIRenderDestination *destination=[[CIRenderDestination alloc] initWithPixelBuffer:dst];
  destination.colorSpace=nil;
  NSError *error=nil;
  CIRenderTask *task=[context startTaskToRender:image fromRect:bounds toDestination:destination atPoint:CGPointZero error:&error];
  if(task&&[task waitUntilCompletedAndReturnError:&error])done=YES;
 }
 // The documented completion wait is the success path. Only if the task API is unavailable or fails is the
 // synchronous render used, and then the frame counts as finished only if a CPU lock (which waits for pending GPU
 // writes to the IOSurface) also succeeds. Anything else reports failure, and the caller serves the normal photo.
 if(done)return YES;
 @try{[context render:image toCVPixelBuffer:dst bounds:bounds colorSpace:nil];}@catch(__unused NSException *e){return NO;}
 if(CVPixelBufferLockBaseAddress(dst,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess)return NO;
 CVPixelBufferUnlockBaseAddress(dst,kCVPixelBufferLock_ReadOnly);
 return YES;
}
static CVPixelBufferRef squareCanvasCopy(CVPixelBufferRef src){
 size_t w=CVPixelBufferGetWidth(src),h=CVPixelBufferGetHeight(src),side=MAX(w,h);
 if(w<2||h<2||w==h||side>8192)return NULL;
 CVPixelBufferRef dst=NULL;
 NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
 if(CVPixelBufferCreate(kCFAllocatorDefault,side,side,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)attrs,&dst)!=kCVReturnSuccess||!dst)return NULL;
 static CIContext *context;static dispatch_once_t once;
 dispatch_once(&once,^{context=[CIContext contextWithOptions:@{kCIContextWorkingColorSpace:NSNull.null,kCIContextOutputColorSpace:NSNull.null,kCIContextCacheIntermediates:@NO}];});
 @autoreleasepool{
  CIImage *image=[CIImage imageWithCVPixelBuffer:src];
  if(!image){CVPixelBufferRelease(dst);return NULL;}
  CIImage *black=[[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]] imageByCroppingToRect:CGRectMake(0,0,side,side)];
  CGFloat dx=floor((side-w)/2.0),dy=floor((side-h)/2.0);
  CIImage *placed=[[image imageByApplyingTransform:CGAffineTransformMakeTranslation(dx,dy)] imageByCompositingOverImage:black];
  if(!renderAndWait(context,placed,dst,CGRectMake(0,0,side,side))){CVPixelBufferRelease(dst);return NULL;}
 }
 CVBufferPropagateAttachments(src,dst);
 return dst;
}
// Photo shape the camera asked for: AVServicesd's shared request record ('1DCC', v1) at *(base+0x28bde0):
// +0x18 width, +0x1c height, +0x20 portrait flag. Returns width/height of the photo as seen upright.
// AVServicesd offsets per slice (the shipped AVServicesd is fat; arm64 matched to arm64e instruction by instruction).
#if __arm64e__
#define AVS_SERVE_PHOTO 0xa5e8c
#define AVS_DEMAND_RECORD 0x28bde0
static const uint8_t servePhotoPrologue[12]={0x7f,0x23,0x03,0xd5,0xff,0xc3,0x01,0xd1,0xfc,0x6f,0x01,0xa9};
#else
#define AVS_SERVE_PHOTO 0xa21c8
#define AVS_DEMAND_RECORD 0x27bde0
static const uint8_t servePhotoPrologue[12]={0xff,0xc3,0x01,0xd1,0xfc,0x6f,0x01,0xa9,0xfa,0x67,0x02,0xa9};
#endif
static const uint8_t *shutterAvsBase;
static double requestedPhotoAspect(void){
 if(!shutterAvsBase)return 0;
 const uint8_t *demand=*(const uint8_t * const *)(shutterAvsBase+AVS_DEMAND_RECORD);
 if(!demand||*(const uint32_t *)demand!=0x43434431||*(const uint32_t *)(demand+4)!=1)return 0;
 uint32_t w=*(const uint32_t *)(demand+0x18),h=*(const uint32_t *)(demand+0x1c),portrait=*(const uint32_t *)(demand+0x20);
 if(w<2||h<2)return 0;
 return portrait?(double)MIN(w,h)/MAX(w,h):(double)w/h;
}
// The camera fits the served frame into the photo, leaving black bars whenever their shapes differ. Cut the
// served frame to the photo's shape first (centred, like the preview fill), so the photo has no black bars.
static CVPixelBufferRef filledCopy(CVPixelBufferRef src,double aspect){
 size_t w=CVPixelBufferGetWidth(src),h=CVPixelBufferGetHeight(src);
 if(aspect<=0||w<2||h<2)return NULL;
 double sourceAspect=(double)w/h,mismatch=fabs(sourceAspect-aspect)/aspect;
 if(mismatch<0.02)return NULL;
 size_t outW=w,outH=h;
 if(sourceAspect<aspect)outH=(size_t)llround(w/aspect);else outW=(size_t)llround(h*aspect);
 outW&=~(size_t)1;outH&=~(size_t)1;
 if(outW<2||outH<2)return NULL;
 CVPixelBufferRef dst=NULL;
 NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
 if(CVPixelBufferCreate(kCFAllocatorDefault,outW,outH,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)attrs,&dst)!=kCVReturnSuccess||!dst)return NULL;
 static CIContext *context;static dispatch_once_t once;
 dispatch_once(&once,^{context=[CIContext contextWithOptions:@{kCIContextWorkingColorSpace:NSNull.null,kCIContextOutputColorSpace:NSNull.null,kCIContextCacheIntermediates:@NO}];});
 @autoreleasepool{
  CIImage *image=[CIImage imageWithCVPixelBuffer:src];
  if(!image){CVPixelBufferRelease(dst);return NULL;}
  CGFloat dx=floor((w-outW)/2.0),dy=floor((h-outH)/2.0);
  CIImage *cut=[[image imageByCroppingToRect:CGRectMake(dx,dy,outW,outH)] imageByApplyingTransform:CGAffineTransformMakeTranslation(-dx,-dy)];
  if(!renderAndWait(context,cut,dst,CGRectMake(0,0,outW,outH))){CVPixelBufferRelease(dst);return NULL;}
 }
 CVBufferPropagateAttachments(src,dst);
 return dst;
}
// Zoomed/panned shutter photo from the full-resolution original. The camera daemon (FemBabePreviewFill) publishes
// which part of the source the live preview shows (FB_VIEW_NOTIFY); here the photo-shaped part of that region is cut
// from the full-resolution frame the shutter is served (12 MP for a 12 MP gallery photo), so the photo matches the
// preview's framing and keeps the original pixels instead of an enlarged 2 MP preview frame. Rotate/flip, no
// published region, or no real zoom (fb_view_photo_crop) -> the normal centred photo crop, unchanged.
// Region of the original shown in the last frame sent to the camera, when that frame was pre-zoomed (see the
// crop-first section below); 0 = the last frame was not pre-zoomed. Stamp in 0.1 s uptime units.
static _Atomic uint64_t servedPrezoomRegion,servedPrezoomAt;
// rot = gallery rotation (0/90/180/270). For rot 0 this is exactly the original routine. A rotated source is served to
// the shutter unrotated (the camera rotates it), so the cut is made in the unrotated source's axes.
static CVPixelBufferRef zoomedPhotoCopy(CVPixelBufferRef src,double aspect,int rot){
 static int token=-1,stampToken=-1;
 if(token<0&&notify_register_check(FB_VIEW_NOTIFY,&token)!=NOTIFY_STATUS_OK){token=-1;return NULL;}
 if(stampToken<0&&notify_register_check(FB_VIEW_STAMP_NOTIFY,&stampToken)!=NOTIFY_STATUS_OK){stampToken=-1;return NULL;}
 uint64_t stamp=0,now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/100000000ull;
 if(notify_get_state(stampToken,&stamp)!=NOTIFY_STATUS_OK||!stamp||now<stamp||now-stamp>FB_VIEW_MAX_AGE)return NULL;   // no live preview just now
 uint64_t state=0;FBViewRect r;
 if(notify_get_state(token,&state)!=NOTIFY_STATUS_OK||!fb_view_unpack(state,&r))return NULL;
 // The camera daemon measures the visible region in the frame AS DRAWN, i.e. in the displayed (rotated) picture. It
 // already includes whatever did the zooming (pre-zoom header, the camera's fill zoom, the engine's own zoom/pan,
 // PreviewFill's cover). Map it back to the unrotated frame the shutter is served. Identity for rotation 0.
 r=fb_region_from_display(r,rot);
 // The preview frame may itself be a pre-zoomed region of the original: compose, but only with a fresh record of
 // what was actually sent (never stale metadata). Both regions are now in the unrotated axes.
 FBViewRect outer;uint64_t pz=atomic_load(&servedPrezoomRegion),pzAt=atomic_load(&servedPrezoomAt);
 if(pz&&pzAt&&now>=pzAt&&now-pzAt<=10&&fb_view_unpack(pz,&outer))r=fb_view_compose(outer,r);
 // 90/270: the camera turns this cut a quarter turn (width and height swap), so cut it in the swapped shape and it
 // comes out exactly photo-shaped after the turn.
 double cropAspect=(rot==90||rot==270)?1.0/aspect:aspect;
 double W=CVPixelBufferGetWidth(src),H=CVPixelBufferGetHeight(src),x,y,w,h;
 if(!fb_view_photo_crop(r,W,H,cropAspect,&x,&y,&w,&h))return NULL;
 CVPixelBufferRef dst=NULL;
 NSDictionary *attrs=@{(id)kCVPixelBufferIOSurfacePropertiesKey:@{},(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA)};
 if(CVPixelBufferCreate(kCFAllocatorDefault,(size_t)w,(size_t)h,kCVPixelFormatType_32BGRA,(__bridge CFDictionaryRef)attrs,&dst)!=kCVReturnSuccess||!dst)return NULL;
 static CIContext *context;static dispatch_once_t once;
 dispatch_once(&once,^{context=[CIContext contextWithOptions:@{kCIContextWorkingColorSpace:NSNull.null,kCIContextOutputColorSpace:NSNull.null,kCIContextCacheIntermediates:@NO}];});
 @autoreleasepool{
  CIImage *image=[CIImage imageWithCVPixelBuffer:src];
  if(!image){CVPixelBufferRelease(dst);return NULL;}
  CIImage *cut=[[image imageByCroppingToRect:CGRectMake(x,y,w,h)] imageByApplyingTransform:CGAffineTransformMakeTranslation(-x,-y)];
  if(!renderAndWait(context,cut,dst,CGRectMake(0,0,w,h))){CVPixelBufferRelease(dst);return NULL;}
 }
 CVBufferPropagateAttachments(src,dst);
 return dst;
}
static BOOL galleryFlipped(void){
 id owner=rotationOwner;
 if(!owner||![owner respondsToSelector:sel_registerName("flipHEnabled")])return YES;   // unknown -> don't zoom-crop
 return ((BOOL(*)(id,SEL))objc_msgSend)(owner,sel_registerName("flipHEnabled"));
}
// ---- Crop-first gallery preview (step 1 prototype: still photos, zoom >= 1, pan; no rotation/flip) ----
// Verified path (AVServicesd arm64e offsets; arm64 in brackets):
//  * The serve routine (0xa5060 [0xa13d4]) shrinks the source frame to <= 2,073,600 px with Core Image:
//    +imageWithCVPixelBuffer: (returns to 0xa5520 [0xa1890]) -> scale -> -render:toCVPixelBuffer: (returns to
//    0xa557c [0xa18ec]), then the slot writer (0xa750c [0xa37f0]) copies the result into the shared frame slot and
//    stores that frame's transform in the slot header from the helper 0xa6a84 [0xa2d88] (zoom, pan x, pan y,
//    rotation, flip, packed).
//  * VCCamGraph's slot reader (0x7af0) applies the header transform of each frame to that frame (packed value at
//    +0x60 if non-zero, else the zoom/pan floats). So the transform travels with the frame.
// Here, for a still photo (the engine draws it once and keeps re-sending the cached shrunk frame) with zoom >= 1 and
// no rotation/flip, the zoom/pan is applied in that Core Image step instead - Core Image samples the full-resolution
// source once, into the same frame size - and THAT frame's header gets zoom 1 / pan 0 (rotation and flip kept). Every
// frame carries its own record (source + transform) as a buffer attachment; the slot-write hook re-draws a cached
// still frame when the transform changed, restores it when the transform becomes unsupported, and only overrides the
// header of frames that really are pre-zoomed. Video (frequent redraws), USB (no shrink), rotation, flip and zoom < 1
// keep the engine's own path on both sides.
#if __arm64e__
#define AVS_SERVE_SOURCE_RET 0xa5520
#define AVS_SERVE_RENDER_RET 0xa557c
#define AVS_SLOT_WRITE 0xa750c
#define AVS_HEADER_VALUES 0xa6a84
static const uint8_t serveSourceCall[16]={0x48,0x0e,0x00,0xb0,0x00,0x6d,0x44,0xf9,0xe2,0x03,0x14,0xaa,0xf1,0x6b,0x04,0x94};
static const uint8_t serveRenderCall[16]={0x40,0x73,0x42,0xf9,0x83,0xb3,0x42,0xf9,0xe2,0x03,0x17,0xaa,0xea,0x79,0x04,0x94};
static const uint8_t slotWriteStart[16]={0xa0,0x0f,0x00,0xb4,0x7f,0x23,0x03,0xd5,0xff,0x03,0x04,0xd1,0xeb,0x2b,0x08,0x6d};
static const uint8_t headerValuesStart[16]={0x7f,0x23,0x03,0xd5,0xff,0x83,0x02,0xd1,0xe9,0x23,0x03,0x6d,0xfc,0x6f,0x04,0xa9};
#else
#define AVS_SERVE_SOURCE_RET 0xa1890
#define AVS_SERVE_RENDER_RET 0xa18ec
#define AVS_SLOT_WRITE 0xa37f0
#define AVS_HEADER_VALUES 0xa2d88
static const uint8_t serveSourceCall[16]={0xe8,0x0d,0x00,0xb0,0x00,0x6d,0x44,0xf9,0xe2,0x03,0x14,0xaa,0x55,0x35,0x04,0x94};
static const uint8_t serveRenderCall[16]={0x40,0x73,0x42,0xf9,0x83,0xb3,0x42,0xf9,0xe2,0x03,0x17,0xaa,0x4e,0x43,0x04,0x94};
static const uint8_t slotWriteStart[16]={0x00,0x10,0x00,0xb4,0xff,0x03,0x04,0xd1,0xeb,0x2b,0x08,0x6d,0xe9,0x23,0x09,0x6d};
static const uint8_t headerValuesStart[16]={0xff,0x83,0x02,0xd1,0xe9,0x23,0x03,0x6d,0xfc,0x6f,0x04,0xa9,0xfa,0x67,0x05,0xa9};
#endif
#define FB_PREZOOM_MIN_SOURCE_PIXELS 2100000.0   // only sources the engine actually shrinks (USB 720x1280 never is)
static _Atomic uint64_t lastTransformTouch;            // ns uptime of the last zoom/pan tap or transform change
static _Atomic int lastServedPrezoomStill;             // the last frame sent was a tagged still frame
static void markTransformTouch(void){atomic_store(&lastTransformTouch,clock_gettime_nsec_np(CLOCK_UPTIME_RAW));}
static uintptr_t serveSourceReturn,serveRenderReturn;
static IMP origImageWithPixelBuffer,origRender2;
static __thread CVPixelBufferRef serveSource;          // source of the frame being served on this thread
static __thread int overrideHeaderTransform;           // the frame being written is pre-zoomed
static __thread double overrideCameraZoom;             // zoom the camera still applies to it (1, or the fill zoom)
static void *(*origSlotWrite)(CVPixelBufferRef,uint64_t);
static void *(*origHeaderValues)(float *,float *,float *,int *,int *,uint64_t *);
static __strong CIContext *engineContext;              // the engine's own context (same colour handling)
static CFStringRef const kFBPrezoomTag=CFSTR("com.fembabe.prezoom");          // NSData FBPrezoomRecord
static CFStringRef const kFBPrezoomSource=CFSTR("com.fembabe.prezoom.source"); // full-resolution source buffer
typedef struct{double z,px,py;uint32_t prezoomed;uint32_t sourceID;int32_t rotation;int32_t pad;double cameraZoom;}FBPrezoomRecord;
// Still or video? Asked of the engine itself (+[AVSLocalDataProvider shared].isVideo). The earlier render-rate guess
// (4 renders in 1 s = video) misread the burst of renders when a photo is first loaded as a video: the cached still
// frame stayed unmarked and was never pre-zoomed (soft zoom in every app). The rate guess remains only as a fallback
// when the engine's provider cannot be asked.
static uint64_t recentRenderAt[4];static unsigned recentRenderIndex;
static BOOL looksLikeVideo(uint64_t now){
 recentRenderAt[recentRenderIndex++&3]=now;
 Class cls=NSClassFromString(@"AVSLocalDataProvider");
 SEL shared=sel_registerName("shared"),isVideo=sel_registerName("isVideo");
 if(cls&&[cls respondsToSelector:shared]){
  id provider=((id(*)(id,SEL))objc_msgSend)(cls,shared);
  if(provider&&[provider respondsToSelector:isVideo])return ((BOOL(*)(id,SEL))objc_msgSend)(provider,isVideo);
 }
 uint64_t oldest=recentRenderAt[recentRenderIndex&3];
 return oldest&&now-oldest<1000000000ull;
}
static BOOL currentPrezoom(double *z,double *px,double *py,int *rot){   // supported? (zoom >= 1, any quarter rotation, no flip)
 id owner=rotationOwner;
 if(!owner||galleryFlipped())return NO;
 *rot=galleryRotation();
 if(*rot%90)return NO;
 *z=((double(*)(id,SEL))objc_msgSend)(owner,sel_registerName("currentZoom"));
 *px=((double(*)(id,SEL))objc_msgSend)(owner,sel_registerName("currentPanX"));
 *py=((double(*)(id,SEL))objc_msgSend)(owner,sel_registerName("currentPanY"));
 return isfinite(*z)&&isfinite(*px)&&isfinite(*py)&&*z>=1.0&&*z<=5.0;
}
static uint32_t surfaceID(CVPixelBufferRef b){IOSurfaceRef s=b?CVPixelBufferGetIOSurface(b):NULL;return s?IOSurfaceGetID(s):0;}
// The engine's graph for a frame: the source scaled to the frame buffer, plus our zoom/pan (identity when z == 1).
// Zoom/pan are screen-space controls (measured): the region is chosen in the displayed (rotated) frame and mapped
// back to the unrotated source, which is what this frame holds; the camera still applies the rotation itself.
static CIImage *prezoomImage(CIImage *engineImage,double z,double px,double py,int rot,double cameraZoom,int wide,FBViewRect *outRegion){
 CGRect e=engineImage.extent;
 FBViewRect r=fb_region_from_display(fb_prezoom_window(z,px,py,cameraZoom,wide),rot);
 if(outRegion)*outRegion=r;
 if(!(z>1.0001))return engineImage;
 double W=e.size.width,H=e.size.height,zp=1.0/(r.u1-r.u0);   // region scale (z/cameraZoom)
 CGAffineTransform t=CGAffineTransformMakeTranslation(-(e.origin.x+r.u0*W),-(e.origin.y+r.v0*H));
 t=CGAffineTransformConcat(t,CGAffineTransformMakeScale(zp,zp));
 t=CGAffineTransformConcat(t,CGAffineTransformMakeTranslation(e.origin.x,e.origin.y));
 // Parts of the region past the picture edge (only possible outside the camera's visible centre) stay black.
 CIImage *black=[[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]] imageByCroppingToRect:e];
 return [[[engineImage imageByApplyingTransform:t] imageByCompositingOverImage:black] imageByCroppingToRect:e];
}
// source NULL = video frame: drawn fresh every frame, so it is never redrawn later and keeps no source alive.
static void tagFrame(CVPixelBufferRef frame,CVPixelBufferRef source,double z,double px,double py,int rot,double cameraZoom,BOOL prezoomed){
 FBPrezoomRecord rec={z,px,py,prezoomed?1u:0u,surfaceID(source),rot,0,cameraZoom};
 CVBufferSetAttachment(frame,kFBPrezoomTag,(__bridge CFDataRef)[NSData dataWithBytes:&rec length:sizeof rec],kCVAttachmentMode_ShouldNotPropagate);
 if(source)CVBufferSetAttachment(frame,kFBPrezoomSource,source,kCVAttachmentMode_ShouldNotPropagate);
 else CVBufferRemoveAttachment(frame,kFBPrezoomSource);
}
static void untagFrame(CVPixelBufferRef frame){
 CVBufferRemoveAttachment(frame,kFBPrezoomTag);CVBufferRemoveAttachment(frame,kFBPrezoomSource);
}
// Preview destination shape, published by FemBabePreviewFill from live preview frames (fresh within 2 s).
static double previewDstAspect(void){
 static int token=-1,stampToken=-1;
 if(token<0&&notify_register_check(FB_DST_NOTIFY,&token)!=NOTIFY_STATUS_OK){token=-1;return 0;}
 if(stampToken<0&&notify_register_check(FB_VIEW_STAMP_NOTIFY,&stampToken)!=NOTIFY_STATUS_OK){stampToken=-1;return 0;}
 uint64_t stamp=0,now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/100000000ull,dst=0;
 if(notify_get_state(stampToken,&stamp)!=NOTIFY_STATUS_OK||!stamp||now<stamp||now-stamp>FB_VIEW_MAX_AGE)return 0;
 if(notify_get_state(token,&dst)!=NOTIFY_STATUS_OK)return 0;
 double dw=(double)(dst>>32),dh=(double)(dst&0xffffffff);
 return dw>=2&&dh>=2?dw/dh:0;
}
// Split zoom (option chosen 2026-12-12): when the displayed picture is letterboxed (e.g. a 4:3 photo rotated 90/270
// on a tall screen), the camera keeps zooming it up to the fill zoom (black bars shrink as before) and the sharp
// crop only takes the zoom beyond that. Returns YES when this frame should be pre-zoomed; *cameraZoom = the zoom the
// camera still applies to it.
static BOOL prezoomPlan(CVPixelBufferRef frame,double z,int rot,double *cameraZoom,int *wide){
 double fw=CVPixelBufferGetWidth(frame),fh=CVPixelBufferGetHeight(frame);
 double shown=(rot==90||rot==270)?fh/fw:fw/fh,dst=previewDstAspect();
 double fill=fb_fill_zoom(shown,dst);
 *cameraZoom=fill;*wide=shown>dst;
 return fill>1?z>fill+0.001:z>1.0001;
}
static id imageWithPixelBufferHook(id self,SEL _cmd,CVPixelBufferRef buffer){
 uintptr_t caller=(uintptr_t)ptrauth_strip(__builtin_return_address(0),ptrauth_key_return_address);
 if(caller==serveSourceReturn)serveSource=buffer;
 return ((id(*)(id,SEL,CVPixelBufferRef))origImageWithPixelBuffer)(self,_cmd,buffer);
}
static void render2Hook(CIContext *self,SEL _cmd,CIImage *image,CVPixelBufferRef frame){
 uintptr_t caller=(uintptr_t)ptrauth_strip(__builtin_return_address(0),ptrauth_key_return_address);
 CVPixelBufferRef source=serveSource;
 if(caller!=serveRenderReturn||!image||!frame||!source){((void(*)(id,SEL,CIImage*,CVPixelBufferRef))origRender2)(self,_cmd,image,frame);return;}
 serveSource=NULL;
 engineContext=self;
 double z=1,px=0,py=0;int rot=0;
 BOOL still=!looksLikeVideo(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
 BOOL big=(double)CVPixelBufferGetWidth(source)*(double)CVPixelBufferGetHeight(source)>=FB_PREZOOM_MIN_SOURCE_PIXELS;
 CVBufferRemoveAttachment(frame,fbSmallVisit);
 if(!big){
  uint64_t small=still?fbSourceVisit(source):0;
  if(small)CVBufferSetAttachment(frame,fbSmallVisit,(__bridge CFNumberRef)@(small),kCVAttachmentMode_ShouldNotPropagate);
  untagFrame(frame);((void(*)(id,SEL,CIImage*,CVPixelBufferRef))origRender2)(self,_cmd,image,frame);return;}
 uint64_t sampledVisit=still?atomic_load(&fbStillVisit):0;
 BOOL supported=currentPrezoom(&z,&px,&py,&rot);
 if(still)fbResolveStill(sampledVisit,source,&supported,&z,&px,&py,&rot);
 double cameraZoom=1;int wide=1;
 BOOL prezoomed=supported&&prezoomPlan(frame,z,rot,&cameraZoom,&wide);
 CIImage *drawn=prezoomed?prezoomImage(image,z,px,py,rot,cameraZoom,wide,NULL):image;
 if(!drawn){drawn=image;prezoomed=NO;}
 ((void(*)(id,SEL,CIImage*,CVPixelBufferRef))origRender2)(self,_cmd,drawn,frame);
 if(!still&&!prezoomed){untagFrame(frame);return;}      // plain video frame: nothing to remember
 tagFrame(frame,still?source:NULL,prezoomed?z:1,prezoomed?px:0,prezoomed?py:0,prezoomed?rot:0,prezoomed?cameraZoom:1,prezoomed);
}
// Re-draw a cached still frame for the current transform (or back to plain when unsupported). NO on any failure.
static BOOL redrawStill(CVPixelBufferRef frame,CVPixelBufferRef source,double z,double px,double py,int rot,double cameraZoom,int wide,BOOL prezoom){
 CIContext *context=engineContext;
 if(!context||!source)return NO;
 BOOL ok=NO;
 @autoreleasepool{
  CIImage *src=[CIImage imageWithCVPixelBuffer:source];
  double sw=CVPixelBufferGetWidth(source),fw=CVPixelBufferGetWidth(frame),fh=CVPixelBufferGetHeight(frame);
  if(src&&sw>0){
   CIImage *engineImage=[src imageByApplyingTransform:CGAffineTransformMakeScale(fw/sw,fw/sw)];
   CIImage *drawn=prezoom?prezoomImage(engineImage,z,px,py,rot,cameraZoom,wide,NULL):engineImage;
   if(drawn)ok=renderAndWait(context,drawn,frame,CGRectMake(0,0,fw,fh));
  }
 }
 return ok;
}
static __thread int fbFrameAngle=-1;
typedef struct {uint64_t visit;FBFraming sent;} FBWrite;
static __thread FBWrite *fbWriting;
// Publish on first media activity without touching providers on the frame thread.
// The startup timer remains the fallback if no frames arrive.
static dispatch_source_t fbReadyTimer;
static atomic_bool fbAwaitFirstFrame;
static dispatch_queue_t fbReadyQueue;
static atomic_bool fbPublisherRunning,fbReadyPublished,fbProbePending;
static unsigned fbProbesLeft; // only accessed on fbReadyQueue
// Media selection and decoder creation can precede both the first frame and
// camera configuration. Never publish on intent alone. Reuse the validator.
static void fbProbeGalleryStartup(void){
 if(!atomic_load(&fbPublisherRunning)||atomic_load(&fbReadyPublished)||
    atomic_exchange(&fbProbePending,true))return;
 dispatch_async(fbReadyQueue,^{
  atomic_store(&fbProbePending,false);
  if(atomic_load(&fbReadyPublished)||fbProbesLeft)return;
  fbProbesLeft=10;
  dispatch_source_set_timer(fbReadyTimer,DISPATCH_TIME_NOW,100*NSEC_PER_MSEC,10*NSEC_PER_MSEC);
 });
}
static void *slotWriteHook(CVPixelBufferRef frame,uint64_t seq){
 int frameAngle=-1;
 uint64_t photoVisit=0;
 uint64_t videoVisit=atomic_load(&fbVideoVisit);
 overrideCameraZoom=1;
 BOOL prezoomed=NO;FBViewRect region={0,0,1,1};
 CFDataRef tag=frame?(CFDataRef)CVBufferGetAttachment(frame,kFBPrezoomTag,NULL):NULL;
 if(tag&&CFGetTypeID(tag)==CFDataGetTypeID()&&CFDataGetLength(tag)==sizeof(FBPrezoomRecord)){
  FBPrezoomRecord rec;memcpy(&rec,CFDataGetBytePtr(tag),sizeof rec);
  CVPixelBufferRef source=(CVPixelBufferRef)CVBufferGetAttachment(frame,kFBPrezoomSource,NULL);
  photoVisit=fbSourceVisit(source);
  double z=1,px=0,py=0;int rot=0;
  uint64_t sampledVisit=source?atomic_load(&fbStillVisit):0;
  BOOL supported=currentPrezoom(&z,&px,&py,&rot);
  if(source && fbResolveStill(sampledVisit,source,&supported,&z,&px,&py,&rot))frameAngle=rot;
  double cameraZoom=1;int wide=1;
  BOOL want=supported&&prezoomPlan(frame,z,rot,&cameraZoom,&wide);
  BOOL same=want==(rec.prezoomed!=0)&&(!want||(fabs(z-rec.z)<1e-6&&fabs(px-rec.px)<1e-6&&fabs(py-rec.py)<1e-6&&rot==rec.rotation&&fabs(cameraZoom-rec.cameraZoom)<1e-6));
  if(!same)markTransformTouch();
  if(!same&&source&&surfaceID(source)==rec.sourceID&&redrawStill(frame,source,z,px,py,rot,cameraZoom,wide,want)){
   tagFrame(frame,source,want?z:1,want?px:0,want?py:0,want?rot:0,want?cameraZoom:1,want);
   rec.prezoomed=want;rec.z=z;rec.px=px;rec.py=py;rec.rotation=want?rot:0;rec.cameraZoom=want?cameraZoom:1;
  }
  // If a redraw failed keep the angle that matches the existing crop.
  if(frameAngle>=0 && rec.prezoomed)frameAngle=rec.rotation;
  // Whatever the pixels hold now decides the header: pre-zoomed pixels always get an identity zoom/pan header
  // (even if a redraw failed), plain pixels keep the engine's transform. Never a mismatch.
  prezoomed=rec.prezoomed!=0;
  // Shutter composition: the region of the original this frame's pixels hold.
  //  * unrotated: exactly the original rule (unchanged).
  //  * rotated: the exact window prezoomImage baked (same call, incl. the letterbox fill zoom), mapped back to the
  //    unrotated source. The shutter composes it with the camera's measured visible part of this frame, which carries
  //    the camera's own fill zoom - so the photo is what is on screen at any zoom, letterboxed or not.
  if(prezoomed){
   region=rec.rotation==0
    ?(!(rec.cameraZoom>1)?fb_prezoom_region(rec.z,rec.px,rec.py):(FBViewRect){0,0,1,1})
    :fb_region_from_display(fb_prezoom_window(rec.z,rec.px,rec.py,rec.cameraZoom,wide),rec.rotation);
   overrideCameraZoom=rec.cameraZoom>1?rec.cameraZoom:1;
  }
 }
 uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/100000000ull;
 BOOL composable=prezoomed&&!(region.u0==0&&region.v0==0&&region.u1==1&&region.v1==1);
 atomic_store(&servedPrezoomRegion,composable?fb_view_pack(region):0);atomic_store(&servedPrezoomAt,now);
 atomic_store(&lastServedPrezoomStill,tag!=NULL&&CVBufferGetAttachment(frame,kFBPrezoomSource,NULL)!=NULL);
 overrideHeaderTransform=prezoomed;
 int priorAngle=fbFrameAngle;
 fbFrameAngle=frameAngle;
 if(!photoVisit && frame){
  NSNumber *small=(__bridge NSNumber *)CVBufferGetAttachment(frame,fbSmallVisit,NULL);
  if(small)photoVisit=small.unsignedLongLongValue;
 }
 FBWrite writing={.visit=photoVisit?:videoVisit};
 FBWrite *outer=fbWriting;fbWriting=&writing;
 void *result=origSlotWrite(frame,seq);
 if(frame && atomic_load(&fbAwaitFirstFrame) && atomic_exchange(&fbAwaitFirstFrame,false))
  fbProbeGalleryStartup();
 fbWriting=outer;
 if(writing.visit && writing.sent.valid){
  os_unfair_lock_lock(&fbSwapLock);
  fbPublished(&fbSwap,writing.visit,atomic_load(&fbStillVisit),writing.sent);
  os_unfair_lock_unlock(&fbSwapLock);
 }
 fbFrameAngle=priorAngle;
 overrideHeaderTransform=0;
 return result;
}
static void *headerValuesHook(float *zoom,float *panX,float *panY,int *rotation,int *flip,uint64_t *packed){
 void *result=origHeaderValues(zoom,panX,panY,rotation,flip,packed);
 int angle=fbFrameAngle;
 if(angle>=0){
  if(rotation)*rotation=angle;
  if(packed && *packed)*packed=fbStillPackAngle(*packed,angle);
 }
 if(overrideHeaderTransform){             // this frame's pixels already carry the zoom/pan
  float cz=(float)(overrideCameraZoom>1?overrideCameraZoom:1);
  if(zoom)*zoom=cz;
  if(panX)*panX=0.0f;
  if(panY)*panY=0.0f;
  // Packed form the camera's reader applies (VCCamGraph 0xccac): zoom*200 | (panX+1)*10000<<16 |
  // (panY+1)*10000<<32 | rotation/90<<48 | flip<<50 (bit 51 kept as the engine set it). Identity zoom/pan, the
  // frame's real rotation/flip, and bit 63 (read by neither decoder) marks "this frame is pre-zoomed" for
  // FemBabePreviewFill, which then keeps tap notifications from zooming this frame a second time.
  if(packed){
   uint64_t rf=*packed?(*packed&(0xFull<<48)):((uint64_t)(((rotation?*rotation:0)/90)&3)<<48)|((uint64_t)((flip&&*flip)?1:0)<<50);
   *packed=((uint64_t)llround(cz*200.0)&0xffff)|(10000ull<<16)|(10000ull<<32)|rf|(1ull<<63);
  }
 }
 // Standalone settings updates and trailing frames keep the last published framing.
 os_unfair_lock_lock(&fbSwapLock);
 FBFraming last=fbSwap.last;
 bool hold=fbSwap.target && fbUsePrior(&fbSwap,fbWriting?fbWriting->visit:0,fbVideoNow());
 os_unfair_lock_unlock(&fbSwapLock);
 if(hold){
  if(zoom)*zoom=last.z;
  if(panX)*panX=last.x;
  if(panY)*panY=last.y;
  if(rotation)*rotation=last.angle;
  if(flip)*flip=last.flip;
  if(packed)*packed=last.packed;
 }else if(fbWriting && zoom && panX && panY && rotation && flip && packed){
  fbWriting->sent=(FBFraming){*zoom,*panX,*panY,*rotation,*flip,*packed,true};
 }
 return result;
}
// Responsiveness: the engine sends a still photo at only 10 fps (its frame-timer setup, 0xd9e74 [0xd52ac], drops an
// idle still to 10 fps). With the zoom now inside the frame, a zoom/pan tap could take up to 100 ms to show and moved
// in 100 ms steps. For 1.2 s after a tap (still frames only) the timer is re-armed at 30 fps exactly the way the
// engine re-arms it itself (same timer, same lock, same call); afterwards the engine's own logic returns it to 10.
#if __arm64e__
#define AVS_PULL_RATE_FN 0xd9e74
#define AVS_PULL_TIMER_LOCK 0x28f490
#define AVS_PULL_TIMER 0x28f488
#define AVS_PULL_FPS 0x28e448
static const uint8_t pullRateStart[16]={0x7f,0x23,0x03,0xd5,0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d,0xf6,0x57,0x02,0xa9};
#else
#define AVS_PULL_RATE_FN 0xd52ac
#define AVS_PULL_TIMER_LOCK 0x27f488
#define AVS_PULL_TIMER 0x27f480
#define AVS_PULL_FPS 0x27e448
static const uint8_t pullRateStart[16]={0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9};
#endif
#define FB_TOUCH_BOOST_NS 1200000000ull
static uint8_t *pullRateBase;
static void (*origPullRate)(void);
static BOOL boostWanted(void){
 uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW),touch=atomic_load(&lastTransformTouch);
 return pullRateBase&&touch&&now-touch<=FB_TOUCH_BOOST_NS&&atomic_load(&lastServedPrezoomStill);
}
// Re-arm at 30 fps once (not every tick: re-arming each tick made frames fire twice and unevenly). fireNow: a tap
// wants the next frame at once; from the timer path the next frame comes one 30 fps period later.
static void boostFrameTimer(BOOL fireNow){
 if(!boostWanted())return;
 os_unfair_lock_t lock=(os_unfair_lock_t)(pullRateBase+AVS_PULL_TIMER_LOCK);
 os_unfair_lock_lock(lock);
 void *timer=*(void * volatile *)(pullRateBase+AVS_PULL_TIMER);
 volatile double *fps=(volatile double *)(pullRateBase+AVS_PULL_FPS);
 if(timer&&*fps<29.9){
  dispatch_source_set_timer((__bridge dispatch_source_t)timer,fireNow?DISPATCH_TIME_NOW:dispatch_time(DISPATCH_TIME_NOW,(int64_t)(NSEC_PER_SEC/30)),NSEC_PER_SEC/30,NSEC_PER_MSEC);
  *fps=30.0;
 }
 os_unfair_lock_unlock(lock);
}
// While boosting at 30 fps the engine's own rate logic is skipped (it would drop an idle still back to 10 and
// re-arm the timer every tick); once the boost window ends it runs again and returns the still to 10 fps.
static void pullRateHook(void){
 if(boostWanted()&&*(volatile double *)(pullRateBase+AVS_PULL_FPS)>=29.9)return;
 origPullRate();
 boostFrameTimer(NO);
}
static void touchedTransform(void){markTransformTouch();boostFrameTimer(YES);}   // tap: respond at once
static IMP origPanUp,origPanDown,origPanLeft,origPanRight;
static void panUpHook(id self,SEL _cmd){((void(*)(id,SEL))origPanUp)(self,_cmd);touchedTransform();}
static void panDownHook(id self,SEL _cmd){((void(*)(id,SEL))origPanDown)(self,_cmd);touchedTransform();}
static void panLeftHook(id self,SEL _cmd){((void(*)(id,SEL))origPanLeft)(self,_cmd);touchedTransform();}
static void panRightHook(id self,SEL _cmd){((void(*)(id,SEL))origPanRight)(self,_cmd);touchedTransform();}
static void installTouchBoost(const void *avsBase,Class overlay,void (*hookFunction)(void *,void *,void **)){
 const uint8_t *b=(const uint8_t *)avsBase;
 if(memcmp(b+AVS_PULL_RATE_FN,pullRateStart,16))return;                       // exact build only
 pullRateBase=(uint8_t *)avsBase;
 hookFunction((void *)(b+AVS_PULL_RATE_FN),(void *)pullRateHook,(void **)&origPullRate);
 struct{const char *n;IMP h;IMP *o;}pans[]={{"panUp",(IMP)panUpHook,&origPanUp},{"panDown",(IMP)panDownHook,&origPanDown},{"panLeft",(IMP)panLeftHook,&origPanLeft},{"panRight",(IMP)panRightHook,&origPanRight}};
 for(size_t i=0;i<4;i++){Method m=class_getInstanceMethod(overlay,sel_registerName(pans[i].n));if(m&&!strcmp(method_getTypeEncoding(m),"v16@0:8"))*pans[i].o=method_setImplementation(m,pans[i].h);}
}
static void installCropFirstPreview(const void *avsBase){
 static BOOL done;if(done||!avsBase||!shutterAvsBase)return;     // needs the shutter hooks (rotation owner)
 const uint8_t *b=(const uint8_t *)avsBase;
 if(memcmp(b+AVS_SERVE_SOURCE_RET-16,serveSourceCall,16)||memcmp(b+AVS_SERVE_RENDER_RET-16,serveRenderCall,16)||
    memcmp(b+AVS_SLOT_WRITE,slotWriteStart,16)||memcmp(b+AVS_HEADER_VALUES,headerValuesStart,16))return;   // exact build only
 void (*hookFunction)(void *,void *,void **)=(void(*)(void *,void *,void **))dlsym(RTLD_DEFAULT,"MSHookFunction");
 Method src=class_getClassMethod(CIImage.class,@selector(imageWithCVPixelBuffer:));
 Method rnd=class_getInstanceMethod(CIContext.class,@selector(render:toCVPixelBuffer:));
 Class overlay=NSClassFromString(@"AVSAccessibilityOverlay");
 if(!hookFunction||!src||!rnd||!overlay||!class_getInstanceMethod(overlay,sel_registerName("currentPanX"))||!class_getInstanceMethod(overlay,sel_registerName("currentPanY")))return;
 done=YES;
 serveSourceReturn=(uintptr_t)(b+AVS_SERVE_SOURCE_RET);serveRenderReturn=(uintptr_t)(b+AVS_SERVE_RENDER_RET);
 // Order: the header and slot hooks first (they only act on tagged frames), the tagging render hook last.
 hookFunction((void *)(b+AVS_HEADER_VALUES),(void *)headerValuesHook,(void **)&origHeaderValues);
 hookFunction((void *)(b+AVS_SLOT_WRITE),(void *)slotWriteHook,(void **)&origSlotWrite);
 origImageWithPixelBuffer=method_setImplementation(src,(IMP)imageWithPixelBufferHook);
 origRender2=method_setImplementation(rnd,(IMP)render2Hook);
 installTouchBoost(avsBase,overlay,hookFunction);
}
// ---- end crop-first ----
typedef uint64_t (*ServePhotoFn)(CVPixelBufferRef,uint64_t,uint64_t,uint64_t,uint64_t,uint64_t);
static ServePhotoFn origServePhoto;
static uint64_t servePhotoHook(CVPixelBufferRef src,uint64_t maxDim,uint64_t seq,uint64_t a3,uint64_t outW,uint64_t outH){
 int r=src?galleryRotation():0;   // 0..359
 double aspect=requestedPhotoAspect();
 int flipped=galleryFlipped();
 // Zoomed/panned photo (any quarter rotation, no flip): cut the previewed region from the full-resolution source,
 // at the original's own pixels (no rescale). A 90/270 cut stays in the unrotated source's axes; FemBabeCamFix
 // then rotates it and gives it the right canvas exactly as it does for the whole picture, so the photo shows the
 // zoomed framing of the preview. NULL (no real zoom / no fresh record) -> the unchanged paths below.
 if(src&&aspect>0&&!flipped&&(r==0||r==90||r==180||r==270)){
  CVPixelBufferRef zoomed=zoomedPhotoCopy(src,aspect,r);
  if(zoomed){uint64_t result=origServePhoto(zoomed,maxDim,seq,a3,outW,outH);CVPixelBufferRelease(zoomed);return result;}
 }
 // Not zoomed (or flipped): unchanged. 90/270 is served whole (FemBabeCamFix gives the rotated picture the right
 // canvas, so the photo shows the whole rotated picture like the preview); otherwise cut to the photo's shape so
 // there are no black bars.
 if(src&&aspect>0&&r!=90&&r!=270){
  CVPixelBufferRef filled=filledCopy(src,aspect);
  if(filled){uint64_t result=origServePhoto(filled,maxDim,seq,a3,outW,outH);CVPixelBufferRelease(filled);return result;}
 }
 return origServePhoto(src,maxDim,seq,a3,outW,outH);
}
static void installShutterRotationFix(const void *avsBase){
 static BOOL done;if(done||!avsBase)return;
 Class overlay=NSClassFromString(@"AVSAccessibilityOverlay");
 Method get=overlay?class_getInstanceMethod(overlay,sel_registerName("currentRotation")):NULL;
 Method set=overlay?class_getInstanceMethod(overlay,sel_registerName("setCurrentRotation:")):NULL;
 if(!get||!set)return;
 // Only hook the exact AVServicesd build this package ships: check the function prologue first.
 const uint8_t *target=(const uint8_t *)avsBase+AVS_SERVE_PHOTO;
 if(memcmp(target,servePhotoPrologue,sizeof servePhotoPrologue)!=0)return;
 void (*hookFunction)(void *,void *,void **)=(void(*)(void *,void *,void **))dlsym(RTLD_DEFAULT,"MSHookFunction");
 if(!hookFunction)return;
 done=YES;
 shutterAvsBase=(const uint8_t *)avsBase;
 origCurrentRotation=method_setImplementation(get,(IMP)currentRotationHook);
 origSetCurrentRotation=method_setImplementation(set,(IMP)setCurrentRotationHook);
 hookFunction((void *)target,(void *)servePhotoHook,(void **)&origServePhoto);
}
// Low-memory decode gate. AVServicesd's decode entry asks a cached "is memory low?" helper for every frame
// (AVServicesd+0x27c24 arm64e / +0x27370 arm64; its only caller is that decode entry). The helper answers yes
// when kern.memorystatus_level < 13, and the decode entry then drops every frame and tears the decoder down
// until the level is back at 13. On a 4 GB iPhone with apps open the level routinely sits at 10-16
// ("warning", ~500 MB still available), so the stream froze at random and was slow to come back.
// The guard is kept, but only for genuinely critical memory: below FB_DECODE_LOW_LEVEL instead of 13.
// Same 250 ms caching as the original so the per-frame cost is unchanged.
#define FB_DECODE_LOW_LEVEL 6
#if __arm64e__
#define AVS_MEMORY_GATE 0x27c24
static const uint8_t memoryGatePrologue[16]={0x7f,0x23,0x03,0xd5,0xff,0xc3,0x00,0xd1,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9};
#else
#define AVS_MEMORY_GATE 0x27370
static const uint8_t memoryGatePrologue[16]={0xff,0xc3,0x00,0xd1,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91};
#endif
static _Atomic uint64_t memoryGateCheckedAt;
static _Atomic int memoryGateLow;
static BOOL (*origMemoryGate)(void);
static BOOL memoryGateHook(void){
 uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW),last=atomic_load(&memoryGateCheckedAt);
 if(last&&now-last<250000000ull)return atomic_load(&memoryGateLow)!=0;
 int level=100;size_t size=sizeof level;
 if(sysctlbyname("kern.memorystatus_level",&level,&size,NULL,0)!=0)return origMemoryGate?origMemoryGate():NO;
 int low=level<FB_DECODE_LOW_LEVEL;
 atomic_store(&memoryGateLow,low);atomic_store(&memoryGateCheckedAt,now);
 return low?YES:NO;
}
static void installMemoryGateTuning(const void *avsBase){
 static BOOL done;if(done||!avsBase)return;
 const uint8_t *target=(const uint8_t *)avsBase+AVS_MEMORY_GATE;
 if(memcmp(target,memoryGatePrologue,sizeof memoryGatePrologue)!=0)return;   // only this exact AVServicesd build
 void (*hookFunction)(void *,void *,void **)=(void(*)(void *,void *,void **))dlsym(RTLD_DEFAULT,"MSHookFunction");
 if(!hookFunction)return;
 done=YES;
 hookFunction((void *)target,(void *)memoryGateHook,(void **)&origMemoryGate);
}
// USB pull-rate ratchet. -[AVSRemoteDataProvider vcTrackServerJitter:] runs once per received frame: it smooths
// the interval between frames arriving from the PC (ms, AVServicesd+0x28bb90), snaps it to a standard rate and
// stores that (int fps, +0x28bb78). The pull timer is re-armed from that value right after, every frame, and the
// PC sends at the rate the phone pulls - so the loop measures its own output. Once a slow camera session (an app
// that lets the sensor drop to ~15-22 fps) pulled it down to 20 it stayed at 20 for the rest of the stream, even
// with a 30 fps source and a 30 fps camera (engine: reason=camera request=20 motion=30). Only -stop reset it.
// While the phone is cool and memory is fine, a measured rate below 30 is lifted back to 30 (and the smoothed
// interval to 33.3 ms) right after the measurement, on the same thread, so the next pull asks for the source rate.
// Under thermal pressure or low memory the engine's own measurement is left untouched.
#define FB_PULL_FLOOR_FPS 30
#define FB_PULL_FLOOR_MIN_MEMORY 12
#if __arm64e__
#define AVS_JITTER_IMP 0x579ac
#define AVS_PULL_FPS 0x28bb78
#define AVS_PULL_INTERVAL 0x28bb90
static const uint8_t jitterPrologue[16]={0x7f,0x23,0x03,0xd5,0xe9,0x23,0xbd,0x6d,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9};
#else
#define AVS_JITTER_IMP 0x55ff0
#define AVS_PULL_FPS 0x27bb78
#define AVS_PULL_INTERVAL 0x27bb90
static const uint8_t jitterPrologue[16]={0xe9,0x23,0xbd,0x6d,0xf4,0x4f,0x01,0xa9,0xfd,0x7b,0x02,0xa9,0xfd,0x83,0x00,0x91};
#endif
static uint8_t *pullFloorAvsBase;
static void (*origTrackJitter)(id,SEL,double);
static uint64_t pullFloorCheckedAt;
static BOOL pullFloorAllowed;
static void trackJitterHook(id self,SEL _cmd,double now){
 origTrackJitter(self,_cmd,now);
 uint64_t t=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
 if(!pullFloorCheckedAt||t-pullFloorCheckedAt>1000000000ull){
  int level=100;size_t size=sizeof level;
  BOOL memoryOK=sysctlbyname("kern.memorystatus_level",&level,&size,NULL,0)!=0||level>=FB_PULL_FLOOR_MIN_MEMORY;
  pullFloorAllowed=memoryOK&&NSProcessInfo.processInfo.thermalState<=NSProcessInfoThermalStateFair;
  pullFloorCheckedAt=t;
 }
 if(!pullFloorAllowed)return;
 volatile int32_t *fps=(volatile int32_t *)(pullFloorAvsBase+AVS_PULL_FPS);
 int32_t measured=*fps;
 if(measured>0&&measured<FB_PULL_FLOOR_FPS){
  *(volatile double *)(pullFloorAvsBase+AVS_PULL_INTERVAL)=1000.0/FB_PULL_FLOOR_FPS;
  *fps=FB_PULL_FLOOR_FPS;
 }
}
static void installPullRateFloor(const void *avsBase){
 static BOOL done;if(done||!avsBase)return;
 Class provider=NSClassFromString(@"AVSRemoteDataProvider");
 Method m=provider?class_getInstanceMethod(provider,sel_registerName("vcTrackServerJitter:")):NULL;
 const char *types=m?method_getTypeEncoding(m):NULL;
 if(!types||strcmp(types,"v24@0:8d16")!=0)return;
 const uint8_t *expected=(const uint8_t *)avsBase+AVS_JITTER_IMP;
 const void *imp=(const void *)method_getImplementation(m);
#if __arm64e__
 imp=ptrauth_strip(imp,ptrauth_key_asia);
#endif
 if(imp!=(const void *)expected)return;                                        // only this exact AVServicesd build
 if(memcmp(expected,jitterPrologue,sizeof jitterPrologue)!=0)return;
 done=YES;
 pullFloorAvsBase=(uint8_t *)avsBase;
 origTrackJitter=(void(*)(id,SEL,double))method_setImplementation(m,(IMP)trackJitterHook);
}
// Gallery decode resolution. The gallery player (AVSAssetFrameReader) creates a hardware decoder per loop and asks
// it for frames sized to the screen at letterboxed 1x (iPhone 11: 828 wide; a 2284x3628 video came out 828x1316).
// The preview then fills the screen (+36% on a 9:16 video) and the panel zoom enlarges it further, so the camera
// was upscaling detail that the decoder had thrown away. Here only that one decoder (exact call site, both slices)
// is asked for frames sized for fill x zoom instead, never above the video's own resolution and never above
// FB_GALLERY_MAX_PIXELS (memory: the engine keeps a few of these BGRA frames buffered). Same decoder, same format,
// same pixel path - only the output size changes. A new zoom applies when the decoder is next created (each loop).
#define FB_GALLERY_MAX_PIXELS 2400000.0
#define FB_GALLERY_FULL_MAX_PIXELS 3500000.0
#define FB_GALLERY_MAX_ZOOM 3.0
#if __arm64e__
#define AVS_GALLERY_DECODER_RET 0x52a1c
static const uint8_t galleryDecoderCall[12]={0x02,0x00,0x80,0xd2,0xe5,0x03,0x13,0xaa,0xf8,0x9b,0x05,0x94};
#else
#define AVS_GALLERY_DECODER_RET 0x5113c
static const uint8_t galleryDecoderCall[12]={0x02,0x00,0x80,0xd2,0xe5,0x03,0x13,0xaa,0x55,0x5d,0x05,0x94};
#endif
typedef struct{int32_t width,height;}FBVideoDims;
static FBVideoDims (*fbFormatDims)(const void *);
static int32_t (*origDecoderCreate)(CFAllocatorRef,const void *,CFDictionaryRef,CFDictionaryRef,const void *,void *);
static uintptr_t galleryDecoderReturn;
static _Atomic double galleryScreenAspect;
static _Atomic double galleryZoom=1.0;
static _Atomic uint64_t galleryOrigW,galleryOrigH,galleryBigW,galleryBigH;   // last enlarged gallery decoder
// Main thread only, once SpringBoard's UIApplication exists (retries every 2 s for up to a minute).
static void readGalleryScreenAspect(unsigned attempt){
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(attempt?2:5)*(int64_t)NSEC_PER_SEC),dispatch_get_main_queue(),^{
  CGRect screen=CGRectZero;
  @try{ if(UIApplication.sharedApplication)screen=UIScreen.mainScreen.nativeBounds; }@catch(__unused NSException *e){}
  if(screen.size.width>=2&&screen.size.height>=2){
   atomic_store(&galleryScreenAspect,fmin(screen.size.width,screen.size.height)/fmax(screen.size.width,screen.size.height));
   return;
  }
  if(attempt<30)readGalleryScreenAspect(attempt+1);
 });
}
static void (*origSetCurrentZoom)(id,SEL,double);
static void setCurrentZoomHook(id self,SEL _cmd,double zoom){
 origSetCurrentZoom(self,_cmd,zoom);
 if(isfinite(zoom)&&zoom>0)atomic_store(&galleryZoom,zoom);
}
static double galleryDecodeScale(double w,double h,double nativeW,double nativeH){
 double d=atomic_load(&galleryScreenAspect);
 if(!(w>=2&&h>=2&&nativeW>=2&&nativeH>=2&&d>0))return 1.0;
 if(fabs(w/h-nativeW/nativeH)>0.02*(nativeW/nativeH)){double t=nativeW;nativeW=nativeH;nativeH=t;}   // rotated track
 if(fabs(w/h-nativeW/nativeH)>0.02*(nativeW/nativeH))return 1.0;                                     // not a plain resize
 double a=w/h,fill=fmax(a/d,d/a);
 if(fill>2.0)fill=1.0;                                        // the preview fill leaves such shapes letterboxed
 // Live panel zoom (every control: buttons, reset, link); the stored value from the zoom-button hooks is only a
 // fallback - it missed changes made by other controls, so the zoomed decode tier stayed on after zooming out.
 double live=atomic_load(&galleryZoom);
 id owner=rotationOwner;
 if(owner&&[owner respondsToSelector:sel_registerName("currentZoom")]){
  double z=((double(*)(id,SEL))objc_msgSend)(owner,sel_registerName("currentZoom"));
  if(isfinite(z)&&z>0)live=z;
 }
 double zoom=fmin(fmax(live,1.0),FB_GALLERY_MAX_ZOOM);
 double k=fill*zoom;
 k=fmin(k,fmin(nativeW/w,nativeH/h));                       // never above the video's own resolution
 // Gallery video decode budget (user's choice 2026-12-12): with healthy memory (kern.memorystatus_level >= 15) the
 // decoder outputs up to FB_GALLERY_FULL_MAX_PIXELS at every zoom - real pixels from the file, never above the
 // video's own resolution - so the zoomed preview (cut before the ~2 MP handoff) and shutter photos taken from a
 // playing video keep more original detail. Measured on the iPhone 11 with a 4K clip: ~+50 MB SpringBoard, 24 fps
 // held, decode 12-17 ms. Under memory pressure it falls back to fill x zoom capped at 2.4 MP. Applies when the
 // decoder is next created (each loop), so zoom taps never rebuild it.
 // Hysteresis (4.0.125): the iPhone 11 sits at memory level 14-17 while a video plays, so a single threshold flipped
 // the decode size between loops - each flip builds a fresh set of 7-8 engine pool buffers while the old set is
 // still being released (a transient spike) and changes detail loop to loop. The bigger size turns on at level >= 15
 // and only turns off below 11; the engine's own freeze point is below 6.
 static atomic_bool fullTier;
 int level=0;size_t size=sizeof level;
 BOOL known=sysctlbyname("kern.memorystatus_level",&level,&size,NULL,0)==0;
 BOOL full=known&&(atomic_load(&fullTier)?level>=11:level>=15);
 atomic_store(&fullTier,full);
 if(full)
  k=fmin(fmin(nativeW/w,nativeH/h),sqrt(FB_GALLERY_FULL_MAX_PIXELS/(w*h)));
 else k=fmin(k,sqrt(FB_GALLERY_MAX_PIXELS/(w*h)));         // memory cap
 return k>1.02?k:1.0;
}
static int32_t decoderCreateHook(CFAllocatorRef allocator,const void *format,CFDictionaryRef spec,CFDictionaryRef attrs,const void *callback,void *out){
 uintptr_t caller=(uintptr_t)ptrauth_strip(__builtin_return_address(0),ptrauth_key_return_address);
 if(caller!=galleryDecoderReturn||!format||!attrs||!fbFormatDims)return origDecoderCreate(allocator,format,spec,attrs,callback,out);
 fbProbeGalleryStartup();
 NSDictionary *a=(__bridge NSDictionary *)attrs;
 id wv=a[(__bridge NSString *)kCVPixelBufferWidthKey],hv=a[(__bridge NSString *)kCVPixelBufferHeightKey];
 if(![wv isKindOfClass:NSNumber.class]||![hv isKindOfClass:NSNumber.class])return origDecoderCreate(allocator,format,spec,attrs,callback,out);
 FBVideoDims dims=fbFormatDims(format);
 double w=[wv doubleValue],h=[hv doubleValue],k=galleryDecodeScale(w,h,dims.width,dims.height);
 if(k<=1.0)return origDecoderCreate(allocator,format,spec,attrs,callback,out);
 long bw=((long)llround(w*k))&~1L,bh=((long)llround(h*k))&~1L;
 NSMutableDictionary *bigger=[a mutableCopy];
 bigger[(__bridge NSString *)kCVPixelBufferWidthKey]=@(bw);
 bigger[(__bridge NSString *)kCVPixelBufferHeightKey]=@(bh);
 int32_t status=origDecoderCreate(allocator,format,spec,(__bridge CFDictionaryRef)bigger,callback,out);
 if(status==0){
  atomic_store(&galleryOrigW,(uint64_t)w);atomic_store(&galleryOrigH,(uint64_t)h);
  atomic_store(&galleryBigW,(uint64_t)bw);atomic_store(&galleryBigH,(uint64_t)bh);
  return status;
 }
 atomic_store(&galleryBigW,0);atomic_store(&galleryBigH,0);
 return origDecoderCreate(allocator,format,spec,attrs,callback,out);      // bigger size refused: engine's own size
}
// The frame step after the decoder (AVServicesd+0x533a8 arm64e / +0x51af0 arm64) compares each decoded frame to its
// own target (+0x58 width, +0x60 height, +0x68/+0x6c rotation-pool size, +0x70 rotation, +0x74 format) and
// resizes any other size back down to it - so the bigger decode alone was shrunk again (live: decoded 1256 wide,
// target 828x1180). When the target is exactly the engine's original size and the frame is exactly the size asked
// for above, the target is moved to the bigger size, so no resize happens. Anything else is left untouched.
#if __arm64e__
#define AVS_GALLERY_FRAME_STEP 0x533a8
static const uint8_t galleryFrameStepPrologue[16]={0x7f,0x23,0x03,0xd5,0xff,0x83,0x03,0xd1,0xfa,0x67,0x09,0xa9,0xf8,0x5f,0x0a,0xa9};
#else
#define AVS_GALLERY_FRAME_STEP 0x51af0
static const uint8_t galleryFrameStepPrologue[16]={0xff,0x83,0x03,0xd1,0xfa,0x67,0x09,0xa9,0xf8,0x5f,0x0a,0xa9,0xf6,0x57,0x0b,0xa9};
#endif
static void *(*origGalleryFrameStep)(uint8_t *,void *,void *,void *,void *,void *,void *,void *);
static CVImageBufferRef (*fbSampleImage)(void *);
static void *galleryFrameStepHook(uint8_t *reader,void *a1,void *sample,void *a3,void *a4,void *a5,void *a6,void *a7){
 uint64_t ow=atomic_load(&galleryOrigW),oh=atomic_load(&galleryOrigH),bw=atomic_load(&galleryBigW),bh=atomic_load(&galleryBigH);
 if(reader&&sample&&bw&&bh&&fbSampleImage){
  uint64_t *tw=(uint64_t *)(reader+0x58),*th=(uint64_t *)(reader+0x60);
  if(*tw==ow&&*th==oh){
   // The engine hands this step the decoded image buffer itself (verified live on 4.0.105: asking it for a
   // sample buffer's image returned nothing). Accept a pixel buffer directly; a sample buffer is unwrapped.
   CVImageBufferRef image=CFGetTypeID((CFTypeRef)sample)==CVPixelBufferGetTypeID()?(CVImageBufferRef)sample:fbSampleImage(sample);
   if(image&&CFGetTypeID(image)==CVPixelBufferGetTypeID()&&CVPixelBufferGetWidth(image)==bw&&CVPixelBufferGetHeight(image)==bh){
    int32_t rot=*(int32_t *)(reader+0x70),*rw=(int32_t *)(reader+0x68),*rh=(int32_t *)(reader+0x6c);
    BOOL quarter=(rot==90||rot==270||rot==-90);
    if(!quarter&&*rw==(int32_t)ow&&*rh==(int32_t)oh){*rw=(int32_t)bw;*rh=(int32_t)bh;}
    else if(quarter&&*rw==(int32_t)oh&&*rh==(int32_t)ow){*rw=(int32_t)bh;*rh=(int32_t)bw;}
    else goto pass;                                                         // unexpected layout: leave it alone
    *tw=bw;*th=bh;
   }
  }
 }
pass:
 return origGalleryFrameStep(reader,a1,sample,a3,a4,a5,a6,a7);
}
// The panel's zoom buttons change the zoom without going through -setCurrentZoom:, so read it after each step.
static void (*origZoomIn)(id,SEL),(*origZoomOut)(id,SEL);
static void storeGalleryZoom(id overlay){
 rotationOwner=overlay;   // the crop-first preview reads zoom/pan/rotation/flip from this overlay
 double zoom=((double(*)(id,SEL))objc_msgSend)(overlay,sel_registerName("currentZoom"));
 if(isfinite(zoom)&&zoom>0)atomic_store(&galleryZoom,zoom);
}
static void zoomInHook(id self,SEL _cmd){origZoomIn(self,_cmd);storeGalleryZoom(self);touchedTransform();}
static void zoomOutHook(id self,SEL _cmd){origZoomOut(self,_cmd);storeGalleryZoom(self);touchedTransform();}
static void installGalleryDecodeSize(const void *avsBase){
 static BOOL done;if(done||!avsBase)return;
 const uint8_t *ret=(const uint8_t *)avsBase+AVS_GALLERY_DECODER_RET;
 if(memcmp(ret-sizeof galleryDecoderCall,galleryDecoderCall,sizeof galleryDecoderCall)!=0)return;   // only this exact build
 void (*hookFunction)(void *,void *,void **)=(void(*)(void *,void *,void **))dlsym(RTLD_DEFAULT,"MSHookFunction");
 void *create=dlsym(RTLD_DEFAULT,"VTDecompressionSessionCreate");
 fbFormatDims=(FBVideoDims(*)(const void *))dlsym(RTLD_DEFAULT,"CMVideoFormatDescriptionGetDimensions");
 Class overlay=NSClassFromString(@"AVSAccessibilityOverlay");
 Method zoom=overlay?class_getInstanceMethod(overlay,sel_registerName("setCurrentZoom:")):NULL;
 const char *zt=zoom?method_getTypeEncoding(zoom):NULL;
 if(!hookFunction||!create||!fbFormatDims||!zt||strcmp(zt,"v24@0:8d16")!=0)return;
 const uint8_t *frameStep=(const uint8_t *)avsBase+AVS_GALLERY_FRAME_STEP;
 fbSampleImage=(CVImageBufferRef(*)(void *))dlsym(RTLD_DEFAULT,"CMSampleBufferGetImageBuffer");
 Method zin=class_getInstanceMethod(overlay,sel_registerName("zoomIn")),zout=class_getInstanceMethod(overlay,sel_registerName("zoomOut"));
 Method zget=class_getInstanceMethod(overlay,sel_registerName("currentZoom"));
 const char *zgt=zget?method_getTypeEncoding(zget):NULL;
 // Without the frame step the bigger decode would only be shrunk again: install all of it or none of it.
 if(memcmp(frameStep,galleryFrameStepPrologue,sizeof galleryFrameStepPrologue)!=0||!fbSampleImage||!zin||!zout||!zgt||strcmp(zgt,"d16@0:8")!=0)return;
 done=YES;
 origZoomIn=(void(*)(id,SEL))method_setImplementation(zin,(IMP)zoomInHook);
 origZoomOut=(void(*)(id,SEL))method_setImplementation(zout,(IMP)zoomOutHook);
 hookFunction((void *)frameStep,(void *)galleryFrameStepHook,(void **)&origGalleryFrameStep);
 // Never touch UIKit here: this runs from the dylib initializer, before SpringBoard's UIApplication exists, and
 // +[UIScreen mainScreen] asserts there (SIGABRT -> safe mode, 4.0.103). The screen is read later on the main
 // thread; until then galleryScreenAspect is 0 and the decoder size is left exactly as the engine asked.
 readGalleryScreenAspect(0);
 galleryDecoderReturn=(uintptr_t)ret;
 origSetCurrentZoom=(void(*)(id,SEL,double))method_setImplementation(zoom,(IMP)setCurrentZoomHook);
 hookFunction(create,(void *)decoderCreateHook,(void **)&origDecoderCreate);
}
// ---- Gallery readiness (first-open smoothness) ----
// The camera floor (FemBabeDaemonFPS) applied only while the engine's activity heartbeat (com.apple.avfcache.inj)
// was fresh - i.e. while frames were already flowing. An app opening its camera for the first time configures it
// BEFORE injection starts (measured 2026-12-12: DoorDash's 15/30 request read with a 32 s old heartbeat), so the
// first session ran unclamped and stuttered until the user backed out and in. This publishes a separate, expiring
// "gallery injection ready" state from the engine's own provider state - before any camera opens:
//   ready = +[AVSLocalDataProvider shared].isActive, its currentMediaPath exists on disk, and for a video its frame
//           reader is loaded.
// State = session generation << 32 | uptime stamp (0.1 s), refreshed every second while ready, cleared at once when
// not ready; consumers treat it as expired after 3 s (covers a SpringBoard crash/restart). The activity heartbeat
// is left untouched.
#define FB_READY_NOTIFY "com.apple.avfcache.fbready"
static BOOL galleryReady(void){
 Class cls=NSClassFromString(@"AVSLocalDataProvider");
 if(!cls||![cls respondsToSelector:sel_registerName("shared")])return NO;
 id provider=((id(*)(id,SEL))objc_msgSend)(cls,sel_registerName("shared"));
 if(!provider)return NO;
 SEL isActive=sel_registerName("isActive"),isVideo=sel_registerName("isVideo"),path=sel_registerName("currentMediaPath");
 if(![provider respondsToSelector:isActive]||![provider respondsToSelector:path])return NO;
 if(!((BOOL(*)(id,SEL))objc_msgSend)(provider,isActive))return NO;
 id media=((id(*)(id,SEL))objc_msgSend)(provider,path);
 if(![media isKindOfClass:NSString.class]||![NSFileManager.defaultManager fileExistsAtPath:media])return NO;
 if([provider respondsToSelector:isVideo]&&((BOOL(*)(id,SEL))objc_msgSend)(provider,isVideo)){
  Ivar reader=class_getInstanceVariable(cls,"_assetReader");
  if(!reader||!object_getIvar(provider,reader))return NO;   // video selected but not loaded yet
 }
 return YES;
}
// USB / Wi-Fi stream readiness (4.0.126): AVSRemoteDataProvider decodes the PC stream whether or not a camera is
// open and stamps every stored frame (_latestFrameStoreTime, CACurrentMediaTime clock - verified live). Running with
// a frame stored in the last 1.5 s = a live stream is ready to inject, so the camera floor applies on an app's first
// open in USB mode too (it only covered gallery before). Ivars are read by name with their types checked.
// A typed BOOL ivar of the class's +shared instance; NO when anything doesn't match.
static BOOL sharedBoolIvar(NSString *className,const char *name){
 Class cls=NSClassFromString(className);
 if(!cls||![cls respondsToSelector:sel_registerName("shared")])return NO;
 id shared=((id(*)(id,SEL))objc_msgSend)(cls,sel_registerName("shared"));
 Ivar iv=shared?class_getInstanceVariable(cls,name):NULL;
 const char *type=iv?ivar_getTypeEncoding(iv):NULL;
 if(!type||strcmp(type,"B")!=0)return NO;
 return *(BOOL *)((uint8_t *)(__bridge void *)shared+ivar_getOffset(iv));
}
// Measured live (4.0.126): in USB mode the engine stops pulling frames as soon as no camera is open, so "frames in
// the last 1.5 s" was already off when an app opened its camera - the app's 15 fps minimum went through again. The
// PC link itself stays up (PC page: iPhone CONNECTED): AVSLocalTransport running + client connected + handshake
// complete, or AVSStreamTransport connected for Wi-Fi. Ready while that link is up; fresh frames remain a backup.
static BOOL remoteLinkReady(void){
 if(sharedBoolIvar(@"AVSLocalTransport","_isRunning")&&sharedBoolIvar(@"AVSLocalTransport","_isClientConnected")&&sharedBoolIvar(@"AVSLocalTransport","_handshakeComplete"))return YES;
 return sharedBoolIvar(@"AVSStreamTransport","_isConnected");
}
static BOOL remoteStreamReady(void){
 Class cls=NSClassFromString(@"AVSRemoteDataProvider");
 if(!cls||![cls respondsToSelector:sel_registerName("shared")])return NO;
 id provider=((id(*)(id,SEL))objc_msgSend)(cls,sel_registerName("shared"));
 if(!provider)return NO;
 Ivar running=class_getInstanceVariable(cls,"_isRunning"),stored=class_getInstanceVariable(cls,"_latestFrameStoreTime");
 if(!running||!stored)return NO;
 const char *rt=ivar_getTypeEncoding(running),*st=ivar_getTypeEncoding(stored);
 if(!rt||!st||strcmp(rt,"B")!=0||strcmp(st,"d")!=0)return NO;
 uint8_t *base=(uint8_t *)(__bridge void *)provider;
 if(!*(BOOL *)(base+ivar_getOffset(running)))return NO;
 double t=*(double *)(base+ivar_getOffset(stored)),age=CACurrentMediaTime()-t;
 return t>0&&age>=0&&age<=1.5;
}
// Per-media settings (4.0.128). The engine keeps ONE set of transform/filter settings for every media in the
// "Switch media" list (xform.plist): Keep settings ON carries the current set to the next media, OFF resets it on
// each switch (traced live: -[AVSAccessibilityOverlay setLastMediaKey:] with the new media, then setCurrentZoom/
// Rotation/PanX/PanY/FlipH(defaults) in the same instant). Here each media remembers its own: on a switch the
// outgoing media's values are saved under its key, and the incoming media's saved values (if it has any) are put
// back through the engine's own setters; a media never adjusted behaves exactly as before. Live Motion goes through
// the engine's own toggle handler (license check, motion engine apply) with a stand-in switch object. Screen
// Light, chroma key and background colour stay shared. Saved to /var/tmp/com.apple.avfcache/fb_permedia.plist.
#define FB_PERMEDIA_PATH @"/var/tmp/com.apple.avfcache/fb_permedia.plist"
static IMP origSetLastMediaKey;
static NSMutableDictionary *perMediaStore;
static Class perMediaSwitchClass;
static BOOL perMediaSwitchOn(id self,SEL _cmd){return [objc_getAssociatedObject(self,"fbOn") boolValue];}
static void perMediaSwitchSetOn(id self,SEL _cmd,BOOL on){objc_setAssociatedObject(self,"fbOn",@(on),OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
static NSArray<NSString *> *perMediaDoubles(void){
 return @[@"currentZoom",@"currentPanX",@"currentPanY",@"currentBrightness",@"currentContrast",@"currentSaturation",@"currentGamma",
          @"currentGrain",@"currentBlur",@"currentSharpen",@"currentExposure",@"currentTemperature",@"currentTint",@"currentGrainSize",@"currentGrainRoughness"];
}
static NSArray<NSString *> *perMediaBools(void){return @[@"flipHEnabled",@"forceUpright"];}
static SEL perMediaSetter(NSString *getter){
 return NSSelectorFromString([NSString stringWithFormat:@"set%@%@:",[[getter substringToIndex:1] uppercaseString],[getter substringFromIndex:1]]);
}
static BOOL perMediaTypes(id o,NSString *getter,const char *getType,const char *setType){
 Method g=class_getInstanceMethod(object_getClass(o),NSSelectorFromString(getter)),s=class_getInstanceMethod(object_getClass(o),perMediaSetter(getter));
 const char *gt=g?method_getTypeEncoding(g):NULL,*st=s?method_getTypeEncoding(s):NULL;
 return gt&&st&&strcmp(gt,getType)==0&&strcmp(st,setType)==0;
}
static NSDictionary *perMediaSnapshot(id o){
 NSMutableDictionary *d=[NSMutableDictionary dictionary];
 for(NSString *k in perMediaDoubles())if(perMediaTypes(o,k,"d16@0:8","v24@0:8d16")){
  double v=((double(*)(id,SEL))objc_msgSend)(o,NSSelectorFromString(k));if(isfinite(v))d[k]=@(v);
 }
 for(NSString *k in perMediaBools())if(perMediaTypes(o,k,"B16@0:8","v20@0:8B16"))d[k]=@(((BOOL(*)(id,SEL))objc_msgSend)(o,NSSelectorFromString(k)));
 if(perMediaTypes(o,@"currentRotation","i16@0:8","v20@0:8i16"))d[@"currentRotation"]=@(((int(*)(id,SEL))objc_msgSend)(o,sel_registerName("currentRotation")));
 Method mot=class_getInstanceMethod(object_getClass(o),sel_registerName("_avs_cfg_motOn"));
 if(mot&&strcmp(method_getTypeEncoding(mot),"B16@0:8")==0)d[@"motOn"]=@(((BOOL(*)(id,SEL))objc_msgSend)(o,sel_registerName("_avs_cfg_motOn")));
 return d;
}
// The camera side applies zoom/rotation/pan from a packed state the engine publishes in -postTransformNotify (verified:
// its apply routine AVServicesd+0x1a93b8, used by rotate/reset, resets transformRetryN, calls the same publish step and
// re-posts from a timer). Setting the overlay values alone changed the panel but not the picture.
static void perMediaPublishTransform(id o){
 SEL post=sel_registerName("postTransformNotify"),retry=sel_registerName("setTransformRetryN:");
 Method pm=class_getInstanceMethod(object_getClass(o),post),rm=class_getInstanceMethod(object_getClass(o),retry);
 if(!pm||strcmp(method_getTypeEncoding(pm),"v16@0:8")!=0)return;
 const char *rt=rm?method_getTypeEncoding(rm):NULL;
 if(rt&&strcmp(rt,"v24@0:8q16")==0)((void(*)(id,SEL,long long))objc_msgSend)(o,retry,0);
 else if(rt&&strcmp(rt,"v20@0:8i16")==0)((void(*)(id,SEL,int))objc_msgSend)(o,retry,0);
 @try{((void(*)(id,SEL))objc_msgSend)(o,post);}@catch(__unused NSException *e){}
}
static void perMediaApply(id o,NSDictionary *d,NSObject *visit){
 BOOL changed=NO;
 for(NSString *k in perMediaDoubles()){
  NSNumber *v=d[k];if(!v||!perMediaTypes(o,k,"d16@0:8","v24@0:8d16"))continue;
  double now=((double(*)(id,SEL))objc_msgSend)(o,NSSelectorFromString(k));
  if(now!=v.doubleValue){((void(*)(id,SEL,double))objc_msgSend)(o,perMediaSetter(k),v.doubleValue);changed=YES;}
 }
 for(NSString *k in perMediaBools()){
  NSNumber *v=d[k];if(!v||!perMediaTypes(o,k,"B16@0:8","v20@0:8B16"))continue;
  if(((BOOL(*)(id,SEL))objc_msgSend)(o,NSSelectorFromString(k))!=v.boolValue){((void(*)(id,SEL,BOOL))objc_msgSend)(o,perMediaSetter(k),v.boolValue);changed=YES;}
 }
 NSNumber *r=d[@"currentRotation"];
 if(r&&perMediaTypes(o,@"currentRotation","i16@0:8","v20@0:8i16")&&((int(*)(id,SEL))objc_msgSend)(o,sel_registerName("currentRotation"))!=r.intValue){
  ((void(*)(id,SEL,int))objc_msgSend)(o,sel_registerName("setCurrentRotation:"),r.intValue);changed=YES;
 }
 NSNumber *mot=d[@"motOn"];SEL toggle=sel_registerName("_avs_cfg_motTogChg:");
 if(mot&&perMediaSwitchClass&&[o respondsToSelector:toggle]&&[o respondsToSelector:sel_registerName("_avs_cfg_motOn")]
    &&((BOOL(*)(id,SEL))objc_msgSend)(o,sel_registerName("_avs_cfg_motOn"))!=mot.boolValue){
  id sw=[[perMediaSwitchClass alloc] init];perMediaSwitchSetOn(sw,NULL,mot.boolValue);
  @try{((void(*)(id,SEL,id))objc_msgSend)(o,toggle,sw);}@catch(__unused NSException *e){}
 }
 if(changed&&[o respondsToSelector:sel_registerName("persistTransformPrefs")])((void(*)(id,SEL))objc_msgSend)(o,sel_registerName("persistTransformPrefs"));
 if(changed){
  // Publish now and twice more shortly after (the engine's own apply also re-posts from a timer).
  perMediaPublishTransform(o);
  __weak id weak=o;
  for(int i=1;i<=2;i++)dispatch_after(dispatch_time(DISPATCH_TIME_NOW,i*250*NSEC_PER_MSEC),dispatch_get_main_queue(),^{id x=weak;if(fbStillVisiting(x,visit))perMediaPublishTransform(x);});
 }
}
static atomic_bool fbWriteFailed;
static void perMediaSave(void){
 static dispatch_queue_t writer;
 static dispatch_once_t once;
 dispatch_once(&once,^{writer=dispatch_queue_create("com.fembabe.gallery.settings",DISPATCH_QUEUE_SERIAL);});
 NSDictionary *copy=[perMediaStore copy];
 dispatch_async(writer,^{
  if(![copy writeToFile:FB_PERMEDIA_PATH atomically:YES])atomic_store(&fbWriteFailed,true);
 });
}
static void setLastMediaKeyHook(id self,SEL cmd,id key){
 id old=nil;
 @try{if([self respondsToSelector:sel_registerName("lastMediaKey")])old=((id(*)(id,SEL))objc_msgSend)(self,sel_registerName("lastMediaKey"));}@catch(__unused NSException *e){}
 BOOL switching=[old isKindOfClass:NSString.class]&&[key isKindOfClass:NSString.class]&&![old isEqualToString:key];
 NSObject *visit=(switching || !old || !key)?fbNewVisit(self):nil;
 if(switching){
  if(!perMediaStore){perMediaStore=[[NSDictionary dictionaryWithContentsOfFile:FB_PERMEDIA_PATH] mutableCopy]?:[NSMutableDictionary dictionary];}
  BOOL dirty=atomic_exchange(&fbWriteFailed,false) || perMediaStore.count>64;
  @try{
   NSDictionary *snapshot=perMediaSnapshot(self);
   if(snapshot && ![snapshot isEqual:perMediaStore[old]]){perMediaStore[old]=snapshot;dirty=YES;}
  }@catch(__unused NSException *e){}
  if(dirty){
   while(perMediaStore.count>64)[perMediaStore removeObjectForKey:perMediaStore.allKeys.firstObject];
   perMediaSave();
  }
 }
 if(visit){
  os_unfair_lock_lock(&fbSwapLock);
  uint64_t next=atomic_fetch_add(&fbStillVisit,1)+1;
  fbSwap.target=switching && fbSwap.last.valid?next:0;
  fbSwap.until=fbVideoNow()+1000;
  if(!switching)fbSwap.last.valid=false;
  os_unfair_lock_unlock(&fbSwapLock);
 }
 ((void(*)(id,SEL,id))origSetLastMediaKey)(self,cmd,key);
 if(visit && key)fbProbeGalleryStartup();
 if(!switching)return;
 NSDictionary *saved=perMediaStore[key];
 if(![saved isKindOfClass:NSDictionary.class])saved=@{@"currentRotation":@0,@"currentZoom":@1,@"currentPanX":@0,@"currentPanY":@0};
 __weak id weakSelf=self;NSString *wanted=[key copy];
 void (^apply)(void)=^{
  id o=weakSelf;if(!fbStillVisiting(o,visit))return;
  id now=((id(*)(id,SEL))objc_msgSend)(o,sel_registerName("lastMediaKey"));
  if(![now isKindOfClass:NSString.class]||![now isEqualToString:wanted])return;   // switched on again meanwhile
  @try{perMediaApply(o,saved,visit);}@catch(__unused NSException *e){}
 };
 // A second restore could overwrite an adjustment made immediately after switching.
 dispatch_async(dispatch_get_main_queue(),apply);
}
static void installPerMediaSettings(void){
 static BOOL done;if(done)return;
 Class overlay=NSClassFromString(@"AVSAccessibilityOverlay");
 Method set=overlay?class_getInstanceMethod(overlay,sel_registerName("setLastMediaKey:")):NULL;
 Method get=overlay?class_getInstanceMethod(overlay,sel_registerName("lastMediaKey")):NULL;
 if(!set||!get||strcmp(method_getTypeEncoding(set),"v24@0:8@16")!=0||strcmp(method_getTypeEncoding(get),"@16@0:8")!=0)return;
 done=YES;
 Class sw=objc_allocateClassPair(NSObject.class,"FBPerMediaSwitch",0);
 if(sw){
  class_addMethod(sw,sel_registerName("isOn"),(IMP)perMediaSwitchOn,"B16@0:8");
  class_addMethod(sw,sel_registerName("setOn:"),(IMP)perMediaSwitchSetOn,"v20@0:8B16");
  objc_registerClassPair(sw);perMediaSwitchClass=sw;
 }else perMediaSwitchClass=NSClassFromString(@"FBPerMediaSwitch");
 origSetLastMediaKey=method_setImplementation(set,(IMP)setLastMediaKeyHook);
}
static void startReadinessPublisher(void){
 static dispatch_source_t timer;static int token=-1;static uint64_t generation;static int lastReady=-1;
 if(timer)return;
 generation=(uint64_t)(arc4random()|1u);
 dispatch_queue_t q=dispatch_queue_create("com.fembabe.readiness",DISPATCH_QUEUE_SERIAL);
 timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,q);
 dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,15*(int64_t)NSEC_PER_SEC),NSEC_PER_SEC,100*NSEC_PER_MSEC);   // not during SpringBoard start-up
 dispatch_source_set_event_handler(timer,^{
  BOOL registered=token>=0||notify_register_check(FB_READY_NOTIFY,&token)==NOTIFY_STATUS_OK;
  if(!registered)token=-1;
  BOOL ready=NO;
  if(registered)@try{
   BOOL gallery=galleryReady();
   if(gallery)fbNoteGalleryReady();
   ready=(gallery||remoteLinkReady()||remoteStreamReady());
  }@catch(__unused NSException *e){ready=NO;}
  BOOL published=NO;
  if(ready){
   uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/100000000ull;
   published=notify_set_state(token,(generation<<32)|(now&0xffffffffull))==NOTIFY_STATUS_OK;
   if(published)lastReady=1;
  }else if(registered&&lastReady!=0){
   if(notify_set_state(token,0)==NOTIFY_STATUS_OK)lastReady=0;
  }
  BOOL wasPublished=atomic_exchange(&fbReadyPublished,published);
  if(published||wasPublished)atomic_store(&fbAwaitFirstFrame,!published);
  if(fbProbesLeft && (published||!--fbProbesLeft)){
   fbProbesLeft=0;
   dispatch_source_set_timer(fbReadyTimer,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),NSEC_PER_SEC,100*NSEC_PER_MSEC);
  }
 });
 fbReadyTimer=timer;
 fbReadyQueue=q;
 atomic_store(&fbAwaitFirstFrame,true);
 dispatch_resume(timer);
 atomic_store(&fbPublisherRunning,true);
}
// ---- end gallery readiness ----
static void install(unsigned attempt){
 installFloatingFirstFrame();
 Class c=NSClassFromString(@"AVSPresentationController");
 Method m=c?class_getInstanceMethod(c,sel_registerName("buildAndShow")):NULL;
 Method l=c?class_getInstanceMethod(c,sel_registerName("handleLogin")):NULL;
  if(m&&l){original=method_setImplementation(m,(IMP)build);originalLogin=method_setImplementation(l,(IMP)login);
    // Error mappers are installed lazily by login(); scanning classes here blocked SpringBoard's main
    // thread while the home screen was being built after a respring.
   Method error=class_getInstanceMethod(c,sel_registerName("showError:"));if(error)originalShowError=method_setImplementation(error,(IMP)cleanError);
   Method ex=class_getInstanceMethod(c,sel_registerName("_avs_pres_showExp"));
   Method wallet=class_getInstanceMethod(c,sel_registerName("showWallet"));
   Method currency=class_getInstanceMethod(c,sel_registerName("showCurrencySelector"));
   Method wb=class_getInstanceMethod(c,sel_registerName("buildAndShowWallet"));
   Method cb=class_getInstanceMethod(c,sel_registerName("buildAndShowCurrencySelector"));
   if(ex)originalExpired=method_setImplementation(ex,(IMP)expiredScreen);
   if(wallet)method_setImplementation(wallet,(IMP)walletScreen);
   if(currency)method_setImplementation(currency,(IMP)currencyScreen);
   if(wb)method_setImplementation(wb,(IMP)walletBuild);
   if(cb)method_setImplementation(cb,(IMP)currencyBuild);
     class_addMethod(c,sel_registerName("fembabeOpenBot"),(IMP)openBot,"v@:");
     class_addMethod(c,sel_registerName("fembabeOpenSupport"),(IMP)openSupport,"v@:");
    for(const char **p=(const char*[]){"showTelegramPrompt",NULL};*p;p++){Method method=class_getInstanceMethod(c,sel_registerName(*p));if(method)method_setImplementation(method,(IMP)noChannelInvite);}
    for(const char **p=(const char*[]){"showWelcome","buildAndShowWelcome",NULL};*p;p++){Method method=class_getInstanceMethod(c,sel_registerName(*p));if(method)method_setImplementation(method,(IMP)skipChannelScreen);}
    Method channel=class_getInstanceMethod(c,sel_registerName("buildAndShowTelegramWithTitle:body:"));if(channel)method_setImplementation(channel,(IMP)skipChannelBuilder);
    Class config=NSClassFromString(@"AVSServiceConfiguration");Method invite=config?class_getInstanceMethod(config,sel_registerName("pokeTelegramInviteAfterLogin")):NULL;if(invite)method_setImplementation(invite,(IMP)noChannelInvite);
   for(const char **p=(const char*[]){"openTelegramChannel","handleTelegramJoin",NULL};*p;p++){Method method=class_getInstanceMethod(c,sel_registerName(*p));if(method)method_setImplementation(method,(IMP)openBot);}
   // Remove entry points that construct payment screens or create payments.
   for(const char **p=(const char*[]){"walletRechargeTapped","walletResumePayment","showCoinSelectionForAmount:","_pixRechargeAmount:","createCryptoPaymentWithAmount:currency:","showPIXWindowWithCode:amount:","showCryptoWindowWithAddress:cryptoAmount:cryptoCurrency:fiatAmount:paymentId:display:commit:","handlePlanRecharge:","handlePlanPurchase:",NULL};*p;p++){Method method=class_getInstanceMethod(c,sel_registerName(*p));if(method)method_setImplementation(method,(IMP)botOnly);}
   addThemeHook(c,"showWindow:",YES);
   Class panel=NSClassFromString(@"AVSPreferencePanel"),overlay=NSClassFromString(@"AVSAccessibilityOverlay");
   for(Class cls in @[panel?:NSObject.class,overlay?:NSObject.class,c?:NSObject.class])if(cls!=NSObject.class)installFooterHook(cls);
   for(Class cls in @[panel?:NSObject.class,overlay?:NSObject.class]){
    addThemeHook(cls,"show",NO);
    for(const char **p=(const char*[]){"setMenuWindow:","setPanelWindow:","setButtonWindow:","setMediaListWindow:","setBlurView:","setPanelBlur:","setWalletButton:","setFloatingButton:","set_avs_cfg_statusLabel:",NULL};*p;p++)addThemeHook(cls,*p,YES);
   }
     addThemeHook(overlay,"_avs_ov_showPnl",NO);addThemeHook(overlay,"showMediaSlotsList",NO);
     Class gps=NSClassFromString(@"AVSMapController");
     for(const char **p=(const char*[]){"show","_enterMiniMode","_exitMiniMode","_miniApplyTexts",NULL};*p;p++)addThemeHook(gps,*p,NO);
     addThemeHook(gps,"_speedModeChanged:",YES);
   Method walletTapped=panel?class_getInstanceMethod(panel,sel_registerName("walletTapped")):NULL;if(walletTapped)method_setImplementation(walletTapped,(IMP)openBot);
   Method alertTopmost=panel?class_getInstanceMethod(panel,sel_registerName("presentAlertTopmost:what:")):NULL;
   if(alertTopmost&&method_getNumberOfArguments(alertTopmost)==4&&!originalPresentAlertTopmost)originalPresentAlertTopmost=method_setImplementation(alertTopmost,(IMP)presentAlertTopmostHook);
   Method menuMode=panel?class_getInstanceMethod(panel,sel_registerName("setMenuMode:")):NULL;
   if(menuMode&&method_getNumberOfArguments(menuMode)==3&&!originalSetMenuMode)originalSetMenuMode=method_setImplementation(menuMode,(IMP)setMenuModeHook);
   Class localData=NSClassFromString(@"AVSLocalDataProvider");
   Method avsMethod=localData?class_getInstanceMethod(localData,sel_registerName("_avs_dat_picker")):NULL;
   Dl_info avsInfo;if(avsMethod&&!avsImageBase&&dladdr((const void*)method_getImplementation(avsMethod),&avsInfo))avsImageBase=avsInfo.dli_fbase;
   installShutterRotationFix(avsImageBase);
   installMemoryGateTuning(avsImageBase);
   installPullRateFloor(avsImageBase);
   installGalleryDecodeSize(avsImageBase);
   installCropFirstPreview(avsImageBase);
   startReadinessPublisher();
   installPerMediaSettings();
   fbInstallPhotoCache(avsImageBase,localData);
   if(fbOriginalLoad)fbInstallStillVisit(localData);
   Method canLoad=class_getInstanceMethod(NSClassFromString(@"NSItemProvider"),sel_registerName("canLoadObjectOfClass:"));
   if(canLoad&&avsImageBase&&method_getNumberOfArguments(canLoad)==3&&!originalCanLoadObjectOfClass)originalCanLoadObjectOfClass=method_setImplementation(canLoad,(IMP)canLoadObjectOfClassHook);
   Method panelWebsite=panel?class_getInstanceMethod(panel,sel_registerName("openWebsiteTapped")):NULL;if(panelWebsite)method_setImplementation(panelWebsite,(IMP)openWebsite);
  Method website=class_getInstanceMethod(c,sel_registerName("openWebsite"));
  if(website&&method_getNumberOfArguments(website)==2)method_setImplementation(website,(IMP)openWebsite);
  return;}
 if(attempt<40)dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC/4),dispatch_get_main_queue(),^{install(attempt+1);});
}
__attribute__((constructor))static void init(){
 installLegacyTextFilter();
 // Install interception synchronously; view/image work still occurs on UIKit's
 // main-thread creation path, never here during image loading.
 installFloatingFirstFrame();install(0);
}
