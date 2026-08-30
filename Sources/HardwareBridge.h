#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray<NSDictionary *> *PPKScanUSBDevices(void);
FOUNDATION_EXPORT NSDictionary *PPKPowerState(void);
FOUNDATION_EXPORT NSNumber * _Nullable PPKLidClosed(void);
FOUNDATION_EXPORT NSArray<NSDictionary *> *PPKPortSnapshotsWithDevices(NSArray<NSDictionary *> *devices);

@interface PPKUSBObserver : NSObject
- (instancetype)initWithHandler:(dispatch_block_t)handler;
@end

@interface PPKLidObserver : NSObject
- (instancetype)initWithHandler:(dispatch_block_t)handler;
@end

@interface PPKSleepGuard : NSObject
@property(nonatomic, readonly, getter=isActive) BOOL active;
- (BOOL)setActive:(BOOL)active error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
