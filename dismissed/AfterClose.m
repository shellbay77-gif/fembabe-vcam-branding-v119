#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <unistd.h>

// Only the four exact main-app identifiers. Never use process name matching.
static NSArray<NSString *> *targets;
static __weak id model;
static void (*removeOriginal)(id,SEL,id);
static void (*terminateApp)(NSString *,int,bool,NSString *);
static BOOL scheduled;
static const double grace=15, retry=120;
typedef struct {
 BOOL armed;
 pid_t seen;
 double since,lastRequest;
} Watch;
static Watch watches[4];

static BOOL typed(id obj,SEL selector,const char *encoding){
 if(!obj)return NO;
 Method m=class_getInstanceMethod(object_getClass(obj),selector);
 const char *t=m?method_getTypeEncoding(m):NULL;
 return t && strcmp(t,encoding)==0;
}
static id getObject(id obj,const char *name){
 SEL s=sel_registerName(name);
 return typed(obj,s,"@16@0:8")?((id(*)(id,SEL))objc_msgSend)(obj,s):nil;
}
static BOOL flag(id obj,const char *name,BOOL *result){
 SEL s=sel_registerName(name);
 if(!typed(obj,s,"B16@0:8"))return NO;
 *result=((BOOL(*)(id,SEL))objc_msgSend)(obj,s);
 return YES;
}
// -1 = uncertain. A hidden card also counts as open.
static int cardState(id m,NSString *bid){
 SEL query=sel_registerName("appLayoutsForBundleIdentifier:includingHiddenAppLayouts:");
 if(!typed(m,query,"@28@0:8@16B24"))return -1;
 id arr=((id(*)(id,SEL,id,BOOL))objc_msgSend)(m,query,bid,YES);
 if(!arr){
  SEL all=sel_registerName("appLayoutsIncludingHiddenAppLayouts:");
  if(!typed(m,all,"@20@0:8B16"))return -1;
  id list=((id(*)(id,SEL,BOOL))objc_msgSend)(m,all,YES);
  if(![list isKindOfClass:NSArray.class] && ![list isKindOfClass:NSSet.class])return -1;
  SEL contains=sel_registerName("containsItemWithBundleIdentifier:");
  for(id card in list){
   if(!typed(card,contains,"B24@0:8@16"))return -1;
   if(((BOOL(*)(id,SEL,id))objc_msgSend)(card,contains,bid))return 1;
  }
  return 0;
 }
 if(![arr isKindOfClass:NSArray.class] && ![arr isKindOfClass:NSSet.class])return -1;
 return [arr count]?1:0;
}
static BOOL inRemoved(id layouts,NSString *bid){
 if(![layouts isKindOfClass:NSArray.class] && ![layouts isKindOfClass:NSSet.class])return NO;
 SEL s=sel_registerName("containsItemWithBundleIdentifier:");
 for(id layout in layouts){
  if(typed(layout,s,"B24@0:8@16") &&
    ((BOOL(*)(id,SEL,id))objc_msgSend)(layout,s,bid))return YES;
 }
 return NO;
}
static void resetWatch(Watch *w){
 double last=w->lastRequest;*w=(Watch){.lastRequest=last};
}
static void disarmAll(void){for(int i=0;i<4;i++)resetWatch(&watches[i]);}
static void arm(id sender,unsigned mask){
 if(model!=sender){disarmAll();model=sender;}
 for(NSUInteger i=0;i<targets.count;i++)if(mask&(1u<<i)){
  Watch *w=&watches[i];
  resetWatch(w);
  w->armed=cardState(sender,targets[i])==0;
 }
}
// Returns a positive PID only for a running, nonforeground main app.
// Unknown state, audio or reported background activity veto the request.
static pid_t eligible(NSString *bid,BOOL *reopened){
 id ctl=getObject(NSClassFromString(@"SBApplicationController"),"sharedInstanceIfExists");
 SEL lookup=sel_registerName("applicationWithBundleIdentifier:");
 if(!typed(ctl,lookup,"@24@0:8@16"))return 0;
 id app=((id(*)(id,SEL,id))objc_msgSend)(ctl,lookup,bid);
 if(![getObject(app,"bundleIdentifier") isEqual:bid])return 0;
 id state=getObject(app,"processState");
 BOOL running=NO,front=NO,audio=NO;
 if(!flag(state,"isRunning",&running)||!running||!flag(state,"isForeground",&front))return 0;
 if(front){*reopened=YES;return 0;}
 if(!flag(app,"isPlayingAudio",&audio)||audio)return 0;
 SEL activity=sel_registerName("backgroundActivityAttributionsByIdentifier");
 if(!typed(app,activity,"@16@0:8"))return 0;
 id work=((id(*)(id,SEL))objc_msgSend)(app,activity);
 if(work && (![work isKindOfClass:NSDictionary.class] || [work count]))return 0;
 SEL pid=sel_registerName("pid");
 if(!typed(state,pid,"i16@0:8"))return 0;
 pid_t p=((pid_t(*)(id,SEL))objc_msgSend)(state,pid);
 return p>1 && p!=getpid()?p:0;
}
static void checkWatch(id sender,NSUInteger i,double now){
 Watch *w=&watches[i];
 if(!w->armed)return;
 NSString *bid=targets[i];
 if((w->seen && now-w->since>25) || !sender || model!=sender || cardState(sender,bid)!=0){resetWatch(w);return;}
 BOOL front=NO;
 pid_t p=eligible(bid,&front);
 if(front || !p || (w->seen && w->seen!=p) ||
    (w->lastRequest>0 && now-w->lastRequest<retry)){
  resetWatch(w);return;
 }
 if(!w->seen){w->seen=p;w->since=now;return;}
 if(now-w->since<grace)return;
 if(!terminateApp || cardState(sender,bid)!=0 || eligible(bid,&front)!=p){
  resetWatch(w);return;
 }
 w->lastRequest=now;resetWatch(w);
 terminateApp(bid,5,false,@"AfterClose: dismissed application");
 NSLog(@"[AfterClose] Requested termination of %@ (%d)",bid,p);
}
static void schedule(void){
#ifndef AC_TEST
 if(scheduled)return;
 BOOL any=NO;
 for(int i=0;i<4;i++)any|=watches[i].armed;
 if(!any)return;
 scheduled=YES;
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
  scheduled=NO;
  @try{
   id m=model;
   if(!m){disarmAll();return;}
   double now=NSProcessInfo.processInfo.systemUptime;
   for(NSUInteger i=0;i<targets.count;i++)checkWatch(m,i,now);
   schedule();
  }@catch(__unused NSException *e){disarmAll();}
 });
