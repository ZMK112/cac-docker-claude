//go:build darwin && cgo

package main

/*
#cgo CFLAGS: -x objective-c
#cgo LDFLAGS: -framework Cocoa
#import <Cocoa/Cocoa.h>
#include <stdlib.h>
#include <string.h>

static int cac_read_pasteboard_png(void **outBuf, size_t *outLen) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        NSData *pngData = [pb dataForType:NSPasteboardTypePNG];
        if (!pngData || [pngData length] <= 8) {
            NSData *tiffData = [pb dataForType:NSPasteboardTypeTIFF];
            if (tiffData && [tiffData length] > 0) {
                NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiffData];
                if (rep) {
                    pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                }
            }
        }
        if (!pngData || [pngData length] <= 8) {
            return 0;
        }
        NSUInteger n = [pngData length];
        void *buf = malloc((size_t)n);
        if (!buf) {
            return -1;
        }
        memcpy(buf, [pngData bytes], (size_t)n);
        *outBuf = buf;
        *outLen = (size_t)n;
        return 1;
    }
}
*/
import "C"
import (
	"errors"
	"unsafe"
)

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	var ptr unsafe.Pointer
	var length C.size_t
	rc := C.cac_read_pasteboard_png(&ptr, &length)
	if ptr != nil {
		defer C.free(ptr)
	}
	if rc == 0 {
		return nil, ErrNoImage
	}
	if rc < 0 {
		return nil, errors.New("failed to allocate memory reading macOS pasteboard")
	}
	raw := C.GoBytes(ptr, C.int(length))
	return NormalizeToPNGWithLimit(raw, maxBytes)
}
