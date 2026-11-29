// Uses the engine's original authenticated transport and grant verifier.
// A configuration probe never sets status, writes sessions, or enables Live.
static void nativeConfigProbe(void(^finish)(NSString*)){
 Class cfg=NSClassFromString(@"AVSServiceConfiguration"),att=NSClassFromString(@"AVSAttestationProvider");
 SEL shared=sel_registerName("shared"),post=sel_registerName("postToEndpoint:body:completion:"),verify=sel_registerName("_avs_att_grant:_avs_cfg_sysId:epoch:");
 if(![cfg respondsToSelector:shared]||![att respondsToSelector:verify]){finish(@"Native verifier unavailable; configuration not tested.");return;}
 id engine=((id(*)(id,SEL))objc_msgSend)(cfg,shared);
 if(![engine respondsToSelector:post]){finish(@"Native request builder unavailable.");return;}
 void(^reply)(id,id)=^(id body,id error){
  if(error||![body isKindOfClass:NSDictionary.class]||![body[@"status"]isEqual:@"config_test"]){finish(@"Original transport rejected or could not reach the test response. No camera authorization was attempted.");return;}
  NSString *identifier=body[@"identifier"],*signature=body[@"grant_signature"];NSNumber *minute=body[@"grant_minute"];
  if(![identifier isKindOfClass:NSString.class]||![signature isKindOfClass:NSString.class]||![minute isKindOfClass:NSNumber.class]||![identifier isEqual:@"0000000000000000000000000000000000000000000000000000000000000000"]){finish(@"Unexpected test-grant structure; rejected.");return;}
  BOOL accepted=((BOOL(*)(id,SEL,id,id,long long))objc_msgSend)(att,verify,signature,identifier,minute.longLongValue);
  NSData *bytes=[[NSData alloc]initWithBase64EncodedString:signature options:0];NSMutableData *bad=[bytes mutableCopy];
  if(bad.length)((unsigned char*)bad.mutableBytes)[bad.length-1]^=1;
  BOOL corruptAccepted=bad.length?((BOOL(*)(id,SEL,id,id,long long))objc_msgSend)(att,verify,[bad base64EncodedStringWithOptions:0],identifier,minute.longLongValue):YES;
  BOOL wrongDevice= ((BOOL(*)(id,SEL,id,id,long long))objc_msgSend)(att,verify,signature,@"1111111111111111111111111111111111111111111111111111111111111111",minute.longLongValue);
  finish(accepted&&!corruptAccepted&&!wrongDevice?@"Native configuration PASSED: original transport accepted the authenticated response; original grant verifier accepted the new issuer and rejected modified signature/device. This dummy grant does not activate the camera.":@"Native configuration FAILED. No camera session granted; capture verifier results for diagnosis.");
 };
 ((void(*)(id,SEL,id,id,id))objc_msgSend)(engine,post,@"/auth/config-test",@{@"scope":@"configuration-only"},reply);
}
