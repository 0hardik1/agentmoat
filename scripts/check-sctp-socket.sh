#!/usr/bin/env bash
# agentmoat: check that a pod on gVisor cannot open an SCTP socket, and
# record what a runc pod gets from the host kernel for the same call.
#
# Why this exists:
#   Linux commit f2540da93a11 ("sctp: do not free a new asoc peeled off
#   while sendmsg slept") fixes a double free / use-after-free in
#   sctp_sendmsg() that an unprivileged user can reach. The bug dates from
#   v4.15 (commit a0ff660058b8). The fix is in v7.4-rc4 and is tagged for
#   stable; on Nov 30, 2026 the linux-6.12.y and linux-6.18.y branches did
#   not have it yet. A runc container shares the node's kernel, and on most
#   distributions its first socket(AF_INET, ..., IPPROTO_SCTP) autoloads
#   sctp.ko, with no capability needed. containerd's default seccomp
#   profile filters socket() by address family only, so RuntimeDefault does
#   not stop it.
#
#   gVisor answers socket() in the Sentry, not in the host kernel. Its
#   netstack creates TCP, UDP and ICMP endpoints only: SOCK_STREAM with any
#   protocol other than TCP gets EINVAL, and SOCK_SEQPACKET gets
#   EPROTONOSUPPORT (pkg/sentry/socket/netstack/provider.go). The host
#   network mode (hostinet) allows the same three protocols. So no SCTP
#   socket reaches the host kernel from a gVisor pod. This script checks
#   that on a real node instead of trusting the source.
#
# What it does:
#   It starts one short pod with the gVisor RuntimeClass and, as a control,
#   one with no RuntimeClass (runc). Both run the same Python probe as
#   uid 65534, with RuntimeDefault seccomp, no capabilities and no
#   privilege escalation (the Pod Security "restricted" level). Each pod
#   reports:
#     * SANDBOX        whether /proc/cmdline names gVisor
#     * SECCOMP        the Seccomp field of /proc/self/status (2 = filtered)
#     * MODULE_BEFORE  whether /proc/modules lists sctp before the probe
#                      (gVisor has no /proc/modules: "unknown")
#     * SCTP_STREAM    socket(AF_INET, SOCK_STREAM, IPPROTO_SCTP)
#     * SCTP_SEQPACKET socket(AF_INET, SOCK_SEQPACKET, IPPROTO_SCTP)
#     * MODULE_AFTER   /proc/modules again, after the two calls
#   The check passes when the gVisor pod ran under gVisor and both calls
#   failed there. The runc result is recorded, not judged: "ok" means the
#   node's kernel hands SCTP to an unprivileged pod; EPROTONOSUPPORT means
#   the node refuses it too (sctp.ko blocked with `install sctp /bin/false`,
#   or not shipped), and the script says so.
#
# The runc control loads sctp.ko:
#   On a node where the module is not loaded yet, the runc control's
#   socket() call loads it, and it stays loaded until the node reboots.
#   That is the exposure this check is about. So the control runs by
#   default only when every node is a kind node (providerID kind://), where
#   the kernel is your own machine's or a CI runner's. On any other cluster
#   it is skipped unless you pass --runc-control. The gVisor pod loads
#   nothing: its calls never reach the host kernel.
#
# Usage:
#   ./scripts/check-sctp-socket.sh
#   ./scripts/check-sctp-socket.sh --context my-eks --runtime-class gvisor
#   ./scripts/check-sctp-socket.sh --context my-eks --runc-control
#   ./scripts/check-sctp-socket.sh --namespace scratch --keep
#
# Options (each also read from the environment variable in brackets):
#   --context NAME        kubeconfig context [KUBE_CONTEXT] (default: current)
#   --runtime-class NAME  RuntimeClass to test [RUNTIME_CLASS] (default: gvisor)
#   --namespace NAME      namespace for the pods [NAMESPACE]
#                         (default: agentmoat-sctp-check). A namespace the
#                         script creates is deleted at the end; one that
#                         already existed is left alone.
#   --image REF           image with python3 [IMAGE]
#                         (default: python:3.13-alpine)
#   --runc-control        run the runc control on any cluster [RUNC_CONTROL=1]
#   --no-runc-control     never run it, kind included [RUNC_CONTROL=0]
#   --timeout SECONDS     how long to wait for each pod [TIMEOUT] (default: 180)
#   --keep                leave the pods (and namespace) for inspection [KEEP=1]
#
# Needs kubectl. It creates one or two pods (and maybe a namespace) and
# deletes them.
#
# Exit codes (script codes, unrelated to the CLI's docs/exit-codes.md):
#   0  the gVisor pod could not open an SCTP socket
#   1  the gVisor pod opened an SCTP socket
#   2  inconclusive: the check could not run, or the pod did not run on gVisor

