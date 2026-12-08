#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

/// A display that exists only in software (macOS's private CGVirtualDisplay, as BetterDisplay and
/// DeskPad use). macOS lists it in System Settings → Displays like a real monitor for as long as
/// this object lives; it comes online about a second after it was made. nil when this macOS has
/// no CGVirtualDisplay.
@interface AIFaceVirtualDisplay : NSObject
- (nullable instancetype)initWithName:(nonnull NSString *)name pixels:(NSUInteger)pixels refreshRate:(double)refreshRate;
/// `width` x `height` points; with `hiDPI` each point is 2x2 pixels (macOS then offers the
/// display at that size in points, backed by twice the pixels).
- (nullable instancetype)initWithName:(nonnull NSString *)name width:(NSUInteger)width height:(NSUInteger)height
                          refreshRate:(double)refreshRate hiDPI:(BOOL)hiDPI;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end
