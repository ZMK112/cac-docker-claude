//go:build darwin && cgo

package main

/*
#cgo CFLAGS: -x objective-c
#cgo LDFLAGS: -framework Cocoa -framework CoreGraphics
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <unistd.h>

#if __has_feature(objc_arc)
#define CAC_AUTORELEASE(x) (x)
#else
#define CAC_AUTORELEASE(x) [(x) autorelease]
#endif

// Session check result codes:
//  1: foreground unlocked GUI session matching current euid
// -1: no GUI session / CGSessionCopyCurrentDictionary returned NULL
// -2: session is not on active console (fast-user-switched or headless)
// -3: screen is locked
// -4: session user ID does not match geteuid()
// -5: login not done
// -6: NSPasteboard generalPasteboard unavailable
static int cac_check_gui_session(void) {
    @autoreleasepool {
        CFDictionaryRef dict = CGSessionCopyCurrentDictionary();
        if (!dict) {
            return -1;
        }
        int rc = 1;

        CFBooleanRef onConsole = (CFBooleanRef)CFDictionaryGetValue(dict, CFSTR("kCGSSessionOnConsoleKey"));
        if (!onConsole || CFGetTypeID(onConsole) != CFBooleanGetTypeID() || !CFBooleanGetValue(onConsole)) {
            rc = -2;
        }

        if (rc == 1) {
            CFBooleanRef locked = (CFBooleanRef)CFDictionaryGetValue(dict, CFSTR("CGSSessionScreenIsLocked"));
            if (locked && CFGetTypeID(locked) == CFBooleanGetTypeID() && CFBooleanGetValue(locked)) {
                rc = -3;
            }
        }

        if (rc == 1) {
            CFBooleanRef loginDone = (CFBooleanRef)CFDictionaryGetValue(dict, CFSTR("kCGSessionLoginDoneKey"));
            if (loginDone && CFGetTypeID(loginDone) == CFBooleanGetTypeID() && !CFBooleanGetValue(loginDone)) {
                rc = -5;
            }
        }

        if (rc == 1) {
            CFNumberRef uidNum = (CFNumberRef)CFDictionaryGetValue(dict, CFSTR("kCGSSessionUserIDKey"));
            long long sessionUID = -1;
            if (!uidNum || CFGetTypeID(uidNum) != CFNumberGetTypeID() ||
                !CFNumberGetValue(uidNum, kCFNumberLongLongType, &sessionUID) ||
                sessionUID != (long long)geteuid()) {
                rc = -4;
            }
        }

        CFRelease(dict);
        if (rc != 1) {
            return rc;
        }

        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return -6;
        }
        return 1;
    }
}

static int cac_get_pasteboard_change_count(long long *outCount) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return 0;
        }
        *outCount = (long long)[pb changeCount];
        return 1;
    }
}

static int cac_write_pasteboard_text(
    const char *utf8,
    size_t len,
    long long *outChangeCount,
    int *outCleared
) {
    @autoreleasepool {
        *outCleared = 0;
        *outChangeCount = 0;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return -1;
        }
        NSString *str = CAC_AUTORELEASE([[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding]);
        if (!str) {
            return -2;
        }
        NSInteger before = [pb changeCount];
        [pb clearContents];
        *outCleared = 1;
        BOOL ok = [pb writeObjects:@[str]];
        NSInteger after = [pb changeCount];
        *outChangeCount = (long long)after;
        if (!ok || after == before) {
            return -3;
        }
        return 1;
    }
}

static int cac_write_pasteboard_png(
    const void *pngBytes,
    size_t len,
    long long *outChangeCount,
    int *outCleared
) {
    @autoreleasepool {
        *outCleared = 0;
        *outChangeCount = 0;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return -1;
        }
        NSData *data = [NSData dataWithBytes:pngBytes length:len];
        if (!data || [data length] != len) {
            return -2;
        }
        NSPasteboardItem *item = CAC_AUTORELEASE([[NSPasteboardItem alloc] init]);
        if (!item || ![item setData:data forType:NSPasteboardTypePNG]) {
            return -2;
        }
        NSInteger before = [pb changeCount];
        [pb clearContents];
        *outCleared = 1;
        BOOL ok = [pb writeObjects:@[item]];
        NSInteger after = [pb changeCount];
        *outChangeCount = (long long)after;
        if (!ok || after == before) {
            return -3;
        }
        return 1;
    }
}

static int cac_write_pasteboard_files(
    const char *nullSepPaths,
    size_t totalLen,
    size_t expectedCount,
    long long *outChangeCount,
    int *outCleared
) {
    @autoreleasepool {
        *outCleared = 0;
        *outChangeCount = 0;
        if (!nullSepPaths || totalLen == 0 || expectedCount == 0) {
            return -2;
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        if (!pb) {
            return -1;
        }
        NSMutableArray *urls = [NSMutableArray arrayWithCapacity:(NSUInteger)expectedCount];
        size_t pos = 0;
        while (pos < totalLen) {
            size_t end = pos;
            while (end < totalLen && nullSepPaths[end] != '\0') {
                end++;
            }
            if (end > pos) {
                NSString *p = CAC_AUTORELEASE([[NSString alloc] initWithBytes:nullSepPaths + pos length:(NSUInteger)(end - pos) encoding:NSUTF8StringEncoding]);
                if (!p) {
                    return -2;
                }
                NSURL *u = [NSURL fileURLWithPath:p isDirectory:NO];
                if (!u || ![u isFileURL]) {
                    return -2;
                }
                [urls addObject:u];
            }
            pos = end + 1;
        }
        if ([urls count] != (NSUInteger)expectedCount) {
            return -2;
        }
        NSInteger before = [pb changeCount];
        [pb clearContents];
        *outCleared = 1;
        BOOL ok = [pb writeObjects:urls];
        NSInteger after = [pb changeCount];
        *outChangeCount = (long long)after;
        if (!ok || after == before) {
            return -3;
        }
        return 1;
    }
}

static int cac_clonefile_nofollow(const char *src, const char *dst) {
    if (clonefile(src, dst, CLONE_NOFOLLOW) != 0) {
        return errno ? errno : EIO;
    }
    return 0;
}
*/
import "C"

