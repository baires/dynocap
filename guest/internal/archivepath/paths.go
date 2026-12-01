// Package archivepath checks names and links in staged filesystem trees.
package archivepath

import (
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// Local checks a canonical slash-separated name before it reaches the filesystem.
func Local(name string) bool {
	return name != "." && path.Clean(name) == name && filepath.IsLocal(filepath.FromSlash(name)) &&
		!strings.ContainsAny(name, "\\\x00")
}

// CheckParents enforces the archive rule that only directories can be parents.
func CheckParents(root *os.Root, name string) error {
	for dir := filepath.Dir(name); dir != "."; dir = filepath.Dir(dir) {
		st, err := root.Lstat(dir)
		if err == nil && !st.IsDir() {
			return fmt.Errorf("unsafe archive parent %q", dir)
		}
		if err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}

// resolvesInside follows the link at name the way the kernel would, through
// any links among its components, and reports whether it stays under root.
// safeLink alone reads the text: s -> ../../../x and t -> s/../../.. both look
// inside, yet t resolves above root. A missing component ends link following;
// the rest of the path is lexical.
func resolvesInside(root, name string) bool {
	target, err := os.Readlink(filepath.Join(root, filepath.FromSlash(name)))
	if err != nil || path.IsAbs(target) {
		return false
	}
	var resolved []string
	if dir := path.Dir(name); dir != "." {
		resolved = strings.Split(dir, "/")
	}
	pending := strings.Split(target, "/")
	hops := 0
	for len(pending) > 0 {
		part := pending[0]
		pending = pending[1:]
		switch part {
		case "", ".":
			continue
		case "..":
			if len(resolved) == 0 {
				return false
			}
			resolved = resolved[:len(resolved)-1]
			continue
		}
		resolved = append(resolved, part)
		p := filepath.Join(root, filepath.FromSlash(strings.Join(resolved, "/")))
		st, err := os.Lstat(p)
		if err != nil || st.Mode()&os.ModeSymlink == 0 {
			continue
		}
		if hops++; hops > 40 {
			return false
		}
		next, err := os.Readlink(p)
		if err != nil || path.IsAbs(next) {
			return false
		}
		resolved = resolved[:len(resolved)-1]
		pending = append(strings.Split(next, "/"), pending...)
	}
	return true
}

// LinksStayInside checks every symlink under root after a whole tree exists,
// because a later entry can turn an earlier link's component into a link.
func LinksStayInside(root string) error {
	return filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.Type()&fs.ModeSymlink == 0 {
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		if !resolvesInside(root, filepath.ToSlash(rel)) {
			return fmt.Errorf("symlink %q resolves outside the tree", filepath.ToSlash(rel))
		}
		return nil
	})
}
