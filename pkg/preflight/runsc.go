// Package preflight: the runsc version floor.
//
// Some gVisor fixes have no runtime signal: nothing a pod or the Kubernetes
// API can see tells a patched node from an unpatched one. The only control
// is the runsc release on the node, so the preflight compares the release
// the probe read (facts.Runsc, filled by `agentmoat probe nvproxy`) against
// MinRunsc:
//
//	no probed runsc version                -> no finding (Collect cannot read it)
//	version not in release-yyyymmdd.N form -> info, runsc-version-unparsed
//	older than MinRunsc                    -> warn, runsc-below-minimum
//	MinRunsc or newer                      -> no finding
//
// The finding warns and does not block: the fixes behind the floor are
// hardening and an information leak, not an escape, and `apply` should not
// refuse to run on them. The probe reads one node, so a cluster whose
// gVisor nodes run different releases is judged by that node only; the
// message says which node it was.
package preflight

import (
	"fmt"
	"regexp"
	"strconv"

	"github.com/0hardik1/agentmoat/internal/schema"
)

// MinRunsc is the oldest gVisor release the preflight accepts without a
// warning, as a download tag (no "release-" prefix).
//
// 20261123.0 is the first release with both of these:
//
//   - /proc/[pid]/fdinfo requires ptrace read access, as on Linux. Before,
//     the Sentry checked only the mode bits, so a process in a sandbox could
//     read the file offsets, open flags and mount ids of a process of
//     another uid in the same sandbox (google/gvisor PR 17107).
//   - The Sentry's host chroot keeps nosuid, nodev and noexec on its root
//     mount. A read-only remount before pivot_root had cleared them, which
//     thinned the layer behind the Sentry (google/gvisor PR 17743).
//
// Raise this only for a fix that matters to agentmoat users, not on every
// pin bump: a newer floor warns on every node that has not been rebuilt.
// The pin (packer/, kind/, scripts/build-gvisor-node.sh) must never be
// older than this; TestPinnedReleaseMeetsMinRunsc enforces it.
const MinRunsc = "20261123.0"

// FindingRunscBelowMinimum (warn): the probed runsc is older than MinRunsc.
const FindingRunscBelowMinimum = "runsc-below-minimum"

// FindingRunscVersionUnparsed (info): the probed runsc printed a version
// that is not a release tag (a development build), so the floor cannot be
// checked.
const FindingRunscVersionUnparsed = "runsc-version-unparsed"

// runscFloorFindings applies the table in the file header.
func runscFloorFindings(f *schema.ClusterFacts) []schema.PreflightFinding {
	version := RunscVersion(f)
	if version == "" {
		return nil
	}
	node := ""
	if f.Runsc != nil && f.Runsc.Node != "" {
		node = " on node " + f.Runsc.Node
	} else if f.GPU != nil && f.GPU.Nvproxy != nil && f.GPU.Nvproxy.Node != "" {
		node = " on node " + f.GPU.Nvproxy.Node
	}
	older, ok := RunscOlderThan(version, MinRunsc)
	switch {
	case !ok:
		return []schema.PreflightFinding{{
			ID:       FindingRunscVersionUnparsed,
			Severity: schema.SeverityInfo,
			Message: fmt.Sprintf("runsc%s reports version %q, which is not a release-yyyymmdd.N tag, so it cannot be checked against the minimum release-%s",
				node, version, MinRunsc),
			Remediation: fmt.Sprintf("If this is a development build, confirm it includes the fixes in release-%s (docs/preflight.md lists them).", MinRunsc),
		}}
	case older:
		return []schema.PreflightFinding{{
			ID:       FindingRunscBelowMinimum,
			Severity: schema.SeverityWarn,
			Message: fmt.Sprintf("runsc%s is %s, older than the minimum release-%s. Older releases let a process in a sandbox read the /proc/[pid]/fdinfo of a process of another uid in the same sandbox, "+
				"and run the Sentry in a host chroot without nosuid, nodev and noexec. Neither shows at run time; only the installed release tells",
				node, version, MinRunsc),
			Remediation: fmt.Sprintf("Rebuild the gVisor node group on release-%s or newer (the agentmoat AMI in packer/ pins it), roll the nodes, then re-run 'agentmoat probe nvproxy --dry-run=false'. "+
				"The probe reads one node: check every gVisor node group.", MinRunsc),
		}}
	default:
		return nil
	}
}

// RunscVersion returns the probed runsc release string from facts, or "".
// Reports saved by a probe from before facts.Runsc existed carry the same
// value under the GPU facts only, so it falls back to that.
func RunscVersion(facts *schema.ClusterFacts) string {
	if facts == nil {
		return ""
	}
	if facts.Runsc != nil && facts.Runsc.Version != "" {
		return facts.Runsc.Version
	}
	if facts.GPU != nil && facts.GPU.Nvproxy != nil {
		return facts.GPU.Nvproxy.RunscVersion
	}
	return ""
}

// runscTagRe matches a gVisor release as `runsc --version` prints it
// ("release-20260914.0") or as the download URLs spell it ("20260914.0").
var runscTagRe = regexp.MustCompile(`^(?:release-)?(\d{8})\.(\d+)$`)

// RunscOlderThan reports whether release a is older than release b,
// comparing the date and then the point number. ok is false when either
// does not parse (a development build prints no release tag).
func RunscOlderThan(a, b string) (older, ok bool) {
	ad, an, okA := parseRunscTag(a)
	bd, bn, okB := parseRunscTag(b)
	if !okA || !okB {
		return false, false
	}
	if ad != bd {
		return ad < bd, true
	}
	return an < bn, true
}

func parseRunscTag(s string) (date, point int, ok bool) {
	m := runscTagRe.FindStringSubmatch(s)
	if m == nil {
		return 0, 0, false
	}
	date, errD := strconv.Atoi(m[1])
	point, errP := strconv.Atoi(m[2])
	return date, point, errD == nil && errP == nil
}
