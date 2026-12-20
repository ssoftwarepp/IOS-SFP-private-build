#import "SFBCrypto.h"

#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonKeyDerivation.h>
#import <Security/Security.h>
#include <stdlib.h>
#include <string.h>

NSString *const SFBErrorDomain = @"com.zjx.zxtouch.sfb";

static const uint32_t kSFBMaxHeaderLen = 16384;
static const uint32_t kSFBMaxCiphertextLen = 32u * 1024u * 1024u;
static const uint32_t kSFBPBKDF2Rounds = 10000;

@implementation SFBParsedContainer
@end

static NSError *SFBMakeError(SFBErrorCode code, NSString *message) {
    return [NSError errorWithDomain:SFBErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"SFB error"}];
}

static uint16_t SFBReadBE16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t SFBReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

static BOOL SFBConstantTimeEqual(const uint8_t *a, const uint8_t *b, size_t len) {
    volatile uint8_t diff = 0;
    for (size_t i = 0; i < len; i++) {
        diff |= (uint8_t)(a[i] ^ b[i]);
    }
    return diff == 0;
}

void SFBZeroBytes(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
    memset_s(ptr, len, 0, len);
}

void SFBZeroData(NSMutableData *data) {
    if (!data || data.length == 0) return;
    SFBZeroBytes(data.mutableBytes, data.length);
}

BOOL SFBVerifyECDSASignature(NSData *message,
                             NSData *derSignature,
                             NSData *publicKeyX963,
                             NSError **error) {
    if (!message || derSignature.length < 8 || publicKeyX963.length != 65 ||
        ((const uint8_t *)publicKeyX963.bytes)[0] != 0x04) {
        if (error) *error = SFBMakeError(SFBErrorSignature, @"签名或公钥格式无效");
        return NO;
    }

    NSDictionary *attrs = @{
        (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
        (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
        (__bridge id)kSecAttrKeySizeInBits: @256,
    };
    CFErrorRef cfErr = NULL;
    SecKeyRef pubKey = SecKeyCreateWithData((__bridge CFDataRef)publicKeyX963,
                                            (__bridge CFDictionaryRef)attrs,
                                            &cfErr);
    if (!pubKey) {
        NSString *desc = cfErr ? [(__bridge NSError *)cfErr localizedDescription] : @"无法加载 ECDSA 公钥";
        if (cfErr) CFRelease(cfErr);
        if (error) *error = SFBMakeError(SFBErrorSignature, desc);
        return NO;
    }

    Boolean valid = SecKeyVerifySignature(pubKey,
                                          kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                          (__bridge CFDataRef)message,
                                          (__bridge CFDataRef)derSignature,
                                          &cfErr);
    CFRelease(pubKey);
    if (!valid) {
        if (cfErr) CFRelease(cfErr);
        if (error) *error = SFBMakeError(SFBErrorSignature, @"数字签名校验失败");
        return NO;
    }
    return YES;
}

SFBParsedContainer *SFBParseContainer(NSData *blob, NSError **error) {
    const uint8_t *bytes = (const uint8_t *)blob.bytes;
    const NSUInteger total = blob.length;
    if (!bytes || total < 12) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"脚本包过短或为空");
        return nil;
    }
    if (memcmp(bytes, "ZXS1", 4) != 0) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"不是有效的 SFB 脚本包");
        return nil;
    }
    uint8_t ver = bytes[4];
    uint8_t mode = bytes[5];
    uint16_t flags = SFBReadBE16(bytes + 6);
    uint32_t headLen = SFBReadBE32(bytes + 8);
    if (ver != 1 || (mode != 1 && mode != 2) || flags != 0 || headLen > kSFBMaxHeaderLen) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"脚本包头部字段不受支持");
        return nil;
    }

    NSUInteger pos = 12;
    if (total < pos + (NSUInteger)headLen + 16 + 4) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"脚本包已截断");
        return nil;
    }
    NSData *headRaw = [NSData dataWithBytes:bytes + pos length:headLen];
    pos += headLen;

    NSData *iv = [NSData dataWithBytes:bytes + pos length:16];
    pos += 16;

    uint32_t cipherLen = SFBReadBE32(bytes + pos);
    pos += 4;
    if (cipherLen == 0 || cipherLen > kSFBMaxCiphertextLen || (cipherLen % 16) != 0) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"密文长度非法");
        return nil;
    }
    if (total < pos + (NSUInteger)cipherLen + 32 + 2) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"脚本包已截断");
        return nil;
    }
    NSData *ciphertext = [NSData dataWithBytes:bytes + pos length:cipherLen];
    pos += cipherLen;
    NSUInteger macEnd = pos;

    NSData *mac = [NSData dataWithBytes:bytes + pos length:32];
    pos += 32;
    NSUInteger signedEnd = pos;

    uint16_t sigLen = SFBReadBE16(bytes + pos);
    pos += 2;
    if (sigLen < 8 || sigLen > 128 || total != pos + (NSUInteger)sigLen) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"签名长度非法或存在尾随垃圾数据");
        return nil;
    }
    NSData *signature = [NSData dataWithBytes:bytes + pos length:sigLen];

    NSError *jsonErr = nil;
    id headerObj = [NSJSONSerialization JSONObjectWithData:headRaw options:0 error:&jsonErr];
    if (jsonErr || ![headerObj isKindOfClass:[NSDictionary class]]) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"脚本包头部 JSON 无效");
        return nil;
    }

    SFBParsedContainer *parsed = [SFBParsedContainer new];
    parsed.keyMode = mode;
    parsed.header = (NSDictionary *)headerObj;
    parsed.iv = iv;
    parsed.ciphertext = ciphertext;
    parsed.hmac = mac;
    parsed.signature = signature;
    parsed.macEnd = macEnd;
    parsed.signedEnd = signedEnd;
    return parsed;
}

