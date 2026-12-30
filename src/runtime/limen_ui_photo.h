/* The std `ui` module's photos on Apple's systems, the part both backends share;
   it is pasted into limen_ui_mac.m and limen_ui_ios.m (selfhost/sources.lmn).
   Any format that ImageIO reads, turned as the camera was held, and no more of
   its pixels than a page shows on the finest screen. */
#import <ImageIO/ImageIO.h>
enum { UI_PHOTO_MOST = 2560 };
/* a CGImage, or a CVPixelBuffer when it is of a film (limen_ui_media.h) */
static void *ui_photo_hold(void *is) { return (void *)CFRetain(is); }
static void ui_photo_drop(void *is) { CFRelease(is); }
int64_t limen_ui_photo(const char *data, int64_t n) {
  @autoreleasepool {
    NSData *d = [NSData dataWithBytes:data length:(NSUInteger)n];
    CGImageSourceRef from = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
    if (!from) return -1;
    NSDictionary *is = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(from, 0, NULL));
    NSDictionary *how = @{ (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                           (id)kCGImageSourceThumbnailMaxPixelSize: @(UI_PHOTO_MOST), (id)kCGImageSourceShouldCacheImmediately: @YES };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(from, 0, (__bridge CFDictionaryRef)how);
    CFRelease(from);
    if (!image) return -1;
    double w = [is[(id)kCGImagePropertyPixelWidth] doubleValue], h = [is[(id)kCGImagePropertyPixelHeight] doubleValue];
    /* (a PNG has it by the meter, so not quite) */
    long across = lround([is[(id)kCGImagePropertyDPIWidth] doubleValue]), down = lround([is[(id)kCGImagePropertyDPIHeight] doubleValue]);
    /* a picture of a fine screen says 144; what a camera or a scanner says is
       about paper */
    double fine = across == down && (across == 144 || across == 216) ? across / 72.0 : 1;
    if ([is[(id)kCGImagePropertyOrientation] intValue] > 4) { double x = w; w = h; h = x; }
    if (w <= 0 || h <= 0) { w = (double)CGImageGetWidth(image); h = (double)CGImageGetHeight(image); }
    return ui_photo_keep(image, w / fine, h / fine);
  }
}
/* where y goes down */
static void ui_photo_draw(CGContextRef g, const UiMark *m) {
  CGImageRef image = ui_photo_get(m->n);
  if (!image) return;
  if (CFGetTypeID(image) == CVPixelBufferGetTypeID()) {
    CVPixelBufferRef of = (CVPixelBufferRef)image;
    image = NULL;
    VTCreateCGImageFromCVPixelBuffer(of, NULL, &image);
    CVPixelBufferRelease(of);
    if (!image) return;
  }
  CGContextSaveGState(g);
  CGContextSetInterpolationQuality(g, kCGInterpolationHigh);
  CGContextTranslateCTM(g, m->x, m->y + m->h);
  CGContextScaleCTM(g, 1, -1);
  CGContextDrawImage(g, CGRectMake(0, 0, m->w, m->h), image);
  CGContextRestoreGState(g);
  CGImageRelease(image);
}
