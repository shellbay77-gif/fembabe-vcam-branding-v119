#import "../SessionClockProtocol.h"

static void require(BOOL value, NSString *message) {
    if (!value) { NSLog(@"FAIL: %@", message); exit(1); }
}

static NSData *rawSignature(NSData *der) {
    const uint8_t *bytes = (const uint8_t *)der.bytes;
    require(der.length >= 8 && bytes[0] == 0x30, @"valid DER signature");
    NSMutableData *raw = [NSMutableData dataWithLength:64];
    uint8_t *out = (uint8_t *)raw.mutableBytes;
    NSUInteger cursor = 2;
    for (NSUInteger i = 0; i < 2; i++) {
        require(bytes[cursor++] == 0x02, @"signature integer");
        NSUInteger length = bytes[cursor++];
        if (length == 33) { require(bytes[cursor] == 0, @"integer padding"); cursor++; length--; }
        require(length <= 32 && cursor + length <= der.length, @"signature bounds");
        memcpy(out + i * 32 + 32 - length, bytes + cursor, length);
        cursor += length;
    }
    return raw;
}

int main(void) {
    @autoreleasepool {
        NSDictionary *attributes = @{(id)kSecAttrKeyType:(id)kSecAttrKeyTypeECSECPrimeRandom,
                                      (id)kSecAttrKeySizeInBits:@256};
        SecKeyRef privateKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, NULL);
        require(privateKey != NULL, @"generate test key");
        SecKeyRef publicKey = SecKeyCopyPublicKey(privateKey);
        NSMutableDictionary *response = [@{@"ok":@YES,@"productCode":@"vcam",@"component":@"plugin",
             @"serverTime":@"2026-10-10T19:00:00.000Z",@"expireAt":@"2026-10-10T19:00:30.000Z",
             @"remainingMinutes":@0,@"nonce":@"test_nonce",@"sig":@""} mutableCopy];
        NSString *canonical = @"{\"ok\":true,\"productCode\":\"vcam\",\"component\":\"plugin\",\"serverTime\":\"2026-10-10T19:00:00.000Z\",\"expireAt\":\"2026-10-10T19:00:30.000Z\",\"remainingMinutes\":0,\"nonce\":\"test_nonce\"}";
        require([FemBabeHeartbeatSignedData(response) isEqualToData:[canonical dataUsingEncoding:NSUTF8StringEncoding]], @"matches server canonical JSON");
        NSData *der = CFBridgingRelease(SecKeyCreateSignature(privateKey,
            kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
            (__bridge CFDataRef)[canonical dataUsingEncoding:NSUTF8StringEncoding], NULL));
        response[@"sig"] = [rawSignature(der) base64EncodedStringWithOptions:0];
        NSTimeInterval remaining = 0;
        require(FemBabeValidateHeartbeat(response, publicKey, &remaining) && remaining == 30,
                @"signed short key validated without device wall clock");
        NSMutableDictionary *tampered = [response mutableCopy];
        tampered[@"expireAt"] = @"2026-11-10T19:00:30.000Z";
        require(!FemBabeValidateHeartbeat(tampered, publicKey, NULL), @"tampered deadline rejected");
        tampered = [response mutableCopy]; tampered[@"serverTime"] = @"2026-10-01T19:00:00.000Z";
        require(!FemBabeValidateHeartbeat(tampered, publicKey, NULL), @"tampered server time rejected");
        tampered = [response mutableCopy]; tampered[@"sig"] = @"invalid";
        require(!FemBabeValidateHeartbeat(tampered, publicKey, NULL), @"malformed signature rejected");
        tampered = [response mutableCopy]; tampered[@"extra"] = @1;
        require(!FemBabeValidateHeartbeat(tampered, publicKey, NULL), @"unexpected fields rejected");
        SecKeyRef serverKey = FemBabeCreateServerVerificationKey();
        require(serverKey != NULL, @"production public key imports");
        require(!FemBabeValidateHeartbeat(response, serverKey, NULL), @"wrong signing key rejected");
        CFRelease(serverKey); CFRelease(publicKey); CFRelease(privateKey);
        NSLog(@"All session clock protocol tests passed");
    }
    return 0;
}
