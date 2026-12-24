#define AC_TEST
#import "AfterClose.m"
#include <assert.h>
static NSString *bid;
static bool running,front,audio,work,visible,unknown;
static int pidValue,requests,originalCalls;
@interface SBAppSwitcherModel : NSObject
-(void)removeAppLayouts:(id)layouts;
@end
@implementation SBAppSwitcherModel
-(id)appLayout{return self;}
-(id)allItems{return @[self];}
-(id)bundleIdentifier{return bid;}
-(bool)isHomeScreenDisplayItem{return false;}
-(void)removeAppLayouts:(id)layouts {originalCalls++;}
-(id)appLayoutsForBundleIdentifier:(id)key includingHiddenAppLayouts:(bool)include{
 assert(include);return unknown?nil:(visible?@[@1]:@[]);
}
-(bool)containsItemWithBundleIdentifier:(id)key{return [key isEqual:bid];}
@end
@interface SBApplicationController : NSObject
@end
@implementation SBApplicationController
+(id)sharedInstanceIfExists{return self;}
+(id)applicationWithBundleIdentifier:(id)key{return [key isEqual:bid]?self:nil;}
+(id)bundleIdentifier{return bid;}
+(bool)isInternalApplication{return [bid hasSuffix:@".internal"];}
+(bool)isAnyTerminationAssertionInEffect{return false;}
+(id)bundleURL{return [NSURL fileURLWithPath:[bid hasSuffix:@".extension"]?@"/Example.appex":@"/Applications/Test.app"];}
+(id)processState{return self;}
+(bool)isRunning{return running;}
+(bool)isForeground{return front;}
+(bool)isPlayingAudio{return audio;}
+(id)backgroundActivityAttributionsByIdentifier{return work?@{@"call":@YES}:@{};}
+(int)pid{return pidValue;}
@end
static void record(NSString *key,int reason,bool report,NSString *message){
 assert([key isEqual:bid] && !front && !audio && !work && !visible && running);
 assert(reason==5 && !report);requests++;
}

@interface SBFluidSwitcherViewController:NSObject
@end
@implementation SBFluidSwitcherViewController
-(void)containerWillBeginSwipingToKill:(id)c{}
-(void)killContainer:(id)c forReason:(long long)r{}
@end
int main(void){@autoreleasepool{
 configure(@[@"test.skip"]);assert(!install());terminateApp=record;assert(install());assert(!install());
 SBAppSwitcherModel *m=[SBAppSwitcherModel new];
 SBFluidSwitcherViewController *vc=[SBFluidSwitcherViewController new];
 running=true;pidValue=987654;
 for(NSString *key in @[@"test.skip",@"test.internal",@"test.extension",@"com.apple.springboard",@"com.apple.mobilesafari",@"new.app",@"example.other"]){
  bid=key;
  int before=requests;
  [m removeAppLayouts:@[m]];assert(!pending.count);
  [vc killContainer:m forReason:1];[m removeAppLayouts:@[m]];assert(!pending.count);
  [vc containerWillBeginSwipingToKill:m];[m removeAppLayouts:@[m]];assert(!pending.count);
  for(int i=0;i<10;i++){
   visible=i==0;unknown=i==1;
   [vc containerWillBeginSwipingToKill:m];[vc killContainer:m forReason:1];
   [m removeAppLayouts:@[m]];
   if(i<2||originalCalls<=52){assert(!pending.count);continue;}
   ACDismissal *w=pending[key];assert(w);
   check(w,w.start+14);assert(pending.count==1);
   switch(i){
    case 2:audio=true;break;
    case 3:work=true;break;
    case 4:pidValue++;break;
    case 5:front=true;break;
    case 6:visible=true;break;
    case 7:running=false;break;
   }
   check(w,w.start+(i==8?26:15));check(w,w.start+16);
   assert(!pending.count && requests==before+(i==9));
   audio=front=work=visible=false;running=true;
  }
 }
 assert(requests==3 && originalCalls==91);
 puts("PASS dynamic apps, exclusions, internal apps, extensions, canceled swipe, no swipe, automatic removal, grace, expiry, reopen, activity and process changes");
}}
