#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
static IMP original,originalLogin;
static char busyKey, inputKey;
static UITextField *visibleInput(UIView *v){
 if(!v||v.hidden||v.alpha<0.01)return nil;
 if([v isKindOfClass:UITextField.class]&&[v.accessibilityLabel isEqualToString:@"Activation key"])return (UITextField*)v;
 for(UIView *child in v.subviews){UITextField*f=visibleInput(child);if(f)return f;}return nil;
}
static id get(id o,const char *s){SEL sel=sel_registerName(s);return [o respondsToSelector:sel]?((id(*)(id,SEL))objc_msgSend)(o,sel):nil;}
static void labels(UIView *v){
 if([v isKindOfClass:UILabel.class]){UILabel*l=(id)v;NSString*t=l.text.lowercaseString;
 if([t isEqual:@"email"]||[t isEqual:@"e-mail"])l.text=@"ACTIVATION KEY";
 if([t isEqual:@"password"]||[t isEqual:@"save login & password"])l.hidden=YES;
 }
 if([v isKindOfClass:UIButton.class]){UIButton*b=(id)v;NSString*t=[b titleForState:UIControlStateNormal].lowercaseString;
 if([t containsString:@"login"]||[t containsString:@"log in"])[b setTitle:@"Activate" forState:UIControlStateNormal];
 if([t containsString:@"create"]||[t containsString:@"register"])b.hidden=YES;
 }
 for(UIView*c in v.subviews)labels(c);
}
static void build(id self,SEL cmd){
 ((void(*)(id,SEL))original)(self,cmd);
 UITextField *email=get(self,"_avs_cfg_emailFld"),*pass=get(self,"_avs_cfg_passFld");
 if(![email isKindOfClass:UITextField.class]||![pass isKindOfClass:UITextField.class])return;
 email.placeholder=@"Paste activation key";email.accessibilityLabel=@"Activation key";
 objc_setAssociatedObject(self,&inputKey,email,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 email.keyboardType=UIKeyboardTypeASCIICapable;email.autocorrectionType=UITextAutocorrectionTypeNo;
 email.autocapitalizationType=UITextAutocapitalizationTypeAllCharacters;
 pass.hidden=YES;
 for(const char **p=(const char*[]){"saveCredsCheckbox","loginForgotButton","loginToggleButton","loginEmailNotice",NULL};*p;p++){UIView*v=get(self,*p);if([v isKindOfClass:UIView.class])v.hidden=YES;}
 UIButton*b=get(self,"accessButton");if([b isKindOfClass:UIButton.class])[b setTitle:@"Activate" forState:UIControlStateNormal];
 UIView*top=email;while(top.superview)top=top.superview;labels(top);
}
static void notice(id owner,NSString*message){
 SEL sel=sel_registerName("showError:");if([owner respondsToSelector:sel])((void(*)(id,SEL,id))objc_msgSend)(owner,sel,message);
}
static void login(id self,SEL cmd){
 if([objc_getAssociatedObject(self,&busyKey) boolValue])return;
 UITextField *field=visibleInput(get(self,"window"));
 if(!field){UITextField *saved=objc_getAssociatedObject(self,&inputKey);if(saved.window&&!saved.hidden)field=saved;}
 if(!field){notice(self,@"Could not read the activation field. Close and reopen the overlay.");return;}
 NSString *key=[[field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
 if(!key.length){notice(self,@"Enter an activation key first.");return;}
 if(key.length>128){notice(self,@"Activation key is too long.");return;}
 [field resignFirstResponder];objc_setAssociatedObject(self,&busyKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 NSMutableURLRequest*r=[NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://v.fembabe.org/v1/auth/activate-key"]];
 r.HTTPMethod=@"POST";r.timeoutInterval=12;[r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
 r.HTTPBody=[NSJSONSerialization dataWithJSONObject:@{@"activation_key":key} options:0 error:NULL];
 // This diagnostic submission deliberately never grants camera authorization.
 NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
 [[session dataTaskWithRequest:r completionHandler:^(NSData*data,NSURLResponse*response,NSError*error){
  NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse*)response statusCode]:0;
  dispatch_async(dispatch_get_main_queue(),^{objc_setAssociatedObject(self,&busyKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
   notice(self,status==401?@"Invalid activation key.":@"Key submission test completed. Server activation integration is not ready yet; no camera session was granted.");});
  [session finishTasksAndInvalidate];
 }] resume];
}
static void install(unsigned attempt){
 Class c=NSClassFromString(@"AVSPresentationController");
 Method m=c?class_getInstanceMethod(c,sel_registerName("buildAndShow")):NULL;
 Method l=c?class_getInstanceMethod(c,sel_registerName("handleLogin")):NULL;
 if(m&&l){original=method_setImplementation(m,(IMP)build);originalLogin=method_setImplementation(l,(IMP)login);return;}
 if(attempt<40)dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC/4),dispatch_get_main_queue(),^{install(attempt+1);});
}
__attribute__((constructor))static void init(){dispatch_async(dispatch_get_main_queue(),^{install(0);});}
