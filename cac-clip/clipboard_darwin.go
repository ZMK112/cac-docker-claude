//go:build darwin && cgo

package main

/*
#cgo CFLAGS: -x objective-c
#cgo LDFLAGS: -framework Cocoa -framework ImageIO
#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static int cac_check_image_data_dimensions(NSData *data, int maxDim, uint64_t maxPixels) {
    if (!data || [data length] == 0) {
        return 0;
    }
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) {
        return -1;
    }
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!props) {
        return -1;
    }
    int rc = 1;
    CFNumberRef wNum = (CFNumberRef)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
    CFNumberRef hNum = (CFNumberRef)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
    long long w = 0, h = 0;
    if (wNum && hNum &&
        CFNumberGetValue(wNum, kCFNumberLongLongType, &w) &&
        CFNumberGetValue(hNum, kCFNumberLongLongType, &h)) {
        if (w <= 0 || h <= 0 || w > (long long)maxDim || h > (long long)maxDim ||
            (uint64_t)w * (uint64_t)h > maxPixels) {
            rc = -2;
        }
    }
    CFRelease(props);
    return rc;
}

static int cac_read_pasteboard_png(
    size_t maxPngBytes,
    size_t maxRawBytes,
    int maxDim,
    uint64_t maxPixels,
    void **outBuf,
    size_t *outLen
) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        NSData *pngData = [pb dataForType:NSPasteboardTypePNG];
        if (pngData && [pngData length] > 8) {
            NSUInteger pngLen = [pngData length];
            if ((size_t)pngLen > maxPngBytes || (uint64_t)pngLen > (uint64_t)INT_MAX) {
                return -2;
            }
            int dimRc = cac_check_image_data_dimensions(pngData, maxDim, maxPixels);
            if (dimRc == -2) {
                return -3;
            }
        } else {
            pngData = nil;
            NSData *tiffData = [pb dataForType:NSPasteboardTypeTIFF];
            if (tiffData && [tiffData length] > 0) {
                NSUInteger tiffLen = [tiffData length];
                if ((size_t)tiffLen > maxRawBytes) {
                    return -2;
                }
                int dimRc = cac_check_image_data_dimensions(tiffData, maxDim, maxPixels);
                if (dimRc == -2) {
                    return -3;
                }
                if (dimRc > 0) {
                    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiffData];
                    if (rep) {
                        NSInteger rw = [rep pixelsWide];
                        NSInteger rh = [rep pixelsHigh];
                        if (rw <= 0 || rh <= 0 || rw > maxDim || rh > maxDim ||
                            (uint64_t)rw * (uint64_t)rh > maxPixels) {
                            return -3;
                        }
                        pngData = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                    }
                }
            }
        }
        if (!pngData || [pngData length] <= 8) {
            return 0;
        }
        NSUInteger n = [pngData length];
        if ((size_t)n > maxPngBytes || (uint64_t)n > (uint64_t)INT_MAX) {
            return -2;
        }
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

static int cac_read_pasteboard_files(
    size_t maxListBytes,
    size_t maxEntries,
    void **outBuf,
    size_t *outLen
) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        // Only treat pasteboard as copied files when public.file-url is explicitly advertised,
        // preventing plain-text strings starting with "file://" from being read as file uploads.
        if (![pb availableTypeFromArray:@[NSPasteboardTypeFileURL]]) {
            return 0;
        }
        NSDictionary *opts = @{ NSPasteboardURLReadingFileURLsOnlyKey: @YES };
        NSArray *urls = [pb readObjectsForClasses:@[[NSURL class]] options:opts];
        if (!urls || [urls count] == 0) {
            return 0;
        }
        NSMutableData *buf = [NSMutableData data];
        size_t count = 0;
        for (id obj in urls) {
            if (![obj isKindOfClass:[NSURL class]]) {
                continue;
            }
            NSURL *url = (NSURL *)obj;
            if (![url isFileURL]) {
                continue;
            }
            NSURL *fpURL = [url filePathURL];
            if (fpURL && [fpURL isFileURL]) {
                url = fpURL;
            }
            NSString *path = [url path];
            if (!path || [path length] == 0) {
                continue;
            }
            const char *utf8 = [path UTF8String];
            if (!utf8 || utf8[0] == '\0') {
                continue;
            }
            size_t plen = strlen(utf8);
            size_t curLen = (size_t)[buf length];
            if (plen >= maxListBytes || curLen > maxListBytes - plen - 1 ||
                (uint64_t)curLen + (uint64_t)plen + 1 > (uint64_t)INT_MAX) {
                return -2;
            }
            [buf appendBytes:utf8 length:plen + 1];
            count++;
            if (count > maxEntries) {
                return -3;
            }
        }
        NSUInteger total = [buf length];
        if (total == 0) {
            return 0;
        }
        void *raw = malloc((size_t)total);
        if (!raw) {
            return -1;
        }
        memcpy(raw, [buf bytes], (size_t)total);
        *outBuf = raw;
        *outLen = (size_t)total;
        return 1;
    }
}
static int cac_read_pasteboard_change_count(long long *outCount) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        *outCount = (long long)[pb changeCount];
        return 1;
    }
}

static int cac_read_pasteboard_text(
    size_t maxTextBytes,
    void **outBuf,
    size_t *outLen
) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        if (![pb availableTypeFromArray:@[NSPasteboardTypeString]]) {
            return 0;
        }
        NSString *str = [pb stringForType:NSPasteboardTypeString];
        if (!str || [str length] == 0) {
            return 0;
        }
        NSData *utf8Data = [str dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8Data || [utf8Data length] == 0) {
            return 0;
        }
        NSUInteger n = [utf8Data length];
        if ((size_t)n > maxTextBytes || (uint64_t)n > (uint64_t)INT_MAX) {
            return -2;
        }
        void *buf = malloc((size_t)n);
        if (!buf) {
            return -1;
        }
        memcpy(buf, [utf8Data bytes], (size_t)n);
        *outBuf = buf;
        *outLen = (size_t)n;
        return 1;
    }
}
*/
import "C"
import (
	"errors"
	"fmt"
	"math"
	"unsafe"
)

