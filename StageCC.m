#import <UIKit/UIKit.h>

@interface CCUIToggleModule : NSObject
- (BOOL)isSelected;
- (void)setSelected:(BOOL)selected;
- (UIImage *)iconGlyph;
- (UIColor *)selectedColor;
- (void)refreshState;
@end

@interface StageCC : CCUIToggleModule
@end

static CFStringRef const StageDomain = CFSTR("com.stageproto.prefs");

@implementation StageCC
- (UIImage *)iconGlyph {
    return [UIImage systemImageNamed:@"macwindow"];
}
- (UIColor *)selectedColor {
    return [UIColor systemBlueColor];
}
- (NSInteger)read:(CFStringRef)key {
    CFPreferencesAppSynchronize(StageDomain);
    id value = CFBridgingRelease(CFPreferencesCopyAppValue(key, StageDomain));
    return [value integerValue];
}
- (void)write:(NSInteger)value key:(CFStringRef)key {
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)@(value), StageDomain);
    CFPreferencesAppSynchronize(StageDomain);
}
- (BOOL)isSelected {
    return [self read:CFSTR("mode")] > 0;
}
// Off means full screen; on returns to the last windowed mode
- (void)setSelected:(BOOL)selected {
    NSInteger mode = [self read:CFSTR("mode")];
    if (mode > 0) [self write:mode key:CFSTR("lastMode")];
    NSInteger last = [self read:CFSTR("lastMode")];
    [self write:(selected ? (last > 0 ? last : 1) : 0) key:CFSTR("mode")];
    [self refreshState];
}
@end
