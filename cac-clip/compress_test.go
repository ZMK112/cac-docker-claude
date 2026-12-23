package main

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"math/rand"
	"os"
	"path/filepath"
	"testing"
)

func makeLargeNoisyPNG(t *testing.T, w, h int, withAlpha bool) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	rng := rand.New(rand.NewSource(42))
	for y := 0; y < h; y++ {
		row := img.Pix[y*img.Stride : y*img.Stride+w*4]
		for x := 0; x < w; x++ {
			i := x * 4
			// Mix structured gradient blocks + natural noise so PNG > 1MB initially
			// while still compressing cleanly when downscaled/quantized.
			baseR := uint8((x * 255) / w)
			baseG := uint8((y * 255) / h)
			baseB := uint8(((x ^ y) * 3) & 0xff)
			noise := uint8(rng.Intn(48))
			row[i+0] = baseR ^ noise
			row[i+1] = baseG ^ uint8(rng.Intn(48))
			row[i+2] = baseB ^ uint8(rng.Intn(48))
			if withAlpha && x < w/8 && y < h/8 {
				row[i+3] = 0
			} else {
				row[i+3] = 255
			}
		}
	}
	var buf bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.BestSpeed}
	if err := enc.Encode(&buf, img); err != nil {
		t.Fatalf("encode test png: %v", err)
	}
	return buf.Bytes()
}

func TestParseByteSize(t *testing.T) {
	cases := []struct {
		in      string
		want    int
		wantErr bool
	}{
		{"", DefaultCompressThresholdBytes, false},
		{"1MB", 1024 * 1024, false},
		{"1m", 1024 * 1024, false},
		{"1.5MB", 1572864, false},
		{"1.5 MB", 1572864, false},
		{"512KB", 512 * 1024, false},
		{"512kib", 512 * 1024, false},
		{"1048576", 1048576, false},
		{"4096B", 4096, false},
		{"128MiB", 128 * 1024 * 1024, false},
		{"128MB", 128 * 1024 * 1024, false},
		{"0", 0, false},
		{"off", 0, false},
		{"none", 0, false},
		{"disabled", 0, false},
		{"false", 0, false},
		{"129MB", 0, true},
		{"128.1MB", 0, true},
		{"1 2MB", 0, true},
		{"-5MB", 0, true},
		{"10GB", 0, true},
		{"abc", 0, true},
	}
	for _, tc := range cases {
		got, err := ParseByteSize(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Fatalf("ParseByteSize(%q): expected error, got %d", tc.in, got)
			}
			continue
		}
		if err != nil {
			t.Fatalf("ParseByteSize(%q): unexpected error: %v", tc.in, err)
		}
		if got != tc.want {
			t.Fatalf("ParseByteSize(%q) = %d, want %d", tc.in, got, tc.want)
		}
	}
}

func TestValidateSubcommand(t *testing.T) {
	for _, valid := range []string{"0", "off", "1.5MB", "128MiB"} {
		if rc := run([]string{"validate", "--compress-threshold", valid}); rc != 0 {
			t.Fatalf("validate %q: expected exit 0, got %d", valid, rc)
		}
	}
	for _, invalid := range []string{"129MB", "1 2MB", "99GB", "-1MB", "abc"} {
		if rc := run([]string{"validate", "--compress-threshold", invalid}); rc == 0 {
			t.Fatalf("validate %q: expected non-zero exit, got 0", invalid)
		}
	}
}

func TestCompressPNGIfNeeded_BelowThresholdUntouched(t *testing.T) {
	small := makeTestPNG(120, 80, color.RGBA{R: 30, G: 140, B: 220, A: 255})
	if len(small) >= DefaultCompressThresholdBytes {
		t.Fatalf("expected small test PNG < 1MB, got %d", len(small))
	}

	out, compressed, err := CompressPNGIfNeeded(small, DefaultCompressThresholdBytes, MaxImageBytes)
	if err != nil {
		t.Fatalf("CompressPNGIfNeeded(small): %v", err)
	}
	if compressed {
		t.Fatalf("expected compressed=false for image below threshold")
	}
	if !bytes.Equal(out, small) {
		t.Fatalf("expected exact byte pass-through when <= threshold")
	}
}

