package main

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"testing"
)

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
