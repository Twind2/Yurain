#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray<NSDictionary *> *PPKScanUSBDevices(void);
FOUNDATION_EXPORT NSDictionary *PPKPowerState(void);
FOUNDATION_EXPORT NSArray<NSDictionary *> *PPKPortSnapshots(void);

@interface PPKSleepGuard : NSObject
@property(nonatomic, readonly, getter=isActive) BOOL active;
- (BOOL)setActive:(BOOL)active error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
