#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
static IMP original,originalLogin;
static char busyKey, inputKey;
// Accept the two common paste shapes. Never guess substitutions like 0 -> O.
static NSString *canonicalKey(NSString *raw){
 if(!raw || raw.length>128)return nil;
 NSMutableString *s=[NSMutableString string];
 NSCharacterSet *space=NSCharacterSet.whitespaceAndNewlineCharacterSet;
 for(NSUInteger i=0;i<raw.length;i++){
  unichar c=[raw characterAtIndex:i];
  if([space characterIsMember:c]||c==0x200b||c==0xfeff)continue;
  if(c>=0x2010&&c<=0x2015)c='-';
  if(c==0x2212||c==0xff0d||c==0x2011)c='-';
  if(c>='a'&&c<='z')c-='a'-'A';
  if(!(c=='-'||(c>='A'&&c<='Z')||(c>='2'&&c<='9')))return nil;
  [s appendFormat:@"%C",c];
 }
 NSArray *groups=[s componentsSeparatedByString:@"-"];
 if(groups.count==4){for(NSString*g in groups)if(g.length!=4)return nil;return s;}
 if(groups.count!=1||s.length!=16)return nil;
 return [NSString stringWithFormat:@"%@-%@-%@-%@",[s substringToIndex:4],[s substringWithRange:NSMakeRange(4,4)],[s substringWithRange:NSMakeRange(8,4)],[s substringFromIndex:12]];
}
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
 email.smartDashesType=UITextSmartDashesTypeNo;email.spellCheckingType=UITextSpellCheckingTypeNo;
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
 NSString *key=canonicalKey(field.text);
 if(!key){notice(self,@"Check the key: enter four groups of four letters or digits, for example TEST-TEST-TEST-TEST.");return;}
 field.text=key;
 [field resignFirstResponder];objc_setAssociatedObject(self,&busyKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 NSMutableURLRequest*r=[NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://v.fembabe.org/v1/auth/activate-key"]];
 r.HTTPMethod=@"POST";r.timeoutInterval=12;[r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
 r.HTTPBody=[NSJSONSerialization dataWithJSONObject:@{@"activation_key":key} options:0 error:NULL];
 // This diagnostic submission deliberately never grants camera authorization.
 NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
 [[session dataTaskWithRequest:r completionHandler:^(NSData*data,NSURLResponse*response,NSError*error){
  NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse*)response statusCode]:0;
  dispatch_async(dispatch_get_main_queue(),^{objc_setAssociatedObject(self,&busyKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSString *code=nil;if(data.length&&data.length<=8192){id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];if([obj isKindOfClass:NSDictionary.class])code=obj[@"error"];}
    NSString *message=@"Could not confirm activation. Try again later.";
    if(!error&&status==401&&[code isEqual:@"invalid_activation_key"])message=@"Invalid or inactive activation key.";
    if(!error&&status==503&&[code isEqual:@"signed_session_adapter_not_ready"])message=@"Key recognized. Signed activation is not available yet. Your timer has not been started by this check.";
    notice(self,message);});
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
