#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <mach/mach_time.h>
#import "ProbeIssuer.h"
static NSString *hexDigest(NSData*d){unsigned char out[32];CC_SHA256(d.bytes,(CC_LONG)d.length,out);NSMutableString*s=[NSMutableString string];for(int i=0;i<32;i++)[s appendFormat:@"%02x",out[i]];return s;}
static double continuousNow(void){mach_timebase_info_data_t tb;mach_timebase_info(&tb);return(double)mach_continuous_time()*tb.numer/tb.denom/1e9;}
static void probePost(NSString*path,NSDictionary*body,void(^completion)(NSDictionary*,NSInteger)){
 NSMutableURLRequest*r=[NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://v.fembabe.org/v4-test/v1/auth/" stringByAppendingString:path]]];r.HTTPMethod=@"POST";r.timeoutInterval=10;[r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];r.HTTPBody=[NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
 NSURLSession*s=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];[[s dataTaskWithRequest:r completionHandler:^(NSData*d,NSURLResponse*r,NSError*e){NSDictionary*obj=nil;if(d.length<65536){id v=[NSJSONSerialization JSONObjectWithData:d?:[NSData data] options:0 error:NULL];if([v isKindOfClass:NSDictionary.class])obj=v;}completion(obj,e?0:([r isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse*)r statusCode]:0));[s finishTasksAndInvalidate];}]resume];
}
static void signedProbe(NSString*key,void(^finish)(NSString*)){
 double started=continuousNow();
 SecKeyRef device=SecKeyCreateRandomKey((__bridge CFDictionaryRef)@{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeECSECPrimeRandom,(__bridge id)kSecAttrKeySizeInBits:@256},NULL);
 if(!device){finish(@"Could not generate test device proof.");return;}
 SecKeyRef pub=SecKeyCopyPublicKey(device);NSData*point=CFBridgingRelease(SecKeyCopyExternalRepresentation(pub,NULL));CFRelease(pub);
 probePost(@"challenge",@{},^(NSDictionary*c,NSInteger status){
  NSString*nonce=c[@"challenge"];if(status!=200||![nonce isKindOfClass:NSString.class]||nonce.length!=43){CFRelease(device);finish(@"Temporary test service unavailable. No key was activated.");return;}
  NSDictionary*proof=@{@"action":@"fembabe-staging-activate-v1",@"challenge":nonce,@"key_digest":hexDigest([key dataUsingEncoding:NSUTF8StringEncoding])};
  NSData*bytes=[NSJSONSerialization dataWithJSONObject:proof options:NSJSONWritingSortedKeys|NSJSONWritingWithoutEscapingSlashes error:NULL];
  NSData*sig=CFBridgingRelease(SecKeyCreateSignature(device,kSecKeyAlgorithmECDSASignatureMessageX962SHA256,(__bridge CFDataRef)bytes,NULL));CFRelease(device);
  if(!sig||!point){finish(@"Could not sign test request.");return;}
  probePost(@"activate-key",@{@"activation_key":key,@"challenge":nonce,@"device_pub":[point base64EncodedStringWithOptions:0],@"proof":[sig base64EncodedStringWithOptions:0]},^(NSDictionary*reply,NSInteger http){
   if(http==401){finish(@"Invalid or expired staging test key. Production bot keys are not used by this isolated test.");return;}
   if(http!=200||![reply[@"payload"]isKindOfClass:NSString.class]||![reply[@"signature"]isKindOfClass:NSString.class]){finish(@"Staging activation unavailable.");return;}
   NSData*payload=[[NSData alloc]initWithBase64EncodedString:reply[@"payload"] options:0],*signature=[[NSData alloc]initWithBase64EncodedString:reply[@"signature"] options:0];
   NSData*trust=[[NSData alloc]initWithBase64EncodedString:PROBE_PUBLIC_POINT options:0];SecKeyRef issuer=SecKeyCreateWithData((__bridge CFDataRef)trust,(__bridge CFDictionaryRef)@{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeECSECPrimeRandom,(__bridge id)kSecAttrKeyClass:(__bridge id)kSecAttrKeyClassPublic},NULL);
   BOOL verified=issuer&&payload&&signature&&SecKeyVerifySignature(issuer,kSecKeyAlgorithmECDSASignatureMessageX962SHA256,(__bridge CFDataRef)payload,(__bridge CFDataRef)signature,NULL);if(issuer)CFRelease(issuer);
   id claims=payload?[NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL]:nil;
   if(!verified||![claims isKindOfClass:NSDictionary.class]||![claims[@"aud"]isEqual:@"fembabe-staging"]||![claims[@"challenge"]isEqual:nonce]||![claims[@"device"]isEqual:hexDigest(point)]||![claims[@"iat"]isKindOfClass:NSNumber.class]||![claims[@"exp"]isKindOfClass:NSNumber.class]){finish(@"Signed response rejected. No authorization granted.");return;}
   double ttl=[claims[@"exp"]doubleValue]-[claims[@"iat"]doubleValue];double remaining=started+ttl-continuousNow();
   if(ttl<=0||ttl>60||remaining<=0){finish(@"Signed lease expired or invalid.");return;}
   finish([NSString stringWithFormat:@"Verified signed staging lease: %.0f seconds remain. Device binding and issuer signature passed. Camera authorization is not connected by this probe.",remaining]);
  });
 });
}
