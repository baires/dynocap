package image

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"time"

	"dynocap.dev/guest/internal/archivepath"
)

// Options selects where an image is built.
type Options struct {
	Arch     string
	OutDir   string
	CacheDir string
	RepoRoot string
	Log      io.Writer
	RootDir  string
}

// Manifest is written next to the kernel and initrd.
type Manifest struct {
	Arch          string `json:"arch"`
	Alpine        string `json:"alpine"`
	KernelPackage string `json:"kernelPackage"`
	KernelRelease string `json:"kernelRelease"`
	KernelSHA256  string `json:"kernelSHA256"`
	InitrdSHA256  string `json:"initrdSHA256"`
	GuestPort     int    `json:"guestPort"`
	BuiltAtUnix   int64  `json:"builtAtUnix"`
}

// Build downloads the pinned Alpine virt kernel and minirootfs, compiles the
// static guest agent, and writes kernel + gzip cpio initrd into OutDir.
func Build(opts Options) (Manifest, error) {
	if opts.Log == nil {
		opts.Log = io.Discard
	}
	pin, ok := Pins[opts.Arch]
	if !ok {
		return Manifest{}, fmt.Errorf("unsupported arch %q (want aarch64 or x86_64)", opts.Arch)
	}
	if opts.OutDir == "" || opts.CacheDir == "" || opts.RepoRoot == "" {
		return Manifest{}, fmt.Errorf("out, cache, and repo are required")
	}
	if err := os.MkdirAll(opts.OutDir, 0o755); err != nil {
		return Manifest{}, err
	}
	fmt.Fprintf(opts.Log, "loading Alpine %s minirootfs\n", AlpineVersion)
	rootfsTar, err := imageInput(opts.RepoRoot, pin.MinirootURL, filepath.Join(opts.CacheDir, filepath.Base(pin.MinirootURL)), pin.MinirootSHA256)
	if err != nil {
		return Manifest{}, err
	}
	fmt.Fprintf(opts.Log, "loading %s (%s)\n", KernelPackage, opts.Arch)
	apkPath, err := imageInput(opts.RepoRoot, pin.KernelURL, filepath.Join(opts.CacheDir, opts.Arch+"-"+filepath.Base(pin.KernelURL)), pin.KernelSHA256)
	if err != nil {
		return Manifest{}, err
	}

	apkBytes, err := os.ReadFile(apkPath)
	if err != nil {
		return Manifest{}, err
	}
	members, err := splitGzip(apkBytes)
	if err != nil {
		return Manifest{}, fmt.Errorf("apk: %w", err)
	}
	if len(members) < 2 {
		return Manifest{}, fmt.Errorf("apk: expected signature, control, and data; got %d gzip members", len(members))
	}
	dataTar := members[len(members)-1]

	kernelRaw, configText, depText, release, err := readKernelParts(dataTar)
	if err != nil {
		return Manifest{}, err
	}
	kernel, err := PrepareKernel(opts.Arch, kernelRaw)
	if err != nil {
		return Manifest{}, err
	}
	plan, err := planModules(depText, configText)
	if err != nil {
		return Manifest{}, err
	}
	fmt.Fprintf(opts.Log, "kernel %s (%d bytes), %d modules\n", release, len(kernel), len(plan.Paths))

	agent, err := buildAgent(opts.RepoRoot, pin.GoArch, opts.Log)
	if err != nil {
		return Manifest{}, err
	}

	work, err := os.MkdirTemp("", "dynocap-rootfs-")
	if err != nil {
		return Manifest{}, err
	}
	defer os.RemoveAll(work)
	root := filepath.Join(work, "root")
	if err := os.MkdirAll(root, 0o755); err != nil {
		return Manifest{}, err
	}
	fmt.Fprintf(opts.Log, "extracting minirootfs\n")
	if err := extractTarFile(rootfsTar, root, true); err != nil {
		return Manifest{}, err
	}
	if err := installModules(dataTar, release, plan, root); err != nil {
		return Manifest{}, err
	}
	if err := installGuest(root, agent, plan, release); err != nil {
		return Manifest{}, err
	}

	if err := writeFileAtomic(filepath.Join(opts.OutDir, "kernel"), kernel, 0o644); err != nil {
		return Manifest{}, err
	}
	if opts.RootDir != "" {
		if out, err := exec.Command("cp", "-a", root, opts.RootDir).CombinedOutput(); err != nil {
			return Manifest{}, fmt.Errorf("copy runtime root: %s: %w", out, err)
		}
	}
	initrdPath := filepath.Join(opts.OutDir, "initrd")
	fmt.Fprintf(opts.Log, "packing initrd\n")
	if err := pruneRoot(root); err != nil {
		return Manifest{}, err
	}
	if err := writeInitrd(root, initrdPath); err != nil {
		return Manifest{}, err
	}
	kernelSum, err := fileSHA(filepath.Join(opts.OutDir, "kernel"))
	if err != nil {
		return Manifest{}, err
	}
	initrdSum, err := fileSHA(initrdPath)
	if err != nil {
		return Manifest{}, err
	}
	manifest := Manifest{
		Arch:          opts.Arch,
		Alpine:        AlpineVersion,
		KernelPackage: KernelPackage,
		KernelRelease: release,
		KernelSHA256:  kernelSum,
		InitrdSHA256:  initrdSum,
		GuestPort:     5252,
		BuiltAtUnix:   time.Now().Unix(),
	}
	raw, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return Manifest{}, err
	}
	raw = append(raw, '\n')
	if err := writeFileAtomic(filepath.Join(opts.OutDir, "manifest.json"), raw, 0o644); err != nil {
		return Manifest{}, err
	}
	fmt.Fprintf(opts.Log, "image ready in %s\n", opts.OutDir)
	return manifest, nil
}