BOOL SFBVerifyContainerSignature(NSData *blob,
                                 SFBParsedContainer *parsed,
                                 NSData *publicKeyX963,
                                 NSError **error) {
    if (!blob || !parsed || parsed.signedEnd > blob.length) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"解析状态无效");
        return NO;
    }
    if (!publicKeyX963) {
        if (error) *error = SFBMakeError(SFBErrorMissingPublicKey, @"尚未绑定发布公钥，请在 App 设置中保存云更新配置以完成绑定");
        return NO;
    }
    NSData *signedSlice = [NSData dataWithBytesNoCopy:(void *)blob.bytes
                                               length:parsed.signedEnd
                                         freeWhenDone:NO];
    return SFBVerifyECDSASignature(signedSlice, parsed.signature, publicKeyX963, error);
}

NSMutableData *SFBDeriveOfflineMasterKey(NSData *secret, NSString *scriptId) {
    if (secret.length == 0 || scriptId.length == 0) return nil;
    NSData *salt = [[@"zxs1:" stringByAppendingString:scriptId] dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *out = [NSMutableData dataWithLength:32];
    int rc = CCKeyDerivationPBKDF(kCCPBKDF2,
                                  (const char *)secret.bytes, secret.length,
                                  (const uint8_t *)salt.bytes, salt.length,
                                  kCCPRFHmacAlgSHA256,
                                  kSFBPBKDF2Rounds,
                                  (uint8_t *)out.mutableBytes, out.length);
    if (rc != kCCSuccess) {
        SFBZeroData(out);
        return nil;
    }
    return out;
}

NSMutableData *SFBDecryptContainer(NSData *blob,
                                   SFBParsedContainer *parsed,
                                   NSData *masterKey,
                                   NSError **error) {
    if (!blob || !parsed || masterKey.length != 32 || parsed.macEnd > blob.length) {
        if (error) *error = SFBMakeError(SFBErrorFormat, @"解密参数无效");
        return nil;
    }

    uint8_t encKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t macKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t expectedMac[CC_SHA256_DIGEST_LENGTH];

    static const char kEncLabel[] = "zxs1-enc";
    static const char kMacLabel[] = "zxs1-mac";
    CCHmac(kCCHmacAlgSHA256, masterKey.bytes, masterKey.length, kEncLabel, sizeof(kEncLabel) - 1, encKey);
    CCHmac(kCCHmacAlgSHA256, masterKey.bytes, masterKey.length, kMacLabel, sizeof(kMacLabel) - 1, macKey);

    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), blob.bytes, parsed.macEnd, expectedMac);
    BOOL macOK = SFBConstantTimeEqual(expectedMac, (const uint8_t *)parsed.hmac.bytes, CC_SHA256_DIGEST_LENGTH);
    SFBZeroBytes(macKey, sizeof(macKey));
    SFBZeroBytes(expectedMac, sizeof(expectedMac));

    if (!macOK) {
        SFBZeroBytes(encKey, sizeof(encKey));
        if (error) *error = SFBMakeError(SFBErrorHMAC, @"密文完整性校验失败（密钥错误或数据被篡改）");
        return nil;
    }

    size_t outCap = parsed.ciphertext.length + kCCBlockSizeAES128;
    NSMutableData *plain = [NSMutableData dataWithLength:outCap];
    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCDecrypt,
                                 kCCAlgorithmAES,
                                 kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey),
                                 parsed.iv.bytes,
                                 parsed.ciphertext.bytes, parsed.ciphertext.length,
                                 plain.mutableBytes, outCap,
                                 &outLen);
    SFBZeroBytes(encKey, sizeof(encKey));

    if (st != kCCSuccess) {
        SFBZeroData(plain);
        if (error) *error = SFBMakeError(SFBErrorDecrypt, @"AES 解密失败");
        return nil;
    }
    plain.length = outLen;
    return plain;
}

#pragma mark - Device-Bound Local Secret Sealing (Offline Key Cache)