func readDarwinClipboardFilePaths() ([]string, error) {
	var ptr unsafe.Pointer
	var length C.size_t
	const maxPasteboardEntries = MaxFilesPerSync * 4
	rc := C.cac_read_pasteboard_files(
		C.size_t(MaxFileListClipboardBytes),
		C.size_t(maxPasteboardEntries),
		&ptr,
		&length,
	)
	if ptr != nil {
		defer C.free(ptr)
	}
	switch rc {
	case 0:
		return nil, nil
	case -2:
		return nil, fmt.Errorf("%w (file path list exceeds %d bytes)", ErrFileTooLarge, MaxFileListClipboardBytes)
	case -3:
		return nil, fmt.Errorf("%w (> %d entries)", ErrTooManyFiles, maxPasteboardEntries)
	}
	if rc < 0 {
		return nil, errors.New("failed to allocate memory reading macOS pasteboard file URLs")
	}
	uLen := uint64(length)
	if uLen == 0 {
		return nil, nil
	}
	if uLen > uint64(MaxFileListClipboardBytes) || uLen > math.MaxInt32 {
		return nil, fmt.Errorf("%w (file path list %d bytes)", ErrFileTooLarge, uLen)
	}
	raw := C.GoBytes(ptr, C.int(uLen))
	return parseNullSeparatedPaths(raw), nil
}

func readDarwinPasteboardChangeCount() (int64, bool) {
	var cc C.longlong
	if C.cac_read_pasteboard_change_count(&cc) != 1 {
		return 0, false
	}
	return int64(cc), true
}

