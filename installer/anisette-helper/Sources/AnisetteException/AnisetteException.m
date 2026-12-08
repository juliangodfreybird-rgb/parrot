#import "AnisetteException.h"

NSDictionary *ParrotCatchAnisetteException(NSDictionary *(^readHeaders)(void)) {
    @try {
        return readHeaders();
    } @catch (NSException *exception) {
        return nil;
    }
}