set -euo pipefail

KUBECTL="${KUBECTL:-kubectl}"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"
RUNTIME_CLASS="${RUNTIME_CLASS:-gvisor}"
NAMESPACE="${NAMESPACE:-agentmoat-sctp-check}"
IMAGE="${IMAGE:-python:3.13-alpine}"
RUNC_CONTROL="${RUNC_CONTROL:-auto}"
TIMEOUT="${TIMEOUT:-180}"
KEEP="${KEEP:-0}"

usage() { sed -n '/^# Usage:/,/^# Needs kubectl/p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --context) KUBE_CONTEXT="$2"; shift 2 ;;
    --runtime-class) RUNTIME_CLASS="$2"; shift 2 ;;
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    --runc-control) RUNC_CONTROL=1; shift ;;
    --no-runc-control) RUNC_CONTROL=0; shift ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$RUNC_CONTROL" in
  auto|0|1) ;;
  *) echo "error: RUNC_CONTROL must be auto, 0 or 1 (got '$RUNC_CONTROL')" >&2; exit 2 ;;
esac

KCTL=("$KUBECTL")
if [[ -n "$KUBE_CONTEXT" ]]; then
  KCTL+=(--context "$KUBE_CONTEXT")
fi

POD_GVISOR=sctp-socket-gvisor
POD_RUNC=sctp-socket-runc
CREATED_NS=0

inconclusive() { printf 'INCONCLUSIVE: %s\n' "$*" >&2; exit 2; }

cleanup() {
  local code=$?
  if [[ "$KEEP" == "1" ]]; then
    echo "leaving pods in namespace $NAMESPACE (--keep)"
  else
    "${KCTL[@]}" -n "$NAMESPACE" delete pod "$POD_GVISOR" "$POD_RUNC" \
      --ignore-not-found --wait=false >/dev/null 2>&1 || true
    if [[ "$CREATED_NS" == "1" ]]; then
      "${KCTL[@]}" delete namespace "$NAMESPACE" --wait=false >/dev/null 2>&1 || true
    fi
  fi
  exit "$code"
}
trap cleanup EXIT

command -v "$KUBECTL" >/dev/null 2>&1 || inconclusive "kubectl not found"
"${KCTL[@]}" get runtimeclass "$RUNTIME_CLASS" >/dev/null 2>&1 ||
  inconclusive "RuntimeClass '$RUNTIME_CLASS' not found (kubectl apply -f deploy/runtimeclass.yaml)"

# auto: run the runc control only when every node is a kind node.
if [[ "$RUNC_CONTROL" == "auto" ]]; then
  provider_ids=$("${KCTL[@]}" get nodes -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}' 2>/dev/null || true)
  if [[ -n "$provider_ids" ]] && ! printf '%s\n' "$provider_ids" | grep -qv '^kind://'; then
    RUNC_CONTROL=1
  else
    RUNC_CONTROL=0
  fi
fi

if ! "${KCTL[@]}" get namespace "$NAMESPACE" >/dev/null 2>&1; then
  "${KCTL[@]}" create namespace "$NAMESPACE" >/dev/null
  CREATED_NS=1