func readDarwinClipboardText(maxTextBytes int) (string, error) {
	effMax := effectiveMaxTextBytes(maxTextBytes)
	var ptr unsafe.Pointer
	var length C.size_t
	rc := C.cac_read_pasteboard_text(C.size_t(effMax), &ptr, &length)
	if ptr != nil {
		defer C.free(ptr)
	}
	switch rc {
	case 0:
		return "", ErrNoImage
	case -2:
		return "", fmt.Errorf("%w (> %d bytes)", ErrTextTooLarge, effMax)
	}
	if rc < 0 {
		return "", errors.New("failed to allocate memory reading macOS pasteboard text")
	}
	uLen := uint64(length)
	if uLen == 0 {
		return "", ErrNoImage
	}
	if uLen > uint64(effMax) || uLen > math.MaxInt32 {
		return "", fmt.Errorf("%w (%d > %d bytes)", ErrTextTooLarge, uLen, effMax)
	}
	return string(C.GoBytes(ptr, C.int(uLen))), nil
}

func ReadClipboardPayload(maxImageBytes int, maxFileBytes int64) (ClipboardPayload, error) {
	return ReadClipboardPayloadWithOptions(ClipboardReadOptions{
		MaxImageBytes:     maxImageBytes,
		MaxFileBytes:      maxFileBytes,
		SingleImageAsFile: false,
		AllowText:         false,
		AllowNetworkPaths: allowNetworkFilePaths(),
	})
}

func ReadClipboardPayloadWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	beforeCC, hasCC := readDarwinPasteboardChangeCount()
	checkChanged := func() error {
		if !hasCC {
			return nil
		}
		if afterCC, ok := readDarwinPasteboardChangeCount(); ok && afterCC != beforeCC {
			return ErrClipboardChanged
		}
		return nil
	}

	// Check file URLs before TIFF/PNG/text because macOS Finder also places a file-type
	// TIFF icon and filename string on the pasteboard when copying regular files.
	paths, err := readDarwinClipboardFilePaths()
	if err != nil {
		// Never fall back to plain text when file-list reading fails.
		return ClipboardPayload{}, err
	}
	if len(paths) > 0 {
		if cerr := checkChanged(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		payload, perr := preparePayloadFromPathsWithOptions(paths, opts)
		if perr != nil {
			return payload, perr
		}
		if cerr := checkChanged(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return payload, nil
	}

	pngBytes, err := ReadClipboardImagePNG(opts.MaxImageBytes)
	if err == nil {
		if cerr := checkChanged(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return ClipboardPayload{
			Kind:    ClipboardKindImage,
			PNGData: pngBytes,
		}, nil
	}
	if !errors.Is(err, ErrNoImage) {
		return ClipboardPayload{}, err
	}

	if opts.AllowText {
		text, terr := readDarwinClipboardText(opts.MaxTextBytes)
		if terr != nil {
			return ClipboardPayload{}, terr
		}
		if cerr := checkChanged(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return ClipboardPayload{
			Kind: ClipboardKindText,
			Text: text,
		}, nil
	}
	return ClipboardPayload{}, ErrNoImage
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	effMax := effectiveMaxPNGBytes(maxBytes)
	rawMax := rawInputCapBytes(effMax)

	var ptr unsafe.Pointer
	var length C.size_t
	rc := C.cac_read_pasteboard_png(
		C.size_t(effMax),
		C.size_t(rawMax),
		C.int(MaxImageDim),
		C.uint64_t(MaxImagePixels),
		&ptr,
		&length,
	)
	if ptr != nil {
		defer C.free(ptr)
	}
	switch rc {
	case 0:
		return nil, ErrNoImage
	case -2:
		return nil, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, effMax)
	case -3:
		return nil, ErrImageDimensions
	}
	if rc < 0 {
		return nil, errors.New("failed to allocate memory reading macOS pasteboard")
	}
	uLen := uint64(length)
	if uLen == 0 {
		return nil, ErrNoImage
	}
	if uLen > uint64(effMax) || uLen > math.MaxInt32 {
		return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, uLen, effMax)
	}
	raw := C.GoBytes(ptr, C.int(uLen))
	return NormalizeToPNGWithLimit(raw, effMax)
}