func TestCompressPNGIfNeeded_DisabledPassThrough(t *testing.T) {
	large := makeLargeNoisyPNG(t, 1600, 1200, false)
	if len(large) <= DefaultCompressThresholdBytes {
		t.Fatalf("expected synthetic PNG > 1MB, got %d bytes", len(large))
	}

	out, compressed, err := CompressPNGIfNeeded(large, 0, MaxImageBytes)
	if err != nil {
		t.Fatalf("CompressPNGIfNeeded(disabled): %v", err)
	}
	if compressed || !bytes.Equal(out, large) {
		t.Fatalf("expected disabled threshold (0) to return untouched original PNG")
	}
}

func TestCompressPNGIfNeeded_CompressesAbove1MBAndPreservesValidPNG(t *testing.T) {
	large := makeLargeNoisyPNG(t, 2800, 1800, false)
	if len(large) <= DefaultCompressThresholdBytes {
		t.Fatalf("expected synthetic Retina PNG > 1MB, got %d bytes", len(large))
	}

	out, compressed, err := CompressPNGIfNeeded(large, DefaultCompressThresholdBytes, MaxImageBytes)
	if err != nil {
		t.Fatalf("CompressPNGIfNeeded(large): %v", err)
	}
	if !compressed {
		t.Fatalf("expected compressed=true for %d-byte PNG above 1MB", len(large))
	}
	if len(out) > DefaultCompressThresholdBytes {
		t.Fatalf("expected compressed PNG <= %d bytes, got %d bytes (from %d)", DefaultCompressThresholdBytes, len(out), len(large))
	}

	dec, err := png.Decode(bytes.NewReader(out))
	if err != nil {
		t.Fatalf("compressed output is not valid PNG: %v", err)
	}
	if dec.Bounds().Dx() > 2048 || dec.Bounds().Dy() > 2048 {
		t.Fatalf("expected long edge <= 2048 after compression, got %v", dec.Bounds())
	}
}

func TestCompressPNGIfNeeded_PreservesTransparency(t *testing.T) {
	largeAlpha := makeLargeNoisyPNG(t, 2200, 1500, true)
	if len(largeAlpha) <= DefaultCompressThresholdBytes {
		t.Fatalf("expected alpha PNG > 1MB, got %d bytes", len(largeAlpha))
	}

	out, compressed, err := CompressPNGIfNeeded(largeAlpha, DefaultCompressThresholdBytes, MaxImageBytes)
	if err != nil {
		t.Fatalf("CompressPNGIfNeeded(alpha): %v", err)
	}
	if !compressed || len(out) > DefaultCompressThresholdBytes {
		t.Fatalf("expected alpha PNG compressed <= 1MB, got compressed=%v size=%d", compressed, len(out))
	}
	dec, err := png.Decode(bytes.NewReader(out))
	if err != nil {
		t.Fatalf("decode compressed alpha PNG: %v", err)
	}
	_, _, _, a := dec.At(4, 4).RGBA()
	if a != 0 {
		t.Fatalf("expected top-left transparent corner to remain transparent, got alpha=%d", a)
	}
}

