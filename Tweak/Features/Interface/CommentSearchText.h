#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The parts of comment search that don't touch YouTube's classes.

/// Lowercase, no accents, plain quotes, so "Café" is found by "cafe".
NSString *YTKACECommentFold(NSString *text);
/// The words to find. Text in quotes stays together as one phrase.
NSArray<NSString *> *YTKACECommentTerms(NSString *query);
/// Both sides already folded.
BOOL YTKACECommentTextMatches(NSString *text, NSArray<NSString *> *terms);
/// The top comment a row belongs to: the comment itself, a reply, or a "view replies" button.
NSString *_Nullable YTKACECommentRootID(NSString *_Nullable targetID);
/// Calls back with each comment's ID and text found in a response.
void YTKACECommentsInResponse(NSData *data, void (^found)(NSString *commentID, NSString *text));

NS_ASSUME_NONNULL_END
