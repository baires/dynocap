package main

import (
	"archive/tar"
	"compress/gzip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"dynocap.dev/guest/internal/image"
)

func TestCacheAlpineRejectsInvalidReleaseInputs(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "mkruntime")
	if out, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v: %s", err, out)
	}
	for _, test := range []struct {
		name string
		kind byte
		want string
	}{
		{"corrupt", tar.TypeReg, "does not match pin"},
		{"symlink", tar.TypeSymlink, "invalid Alpine entry"},
	} {
		t.Run(test.name, func(t *testing.T) {
			root := t.TempDir()
			archive := filepath.Join(root, "release.tar.gz")
			file, err := os.Create(archive)
			if err != nil {
				t.Fatal(err)
			}
			z := gzip.NewWriter(file)
			w := tar.NewWriter(z)
			// An old pin and unrelated paths must never enter the new bundle.
			for _, name := range []string{strings.Repeat("a", 64), "../escape", image.Pins["aarch64"].KernelSHA256} {
				header := tar.Header{Name: "alpine-inputs/" + name, Typeflag: test.kind}
				if test.kind == tar.TypeSymlink {
					header.Linkname = "../other"
				}
				if err := w.WriteHeader(&header); err != nil {
					t.Fatal(err)
				}
			}
			for _, err := range []error{w.Close(), z.Close(), file.Close()} {
				if err != nil {
					t.Fatal(err)
				}
			}
			cache := filepath.Join(root, "cache")
			cmd := exec.Command(bin, "cache-alpine", cache, "aarch64", archive)
			cmd.Env = []string{"HTTPS_PROXY=http://127.0.0.1:1"}
			if out, err := cmd.CombinedOutput(); err == nil || !strings.Contains(string(out), test.want) {
				t.Fatalf("expected %q, got %v: %s", test.want, err, out)
			}
			if entries, err := os.ReadDir(cache); err != nil || len(entries) != 0 {
				t.Fatalf("unexpected cache contents: %v, %v", entries, err)
			}
			if _, err := os.Lstat(filepath.Join(root, "escape")); !os.IsNotExist(err) {
				t.Fatal("archive escaped cache")
			}
		})
	}
}