func TestReadImageForPush_Default1MBAndFlagOverride(t *testing.T) {
	large := makeLargeNoisyPNG(t, 2400, 1600, false)
	if len(large) <= DefaultCompressThresholdBytes {
		t.Fatalf("expected test file > 1MB, got %d", len(large))
	}
	tmpFile := filepath.Join(t.TempDir(), "big.png")
	if err := os.WriteFile(tmpFile, large, 0600); err != nil {
		t.Fatalf("write temp png: %v", err)
	}

	t.Setenv("CAC_CLIP_COMPRESS_THRESHOLD", "")
	optsDefault, err := parseFlags("push", []string{"--ssh", "cherny@127.0.0.1:2222", "--file", tmpFile})
	if err != nil {
		t.Fatalf("parseFlags(default): %v", err)
	}
	if optsDefault.compressThreshold != DefaultCompressThresholdBytes {
		t.Fatalf("default compressThreshold = %d, want %d", optsDefault.compressThreshold, DefaultCompressThresholdBytes)
	}
	gotCompressed, err := readImageForPush(optsDefault)
	if err != nil {
		t.Fatalf("readImageForPush(default): %v", err)
	}
	if len(gotCompressed) > DefaultCompressThresholdBytes {
		t.Fatalf("expected default push to compress <= 1MB, got %d bytes", len(gotCompressed))
	}

	optsDisabled, err := parseFlags("push", []string{"--ssh", "cherny@127.0.0.1:2222", "--file", tmpFile, "--compress-threshold", "0"})
	if err != nil {
		t.Fatalf("parseFlags(disabled): %v", err)
	}
	if !optsDisabled.compressThresholdExplicit || optsDisabled.compressThreshold != 0 {
		t.Fatalf("unexpected disabled options: explicit=%v threshold=%d", optsDisabled.compressThresholdExplicit, optsDisabled.compressThreshold)
	}
	gotRaw, err := readImageForPush(optsDisabled)
	if err != nil {
		t.Fatalf("readImageForPush(disabled): %v", err)
	}
	if len(gotRaw) != len(large) {
		t.Fatalf("expected --compress-threshold 0 to preserve %d bytes, got %d", len(large), len(gotRaw))
	}
}

func TestCompressPNGIfNeeded_BestSpeedOverflowTriggersEarlySkip(t *testing.T) {
	// Construct a well-compressed (BestCompression) 1920x1080 noisy PNG (~3.8MB) so
	// Stage 0 BestSpeed overflows probeLimit (> 2*threshold) and returns ErrImageTooLarge.
	w, h := 1920, 1080
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	var state uint32 = 12345
	for y := 0; y < h; y++ {
		row := img.Pix[y*img.Stride : y*img.Stride+w*4]
		for x := 0; x < w; x++ {
			i := x * 4
			state = state*1664525 + 1013904223
			noise := uint8((state >> 24) & 0x3f)
			row[i+0] = uint8((x*255/w + int(noise)) & 0xff)
			row[i+1] = uint8((y*255/h + int(noise>>1)) & 0xff)
			row[i+2] = uint8(((x+y)*127/(w+h) + int(noise)) & 0xff)
			row[i+3] = 255
		}
	}
	var buf bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.BestCompression}
	if err := enc.Encode(&buf, img); err != nil {
		t.Fatalf("encode BestCompression png: %v", err)
	}
	rawPNG := buf.Bytes()
	if len(rawPNG) <= DefaultCompressThresholdBytes*2 {
		t.Fatalf("expected BestCompression PNG > 2MB, got %d bytes", len(rawPNG))
	}

	// Verify encodePNGBounded overflow returns ErrImageTooLarge (which CompressPNGIfNeeded must recognize).
	if _, err := encodePNGBounded(img, png.BestSpeed, DefaultCompressThresholdBytes*2+1); err == nil {
		t.Fatalf("expected Stage 0 BestSpeed probe to overflow 2MB+1 limit")
	}

	out, compressed, err := CompressPNGIfNeeded(rawPNG, DefaultCompressThresholdBytes, MaxImageBytes)
	if err != nil {
		t.Fatalf("CompressPNGIfNeeded(BestCompression): %v", err)
	}
	if !compressed || len(out) > DefaultCompressThresholdBytes {
		t.Fatalf("expected compressed output <= 1MB, got compressed=%v size=%d", compressed, len(out))
	}
	if _, err := png.Decode(bytes.NewReader(out)); err != nil {
		t.Fatalf("compressed output invalid PNG: %v", err)
	}
}
