#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
static IMP original,originalLogin;
static char busyKey, inputKey;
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
static NSString *brandText(NSString *text){
 if(!text)return nil;
 // Scope text changes to views in the v4 overlay, not global UIKit methods.
 text=[text stringByReplacingOccurrencesOfString:@"www.lordvcam.com" withString:@"v.fembabe.org" options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
 text=[text stringByReplacingOccurrencesOfString:@"https://lordvcam.com" withString:@"https://v.fembabe.org" options:NSCaseInsensitiveSearch range:NSMakeRange(0,text.length)];
 text=[text stringByReplacingOccurrencesOfString:@"v4.0.0" withString:@"v4.0.13"];
 return text;
}
static void labels(UIView *v){
 if([v isKindOfClass:UILabel.class]){UILabel*l=(id)v;NSString*t=l.text.lowercaseString;
 if([t isEqual:@"email"]||[t isEqual:@"e-mail"])l.text=@"ACTIVATION KEY";
 if([t isEqual:@"password"]||[t isEqual:@"save login & password"])l.hidden=YES;
 NSString *updated=brandText(l.text);if(![updated isEqualToString:l.text])l.text=updated;
 }
 if([v isKindOfClass:UIButton.class]){UIButton*b=(id)v;NSString*t=[b titleForState:UIControlStateNormal].lowercaseString;
  if([t containsString:@"login"]||[t containsString:@"log in"])[b setTitle:@"Activate test key" forState:UIControlStateNormal];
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
 UITextField *email=get(self,"_avs_cfg_emailFld"),*pass=get(self,"_avs_cfg_passFld");
 if(![email isKindOfClass:UITextField.class]||![pass isKindOfClass:UITextField.class])return;
 email.placeholder=@"Paste activation key";email.accessibilityLabel=@"Activation key";
 objc_setAssociatedObject(self,&inputKey,email,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
 email.keyboardType=UIKeyboardTypeASCIICapable;email.autocorrectionType=UITextAutocorrectionTypeNo;
 email.smartDashesType=UITextSmartDashesTypeNo;email.spellCheckingType=UITextSpellCheckingTypeNo;
 email.autocapitalizationType=UITextAutocapitalizationTypeAllCharacters;
 pass.hidden=YES;
 for(const char **p=(const char*[]){"saveCredsCheckbox","loginForgotButton","loginToggleButton","loginEmailNotice",NULL};*p;p++){UIView*v=get(self,*p);if([v isKindOfClass:UIView.class])v.hidden=YES;}
 UIButton*b=get(self,"accessButton");if([b isKindOfClass:UIButton.class])[b setTitle:@"Activate test key" forState:UIControlStateNormal];
 // Do not expose an internal credential alias as a second credential to users.
 NSString *suffix=@"@activation.invalid";
 if([email.text hasSuffix:suffix])email.text=[email.text substringToIndex:email.text.length-suffix.length];
 UIView*top=email;while(top.superview)top=top.superview;labels(top);
}
static void notice(id owner,NSString*message){
 SEL sel=sel_registerName("showError:");if([owner respondsToSelector:sel])((void(*)(id,SEL,id))objc_msgSend)(owner,sel,message);
}
static void login(id self,SEL cmd){
 if([objc_getAssociatedObject(self,&busyKey) boolValue])return;
 UITextField *visible=visibleInput(get(self,"window"));
 UITextField *email=get(self,"_avs_cfg_emailFld"),*password=get(self,"_avs_cfg_passFld");
 if(!visible||![email isKindOfClass:UITextField.class]||![password isKindOfClass:UITextField.class]){notice(self,@"Reopen the activation overlay and try again.");return;}
 NSString *raw=[visible.text copy];NSString *suffix=@"@activation.invalid";
 if([raw hasSuffix:suffix])raw=[raw substringToIndex:raw.length-suffix.length];
 NSString *key=canonicalKey(raw);
 if(!wireFormat(key)){notice(self,@"Paste a test activation key in XXXX-XXXX-XXXX-XXXX format.");return;}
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
static void install(unsigned attempt){
 Class c=NSClassFromString(@"AVSPresentationController");
 Method m=c?class_getInstanceMethod(c,sel_registerName("buildAndShow")):NULL;
 Method l=c?class_getInstanceMethod(c,sel_registerName("handleLogin")):NULL;
 if(m&&l){original=method_setImplementation(m,(IMP)build);originalLogin=method_setImplementation(l,(IMP)login);
  Method website=class_getInstanceMethod(c,sel_registerName("openWebsite"));
  if(website&&method_getNumberOfArguments(website)==2)method_setImplementation(website,(IMP)openWebsite);
  return;}
 if(attempt<40)dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC/4),dispatch_get_main_queue(),^{install(attempt+1);});
}
__attribute__((constructor))static void init(){dispatch_async(dispatch_get_main_queue(),^{install(0);});}