// Layout: "ZXK1" (4) || iv (16) || ciphertext (16*k) || hmac_sha256 (32)
NSData *SFBWrapSecret(NSData *plaintext, NSData *deviceRootKey, NSString *context) {
    if (plaintext.length == 0 || deviceRootKey.length != 32 || context.length == 0) return nil;

    NSData *encCtx = [[@"zxk1-enc:" stringByAppendingString:context] dataUsingEncoding:NSUTF8StringEncoding];
    NSData *macCtx = [[@"zxk1-mac:" stringByAppendingString:context] dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t encKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t macKey[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, deviceRootKey.bytes, deviceRootKey.length, encCtx.bytes, encCtx.length, encKey);
    CCHmac(kCCHmacAlgSHA256, deviceRootKey.bytes, deviceRootKey.length, macCtx.bytes, macCtx.length, macKey);

    uint8_t iv[16];
    arc4random_buf(iv, sizeof(iv));

    size_t outCap = plaintext.length + kCCBlockSizeAES128;
    NSMutableData *cipher = [NSMutableData dataWithLength:outCap];
    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey), iv,
                                 plaintext.bytes, plaintext.length,
                                 cipher.mutableBytes, outCap, &outLen);
    SFBZeroBytes(encKey, sizeof(encKey));
    if (st != kCCSuccess) {
        SFBZeroBytes(macKey, sizeof(macKey));
        return nil;
    }
    cipher.length = outLen;

    NSMutableData *out = [NSMutableData dataWithCapacity:4 + 16 + cipher.length + 32];
    [out appendBytes:"ZXK1" length:4];
    [out appendBytes:iv length:16];
    [out appendData:cipher];

    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), out.bytes, out.length, mac);
    SFBZeroBytes(macKey, sizeof(macKey));
    [out appendBytes:mac length:sizeof(mac)];
    return out;
}

NSMutableData *SFBUnwrapSecret(NSData *wrapped, NSData *deviceRootKey, NSString *context) {
    if (wrapped.length < 4 + 16 + 16 + 32 || deviceRootKey.length != 32 || context.length == 0) return nil;
    const uint8_t *bytes = (const uint8_t *)wrapped.bytes;
    if (memcmp(bytes, "ZXK1", 4) != 0) return nil;

    NSUInteger bodyLen = wrapped.length - 32;
    NSUInteger cipherLen = bodyLen - 20;
    if (cipherLen == 0 || (cipherLen % 16) != 0) return nil;

    NSData *encCtx = [[@"zxk1-enc:" stringByAppendingString:context] dataUsingEncoding:NSUTF8StringEncoding];
    NSData *macCtx = [[@"zxk1-mac:" stringByAppendingString:context] dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t encKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t macKey[CC_SHA256_DIGEST_LENGTH];
    uint8_t expectedMac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, deviceRootKey.bytes, deviceRootKey.length, encCtx.bytes, encCtx.length, encKey);
    CCHmac(kCCHmacAlgSHA256, deviceRootKey.bytes, deviceRootKey.length, macCtx.bytes, macCtx.length, macKey);

    CCHmac(kCCHmacAlgSHA256, macKey, sizeof(macKey), bytes, bodyLen, expectedMac);
    BOOL ok = SFBConstantTimeEqual(expectedMac, bytes + bodyLen, 32);
    SFBZeroBytes(macKey, sizeof(macKey));
    SFBZeroBytes(expectedMac, sizeof(expectedMac));
    if (!ok) {
        SFBZeroBytes(encKey, sizeof(encKey));
        return nil;
    }

    NSMutableData *plain = [NSMutableData dataWithLength:cipherLen + kCCBlockSizeAES128];
    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 encKey, sizeof(encKey), bytes + 4,
                                 bytes + 20, cipherLen,
                                 plain.mutableBytes, plain.length, &outLen);
    SFBZeroBytes(encKey, sizeof(encKey));
    if (st != kCCSuccess) {
        SFBZeroData(plain);
        return nil;
    }
    plain.length = outLen;
    return plain;
}

static NSString *SFBHexString(const uint8_t *bytes, size_t len) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:len * 2];
    for (size_t i = 0; i < len; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

NSString *SFBSHA256HexOfData(NSData *data) {
    if (!data) return nil;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return SFBHexString(digest, sizeof(digest));
}

NSString *SFBSHA256HexOfFile(NSString *path, uint64_t *outSize) {
    if (outSize) *outSize = 0;
    if (path.length == 0) return nil;
    FILE *fp = fopen(path.fileSystemRepresentation, "rb");
    if (!fp) return nil;

    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    uint64_t total = 0;
    size_t n = 0;
    BOOL ioErr = NO;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        total += (uint64_t)n;
    }
    if (ferror(fp)) ioErr = YES;
    fclose(fp);
    if (ioErr) return nil;

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    if (outSize) *outSize = total;
    return SFBHexString(digest, sizeof(digest));
}