func readKernelParts(dataTar []byte) (kernel []byte, config, dep, release string, err error) {
	tr := tar.NewReader(bytes.NewReader(dataTar))
	var kernelB, configB, depB []byte
	var releaseName string
	for {
		hdr, e := tr.Next()
		if e == io.EOF {
			break
		}
		if e != nil {
			return nil, "", "", "", e
		}
		name := archiveMember(hdr.Name)
		if !archivepath.Local(name) || (hdr.Typeflag != tar.TypeReg && hdr.Typeflag != tar.TypeRegA) {
			continue
		}
		parts := strings.Split(name, "/")
		switch {
		case name == "boot/vmlinuz-virt":
			kernelB, err = io.ReadAll(tr)
		case strings.HasPrefix(name, "boot/config-") && strings.HasSuffix(name, "-virt"):
			configB, err = io.ReadAll(tr)
		case len(parts) == 4 && parts[0] == "lib" && parts[1] == "modules" && parts[3] == "modules.dep":
			if releaseName != "" {
				return nil, "", "", "", fmt.Errorf("duplicate modules.dep in kernel package")
			}
			depB, err = io.ReadAll(tr)
			releaseName = parts[2]
		default:
			continue
		}
		if err != nil {
			return nil, "", "", "", err
		}
	}
	if kernelB == nil || configB == nil || depB == nil {
		return nil, "", "", "", fmt.Errorf("apk is missing vmlinuz, config, or modules.dep")
	}
	return kernelB, string(configB), string(depB), releaseName, nil
}

func installModules(dataTar []byte, release string, plan modulePlan, root string) error {
	if !archivepath.Local(release) || strings.Contains(release, "/") {
		return fmt.Errorf("invalid kernel release %q", release)
	}
	want := map[string]string{}
	for _, rel := range plan.Paths {
		if !archivepath.Local(rel) || !strings.HasSuffix(rel, ".ko") {
			return fmt.Errorf("invalid kernel module path %q", rel)
		}
		// dep paths are stored without .gz; the apk may contain .ko.gz.
		want[rel] = rel
		want[rel+".gz"] = rel
	}
	if len(want) == 0 {
		return nil
	}
	destRoot, err := os.OpenRoot(root)
	if err != nil {
		return err
	}
	defer destRoot.Close()
	found := map[string]bool{}
	tr := tar.NewReader(bytes.NewReader(dataTar))
	prefix := path.Join("lib/modules", release) + "/"
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		name := archiveMember(hdr.Name)
		if !archivepath.Local(name) || !strings.HasPrefix(name, prefix) {
			continue
		}
		rel := strings.TrimPrefix(name, prefix)
		stored, ok := want[rel]
		if !ok {
			continue
		}
		if found[stored] || (hdr.Typeflag != tar.TypeReg && hdr.Typeflag != tar.TypeRegA) {
			return fmt.Errorf("invalid or duplicate kernel module %q", name)
		}
		payload, err := io.ReadAll(tr)
		if err != nil {
			return err
		}
		if len(payload) >= 2 && payload[0] == 0x1f && payload[1] == 0x8b {
			payload, err = gunzip(payload)
			if err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
		}
		dest := filepath.FromSlash(prefix + stored)
		if err := archivepath.CheckParents(destRoot, dest); err != nil {
			return err
		}
		if err := destRoot.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return err
		}
		if err := writeArchiveFile(destRoot, dest, bytes.NewReader(payload), 0o644); err != nil {
			return err
		}
		found[stored] = true
	}
	for _, rel := range plan.Paths {
		if !found[rel] {
			return fmt.Errorf("module %s not in kernel package", rel)
		}
	}
	return nil
}

