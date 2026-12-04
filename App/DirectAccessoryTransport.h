#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Direct accessory transport. All methods and callbacks run on the main queue.
@interface DirectAccessoryTransport : NSObject
@property(nonatomic, copy, nullable) void (^onData)(NSData *data);
- (BOOL)startWithIdentifier:(NSString *)identifier transportType:(NSUInteger)transportType error:(NSError **)error;
- (BOOL)sendData:(NSData *)data error:(NSError **)error;
- (void)stop;
/// 私有传输环境自检：iOS 版本、CoreAccessories 是否可解析、各候选选择器是否可用。
+ (NSDictionary<NSString *, id> *)environmentReport;
+ (NSString *)environmentSummary;
@end
NS_ASSUME_NONNULL_END
