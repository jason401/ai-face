#import "VirtualDisplay.h"

// The private classes are looked up by name, so a macOS without them gives nil rather than a
// failed launch. Only the members used here are declared.
@interface CGVirtualDisplayDescriptor : NSObject
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

@implementation AIFaceVirtualDisplay {
    CGVirtualDisplay *_display;
}

- (instancetype)initWithName:(NSString *)name pixels:(NSUInteger)pixels refreshRate:(double)refreshRate {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptorClass || !modeClass || !settingsClass || !displayClass) return nil;
    if (!(self = [super init])) return nil;
    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    [descriptor setDispatchQueue:dispatch_get_main_queue()];
    descriptor.name = name;
    descriptor.maxPixelsWide = (unsigned int)pixels;
    descriptor.maxPixelsHigh = (unsigned int)pixels;
    // Not the board's real 32 mm: macOS 27 creates a display of 100 mm or less but never brings
    // it online (150 mm and up worked). The size only sets the dots per inch macOS reports.
    descriptor.sizeInMillimeters = CGSizeMake(200, 200);
    descriptor.vendorID = 0x4146;   // "AF"
    descriptor.productID = 0x0001;
    descriptor.serialNum = 0x0001;
    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == 0) return nil;
    // 1x: one point is one board pixel. With hiDPI macOS picks its own 800x600 mode instead.
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = 0;
    settings.modes = @[[[modeClass alloc] initWithWidth:pixels height:pixels refreshRate:refreshRate]];
    if (![display applySettings:settings]) return nil;
    _display = display;
    return self;
}

- (CGDirectDisplayID)displayID {
    return _display.displayID;
}

@end
