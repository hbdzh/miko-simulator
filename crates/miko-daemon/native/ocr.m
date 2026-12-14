// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <Vision/Vision.h>

// Synchronous, no borrowed data escapes. Return 2 for an ambiguous line.
int miko_find_text(const unsigned char *png, size_t length,
                   const unsigned char *utf8, size_t count, double *point) {
    @autoreleasepool {
        NSString *needle = [[NSString alloc] initWithBytes:utf8 length:count
                                                 encoding:NSUTF8StringEncoding];
        NSData *data = [NSData dataWithBytes:png length:length];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithData:data options:@{}];
        VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages = @[@"zh-Hans", @"en-US"];
        request.usesLanguageCorrection = NO;
        NSError *error = nil;
        if (![handler performRequests:@[request] error:&error]) {
            fprintf(stderr, "Vision OCR failed: %s (%ld)\n", error.domain.UTF8String, (long)error.code);
            return -1;
        }
        int found = 0;
        for (VNRecognizedTextObservation *line in request.results) {
            VNRecognizedText *best = [line topCandidates:1].firstObject;
            if (![best.string isEqualToString:needle]) continue;
            if (found) return 2;
            found = 1;
            CGRect rect = line.boundingBox;
            point[0] = rect.origin.x + rect.size.width / 2;
            point[1] = 1 - (rect.origin.y + rect.size.height / 2);
        }
        return found;
    }
}
