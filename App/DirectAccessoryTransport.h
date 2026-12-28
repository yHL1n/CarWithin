#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
/// Direct accessory transport. All methods and callbacks run on the main queue.
@interface DirectAccessoryTransport : NSObject
/// Identifier/type combination CoreAccessories actually accepted (for diagnostics).
@property(nonatomic, copy, readonly) NSString *usedIdentifier;
@property(nonatomic, assign, readonly) NSUInteger usedTransportType;
@property(nonatomic, copy, nullable) void (^onData)(NSData *data);
- (BOOL)startWithIdentifier:(NSString *)identifier transportType:(NSUInteger)transportType error:(NSError **)error;
- (BOOL)sendData:(NSData *)data error:(NSError **)error;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
