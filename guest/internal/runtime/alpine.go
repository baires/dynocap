package runtime

import (
	"archive/tar"
	"compress/gzip"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"dynocap.dev/guest/internal/image"
)

// CacheAlpineInputs builds a fresh release bundle from the current pins.
// An older archive can supply bytes, but never selects packages or versions.
func CacheAlpineInputs(arch, dir, archive string) error {
	pin, ok := image.Pins[arch]
	if !ok {
		return fmt.Errorf("unsupported arch %q", arch)
	}
	inputs := map[string]Input{
		pin.MinirootSHA256: {URL: pin.MinirootURL, SHA256: pin.MinirootSHA256},
		pin.KernelSHA256:   {URL: pin.KernelURL, SHA256: pin.KernelSHA256},
	}
	for _, selection := range Supported() {
		name, version, _ := strings.Cut(selection, ":")
		recipe, err := Resolve([]Request{{Name: name, Version: version}}, arch)
		if err != nil {
			return err
		}
		for _, input := range recipe.Inputs {
			if input.Install == nil && strings.HasSuffix(input.URL, ".apk") {
				inputs[input.SHA256] = input
			}
		}
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if archive != "" {
		if err := seedAlpine(archive, dir, inputs); err != nil {
			return fmt.Errorf("seed Alpine inputs: %w", err)
		}
	}
	for _, input := range inputs {
		// fetch checks the digest before accepting a cache hit or a download.
		if _, err := fetch(input, dir, ""); err != nil {
			return err
		}
	}
	return nil
}

// Read only pinned regular files. Never unpack paths, links or binaries
// selected by the previous release into the new installation.
func seedAlpine(archive, dir string, inputs map[string]Input) error {
	file, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer file.Close()
	z, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	defer z.Close()
	reader := tar.NewReader(z)
	for {
		header, err := reader.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		digest, found := strings.CutPrefix(header.Name, "alpine-inputs/")
		input, wanted := inputs[digest]
		if !found || !wanted {
			continue
		}
		if header.Typeflag != tar.TypeReg {
			return fmt.Errorf("invalid Alpine entry %q", header.Name)
		}
		path := filepath.Join(dir, input.SHA256)
		if err := writeAlpineInput(path, reader, input.SHA256); err != nil {
			return err
		}
	}
}

func writeAlpineInput(path string, src io.Reader, digest string) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".alpine-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = io.Copy(tmp, src)
	if closeErr := tmp.Close(); err != nil {
		return err
	} else if closeErr != nil {
		return closeErr
	}
	if sum, err := hashFile(tmp.Name()); err != nil || sum != digest {
		return fmt.Errorf("Alpine archive input does not match pin %s", digest)
	}
	if err := os.Chmod(tmp.Name(), 0o644); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}
