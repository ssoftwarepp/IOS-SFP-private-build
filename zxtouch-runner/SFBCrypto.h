#ifndef SFB_CRYPTO_H
#define SFB_CRYPTO_H

#import <Foundation/Foundation.h>

extern NSString *const SFBErrorDomain;

typedef NS_ENUM(NSInteger, SFBErrorCode) {
    SFBErrorFormat = 1,
    SFBErrorMissingPublicKey = 2,
    SFBErrorSignature = 3,
    SFBErrorHMAC = 4,
    SFBErrorDecrypt = 5,
};

@interface SFBParsedContainer : NSObject
@property (nonatomic, assign) uint8_t keyMode; // 1 = online + offline cache, 2 = passphrase offline
@property (nonatomic, strong) NSDictionary *header;
@property (nonatomic, strong) NSData *iv;
@property (nonatomic, strong) NSData *ciphertext;
@property (nonatomic, strong) NSData *hmac;
@property (nonatomic, strong) NSData *signature;
@property (nonatomic, assign) NSUInteger macEnd;
@property (nonatomic, assign) NSUInteger signedEnd;
@end

BOOL SFBVerifyECDSASignature(NSData *message,
                             NSData *derSignature,
                             NSData *publicKeyX963,
                             NSError **error);

SFBParsedContainer *SFBParseContainer(NSData *blob, NSError **error);

BOOL SFBVerifyContainerSignature(NSData *blob,
                                 SFBParsedContainer *parsed,
                                 NSData *publicKeyX963,
                                 NSError **error);

// Derives 32-byte master key via PBKDF2-HMAC-SHA256 from arbitrary non-empty passphrase/seed bytes.
NSMutableData *SFBDeriveOfflineMasterKey(NSData *secret, NSString *scriptId);

NSMutableData *SFBDecryptContainer(NSData *blob,
                                   SFBParsedContainer *parsed,
                                   NSData *masterKey,
                                   NSError **error);

// Device-bound local sealing for offline key cache (AES-256-CBC + HMAC-SHA256, Encrypt-then-MAC).
NSData *SFBWrapSecret(NSData *plaintext, NSData *deviceRootKey, NSString *context);
NSMutableData *SFBUnwrapSecret(NSData *wrapped, NSData *deviceRootKey, NSString *context);

NSString *SFBSHA256HexOfData(NSData *data);
NSString *SFBSHA256HexOfFile(NSString *path, uint64_t *outSize);
void SFBZeroData(NSMutableData *data);
void SFBZeroBytes(void *ptr, size_t len);

#endif
