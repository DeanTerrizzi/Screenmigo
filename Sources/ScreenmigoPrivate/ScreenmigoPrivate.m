#import "ScreenmigoPrivate.h"

// ---------------------------------------------------------------------------------------------
// Private CoreGraphics interfaces. These classes ship in CoreGraphics.framework (macOS 11+)
// but have no public header. They are looked up with NSClassFromString so that a missing
// class degrades gracefully instead of failing at launch.
// ---------------------------------------------------------------------------------------------

@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay * _Nullable);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

// Security.framework SPI (exported, but not declared in the public SDK headers).
extern SecIdentityRef SecIdentityCreate(CFAllocatorRef allocator, SecCertificateRef certificate, SecKeyRef privateKey);

SecIdentityRef SMCreateIdentity(SecCertificateRef certificate, SecKeyRef privateKey) {
    return SecIdentityCreate(kCFAllocatorDefault, certificate, privateKey);
}

@implementation SMVirtualDisplay {
    id _display;
}

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil
        && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
        && NSClassFromString(@"CGVirtualDisplaySettings") != nil
        && NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (instancetype)initWithName:(NSString *)name
                      serial:(uint32_t)serial
               maxPixelsWide:(uint32_t)maxPixelsWide
               maxPixelsHigh:(uint32_t)maxPixelsHigh
           sizeInMillimeters:(CGSize)sizeInMillimeters
          terminationHandler:(void (^)(void))terminationHandler {
    self = [super init];
    if (!self) return nil;
    if (![SMVirtualDisplay isSupported]) return nil;

    CGVirtualDisplayDescriptor *descriptor = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    if (!descriptor) return nil;
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name;
    descriptor.maxPixelsWide = maxPixelsWide;
    descriptor.maxPixelsHigh = maxPixelsHigh;
    descriptor.sizeInMillimeters = sizeInMillimeters;
    descriptor.serialNum = serial;
    descriptor.productID = 0x5343; // "SC"
    descriptor.vendorID = 0x534D;  // "SM"
    if ([descriptor respondsToSelector:@selector(setRedPrimary:)]) {
        // sRGB primaries with a D65 white point.
        descriptor.redPrimary = CGPointMake(0.640, 0.330);
        descriptor.greenPrimary = CGPointMake(0.300, 0.600);
        descriptor.bluePrimary = CGPointMake(0.150, 0.060);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    }
    if (terminationHandler) {
        void (^handler)(void) = [terminationHandler copy];
        descriptor.terminationHandler = ^(id _Nullable unused, CGVirtualDisplay * _Nullable display) {
            handler();
        };
    }

    _display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    if (!_display) return nil;
    _displayID = [(CGVirtualDisplay *)_display displayID];
    if (_displayID == 0) {
        _display = nil;
        return nil;
    }
    return self;
}

- (BOOL)applyModeWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate hiDPI:(BOOL)hiDPI {
    if (!_display) return NO;
    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:width
                                                                                            height:height
                                                                                       refreshRate:refreshRate];
    if (!settings || !mode) return NO;
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = @[ mode ];
    return [(CGVirtualDisplay *)_display applySettings:settings];
}

- (void)invalidate {
    _display = nil;
    _displayID = 0;
}

@end