func installGuest(root string, agent []byte, plan modulePlan, release string) error {
	destRoot, err := os.OpenRoot(root)
	if err != nil {
		return err
	}
	defer destRoot.Close()

	writeList := func(name string, rels []string) error {
		var lines []string
		for _, rel := range rels {
			lines = append(lines, path.Join("/lib/modules", release, rel))
		}
		body := strings.Join(lines, "\n")
		if body != "" {
			body += "\n"
		}
		return writeArchiveFile(destRoot, filepath.Join("etc", name), strings.NewReader(body), 0o644)
	}
	if err := destRoot.MkdirAll("etc", 0o755); err != nil {
		return err
	}
	vsock, net := plan.Vsock, plan.Net
	if vsock == nil && net == nil {
		vsock = plan.Paths
	}
	if err := writeList("dynocap-vsock-modules", vsock); err != nil {
		return err
	}
	if err := writeList("dynocap-storage-modules", plan.Storage); err != nil {
		return err
	}
	if err := writeList("dynocap-net-modules", net); err != nil {
		return err
	}
	if err := writeArchiveFile(destRoot, "init", bytes.NewReader(initScript), 0o755); err != nil {
		return err
	}
	binDir := filepath.Join("usr", "local", "bin")
	if err := destRoot.MkdirAll(binDir, 0o755); err != nil {
		return err
	}
	return writeArchiveFile(destRoot, filepath.Join(binDir, "dynocap-agent"), bytes.NewReader(agent), 0o755)
}

func extractTarFile(tarPath, dest string, compressed bool) error {
	f, err := os.Open(tarPath)
	if err != nil {
		return err
	}
	defer f.Close()
	var r io.Reader = f
	if compressed {
		gz, err := gzip.NewReader(f)
		if err != nil {
			return err
		}
		defer gz.Close()
		r = gz
	}
	destRoot, err := os.OpenRoot(dest)
	if err != nil {
		return err
	}
	defer destRoot.Close()
	tr := tar.NewReader(r)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return archivepath.LinksStayInside(dest)
		}
		if err != nil {
			return err
		}
		name := archiveMember(hdr.Name)
		if hdr.Typeflag == tar.TypeDir && (name == "." || hdr.Name == "./") {
			continue
		}
		if !archivepath.Local(name) {
			return fmt.Errorf("invalid tar path %q", hdr.Name)
		}
		switch hdr.Typeflag {
		case tar.TypeDir, tar.TypeReg, tar.TypeRegA, tar.TypeSymlink, tar.TypeLink:
			if err := extractTarEntry(destRoot, name, hdr, tr); err != nil {
				return fmt.Errorf("extract %q: %w", name, err)
			}
		}
		// Device nodes are created by devtmpfs at boot.
	}
}

func archiveMember(name string) string {
	return strings.TrimSuffix(strings.TrimPrefix(name, "./"), "/")
}

func extractTarEntry(root *os.Root, name string, hdr *tar.Header, contents io.Reader) error {
	target := filepath.FromSlash(name)
	if err := archivepath.CheckParents(root, target); err != nil {
		return err
	}
	if err := root.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	mode := os.FileMode(hdr.Mode) & 0o777
	switch hdr.Typeflag {
	case tar.TypeDir:
		if info, err := root.Lstat(target); err == nil && !info.IsDir() {
			return fmt.Errorf("directory collides with archive entry %q", name)
		} else if err != nil && !os.IsNotExist(err) {
			return err
		}
		return root.MkdirAll(target, mode|0o755)
	case tar.TypeReg, tar.TypeRegA:
		if mode == 0 {
			mode = 0o644
		}
		return writeArchiveFile(root, target, contents, mode)
	case tar.TypeSymlink:
		link, err := guestLinkTarget(name, hdr.Linkname)
		if err != nil {
			return err
		}
		if err := removeArchiveFile(root, target); err != nil {
			return err
		}
		return root.Symlink(link, target)
	case tar.TypeLink:
		return extractHardlink(root, target, archiveMember(hdr.Linkname))
	}
	return nil
}