import (
	"bytes"
	"errors"
	"fmt"
	"syscall"
	"unsafe"
)

const darwinReceiverHasCGO = true

func cloneFileFast(src, dst string) error {
	cSrc := C.CString(src)
	defer C.free(unsafe.Pointer(cSrc))
	cDst := C.CString(dst)
	defer C.free(unsafe.Pointer(cDst))
	if rc := C.cac_clonefile_nofollow(cSrc, cDst); rc != 0 {
		return syscall.Errno(rc)
	}
	return nil
}

type darwinPasteboardBackend struct {
	sessionPath string
	execOnMain  func(func())
}

func newDarwinPasteboardBackend(sessionPath string, execOnMain func(func())) MacPasteboardBackend {
	return &darwinPasteboardBackend{
		sessionPath: sessionPath,
		execOnMain:  execOnMain,
	}
}

func (b *darwinPasteboardBackend) run(fn func()) {
	if b.execOnMain != nil {
		b.execOnMain(fn)
		return
	}
	fn()
}

func (b *darwinPasteboardBackend) CheckSession() MacSessionStatus {
	var rc C.int
	b.run(func() {
		rc = C.cac_check_gui_session()
	})
	switch int(rc) {
	case 1:
		return MacSessionStatus{
			Available: true,
			Path:      b.sessionPath,
			Reason:    "ok",
		}
	case -1:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "no_gui_session",
			Hint:      "no active Aqua GUI session reachable from SSH; run 'cac-clip receiver install' inside the logged-in macOS desktop session",
		}
	case -2:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "not_console",
			Hint:      "target user is not the active foreground console user",
		}
	case -3:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "locked",
			Hint:      "unlock the remote Mac screen before pushing clipboard content",
		}
	case -4:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "uid_mismatch",
			Hint:      "SSH account must match the active foreground macOS GUI user",
		}
	case -5:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "login_incomplete",
			Hint:      "complete desktop login on the remote Mac before pushing",
		}
	default:
		return MacSessionStatus{
			Available: false,
			Path:      b.sessionPath,
			Reason:    "pasteboard_unavailable",
			Hint:      "NSPasteboard is unavailable in this session; run 'cac-clip receiver install' in the Mac desktop session",
		}
	}
}

func (b *darwinPasteboardBackend) CurrentChangeCount() (int64, bool) {
	var (
		cc C.longlong
		ok C.int
	)
	b.run(func() {
		ok = C.cac_get_pasteboard_change_count(&cc)
	})
	return int64(cc), ok == 1
}

func (b *darwinPasteboardBackend) WriteText(text string) (int64, bool, error) {
	raw := []byte(text)
	if len(raw) == 0 {
		return 0, false, errors.New("empty text payload")
	}
	var (
		cc      C.longlong
		cleared C.int
		rc      C.int
	)
	b.run(func() {
		rc = C.cac_write_pasteboard_text((*C.char)(unsafe.Pointer(&raw[0])), C.size_t(len(raw)), &cc, &cleared)
	})
	if rc != 1 {
		return int64(cc), cleared != 0, fmt.Errorf("NSPasteboard text write failed (rc=%d)", int(rc))
	}
	return int64(cc), cleared != 0, nil
}

func (b *darwinPasteboardBackend) WritePNG(pngData []byte) (int64, bool, error) {
	if len(pngData) == 0 {
		return 0, false, errors.New("empty PNG payload")
	}
	var (
		cc      C.longlong
		cleared C.int
		rc      C.int
	)
	b.run(func() {
		rc = C.cac_write_pasteboard_png(unsafe.Pointer(&pngData[0]), C.size_t(len(pngData)), &cc, &cleared)
	})
	if rc != 1 {
		return int64(cc), cleared != 0, fmt.Errorf("NSPasteboard PNG write failed (rc=%d)", int(rc))
	}
	return int64(cc), cleared != 0, nil
}

func (b *darwinPasteboardBackend) WriteFiles(absPaths []string) (int64, bool, error) {
	if len(absPaths) == 0 {
		return 0, false, errors.New("empty file list")
	}
	var buf bytes.Buffer
	for _, p := range absPaths {
		if p == "" {
			return 0, false, errors.New("empty file path")
		}
		buf.WriteString(p)
		buf.WriteByte(0)
	}
	raw := buf.Bytes()

	var (
		cc      C.longlong
		cleared C.int
		rc      C.int
	)
	b.run(func() {
		rc = C.cac_write_pasteboard_files(
			(*C.char)(unsafe.Pointer(&raw[0])),
			C.size_t(len(raw)),
			C.size_t(len(absPaths)),
			&cc,
			&cleared,
		)
	})
	if rc != 1 {
		return int64(cc), cleared != 0, fmt.Errorf("NSPasteboard file URL write failed (rc=%d)", int(rc))
	}
	return int64(cc), cleared != 0, nil
}
