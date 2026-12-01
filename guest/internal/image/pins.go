package image

// AlpineVersion is the minirootfs release. The virt kernel package is the
// matching linux-virt build from the same stable branch. Both are fetched
// from dl-cdn.alpinelinux.org and checked against these SHA-256 pins.
const (
	AlpineVersion = "3.24.4"
	KernelPackage = "linux-virt-6.18.66-r0"
	AlpineBranch  = "v3.24"
)

// ArchPin is one guest architecture's kernel package and minirootfs.
type ArchPin struct {
	MinirootURL    string
	MinirootSHA256 string
	KernelURL      string
	KernelSHA256   string
	GoArch         string
}

// Pins is the only image this spike builds.
var Pins = map[string]ArchPin{
	"aarch64": {
		MinirootURL:    "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/aarch64/alpine-minirootfs-3.24.4-aarch64.tar.gz",
		MinirootSHA256: "4b14c18f7e90a063b61462ea1462a5732c154bf6adad594974fe6487cd98a8de",
		KernelURL:      "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/" + KernelPackage + ".apk",
		KernelSHA256:   "f611b27c9cc359419409febd3b7776bab726def96c5a881a41be214b546cc46e",
		GoArch:         "arm64",
	},
	"x86_64": {
		MinirootURL:    "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/x86_64/alpine-minirootfs-3.24.4-x86_64.tar.gz",
		MinirootSHA256: "cdaa38cb8de3537967ee5b6c9b6cd00cc962da2b018e6eea48696bb274923012",
		KernelURL:      "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/" + KernelPackage + ".apk",
		KernelSHA256:   "db0e5f5b808c54e45412ed54b198a3116af107f33f0790a710837e75336bfe41",
		GoArch:         "amd64",
	},
}