func guestLinkTarget(name, link string) (string, error) {
	if link == "" || strings.ContainsAny(link, "\\\x00") {
		return "", fmt.Errorf("invalid symlink target %q", link)
	}
	if path.IsAbs(link) {
		// Alpine absolute links refer to the guest root. Keep that meaning on the host.
		rel := strings.TrimPrefix(path.Clean(link), "/")
		if rel == "" {
			rel = "."
		}
		return filepath.Rel(filepath.FromSlash(path.Dir(name)), filepath.FromSlash(rel))
	}
	if !filepath.IsLocal(filepath.FromSlash(path.Join(path.Dir(name), link))) {
		return "", fmt.Errorf("symlink target escapes image: %q", link)
	}
	return filepath.FromSlash(link), nil
}

func extractHardlink(root *os.Root, target, name string) error {
	if !archivepath.Local(name) {
		return fmt.Errorf("invalid hardlink source %q", name)
	}
	source := filepath.FromSlash(name)
	if source == target {
		return fmt.Errorf("hardlink refers to itself")
	}
	if err := archivepath.CheckParents(root, source); err != nil {
		return err
	}
	info, err := root.Lstat(source)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("hardlink source %q is not a regular file", name)
	}
	if err := removeArchiveFile(root, target); err != nil {
		return err
	}
	if err := root.Link(source, target); err == nil {
		return nil
	}
	file, err := root.Open(source)
	if err != nil {
		return err
	}
	defer file.Close()
	return writeArchiveFile(root, target, file, info.Mode().Perm())
}

func removeArchiveFile(root *os.Root, name string) error {
	info, err := root.Lstat(name)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	if info.IsDir() {
		return fmt.Errorf("archive entry collides with directory %q", name)
	}
	return root.Remove(name)
}

func writeArchiveFile(root *os.Root, name string, contents io.Reader, mode os.FileMode) error {
	if err := archivepath.CheckParents(root, name); err != nil {
		return err
	}
	if err := removeArchiveFile(root, name); err != nil {
		return err
	}
	f, err := root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, contents)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	return closeErr
}

func writeInitrd(root, dest string) error {
	tmp := dest + ".partial"
	f, err := os.Create(tmp)
	if err != nil {
		return err
	}
	gz := gzip.NewWriter(f)
	gz.Name = "initrd.cpio"
	err = WriteCPIO(root, gz)
	closeErr := gz.Close()
	fileErr := f.Close()
	if err != nil {
		os.Remove(tmp)
		return err
	}
	if closeErr != nil {
		os.Remove(tmp)
		return closeErr
	}
	if fileErr != nil {
		os.Remove(tmp)
		return fileErr
	}
	return os.Rename(tmp, dest)
}

func buildAgent(repo, goarch string, log io.Writer) ([]byte, error) {
	dir, err := os.MkdirTemp("", "dynocap-agent-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	out := filepath.Join(dir, "dynocap-agent")
	cmd := exec.Command("go", "build", "-trimpath", "-ldflags=-s -w", "-o", out, "./agent")
	cmd.Dir = filepath.Join(repo, "guest")
	cmd.Env = append(os.Environ(),
		"CGO_ENABLED=0",
		"GOOS=linux",
		"GOARCH="+goarch,
	)
	var stderr bytes.Buffer
	cmd.Stdout = log
	cmd.Stderr = &stderr
	fmt.Fprintf(log, "building guest agent GOOS=linux GOARCH=%s\n", goarch)
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("build agent: %w\n%s", err, stderr.String())
	}
	return os.ReadFile(out)
}

func writeFileAtomic(dest string, data []byte, mode os.FileMode) error {
	tmp := dest + ".partial"
	if err := os.WriteFile(tmp, data, mode); err != nil {
		return err
	}
	return os.Rename(tmp, dest)
}

func fileSHA(path string) (string, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return sha256Sum(b), nil
}
