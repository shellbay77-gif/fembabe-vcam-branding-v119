#import <Foundation/Foundation.h>
#import <Security/Security.h>

NSData *FemBabeHeartbeatSignedData(NSDictionary *response);
BOOL FemBabeValidateHeartbeat(NSDictionary *response, SecKeyRef publicKey,
                              NSTimeInterval *remainingSeconds);
SecKeyRef FemBabeCreateServerVerificationKey(void) CF_RETURNS_RETAINED;
