package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image/color"
	"image/png"
	"testing"
)

func buildTestDIBHeader(size uint32, w, h int32, bpp uint16, compression uint32) []byte {
	hdr := make([]byte, size)
	binary.LittleEndian.PutUint32(hdr[0:4], size)
	binary.LittleEndian.PutUint32(hdr[4:8], uint32(w))
	binary.LittleEndian.PutUint32(hdr[8:12], uint32(h))
	binary.LittleEndian.PutUint16(hdr[12:14], 1)
	binary.LittleEndian.PutUint16(hdr[14:16], bpp)
	binary.LittleEndian.PutUint32(hdr[16:20], compression)
	return hdr
}

func TestDecodeDIBToPNG_24BitBottomUpStride(t *testing.T) {
	// 3x2 bottom-up 24-bit BGR; row stride = ((3*24+31)/32)*4 = 12 bytes (9 pixel bytes + 3 padding)
	dib := buildTestDIBHeader(40, 3, 2, 24, 0)
	// Bottom row (y=1 in output): pure blue, green, red
	rowBottom := []byte{
		255, 0, 0,
		0, 255, 0,
		0, 0, 255,
		0, 0, 0,
	}
	// Top row (y=0 in output): white, gray, black
	rowTop := []byte{
		255, 255, 255,
		128, 128, 128,
		0, 0, 0,
		0, 0, 0,
	}
	dib = append(dib, rowBottom...)
	dib = append(dib, rowTop...)

	pngBytes, err := DecodeDIBToPNG(dib)
	if err != nil {
		t.Fatalf("DecodeDIBToPNG 24-bit: %v", err)
	}
	img, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		t.Fatalf("png.Decode: %v", err)
	}
	if img.Bounds().Dx() != 3 || img.Bounds().Dy() != 2 {
		t.Fatalf("unexpected bounds %v", img.Bounds())
	}

	assertPixel(t, img.At(0, 0), color.NRGBA{255, 255, 255, 255})
	assertPixel(t, img.At(1, 0), color.NRGBA{128, 128, 128, 255})
	assertPixel(t, img.At(0, 1), color.NRGBA{0, 0, 255, 255})
	assertPixel(t, img.At(1, 1), color.NRGBA{0, 255, 0, 255})
	assertPixel(t, img.At(2, 1), color.NRGBA{255, 0, 0, 255})
}

func TestDecodeDIBToPNG_32BitGDIZeroAlphaNormalized(t *testing.T) {
	// 2x1 top-down 32-bit BI_RGB with alpha byte 0x00 (typical GDI clipboard screenshot)
	dib := buildTestDIBHeader(40, 2, -1, 32, 0)
	dib = append(dib,
		10, 20, 30, 0, // BGR0
		40, 50, 60, 0,
	)

	pngBytes, err := DecodeDIBToPNG(dib)
	if err != nil {
		t.Fatalf("DecodeDIBToPNG 32-bit zero-alpha: %v", err)
	}
	img, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		t.Fatalf("png.Decode: %v", err)
	}
	assertPixel(t, img.At(0, 0), color.NRGBA{30, 20, 10, 255})
	assertPixel(t, img.At(1, 0), color.NRGBA{60, 50, 40, 255})
}

func TestDecodeDIBToPNG_32BitPreservesNonZeroAlphaAndBitfields(t *testing.T) {
	// BITMAPV5HEADER-like 56 bytes with BI_BITFIELDS and RGBA masks
	dib := buildTestDIBHeader(56, 2, -1, 32, 3)
	binary.LittleEndian.PutUint32(dib[40:44], 0x000000FF) // R
	binary.LittleEndian.PutUint32(dib[44:48], 0x0000FF00) // G
	binary.LittleEndian.PutUint32(dib[48:52], 0x00FF0000) // B
	binary.LittleEndian.PutUint32(dib[52:56], 0xFF000000) // A
	dib = append(dib,
		200, 100, 50, 128, // pixel 0: R=200, G=100, B=50, A=128
		10, 20, 30, 255,   // pixel 1: R=10, G=20, B=30, A=255
	)

	pngBytes, err := DecodeDIBToPNG(dib)
	if err != nil {
		t.Fatalf("DecodeDIBToPNG bitfields: %v", err)
	}
	img, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		t.Fatalf("png.Decode: %v", err)
	}
	assertPixel(t, img.At(0, 0), color.NRGBA{200, 100, 50, 128})
	assertPixel(t, img.At(1, 0), color.NRGBA{10, 20, 30, 255})

	// P3 #16: BI_BITFIELDS with explicit alpha mask and all-zero alpha stays transparent (not forced opaque).
	dibTrans := buildTestDIBHeader(56, 2, -1, 32, dibCompressionBitfields)
	binary.LittleEndian.PutUint32(dibTrans[40:44], 0x000000FF)
	binary.LittleEndian.PutUint32(dibTrans[44:48], 0x0000FF00)
	binary.LittleEndian.PutUint32(dibTrans[48:52], 0x00FF0000)
	binary.LittleEndian.PutUint32(dibTrans[52:56], 0xFF000000)
	dibTrans = append(dibTrans,
		200, 100, 50, 0,
		10, 20, 30, 0,
	)
	transPNG, err := DecodeDIBToPNG(dibTrans)
	if err != nil {
		t.Fatalf("DecodeDIBToPNG explicit transparent bitfields: %v", err)
	}
	transImg, err := png.Decode(bytes.NewReader(transPNG))
	if err != nil {
		t.Fatalf("png.Decode transparent: %v", err)
	}
	_, _, _, a0 := transImg.At(0, 0).RGBA()
	if a0 != 0 {
		t.Fatalf("expected explicit BI_BITFIELDS alpha=0 preserved, got alpha=%d", a0)
	}
}

func TestDecodeDIBToPNG_Invalid(t *testing.T) {
	if _, err := DecodeDIBToPNG([]byte{1, 2, 3}); !errors.Is(err, ErrNoImage) {
		t.Fatalf("expected ErrNoImage for short dib, got %v", err)
	}
	bad := buildTestDIBHeader(40, 10, 10, 24, 0)
	if _, err := DecodeDIBToPNG(bad); !errors.Is(err, ErrNoImage) {
		t.Fatalf("expected ErrNoImage for truncated pixels, got %v", err)
	}
}

func assertPixel(t *testing.T, got color.Color, want color.NRGBA) {
	t.Helper()
	r, g, b, a := got.RGBA()
	n := color.NRGBA{uint8(r >> 8), uint8(g >> 8), uint8(b >> 8), uint8(a >> 8)}
	// If image decoded as RGBA (premultiplied), un-premultiply for partial alpha comparison
	if rg, ok := got.(color.NRGBA); ok {
		n = rg
	}
	if n != want {
		t.Fatalf("pixel mismatch: got %+v, want %+v", n, want)
	}
}
