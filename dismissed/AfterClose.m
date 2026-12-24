#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdbool.h>
#include <unistd.h>


static NSSet *excluded;
static void (*removeOriginal)(id,SEL,id),(*beginOriginal)(id,SEL,id);
static void (*commitOriginal)(id,SEL,id,long long);
static void (*terminateApp)(NSString *,int,bool,NSString *);
static double clockNow(void){return NSProcessInfo.processInfo.systemUptime;}
@interface ACDismissal : NSObject
@property(weak) id layout,controller,model;
@property(copy) NSString *bid;
@property double start;
@property pid_t pid;
@end
@implementation ACDismissal
@end
static NSMapTable *begun,*committed;
static NSMutableDictionary<NSString *,ACDismissal *> *pending;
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
static pid_t eligible(NSString *bid){
 id ctl=getObject(NSClassFromString(@"SBApplicationController"),"sharedInstanceIfExists");
 SEL lookup=sel_registerName("applicationWithBundleIdentifier:");
 if(!typed(ctl,lookup,"@24@0:8@16"))return 0;
 id app=((id(*)(id,SEL,id))objc_msgSend)(ctl,lookup,bid);
 if(![getObject(app,"bundleIdentifier") isEqual:bid])return 0;
 BOOL internal=YES,protected=YES;
 if(!flag(app,"isInternalApplication",&internal)||internal||
    !flag(app,"isAnyTerminationAssertionInEffect",&protected)||protected)return 0;
 NSURL *url=getObject(app,"bundleURL");
 if(![url isKindOfClass:NSURL.class] || !url.isFileURL ||
    ![url.pathExtension isEqual:@"app"] || [url.path containsString:@"/CoreServices/"] ||
    [url.path containsString:@"/PlugIns/"])return 0;
 id state=getObject(app,"processState");
 BOOL running=NO,front=NO,audio=NO;
 if(!flag(state,"isRunning",&running)||!running||!flag(state,"isForeground",&front))return 0;
 if(front)return 0;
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

static void check(ACDismissal *w,double now){
 if(pending[w.bid]!=w)return;
 id m=w.model;
 if(!m || now-w.start>25 || cardState(m,w.bid)!=0 || eligible(w.bid)!=w.pid){
  [pending removeObjectForKey:w.bid];return;
 }
 if(now-w.start<15)return;
 [pending removeObjectForKey:w.bid];
 terminateApp(w.bid,5,false,@"AfterClose: confirmed switcher dismissal");
}
#ifndef AC_TEST
static void schedule(ACDismissal *w){
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
  @try{
   check(w,clockNow());
   if(pending[w.bid]==w)schedule(w);
  }@catch(__unused NSException *e){[pending removeAllObjects];}
 });
}
#endif
static void beginSwipe(id self,SEL cmd,id container){
 if(container && [NSThread isMainThread]){
  @try{
   [begun removeObjectForKey:container];
   id layout=getObject(container,"appLayout");
   if(layout){
    [committed removeObjectForKey:layout];
    ACDismissal *w=[ACDismissal new];
    w.controller=self;w.layout=layout;w.start=clockNow();
    [begun setObject:w forKey:container];
   }
  }@catch(__unused NSException *e){[begun removeAllObjects];}
 }
 beginOriginal(self,cmd,container);
}
static void commitSwipe(id self,SEL cmd,id container,long long reason){
 if(container && [NSThread isMainThread]){
  @try{
   ACDismissal *w=[begun objectForKey:container];
   [begun removeObjectForKey:container];
   id layout=w.layout;
   if(layout && w.controller==self && clockNow()-w.start<=3 &&
      getObject(container,"appLayout")==layout){
    id items=getObject(layout,"allItems");
    if(([items isKindOfClass:NSSet.class] || [items isKindOfClass:NSArray.class] ||
        [items isKindOfClass:NSOrderedSet.class]) && [items count]==1){
     for(id item in items){
      BOOL home=YES;
      NSString *bid=getObject(item,"bundleIdentifier");
      if(!flag(item,"isHomeScreenDisplayItem",&home)||home||
         ![bid isKindOfClass:NSString.class]||!bid.length||
         [bid isEqual:@"com.apple.springboard"]||[excluded containsObject:bid])break;
      [pending removeObjectForKey:bid];
      pid_t pid=eligible(bid);
      if(pid){
       w.bid=bid;w.pid=pid;w.start=clockNow();
       [committed setObject:w forKey:layout];
      }
     }
    }
   }
  }@catch(__unused NSException *e){[committed removeAllObjects];}
 }
 commitOriginal(self,cmd,container,reason);
}
static void removed(id self,SEL cmd,id layouts){
 removeOriginal(self,cmd,layouts);
 if(![NSThread isMainThread] || !committed.count)return;
 @try{
  if(![layouts isKindOfClass:NSArray.class] && ![layouts isKindOfClass:NSSet.class])return;
  for(id layout in layouts){
   ACDismissal *w=[committed objectForKey:layout];
   if(!w)continue;
   [committed removeObjectForKey:layout];
   if(clockNow()-w.start>2 || cardState(self,w.bid)!=0 || eligible(w.bid)!=w.pid)continue;
   w.model=self;w.start=clockNow();
   pending[w.bid]=w;
#ifndef AC_TEST
   schedule(w);
#endif
  }
 }@catch(__unused NSException *e){[pending removeAllObjects];}
}
static void configure(NSArray *exceptions){
 excluded=[NSSet setWithArray:[exceptions isKindOfClass:NSArray.class]?exceptions:@[]];
 NSPointerFunctionsOptions opts=NSPointerFunctionsWeakMemory|NSPointerFunctionsObjectPointerPersonality;
 begun=[NSMapTable mapTableWithKeyOptions:opts valueOptions:NSPointerFunctionsStrongMemory];
 committed=[NSMapTable mapTableWithKeyOptions:opts valueOptions:NSPointerFunctionsStrongMemory];
 pending=[NSMutableDictionary dictionary];
}
static BOOL install(void){
 Class vc=NSClassFromString(@"SBFluidSwitcherViewController");
 Method start=class_getInstanceMethod(vc,sel_registerName("containerWillBeginSwipingToKill:"));
 Method commit=class_getInstanceMethod(vc,sel_registerName("killContainer:forReason:"));
 Method remove=class_getInstanceMethod(NSClassFromString(@"SBAppSwitcherModel"),sel_registerName("removeAppLayouts:"));
 if(!terminateApp || removeOriginal || !start || !commit || !remove ||
    strcmp(method_getTypeEncoding(start),"v24@0:8@16") ||
    strcmp(method_getTypeEncoding(commit),"v32@0:8@16q24") ||
    strcmp(method_getTypeEncoding(remove),"v24@0:8@16"))return NO;
 beginOriginal=(void(*)(id,SEL,id))method_getImplementation(start);
 commitOriginal=(void(*)(id,SEL,id,long long))method_getImplementation(commit);
 removeOriginal=(void(*)(id,SEL,id))method_getImplementation(remove);
 method_setImplementation(remove,(IMP)removed);
 method_setImplementation(commit,(IMP)commitSwipe);
 method_setImplementation(start,(IMP)beginSwipe);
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
   }@catch(__unused NSException *e){[pending removeAllObjects];}
  });
 }
}
#endif
