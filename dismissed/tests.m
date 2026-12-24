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
int main(void){@autoreleasepool{
 configure(@[@"ph.telegra.Telegraph"]);assert(targets.count==3);
 configure(nil);assert(targets.count==4);
 assert(!install());terminateApp=record;assert(install());assert(!install());
 SBAppSwitcherModel *m=[SBAppSwitcherModel new];
 running=true;pidValue=987654;
 bid=@"com.apple.camera";[m removeAppLayouts:@[m]];
 for(int i=0;i<4;i++)assert(!watches[i].armed);
 for(int i=0;i<4;i++){
  bid=targets[i];visible=true;
  [m removeAppLayouts:@[m]];assert(!watches[i].armed);
  visible=false;unknown=true;[m removeAppLayouts:@[m]];assert(!watches[i].armed);
  unknown=false;running=false;[m removeAppLayouts:@[m]];assert(watches[i].armed);
  running=true;double t=NSProcessInfo.processInfo.systemUptime;
  checkWatch(m,i,t);checkWatch(m,i,t+14);assert(requests==i*2);
  audio=true;checkWatch(m,i,t+16);audio=false;
  checkWatch(m,i,t+18);work=true;checkWatch(m,i,t+35);work=false;
  checkWatch(m,i,t+36);pidValue++;
  checkWatch(m,i,t+52);assert(requests==i*2);
  checkWatch(m,i,t+67);assert(requests==i*2+1);
  checkWatch(m,i,t+200);assert(requests==i*2+1);
  pidValue++;checkWatch(m,i,t+201);checkWatch(m,i,t+216);
  assert(requests==i*2+2);
  pidValue++;checkWatch(m,i,t+217);checkWatch(m,i,t+235);assert(requests==i*2+2);
  front=true;checkWatch(m,i,t+236);assert(!watches[i].armed);front=false;
  [m removeAppLayouts:@[m]];visible=true;checkWatch(m,i,t+400);assert(!watches[i].armed);
 }
 assert(originalCalls==17 && requests==8);
 puts("PASS 4 targets, exception list, original callback, protected apps, hidden/unknown cards, grace, audio, activity, foreground, PID changes and retry caps");
}}