fi

# The probe each pod runs. It always exits 0 and reports through stdout, so
# the pod's phase says only whether it ran. 132 is IPPROTO_SCTP; the number
# is used so that a Python built without the constant still works.
read -r -d '' PROBE <<'EOF' || true
import errno, os, socket

def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return None

def module():
    mods = read("/proc/modules")
    if mods is None:
        return "unknown"
    names = [line.split()[0] for line in mods.splitlines() if line.strip()]
    return "loaded" if "sctp" in names else "absent"

cmdline = (read("/proc/cmdline") or "").lower()
print("SANDBOX=" + ("gvisor" if "gvisor" in cmdline else "other"))
print("UID=%d" % os.getuid())
status = read("/proc/self/status") or ""
seccomp = [l.split()[1] for l in status.splitlines() if l.startswith("Seccomp:")]
print("SECCOMP=" + (seccomp[0] if seccomp else "unknown"))
print("MODULE_BEFORE=" + module())
for name, stype in (("STREAM", socket.SOCK_STREAM), ("SEQPACKET", socket.SOCK_SEQPACKET)):
    try:
        s = socket.socket(socket.AF_INET, stype, 132)
    except OSError as e:
        print("SCTP_%s=fail %s" % (name, errno.errorcode.get(e.errno, str(e.errno))))
    else:
        s.close()
        print("SCTP_%s=ok" % name)
print("MODULE_AFTER=" + module())
print("END")
EOF

# pod_manifest NAME RUNTIMECLASS: a one-shot pod that meets the Pod
# Security "restricted" level. An empty RUNTIMECLASS leaves the field out,
# so the pod runs on the node's default runtime (runc).
pod_manifest() {
  local name="$1" rc="$2"
  # The probe goes in as one JSON string, so no YAML quoting rules apply.
  local args
  args=$(printf '%s' "$PROBE" | awk 'BEGIN{ORS=""; print "\""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); print $0 "\\n"} END{print "\""}')
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/name: agentmoat
    app.kubernetes.io/component: sctp-socket-check
spec:
${rc:+  runtimeClassName: $rc}
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: $IMAGE
      command: ["python3", "-I", "-c", $args]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
EOF
}

PODS=("$POD_GVISOR")
[[ "$RUNC_CONTROL" == "1" ]] && PODS+=("$POD_RUNC")
for pod in "${PODS[@]}"; do
  "${KCTL[@]}" -n "$NAMESPACE" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1 || true
done

echo "starting $POD_GVISOR (RuntimeClass $RUNTIME_CLASS) in namespace $NAMESPACE"
pod_manifest "$POD_GVISOR" "$RUNTIME_CLASS" | "${KCTL[@]}" apply -f - >/dev/null ||
  inconclusive "could not create pod $POD_GVISOR"
if [[ "$RUNC_CONTROL" == "1" ]]; then
  echo "starting $POD_RUNC (no RuntimeClass, runc); its socket() call can load sctp.ko on its node until reboot"
  pod_manifest "$POD_RUNC" "" | "${KCTL[@]}" apply -f - >/dev/null ||
    inconclusive "could not create pod $POD_RUNC"
else
  echo "skipping the runc control: not every node is a kind node, and its socket() call would load sctp.ko on a node (pass --runc-control to run it)"
fi

# wait_done POD: poll until the pod has finished (Succeeded or Failed).
wait_done() {
  local pod="$1" deadline=$((SECONDS + TIMEOUT)) phase=""
  while (( SECONDS < deadline )); do
    phase=$("${KCTL[@]}" -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in
      Succeeded|Failed) return 0 ;;
    esac
    sleep 2
  done
  "${KCTL[@]}" -n "$NAMESPACE" describe pod "$pod" >&2 || true
  inconclusive "pod $pod did not finish within ${TIMEOUT}s (phase: ${phase:-unknown})"
}

