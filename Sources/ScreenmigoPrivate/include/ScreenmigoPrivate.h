#ifndef SCREENMIGO_PRIVATE_H
#define SCREENMIGO_PRIVATE_H

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Security/Security.h>

NS_ASSUME_NONNULL_BEGIN

/// Wrapper around CoreGraphics' private CGVirtualDisplay API (macOS 11+).
/// The virtual display exists for exactly as long as this object is alive
/// (and is removed by the system when the owning process exits).
@interface SMVirtualDisplay : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;

/// YES when the private virtual display classes are present on this system.
+ (BOOL)isSupported;

- (nullable instancetype)initWithName:(NSString *)name
                               serial:(uint32_t)serial
                        maxPixelsWide:(uint32_t)maxPixelsWide
                        maxPixelsHigh:(uint32_t)maxPixelsHigh
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                   terminationHandler:(nullable void (^)(void))terminationHandler NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// Applies a single display mode. When hiDPI is YES, width/height are in points and the
/// backing store is twice that size in pixels (a "Retina" mode).
- (BOOL)applyModeWithWidth:(uint32_t)width
                    height:(uint32_t)height
               refreshRate:(double)refreshRate
                     hiDPI:(BOOL)hiDPI;

/// Removes the display immediately.
- (void)invalidate;

@end

/// Creates a TLS identity from an in-memory certificate and private key, without touching
/// the keychain. Wraps the Security framework SPI `SecIdentityCreate`.
SecIdentityRef _Nullable SMCreateIdentity(SecCertificateRef certificate, SecKeyRef privateKey) CF_RETURNS_RETAINED;

NS_ASSUME_NONNULL_END

#endif
