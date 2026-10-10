#import "SessionClockProtocol.h"
#include <math.h>

static NSString *FemBabeJSONQuotedString(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:@[value] options:0 error:nil];
    NSString *array = [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
    return array.length >= 2 ? [array substringWithRange:NSMakeRange(1, array.length - 2)] : nil;
}

NSData *FemBabeHeartbeatSignedData(NSDictionary *response) {
    // Match the server's compact JSON insertion order exactly. Never sign a
    // reserialized unordered NSDictionary or accept unsigned timing fields.
    if (![response isKindOfClass:NSDictionary.class] || response.count != 8) return nil;
    if (![response[@"ok"] isKindOfClass:NSNumber.class] || ![response[@"ok"] boolValue]) return nil;
    if (![response[@"productCode"] isEqual:@"vcam"] || ![response[@"component"] isEqual:@"plugin"]) return nil;
    NSString *product = FemBabeJSONQuotedString(response[@"productCode"]);
    NSString *component = FemBabeJSONQuotedString(response[@"component"]);
    NSString *serverTime = FemBabeJSONQuotedString(response[@"serverTime"]);
    NSString *expireAt = FemBabeJSONQuotedString(response[@"expireAt"]);
    NSString *nonce = FemBabeJSONQuotedString(response[@"nonce"]);
    NSNumber *minutes = response[@"remainingMinutes"];
    if (!product || !component || !serverTime || !expireAt || !nonce ||
        ![minutes isKindOfClass:NSNumber.class] || minutes.doubleValue < 0 ||
        minutes.doubleValue != (double)minutes.longLongValue) return nil;
    NSString *json = [NSString stringWithFormat:
        @"{\"ok\":true,\"productCode\":%@,\"component\":%@,\"serverTime\":%@,\"expireAt\":%@,\"remainingMinutes\":%lld,\"nonce\":%@}",
        product, component, serverTime, expireAt, minutes.longLongValue, nonce];
    return [json dataUsingEncoding:NSUTF8StringEncoding];
}

static NSData *FemBabeDERSignature(NSData *raw) {
    if (raw.length != 64) return nil;
    const uint8_t *bytes = (const uint8_t *)raw.bytes;
    NSMutableData *integers = [NSMutableData data];
    for (NSUInteger half = 0; half < 2; half++) {
        const uint8_t *value = bytes + half * 32;
        NSUInteger start = 0;
        while (start < 31 && value[start] == 0) start++;
        BOOL padding = (value[start] & 0x80) != 0;
        uint8_t header[] = {0x02, (uint8_t)(32 - start + (padding ? 1 : 0))};
        [integers appendBytes:header length:2];
        if (padding) { uint8_t zero = 0; [integers appendBytes:&zero length:1]; }
        [integers appendBytes:value + start length:32 - start];
    }
    uint8_t sequence[] = {0x30, (uint8_t)integers.length};
    NSMutableData *der = [NSMutableData dataWithBytes:sequence length:2];
    [der appendData:integers];
    return der;
}

static NSDate *FemBabeServerDate(id value) {
    if (![value isKindOfClass:NSString.class] || ![value hasSuffix:@"Z"]) return nil;
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [formatter dateFromString:value];
    if (!date) {
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        date = [formatter dateFromString:value];
    }
    return date;
}

BOOL FemBabeValidateHeartbeat(NSDictionary *response, SecKeyRef publicKey,
                              NSTimeInterval *remainingSeconds) {
    NSData *signedData = FemBabeHeartbeatSignedData(response);
    id signature = response[@"sig"];
    if (!signedData || !publicKey || ![signature isKindOfClass:NSString.class]) return NO;
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:signature options:0];
    NSData *der = FemBabeDERSignature(raw);
    if (!der || !SecKeyVerifySignature(publicKey, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                       (__bridge CFDataRef)signedData, (__bridge CFDataRef)der, NULL)) return NO;
    NSDate *serverTime = FemBabeServerDate(response[@"serverTime"]);
    NSDate *expiration = FemBabeServerDate(response[@"expireAt"]);
    if (!serverTime || !expiration) return NO;
    // No call to NSDate.now: the device wall clock has no authority here.
    NSTimeInterval remaining = [expiration timeIntervalSinceDate:serverTime];
    if (!isfinite(remaining) || remaining <= 0) return NO;
    if (remainingSeconds) *remainingSeconds = remaining;
    return YES;
}

SecKeyRef FemBabeCreateServerVerificationKey(void) {
    NSString *spki = @"MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE08hkM6GGM3C93cEr9qqIqNXFbjc7kejCaZaBIb0ar5oe+nR+Lb2cuP+Ts28IsQJPt74706msFNljoDwUqTjvCQ==";
    NSData *der = [[NSData alloc] initWithBase64EncodedString:spki options:0];
    if (der.length != 91) return NULL;
    NSData *point = [der subdataWithRange:NSMakeRange(26, 65)];
    if (((const uint8_t *)point.bytes)[0] != 0x04) return NULL;
    NSDictionary *attributes = @{
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
        (id)kSecAttrKeySizeInBits: @256,
    };
    return SecKeyCreateWithData((__bridge CFDataRef)point, (__bridge CFDictionaryRef)attributes, NULL);
}
