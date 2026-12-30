#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^YTKACESponsorCompletion)(
    NSArray<NSDictionary<NSString *, id> *> *segments
);

@interface YTKACESponsorClient : NSObject
+ (instancetype)sharedClient;
- (void)segmentsForVideoID:(NSString *)videoID
                completion:(YTKACESponsorCompletion)completion;
- (void)segmentsForVideoID:(NSString *)videoID
                categories:(NSArray<NSString *> *)categories
                completion:(YTKACESponsorCompletion)completion;
// Chapters as {start, end, title, duration of the video they were written for},
// empty when it has none and nil when the server couldn't be asked.
- (void)chaptersForVideoID:(NSString *)videoID
                completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *_Nullable chapters))completion;
@end

NS_ASSUME_NONNULL_END
