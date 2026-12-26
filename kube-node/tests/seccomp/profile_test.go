// SPDX-License-Identifier: Apache-2.0

// Package seccomp keeps the seccomp profile of the node image equal to the
// default profile of containerd plus the one call unshare. containerd builds its
// default in Go and ships no file, so this test is also the generator:
// go test -update rewrites the profile of the architecture it runs on.
package seccomp

import (
	"encoding/json"
	"flag"
	"os"
	"runtime"
	"slices"
	"testing"

	ctd "github.com/containerd/containerd/v2/contrib/seccomp"
	"github.com/opencontainers/runtime-spec/specs-go"
)

var update = flag.Bool("update", false, "rewrite the profile")

// A file profile is static: it cannot follow the capabilities of a pod. This is
// the default of a container that holds none of the capabilities that add calls.
func containerdDefault() *specs.LinuxSeccomp {
	return ctd.DefaultProfile(&specs.Spec{Process: &specs.Process{Capabilities: &specs.LinuxCapabilities{}}})
}

func TestProfileIsDefaultPlusUnshare(t *testing.T) {
	path := "../../ansible/roles/rke2_bake_common/files/default-unshare." + runtime.GOARCH + ".json"

	want := containerdDefault()
	for _, s := range want.Syscalls {
		if slices.Contains(s.Names, "unshare") {
			t.Fatal("the default of containerd now names unshare: review whether the profile is still needed")
		}
	}
	want.Syscalls = append(want.Syscalls, specs.LinuxSyscall{Names: []string{"unshare"}, Action: specs.ActAllow})

	wantJSON, err := json.MarshalIndent(want, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	wantJSON = append(wantJSON, '\n')

	if *update {
		if err := os.WriteFile(path, wantJSON, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(wantJSON) {
		t.Errorf("%s differs from the default of containerd plus unshare. Run: make update-seccomp", path)
	}
}
