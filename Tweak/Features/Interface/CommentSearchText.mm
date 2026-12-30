#import "CommentSearchText.h"

NSString *YTKACECommentFold(NSString *text) {
    NSMutableString *folded = [[text stringByFoldingWithOptions:NSCaseInsensitiveSearch |
        NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil] mutableCopy];
    // Folding leaves the Turkish dotless i alone.
    [folded replaceOccurrencesOfString:@"ı" withString:@"i" options:NSLiteralSearch range:NSMakeRange(0, folded.length)];
    for (NSString *quote in @[@"“", @"”", @"„", @"«", @"»"]) {
        [folded replaceOccurrencesOfString:quote withString:@"\"" options:NSLiteralSearch range:NSMakeRange(0, folded.length)];
    }
    for (NSString *quote in @[@"’", @"‘"]) {
        [folded replaceOccurrencesOfString:quote withString:@"'" options:NSLiteralSearch range:NSMakeRange(0, folded.length)];
    }
    return folded;
}

NSArray<NSString *> *YTKACECommentTerms(NSString *query) {
    NSMutableOrderedSet<NSString *> *terms = [NSMutableOrderedSet orderedSet];
    NSCharacterSet *spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSArray<NSString *> *parts = [YTKACECommentFold(query) componentsSeparatedByString:@"\""];
    [parts enumerateObjectsUsingBlock:^(NSString *part, NSUInteger index, __unused BOOL *stop) {
        // Odd parts sit inside quotes. The last one has no closing quote, so it's plain words.
        const BOOL phrase = index % 2 == 1 && index + 1 < parts.count;
        NSArray<NSString *> *words = phrase ? @[[part stringByTrimmingCharactersInSet:spaces]]
                                            : [part componentsSeparatedByCharactersInSet:spaces];
        for (NSString *word in words) {
            if (word.length != 0) [terms addObject:word];
        }
    }];
    return terms.array;
}

BOOL YTKACECommentTextMatches(NSString *text, NSArray<NSString *> *terms) {
    for (NSString *term in terms) {
        if ([text rangeOfString:term options:NSLiteralSearch].location == NSNotFound) return NO;
    }
    return YES;
}

NSString *YTKACECommentRootID(NSString *targetID) {
    // "ID", "ID.reply", or "view-replies-button|ID|…"
    static NSString * const repliesButton = @"view-replies-button|";
    if ([targetID hasPrefix:repliesButton]) {
        targetID = [[targetID substringFromIndex:repliesButton.length] componentsSeparatedByString:@"|"].firstObject;
    }
    NSString *root = [targetID componentsSeparatedByString:@"."].firstObject;
    return root.length != 0 ? root : nil;
}

#pragma mark - Reading a response

typedef struct {
    const uint8_t *bytes;
    size_t length;
} YTKACESpan;

static BOOL YTKACEReadVarint(YTKACESpan *span, uint64_t *value) {
    *value = 0;
    for (int shift = 0; shift < 64 && span->length != 0; shift += 7) {
        const uint8_t byte = *span->bytes++;
        span->length--;
        *value |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) return YES;
    }
    return NO;
}

// The next length-delimited field with this number, skipping all others. NO at the end.
static BOOL YTKACENextField(YTKACESpan *message, uint64_t number, YTKACESpan *field) {
    while (message->length != 0) {
        uint64_t tag = 0, size = 0;
        if (!YTKACEReadVarint(message, &tag)) return NO;
        switch (tag & 7) {
            case 0:
                if (!YTKACEReadVarint(message, &size)) return NO;
                continue;
            case 1: size = 8; break;
            case 2:
                if (!YTKACEReadVarint(message, &size)) return NO;
                break;
            case 5: size = 4; break;
            default: return NO;
        }
        if (size > message->length) return NO;
        *field = {message->bytes, (size_t)size};
        message->bytes += size;
        message->length -= size;
        if ((tag & 7) == 2 && tag >> 3 == number) return YES;
    }
    return NO;
}

static NSString *YTKACEFirstString(YTKACESpan message, uint64_t number) {
    YTKACESpan field;
    if (!YTKACENextField(&message, number, &field)) return nil;
    return [[NSString alloc] initWithBytes:field.bytes length:field.length encoding:NSUTF8StringEncoding];
}

void YTKACECommentsInResponse(NSData *data, void (^found)(NSString *commentID, NSString *text)) {
    // Rows only carry a comment's ID. Its text comes separately, in the response's entity updates:
    // frameworkUpdates 777 > entityBatchUpdate 1 > mutations 1 > payload 3 > comment 40 > properties 2,
    // and there the ID is 1 and the text is 3 > 1.
    YTKACESpan response = {(const uint8_t *)data.bytes, data.length};
    YTKACESpan updates, batch, mutation, payload, comment, properties, content;
    while (YTKACENextField(&response, 777, &updates)) {
        while (YTKACENextField(&updates, 1, &batch)) {
            while (YTKACENextField(&batch, 1, &mutation)) {
                if (!YTKACENextField(&mutation, 3, &payload)) continue;
                if (!YTKACENextField(&payload, 40, &comment)) continue;
                if (!YTKACENextField(&comment, 2, &properties)) continue;
                NSString *commentID = YTKACEFirstString(properties, 1);
                if (commentID.length == 0) continue;
                YTKACESpan rest = properties;
                NSString *text = YTKACENextField(&rest, 3, &content) ? YTKACEFirstString(content, 1) : nil;
                found(commentID, text ?: @"");
            }
        }
    }
}
