#import <AppKit/AppKit.h>
@interface RelayDisplay : NSObject
- (nullable instancetype)initWithDirectory:(NSURL * _Nonnull)directory signal:(NSString * _Nonnull)signal;
@property(nonatomic,readonly) NSWindow * _Nonnull window;
@property(nonatomic,readonly) NSString * _Nonnull stats;
- (void)finish;
@end
