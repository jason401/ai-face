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
    // Not the board's real 32 mm: macOS 27 creates a display of 100 mm or less but never brings
    // it online (150 mm and up worked). The size only sets the dots per inch macOS reports.
    // 1x: one point is one board pixel. With hiDPI macOS picks its own 800x600 mode instead.
    return [self initWithName:name width:pixels height:pixels millimeters:CGSizeMake(200, 200) refreshRate:refreshRate hiDPI:NO];
}

- (instancetype)initWithName:(NSString *)name width:(NSUInteger)width height:(NSUInteger)height
                 refreshRate:(double)refreshRate hiDPI:(BOOL)hiDPI {
    // About a 24" monitor's dots per inch (110 per inch at 1x).
    CGSize mm = CGSizeMake(width * 25.4 / 110.0, height * 25.4 / 110.0);
    return [self initWithName:name width:width height:height millimeters:mm refreshRate:refreshRate hiDPI:hiDPI];
}

- (instancetype)initWithName:(NSString *)name width:(NSUInteger)width height:(NSUInteger)height
                 millimeters:(CGSize)mm refreshRate:(double)refreshRate hiDPI:(BOOL)hiDPI {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptorClass || !modeClass || !settingsClass || !displayClass) return nil;
    if (!(self = [super init])) return nil;
    NSUInteger scale = hiDPI ? 2 : 1;
    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    [descriptor setDispatchQueue:dispatch_get_main_queue()];
    descriptor.name = name;
    descriptor.maxPixelsWide = (unsigned int)(width * scale);
    descriptor.maxPixelsHigh = (unsigned int)(height * scale);
    descriptor.sizeInMillimeters = mm;
    descriptor.vendorID = 0x4146;   // "AF"
    descriptor.productID = hiDPI ? 0x0002 : 0x0001;
    descriptor.serialNum = hiDPI ? 0x0002 : 0x0001;
    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == 0) return nil;
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    // The mode in points: with hiDPI macOS then also offers it at 2x (measured on macOS 27: given
    // in pixels instead, its 2x modes stopped at 1920x1200 pixels).
    settings.modes = @[[[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate]];
    if (![display applySettings:settings]) return nil;
    _display = display;
    return self;
}

- (CGDirectDisplayID)displayID {
    return _display.displayID;
}

@end
