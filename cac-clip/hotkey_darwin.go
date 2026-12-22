//go:build darwin && cgo

package main

/*
#cgo LDFLAGS: -framework Carbon
#include <Carbon/Carbon.h>
#include <unistd.h>
#include <stdint.h>

static int cac_hk_pipe[2] = {-1, -1};
static volatile int cac_hk_stopping = 0;

static OSStatus cac_hotkey_handler(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
    (void)nextHandler;
    (void)theEvent;
    (void)userData;
    if (cac_hk_pipe[1] >= 0) {
        uint8_t b = 1;
        ssize_t unused = write(cac_hk_pipe[1], &b, 1);
        (void)unused;
    }
    return noErr;
}

static OSStatus cac_install_hotkey(UInt32 keyCode, UInt32 modifiers, EventHotKeyRef *outRef, EventHandlerRef *outHandlerRef) {
    if (pipe(cac_hk_pipe) != 0) {
        return -1;
    }
    cac_hk_stopping = 0;
    EventTypeSpec eventType;
    eventType.eventClass = kEventClassKeyboard;
    eventType.eventKind = kEventHotKeyPressed;

    OSStatus err = InstallApplicationEventHandler(NewEventHandlerUPP(cac_hotkey_handler), 1, &eventType, NULL, outHandlerRef);
    if (err != noErr) {
        close(cac_hk_pipe[0]);
        close(cac_hk_pipe[1]);
        cac_hk_pipe[0] = -1;
        cac_hk_pipe[1] = -1;
        return err;
    }

    EventHotKeyID hotKeyID;
    hotKeyID.signature = 'CACP';
    hotKeyID.id = 1;
    err = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, outRef);
    if (err != noErr) {
        RemoveEventHandler(*outHandlerRef);
        *outHandlerRef = NULL;
        close(cac_hk_pipe[0]);
        close(cac_hk_pipe[1]);
        cac_hk_pipe[0] = -1;
        cac_hk_pipe[1] = -1;
        return err;
    }
    return noErr;
}

static int cac_hotkey_read_fd(void) {
    return cac_hk_pipe[0];
}

static void cac_event_loop_run(void) {
    EventTargetRef dispatcher = GetEventDispatcherTarget();
    while (!cac_hk_stopping) {
        EventRef theEvent = NULL;
        OSStatus status = ReceiveNextEvent(0, NULL, kEventDurationForever, true, &theEvent);
        if (status == eventLoopQuitErr || cac_hk_stopping) {
            if (theEvent != NULL) {
                ReleaseEvent(theEvent);
            }
            break;
        }
        if (status == noErr && theEvent != NULL) {
            SendEventToEventTarget(theEvent, dispatcher);
            ReleaseEvent(theEvent);
        }
    }
}

static void cac_hotkey_stop_writer(EventHotKeyRef hkRef, EventHandlerRef handlerRef) {
    if (hkRef != NULL) {
        UnregisterEventHotKey(hkRef);
    }
    if (handlerRef != NULL) {
        RemoveEventHandler(handlerRef);
    }
    if (cac_hk_pipe[1] >= 0) {
        close(cac_hk_pipe[1]);
        cac_hk_pipe[1] = -1;
    }
}

static void cac_hotkey_close_reader(void) {
    if (cac_hk_pipe[0] >= 0) {
        close(cac_hk_pipe[0]);
        cac_hk_pipe[0] = -1;
    }
}

static void cac_quit_event_loop_async(void) {
    cac_hk_stopping = 1;
    QuitEventLoop(GetMainEventLoop());
}
*/
import "C"
import (
	"context"
	"fmt"
	"runtime"
	"syscall"
)

func init() {
	// Keep goroutine 0 pinned to OS thread 0 so macOS Carbon RunApplicationEventLoop works reliably.
	runtime.LockOSThread()
}

