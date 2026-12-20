package main

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path"
	"strings"

	"golang.org/x/sys/unix"
)

const editorLimit = 512 << 10

type editRequest struct {
	Op        string
	Path      string
	Target    string
	Data      []byte
	Create    bool
	Overwrite bool
}

type editReply map[string]any

func runEditor() {
	var request editRequest
	var result editReply
	err := json.NewDecoder(io.LimitReader(os.Stdin, 720<<10)).Decode(&request)
	if err == nil {
		result, err = request.apply()
	}
	if err != nil {
		reason := "denied"
		switch {
		case errors.Is(err, fs.ErrNotExist):
			reason = "missing"
		case errors.Is(err, fs.ErrExist):
			reason = "exists"
		case errors.Is(err, unix.EFBIG):
			reason = "large"
		case errors.Is(err, unix.ENOTEMPTY):
			reason = "nonempty"
		}
		result = editReply{"error": reason}
	}
	_ = json.NewEncoder(os.Stdout).Encode(result)
}

func editorName(name string) bool {
	switch strings.ToLower(name) {
	case ".git", ".vscode", ".vscode-insiders":
		return false
	}
	return fs.ValidPath(name) && name != "." && !strings.ContainsAny(name, "/\\") && strings.IndexFunc(name, func(c rune) bool { return c < 32 || c == 127 }) == -1
}

// Hold the parent directory open. Neither a replaced parent nor a leaf symlink
// may redirect a save. /workspace itself is a runtime symlink to /work/project.
func editParent(name string) (*os.File, string, error) {
	if name != "." {
		for _, component := range strings.Split(name, "/") {
			if !editorName(component) {
				return nil, "", fs.ErrPermission
			}
		}
	}
	root, err := unix.Open("/work/project", unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_RDONLY, 0)
	if err != nil {
		return nil, "", err
	}
	defer unix.Close(root)
	parent, err := unix.Openat2(root, path.Dir(name), &unix.OpenHow{
		Flags: unix.O_DIRECTORY | unix.O_RDONLY, Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV,
	})
	if err != nil {
		return nil, "", err
	}
	return os.NewFile(uintptr(parent), "parent"), path.Base(name), nil
}

func (r editRequest) apply() (editReply, error) {
	parent, name, err := editParent(r.Path)
	if err != nil {
		return nil, err
	}
	defer parent.Close()
	fd := int(parent.Fd())
	if name == "." && r.Op != "stat" && r.Op != "list" {
		return nil, fs.ErrPermission
	}
	var st unix.Stat_t
	err = unix.Fstatat(fd, name, &st, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, fs.ErrNotExist) {
		if r.Op == "mkdir" {
			return editReply{}, unix.Mkdirat(fd, name, 0755)
		}
		if r.Op == "write" && r.Create {
			return editReply{}, r.save(fd, name, 0644, false)
		}
	}
	if err != nil {
		return nil, err
	}
	kind := st.Mode & unix.S_IFMT
	directory := kind == unix.S_IFDIR
	if !directory && (kind != unix.S_IFREG || st.Nlink != 1) {
		return nil, fs.ErrPermission
	}
	switch r.Op {
	case "stat":
		return editReply{"directory": directory, "size": st.Size, "mtime": st.Mtim.Nano() / 1e6, "ctime": st.Ctim.Nano() / 1e6}, nil
	case "mkdir":
		return nil, fs.ErrExist
	case "delete":
		flags := 0
		if directory {
			flags = unix.AT_REMOVEDIR
		}
		return editReply{}, unix.Unlinkat(fd, name, flags)
	case "rename":
		dest, leaf, err := editParent(r.Target)
		if err != nil {
			return nil, err
		}
		defer dest.Close()
		if leaf == "." {
			return nil, fs.ErrPermission
		}
		flags := uint(unix.RENAME_NOREPLACE)
		if r.Overwrite {
			var existing unix.Stat_t
			err = unix.Fstatat(int(dest.Fd()), leaf, &existing, unix.AT_SYMLINK_NOFOLLOW)
			if err != nil && !errors.Is(err, fs.ErrNotExist) {
				return nil, err
			}
			if err == nil && (existing.Mode&unix.S_IFMT != unix.S_IFREG || existing.Nlink != 1) {
				return nil, fs.ErrPermission
			}
			flags = 0
		}
		return editReply{}, unix.Renameat2(fd, name, int(dest.Fd()), leaf, flags)
	case "write":
		if directory {
			return nil, fs.ErrPermission
		}
		if !r.Overwrite {
			return nil, fs.ErrExist
		}
		return editReply{}, r.save(fd, name, st.Mode&0777, true)
	case "list", "read":
		if directory != (r.Op == "list") {
			return nil, fs.ErrPermission
		}
		return readEntry(fd, name, directory)
	}
	return nil, fs.ErrPermission
}

func readEntry(fd int, name string, directory bool) (editReply, error) {
	child, err := unix.Openat2(fd, name, &unix.OpenHow{
		Flags: unix.O_RDONLY | unix.O_NONBLOCK | unix.O_NOCTTY, Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV,
	})
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(child), name)
	defer file.Close()
	var st unix.Stat_t
	if err = unix.Fstat(child, &st); err != nil {
		return nil, err
	}
	if !directory {
		if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink != 1 {
			return nil, fs.ErrPermission
		}
		data, err := io.ReadAll(io.LimitReader(file, editorLimit+1))
		if len(data) > editorLimit {
			return nil, unix.EFBIG
		}
		return editReply{"data": data}, err
	}
	entries, err := file.ReadDir(10001)
	if err != nil && err != io.EOF {
		return nil, err
	}
	if len(entries) > 10000 {
		return nil, unix.EFBIG
	}
	result := make([][2]any, 0, len(entries))
	for _, e := range entries {
		if editorName(e.Name()) && (e.IsDir() || e.Type().IsRegular()) {
			result = append(result, [2]any{e.Name(), e.IsDir()})
		}
	}
	return editReply{"entries": result}, nil
}

// Publish only complete files, preserving executable bits and honoring create-only.
func (r editRequest) save(fd int, name string, mode uint32, replace bool) error {
	if len(r.Data) > editorLimit {
		return unix.EFBIG
	}
	tmp := ".dynocap-save-" + rand.Text()
	child, err := unix.Openat(fd, tmp, unix.O_CREAT|unix.O_EXCL|unix.O_WRONLY|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	defer unix.Unlinkat(fd, tmp, 0)
	file := os.NewFile(uintptr(child), tmp)
	if _, err = file.Write(r.Data); err == nil {
		err = file.Chmod(os.FileMode(mode))
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	flags := uint(unix.RENAME_NOREPLACE)
	if replace {
		flags = 0
	}
	return unix.Renameat2(fd, tmp, fd, name, flags)
}
