package main

import (
	rt "dynocap.dev/guest/internal/runtime"
	"encoding/json"
	"fmt"
	"os"
)

func main() {
	if len(os.Args) < 3 || (os.Args[1] != "workspace" && len(os.Args) < 4) {
		fmt.Fprintln(os.Stderr, "mkruntime REPO HOME ARCH | workspace PATH | cache-alpine DIR ARCH [ARCHIVE]")
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "workspace":
		err = rt.Mkfs(os.Args[2], "", 8<<30)
	case "cache-alpine":
		var archive string
		if len(os.Args) > 4 {
			archive = os.Args[4]
		}
		err = rt.CacheAlpineInputs(os.Args[3], os.Args[2], archive)
	default:
		var m rt.Manifest
		requests := []rt.Request{{Name: "node", Version: "24"}}
		if len(os.Args) > 4 {
			err = json.Unmarshal([]byte(os.Args[4]), &requests)
		}
		if err == nil {
			m, err = rt.Build(os.Args[1], os.Args[2], os.Args[3], requests)
		}
		if err == nil {
			err = json.NewEncoder(os.Stdout).Encode(m)
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
