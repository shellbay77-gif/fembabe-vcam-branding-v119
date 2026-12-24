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
  unknown=false;running=false;[m removeAppLayouts:@[m]];assert(!watches[i].armed);
  running=true;
  for(int scenario=0;scenario<8;scenario++){
   [m removeAppLayouts:@[m]];assert(watches[i].armed);
   double t=watches[i].since;
   checkWatch(m,i,t+14);assert(watches[i].armed && requests==i);
   switch(scenario){
    case 0:audio=true;break;
    case 1:work=true;break;
    case 2:pidValue++;break;
    case 3:front=true;break;
    case 4:visible=true;break;
    case 5:running=false;break;
    case 6:break; // overdue timer
    case 7:break; // eligible
   }
   checkWatch(m,i,t+(scenario==6?26:15));
   assert(!watches[i].armed && requests==i+(scenario==7));
   audio=work=front=visible=false;running=true;
  }
  pidValue++;checkWatch(m,i,watches[i].lastRequest+200);
  [m removeAppLayouts:@[m]];assert(!watches[i].armed && requests==i+1);
 }
 assert(originalCalls==49 && requests==4);
 puts("PASS four targets, exceptions, original callback, absent process, activity, PID changes, reopen, expiry, grace, cooldown and timer disarm");
}}