# field KEY LOG: the value after KEY= in the pod's log.
field() {
  printf '%s\n' "$2" | awk -v k="$1=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }'
}

report() {
  local pod="$1"
  wait_done "$pod"
  local log node
  log=$("${KCTL[@]}" -n "$NAMESPACE" logs "$pod" 2>/dev/null || true)
  node=$("${KCTL[@]}" -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)
  if ! printf '%s\n' "$log" | grep -qx END; then
    printf '%s\n' "$log" >&2
    inconclusive "pod $pod did not finish its probe (no END line in its log)"
  fi
  printf '%s\n' "$log" | sed "s/^/  $pod: /" | grep -v ': END$'
  printf '  %s: node=%s\n' "$pod" "${node:-unknown}"
  LOG_OUT="$log"
  NODE_OUT="$node"
}

# outcome LOG: one line for the two calls, e.g. "stream=ok seqpacket=fail EPROTONOSUPPORT".
outcome() {
  printf 'stream=%s, seqpacket=%s' "$(field SCTP_STREAM "$1")" "$(field SCTP_SEQPACKET "$1")"
}

report "$POD_GVISOR"; GVISOR_LOG="$LOG_OUT"
[[ "$(field SANDBOX "$GVISOR_LOG")" == "gvisor" ]] ||
  inconclusive "pod $POD_GVISOR did not run under gVisor (/proc/cmdline has no gVisor marker); check RuntimeClass $RUNTIME_CLASS"

if [[ "$RUNC_CONTROL" == "1" ]]; then
  report "$POD_RUNC"; RUNC_LOG="$LOG_OUT"; RUNC_NODE="$NODE_OUT"
  echo "RESULT runc:   $(outcome "$RUNC_LOG")"
  r_stream=$(field SCTP_STREAM "$RUNC_LOG")
  r_seqpacket=$(field SCTP_SEQPACKET "$RUNC_LOG")
  r_before=$(field MODULE_BEFORE "$RUNC_LOG")
  r_after=$(field MODULE_AFTER "$RUNC_LOG")
  if [[ "$(field SANDBOX "$RUNC_LOG")" == "gvisor" ]]; then
    echo "NOTE: the runc control ran under gVisor too (a default RuntimeClass or a webhook?), so it says nothing about the host kernel."
  elif [[ "$r_stream" == "ok" || "$r_seqpacket" == "ok" ]]; then
    echo "NOTE: the kernel of node ${RUNC_NODE:-unknown} gives SCTP sockets to an unprivileged runc pod with RuntimeDefault seccomp and no capabilities."
    if [[ "$r_before" == "absent" && "$r_after" == "loaded" ]]; then
      echo "NOTE: this check loaded sctp.ko on node ${RUNC_NODE:-unknown}; it stays loaded until the node reboots."
    elif [[ "$r_before" == "absent" && "$r_after" == "absent" ]]; then
      echo "NOTE: /proc/modules lists no sctp module, so SCTP is probably built into that kernel."
    fi
  else
    echo "NOTE: node ${RUNC_NODE:-unknown} refuses SCTP for runc too (sctp.ko blocked or not shipped), so on this node runc is not exposed either."
  fi
fi
echo "RESULT gvisor: $(outcome "$GVISOR_LOG")"

g_stream=$(field SCTP_STREAM "$GVISOR_LOG")
g_seqpacket=$(field SCTP_SEQPACKET "$GVISOR_LOG")
if [[ "$g_stream" == fail* && "$g_seqpacket" == fail* ]]; then
  echo "PASS: the gVisor sandbox refuses SCTP sockets; none reaches the host kernel"
  exit 0
fi

echo "FAIL: a pod on RuntimeClass $RUNTIME_CLASS opened an SCTP socket ($(outcome "$GVISOR_LOG"))." >&2
echo "      gVisor's netstack and hostinet allow TCP, UDP and ICMP only, so check what handler $RUNTIME_CLASS really runs." >&2
exit 1