var darwinKeyCodeMap = map[string]C.UInt32{
	"a":        C.kVK_ANSI_A,
	"b":        C.kVK_ANSI_B,
	"c":        C.kVK_ANSI_C,
	"d":        C.kVK_ANSI_D,
	"e":        C.kVK_ANSI_E,
	"f":        C.kVK_ANSI_F,
	"g":        C.kVK_ANSI_G,
	"h":        C.kVK_ANSI_H,
	"i":        C.kVK_ANSI_I,
	"j":        C.kVK_ANSI_J,
	"k":        C.kVK_ANSI_K,
	"l":        C.kVK_ANSI_L,
	"m":        C.kVK_ANSI_M,
	"n":        C.kVK_ANSI_N,
	"o":        C.kVK_ANSI_O,
	"p":        C.kVK_ANSI_P,
	"q":        C.kVK_ANSI_Q,
	"r":        C.kVK_ANSI_R,
	"s":        C.kVK_ANSI_S,
	"t":        C.kVK_ANSI_T,
	"u":        C.kVK_ANSI_U,
	"v":        C.kVK_ANSI_V,
	"w":        C.kVK_ANSI_W,
	"x":        C.kVK_ANSI_X,
	"y":        C.kVK_ANSI_Y,
	"z":        C.kVK_ANSI_Z,
	"0":        C.kVK_ANSI_0,
	"1":        C.kVK_ANSI_1,
	"2":        C.kVK_ANSI_2,
	"3":        C.kVK_ANSI_3,
	"4":        C.kVK_ANSI_4,
	"5":        C.kVK_ANSI_5,
	"6":        C.kVK_ANSI_6,
	"7":        C.kVK_ANSI_7,
	"8":        C.kVK_ANSI_8,
	"9":        C.kVK_ANSI_9,
	"`":        C.kVK_ANSI_Grave,
	"-":        C.kVK_ANSI_Minus,
	"=":        C.kVK_ANSI_Equal,
	"[":        C.kVK_ANSI_LeftBracket,
	"]":        C.kVK_ANSI_RightBracket,
	"\\":       C.kVK_ANSI_Backslash,
	";":        C.kVK_ANSI_Semicolon,
	"'":        C.kVK_ANSI_Quote,
	",":        C.kVK_ANSI_Comma,
	".":        C.kVK_ANSI_Period,
	"/":        C.kVK_ANSI_Slash,
	"space":    C.kVK_Space,
	"insert":   C.kVK_Help,
	"home":     C.kVK_Home,
	"end":      C.kVK_End,
	"pageup":   C.kVK_PageUp,
	"pagedown": C.kVK_PageDown,
	"f1":       C.kVK_F1,
	"f2":       C.kVK_F2,
	"f3":       C.kVK_F3,
	"f4":       C.kVK_F4,
	"f5":       C.kVK_F5,
	"f6":       C.kVK_F6,
	"f7":       C.kVK_F7,
	"f8":       C.kVK_F8,
	"f9":       C.kVK_F9,
	"f10":      C.kVK_F10,
	"f11":      C.kVK_F11,
	"f12":      C.kVK_F12,
}

func ListenHotkey(ctx context.Context, spec HotkeySpec, onReady, onTrigger func()) error {
	code, ok := darwinKeyCodeMap[spec.Key]
	if !ok {
		return fmt.Errorf("unsupported macOS key %q", spec.Key)
	}
	var mods C.UInt32
	if spec.Mods.Ctrl {
		mods |= C.controlKey
	}
	if spec.Mods.Alt {
		mods |= C.optionKey
	}
	if spec.Mods.Shift {
		mods |= C.shiftKey
	}
	if spec.Mods.Super {
		mods |= C.cmdKey
	}

	var hkRef C.EventHotKeyRef
	var handlerRef C.EventHandlerRef
	status := C.cac_install_hotkey(code, mods, &hkRef, &handlerRef)
	if status != C.noErr {
		return fmt.Errorf("RegisterEventHotKey(%s) failed with OSStatus %d (check if another app already owns this shortcut or run from a macOS GUI session)", spec.FormatForOS("darwin"), int(status))
	}

	readFD := int(C.cac_hotkey_read_fd())
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		buf := make([]byte, 16)
		for {
			n, err := syscall.Read(readFD, buf)
			if n > 0 {
				onTrigger()
				continue
			}
			if err != nil {
				if err == syscall.EINTR {
					continue
				}
				return
			}
			return
		}
	}()

	stopDone := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			C.cac_quit_event_loop_async()
		case <-stopDone:
		}
	}()

	// Carbon event loop must run on OS thread 0 (locked in main.go init()).
	if onReady != nil {
		onReady()
	}
	C.cac_event_loop_run()

	close(stopDone)
	// Close only the write end first so the reader goroutine observes clean EOF on
	// readFD, wait for it to exit, and only then close readFD (eliminates FD-reuse race).
	C.cac_hotkey_stop_writer(hkRef, handlerRef)
	<-readDone
	C.cac_hotkey_close_reader()
	return nil
}
