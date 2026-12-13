package main

import (
	"bytes"
	"errors"
	"hash/crc32"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"testing"
)

func makeNoisyRGBA(w, h int) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	var x uint32 = 0x12345678
	for y := 0; y < h; y++ {
		for px := 0; px < w; px++ {
			x ^= x << 13
			x ^= x >> 17
			x ^= x << 5
			img.SetRGBA(px, y, color.RGBA{R: uint8(x), G: uint8(x >> 8), B: uint8(x >> 16), A: 255})
		}
	}
	return img
}

func encodePNG(w io.Writer, img image.Image) error {
	return png.Encode(w, img)
}

func crc32IEEE(b []byte) uint32 {
	return crc32.ChecksumIEEE(b)
}

func makeTestPNG(w, h int, c color.RGBA) []byte {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, c)
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		panic(err)
	}
	return buf.Bytes()
}

func TestNormalizeToPNG_ValidAndPadded(t *testing.T) {
	orig := makeTestPNG(4, 3, color.RGBA{R: 12, G: 180, B: 90, A: 255})

	out, err := NormalizeToPNG(orig)
	if err != nil {
		t.Fatalf("NormalizeToPNG(valid): %v", err)
	}
	if !bytes.Equal(out, orig) {
		t.Fatalf("expected valid PNG fast-path to return identical bytes")
	}

	padded := append(append([]byte{}, orig...), make([]byte, 1024)...)
	outPadded, err := NormalizeToPNG(padded)
	if err != nil {
		t.Fatalf("NormalizeToPNG(padded): %v", err)
	}
	if len(outPadded) != len(orig) {
		t.Fatalf("expected padded PNG trimmed to %d bytes, got %d", len(orig), len(outPadded))
	}
	if !bytes.Equal(outPadded, orig) {
		t.Fatalf("trimmed PNG differs from original")
	}
}

func TestNormalizeToPNG_JPEGConversion(t *testing.T) {
	src := image.NewRGBA(image.Rect(0, 0, 8, 6))
	for y := 0; y < 6; y++ {
		for x := 0; x < 8; x++ {
			src.SetRGBA(x, y, color.RGBA{R: 200, G: 40, B: 30, A: 255})
		}
	}
	var jbuf bytes.Buffer
	if err := jpeg.Encode(&jbuf, src, &jpeg.Options{Quality: 95}); err != nil {
		t.Fatalf("jpeg encode: %v", err)
	}

	out, err := NormalizeToPNG(jbuf.Bytes())
	if err != nil {
		t.Fatalf("NormalizeToPNG(jpeg): %v", err)
	}
	if !bytes.HasPrefix(out, pngSignature) {
		t.Fatalf("expected PNG output header")
	}
	dec, err := png.Decode(bytes.NewReader(out))
	if err != nil {
		t.Fatalf("png.Decode: %v", err)
	}
	if dec.Bounds().Dx() != 8 || dec.Bounds().Dy() != 6 {
		t.Fatalf("unexpected decoded dimensions: %v", dec.Bounds())
	}
}

func TestNormalizeToPNG_RejectsTextAndInvalid(t *testing.T) {
	cases := [][]byte{
		nil,
		{},
		[]byte("hello clipboard text"),
		{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0x00, 0x01},
		{0xde, 0xad, 0xbe, 0xef, 0x12, 0x34, 0x56, 0x78},
	}
	for i, tc := range cases {
		if _, err := NormalizeToPNG(tc); !errors.Is(err, ErrNoImage) {
			t.Fatalf("case %d: expected ErrNoImage, got %v", i, err)
		}
	}
}

func TestNormalizeToPNGWithLimit(t *testing.T) {
	orig := makeTestPNG(8, 8, color.RGBA{R: 1, G: 2, B: 3, A: 255})
	if _, err := NormalizeToPNGWithLimit(orig, len(orig)-1); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge, got %v", err)
	}
}

func TestNormalizeToPNG_RejectsOversizedDimensionsBeforeDecode(t *testing.T) {
	// Craft a minimal PNG with valid chunk framing/CRCs whose IHDR claims 20000x20000 (> MaxImageDim).
	orig := makeTestPNG(2, 2, color.RGBA{R: 10, G: 20, B: 30, A: 255})
	oversized := append([]byte{}, orig...)
	// Replace IHDR width & height at offset 16..24 (note: png.DecodeConfig checks IHDR before IDAT CRC).
	oversized[16], oversized[17], oversized[18], oversized[19] = 0x00, 0x00, 0x4e, 0x20 // 20000
	oversized[20], oversized[21], oversized[22], oversized[23] = 0x00, 0x00, 0x4e, 0x20 // 20000
	// Recompute IHDR CRC over bytes 12..29 ("IHDR" + 13 bytes data) into bytes 29..33.
	crc := crc32IEEE(oversized[12:29])
	oversized[29] = byte(crc >> 24)
	oversized[30] = byte(crc >> 16)
	oversized[31] = byte(crc >> 8)
	oversized[32] = byte(crc)

	if _, err := NormalizeToPNG(oversized); !errors.Is(err, ErrImageDimensions) {
		t.Fatalf("expected ErrImageDimensions for 20000x20000 PNG, got %v", err)
	}

	// Corrupted IEND CRC must be rejected.
	badIEND := append([]byte{}, orig...)
	badIEND[len(badIEND)-1] ^= 0xff
	if _, err := NormalizeToPNG(badIEND); !errors.Is(err, ErrNoImage) {
		t.Fatalf("expected ErrNoImage for corrupted IEND CRC, got %v", err)
	}
}
