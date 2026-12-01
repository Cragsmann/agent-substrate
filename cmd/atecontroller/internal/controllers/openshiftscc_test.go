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
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/yaml"
)

// workerSCCs maps each sandbox class's capability set to the
// SecurityContextConstraints an OpenShift administrator binds to the ateworker
// ServiceAccount for it. They are applied by hand before the install, outside
// the installer, so nothing at runtime notices when one falls behind its set.
//
// The two sets differ in both directions, which is why there are two SCCs
// rather than one union: see the header of the micro-VM file.
var workerSCCs = []struct {
	name         string
	path         string
	capsVar      string
	capabilities []corev1.Capability
}{
	{
		name:         "gvisor",
		path:         "openshift/scc/11-ateworker-gvisor-scc.yaml",
		capsVar:      "workerGvisorCapabilities",
		capabilities: workerGvisorCapabilities,
	},
	{
		name:         "microvm",
		path:         "openshift/scc/13-ateworker-microvm-scc.yaml",
		capsVar:      "workerMicroVMCapabilities",
		capabilities: workerMicroVMCapabilities,
	},
}

// TestOpenShiftSCCAllowsWorkerCapabilities guards the one coupling that has no
// compiler or cluster behind it until a pod is already being admitted: a
// capability added to a worker capability set but not to its SCC makes every
// worker pod of that class on OpenShift unschedulable, with the failure
// surfacing as a ReplicaSet FailedCreate event rather than anything the
// installer reports.
func TestOpenShiftSCCAllowsWorkerCapabilities(t *testing.T) {
	for _, tc := range workerSCCs {
		t.Run(tc.name, func(t *testing.T) {
			var scc struct {
				Kind                string   `json:"kind"`
				AllowedCapabilities []string `json:"allowedCapabilities"`
			}
			if err := yaml.Unmarshal(firstYAMLDoc(t, filepath.Join(repoRoot(t), tc.path)), &scc); err != nil {
				t.Fatalf("parsing %s: %v", tc.path, err)
			}
			if scc.Kind != "SecurityContextConstraints" {
				t.Fatalf("%s: first document is a %s, want SecurityContextConstraints", tc.path, scc.Kind)
			}

			want := make([]string, 0, len(tc.capabilities))
			for _, capability := range tc.capabilities {
				want = append(want, string(capability))
			}
			sort.Strings(want)
			got := append([]string(nil), scc.AllowedCapabilities...)
			sort.Strings(got)

			if diff := cmp.Diff(want, got); diff != "" {
				t.Errorf("%s allowedCapabilities do not match %s (-want +got):\n%s\n"+
					"Add the capability to the SCC with the reason it is needed, or drop it from the worker.",
					tc.path, tc.capsVar, diff)
			}
		})
	}
}

// TestOpenShiftWorkerSCCsAreDistinct checks the premise of having two SCCs: if
// the sets ever converge, one of them should be deleted rather than left to
// drift. A class admitted under the other class's SCC would be both over- and
// under-privileged, and only the under- half fails loudly.
func TestOpenShiftWorkerSCCsAreDistinct(t *testing.T) {
	gvisor := make(map[corev1.Capability]bool, len(workerGvisorCapabilities))
	for _, capability := range workerGvisorCapabilities {
		gvisor[capability] = true
	}
	for _, capability := range workerMicroVMCapabilities {
		if !gvisor[capability] {
			return
		}
	}
	if len(workerMicroVMCapabilities) == len(workerGvisorCapabilities) {
		t.Errorf("workerMicroVMCapabilities and workerGvisorCapabilities are now identical (%v); "+
			"collapse the two SCCs in openshift/scc/ into one rather than maintaining both",
			workerGvisorCapabilities)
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
