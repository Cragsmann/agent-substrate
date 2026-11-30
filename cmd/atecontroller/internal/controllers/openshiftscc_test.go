// Copyright 2026 The Agent Substrate Authors
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package controllers

import (
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/google/go-cmp/cmp"
	"sigs.k8s.io/yaml"
)

// sccPath is the SecurityContextConstraints an OpenShift administrator binds
// to the ateworker ServiceAccount. It is applied by hand before the install,
// outside the installer, so nothing at runtime notices when it falls behind
// the capability set below.
const sccPath = "openshift/scc/11-ateworker-gvisor-scc.yaml"

// TestOpenShiftSCCAllowsWorkerCapabilities guards the one coupling that has no
// compiler or cluster behind it until a pod is already being admitted: a
// capability added to workerGvisorCapabilities but not to the SCC makes every
// gVisor worker pod on OpenShift unschedulable, with the failure surfacing as
// a ReplicaSet FailedCreate event rather than anything the installer reports.
func TestOpenShiftSCCAllowsWorkerCapabilities(t *testing.T) {
	var scc struct {
		Kind                string   `json:"kind"`
		AllowedCapabilities []string `json:"allowedCapabilities"`
	}
	if err := yaml.Unmarshal(firstYAMLDoc(t, filepath.Join(repoRoot(t), sccPath)), &scc); err != nil {
		t.Fatalf("parsing %s: %v", sccPath, err)
	}
	if scc.Kind != "SecurityContextConstraints" {
		t.Fatalf("%s: first document is a %s, want SecurityContextConstraints", sccPath, scc.Kind)
	}

	want := make([]string, 0, len(workerGvisorCapabilities))
	for _, capability := range workerGvisorCapabilities {
		want = append(want, string(capability))
	}
	sort.Strings(want)
	got := append([]string(nil), scc.AllowedCapabilities...)
	sort.Strings(got)

	if diff := cmp.Diff(want, got); diff != "" {
		t.Errorf("%s allowedCapabilities do not match workerGvisorCapabilities (-want +got):\n%s\n"+
			"Add the capability to the SCC with the reason it is needed, or drop it from the worker.", sccPath, diff)
	}
}

// firstYAMLDoc returns the first document of a multi-document YAML file. The
// SCC files carry their ClusterRole and RoleBinding in the same file.
func firstYAMLDoc(t *testing.T, path string) []byte {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("reading %s: %v", path, err)
	}
	doc, _, _ := strings.Cut(string(data), "\n---\n")
	return []byte(doc)
}

func repoRoot(t *testing.T) string {
	t.Helper()
	out, err := exec.Command("git", "rev-parse", "--show-toplevel").Output()
	if err != nil {
		t.Fatalf("git rev-parse --show-toplevel: %v", err)
	}
	return strings.TrimSpace(string(out))
}