#endif
}
static void removed(id sender,SEL selector,id layouts){
 unsigned mask=0;
 if([NSThread isMainThread]){
  @try{
   for(NSUInteger i=0;i<targets.count;i++)
    if(inRemoved(layouts,targets[i]))mask|=1u<<i;
  }@catch(__unused NSException *e){mask=0;}
 }
 removeOriginal(sender,selector,layouts);
 if(!mask)return;
 @try{
  arm(sender,mask);
  double now=NSProcessInfo.processInfo.systemUptime;
  for(NSUInteger i=0;i<targets.count;i++)if(mask&(1u<<i))checkWatch(sender,i,now);
  schedule();
 }@catch(__unused NSException *e){disarmAll();}
}
static void configure(NSArray *exceptions){
 NSMutableArray *ids=[@[@"com.apple.mobilesafari",@"ph.telegra.Telegraph",
  @"com.doordash.dasher",@"doordash.DoorDashConsumer"] mutableCopy];
 if([exceptions isKindOfClass:NSArray.class])[ids removeObjectsInArray:exceptions];
 targets=[ids copy];
}
static BOOL install(void){
 Class cls=NSClassFromString(@"SBAppSwitcherModel");
 SEL sel=sel_registerName("removeAppLayouts:");
 Method method=cls?class_getInstanceMethod(cls,sel):NULL;
 if(!method || strcmp(method_getTypeEncoding(method),"v24@0:8@16") ||
    !terminateApp || !targets.count || removeOriginal)return NO;
 removeOriginal=(void(*)(id,SEL,id))method_getImplementation(method);
 method_setImplementation(method,(IMP)removed);
 return YES;
}
#ifndef AC_TEST
__attribute__((constructor)) static void setup(void){
 @autoreleasepool{
  if(![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.apple.springboard"])return;
  dispatch_async(dispatch_get_main_queue(),^{
   @try{
    NSDictionary *options=[NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/org.shellbay.afterclose.plist"];
    if([options[@"Disabled"] boolValue])return;
    configure(options[@"Exclude"]);
    const char *symbol="BKSTerminateApplicationForReasonAndReportWithDescription";
    void *fn=dlsym(RTLD_DEFAULT,symbol);
    if(!fn){
     void *lib=dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",RTLD_LAZY|RTLD_LOCAL);
     if(lib)fn=dlsym(lib,symbol);
    }
    terminateApp=(void(*)(NSString *,int,bool,NSString *))fn;
    NSLog(@"[AfterClose] %@",install()?@"ready":@"inactive: no targets or unsupported API");
   }@catch(__unused NSException *e){disarmAll();}
  });
 }
}
#endif
