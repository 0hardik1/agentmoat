// Tests for the runsc version floor (runsc.go).
package preflight

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/0hardik1/agentmoat/internal/schema"
)

func TestRunscOlderThan(t *testing.T) {
	cases := []struct {
		a, b          string
		older, wantOK bool
	}{
		{a: "release-20260817.0", b: "20260831.0", older: true, wantOK: true},
		{a: "release-20260831.0", b: "20260831.0", older: false, wantOK: true},
		{a: "release-20260831.1", b: "20260831.0", older: false, wantOK: true},
		{a: "release-20260830.12", b: "20260831.0", older: true, wantOK: true},
		{a: "20261201.0", b: "20260831.0", older: false, wantOK: true},
		{a: "release-2026083.0", b: "20260831.0"},
		{a: "", b: "20260831.0"},
		{a: "0.0.0", b: "20260831.0"},
		{a: "release-20260914.0-rc1", b: "20260831.0"},
		// The OCI seccomp default (seccomp.go) turns on at 20261123.1.
		{a: "release-20261123.0", b: "20261123.1", older: true, wantOK: true},
		{a: "release-20261123.1", b: "20261123.1", older: false, wantOK: true},
		{a: "0.0.0-dev", b: "20261123.1"},
	}
	for _, tc := range cases {
		older, ok := RunscOlderThan(tc.a, tc.b)
		if older != tc.older || ok != tc.wantOK {
			t.Errorf("RunscOlderThan(%q, %q) = (%v, %v), want (%v, %v)", tc.a, tc.b, older, ok, tc.older, tc.wantOK)
		}
	}
}

func TestMinRunscIsADownloadTag(t *testing.T) {
	if !regexp.MustCompile(`^\d{8}\.\d+$`).MatchString(MinRunsc) {
		t.Fatalf("MinRunsc = %q, want yyyymmdd.N without the release- prefix", MinRunsc)
	}
}

func TestRunscFindings(t *testing.T) {
	probed := func(v string) *schema.ClusterFacts {
		return &schema.ClusterFacts{Runsc: &schema.RunscFacts{Version: v, Node: "ip-10-0-1-5"}}
	}
	cases := []struct {
		name     string
		facts    *schema.ClusterFacts
		wantID   string // "" means no finding
		wantSev  schema.Severity
		contains []string
	}{
		{name: "no probe", facts: &schema.ClusterFacts{}},
		{name: "empty version", facts: probed("")},
		{name: "at the floor", facts: probed("release-" + MinRunsc)},
		{name: "newer", facts: probed("release-20271231.0")},
		{name: "newer point release, same day", facts: probed("release-20261123.1")},
		{
			name: "previous pin", facts: probed("release-20261116.0"),
			wantID: FindingRunscBelowMinimum, wantSev: schema.SeverityWarn,
			contains: []string{"ip-10-0-1-5", "release-20261116.0", "release-" + MinRunsc, "fdinfo", "nosuid"},
		},
		{
			name: "development build", facts: probed("0.0.0"),
			wantID: FindingRunscVersionUnparsed, wantSev: schema.SeverityInfo,
			contains: []string{`"0.0.0"`, "ip-10-0-1-5"},
		},
		{
			// A report from before facts.Runsc existed carries the version
			// under the GPU facts only.
			name: "old report, GPU facts only",
			facts: &schema.ClusterFacts{GPU: &schema.GPUFacts{Nvproxy: &schema.NvproxyFacts{
				RunscVersion: "release-20261102.0", Node: "gpu-1",
			}}},
			wantID: FindingRunscBelowMinimum, wantSev: schema.SeverityWarn,
			contains: []string{"gpu-1", "release-20261102.0"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := runscFloorFindings(tc.facts)
			if tc.wantID == "" {
				if len(got) != 0 {
					t.Fatalf("got %v, want no finding", findingIDs(got))
				}
				return
			}
			if len(got) != 1 || got[0].ID != tc.wantID || got[0].Severity != tc.wantSev {
				t.Fatalf("got %+v, want one %s %s finding", got, tc.wantSev, tc.wantID)
			}
			if got[0].Remediation == "" {
				t.Errorf("finding %s has no remediation", got[0].ID)
			}
			for _, s := range tc.contains {
				if !strings.Contains(got[0].Message, s) {
					t.Errorf("message %q does not mention %q", got[0].Message, s)
				}
			}
		})
	}
}

// The floor never blocks apply: it is a warning on top of whatever else
// the preflight found.
func TestEvaluate_RunscBelowMinimumDoesNotBlock(t *testing.T) {
	facts := &schema.ClusterFacts{Runsc: &schema.RunscFacts{Version: "release-20261116.0", Node: "n1"}}
	got := Evaluate(facts)
	ids := joined(findingIDs(got))
	if !strings.Contains(ids, FindingRunscBelowMinimum) {
		t.Fatalf("Evaluate findings %q do not include %s", ids, FindingRunscBelowMinimum)
	}
	for _, f := range got {
		if f.ID == FindingRunscBelowMinimum && IsBlocking([]schema.PreflightFinding{f}) {
			t.Fatalf("%s blocks apply, want a warning", f.ID)
		}
	}
}

// TestPinnedReleaseMeetsMinRunsc ties the floor to the pin: the AMI and the
// kind node that agentmoat builds must pass agentmoat's own preflight. A
// bump of MinRunsc past the pin, or a pin rolled back below it, fails here.
func TestPinnedReleaseMeetsMinRunsc(t *testing.T) {
	root := filepath.Join("..", "..")
	pins := []struct {
		file string
		re   *regexp.Regexp
	}{
		{"packer/eks-gvisor-al2023.pkr.hcl", regexp.MustCompile(`(?m)^\s*default\s*=\s*"(\d{8}\.\d+)"`)},
		{"scripts/build-gvisor-node.sh", regexp.MustCompile(`(?m)^GVISOR_VERSION="\$\{GVISOR_VERSION:-(\d{8}\.\d+)\}"`)},
		{"kind/Dockerfile.gvisor-node", regexp.MustCompile(`(?m)^ARG GVISOR_VERSION=(\d{8}\.\d+)`)},
	}
	for _, p := range pins {
		b, err := os.ReadFile(filepath.Join(root, p.file)) // #nosec G304 -- a fixed list of repo files, not input.
		if err != nil {
			t.Fatalf("read %s: %v", p.file, err)
		}
		m := p.re.FindSubmatch(b)
		if m == nil {
			t.Fatalf("%s: no gVisor pin found", p.file)
		}
		pin := string(m[1])
		older, ok := RunscOlderThan(pin, MinRunsc)
		if !ok {
			t.Fatalf("%s: pin %q or MinRunsc %q does not parse", p.file, pin, MinRunsc)
		}
		if older {
			t.Errorf("%s pins gVisor %s, older than preflight.MinRunsc %s: the node agentmoat builds would fail its own preflight", p.file, pin, MinRunsc)
		}
	}
}
