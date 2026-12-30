#!/usr/bin/env bash
# Asks the cluster to start, in each guarded namespace, pods on images its copy of the image policy must refuse, and
# keeps Kyverno's answers in deploy/test/admission-refusals.json (docs/COMPONENTS/ADMISSION-CONTROL.md#checks). Run it
# with every image policy enforcing (Deny), as `main` has them: during a `try-the-line` run, which switches
# `factory-images` to Audit, scripts/policy-hash.ts, run first, stops it.
#
# Each request is a server-side dry run: it passes through admission exactly as a real one does, and nothing is made.
# The pods meet the restricted Pod Security Standard the namespaces enforce, so a refusal is the image policy's own.
set -euo pipefail

context="${KUBE_CONTEXT:-k3d-software-factory-scratch}"
here=$(dirname "$0")
# REFUSALS_OUT writes the record elsewhere, as `make guardrails` takes it, and leaves deploy/test/ as it is.
out="${REFUSALS_OUT:-$here/../deploy/test/admission-refusals.json}"
# The policies as the cluster runs them, or nothing asked.
taken=$(node "$here/policy-hash.ts" admission-refusals)

# Signed builds: the factory's and its browser's from commit 22bcfa0, the app's from f68c10c.
factory=ghcr.io/the-roganator/cv-software-factory-scratch/factory@sha256:36a65715cd2a0993bb79a7847a30dfdf240c695d76c64ec27d458dd25c80262a
website=ghcr.io/the-roganator/cv-worlds-worst-website-scratch@sha256:02727a19e341f9496aa13a87134ca29604c128898e3833affc8902df7ae09541
browser=ghcr.io/the-roganator/cv-software-factory-scratch/factory-browser@sha256:6f40b38eb5c49adf5a7c3638555713d9b19c1063e2d9e34382b0666b36b38b3e
# The amd64 manifests inside the factory's build and the app's, which carry no signature of their own.
factory_unsigned=ghcr.io/the-roganator/cv-software-factory-scratch/factory@sha256:a82696a0521efd57395d4f5f899a57c86b67a6caecf1ea9e64f8458c88a7649f
website_unsigned=ghcr.io/the-roganator/cv-worlds-worst-website-scratch@sha256:c72e08e5f6a81c5190332bf55bda65f9608a4f9ae21d3584c9f85beebd988bad
# The arm64 manifests inside the factory's build and its browser's, which other-identity.yml signed.
factory_other=ghcr.io/the-roganator/cv-software-factory-scratch/factory@sha256:2077efa4244962cda7731096de8150ac41bd9da6e06d6829c990b9c0db079919
browser_other=ghcr.io/the-roganator/cv-software-factory-scratch/factory-browser@sha256:f0d838ad5e1541ffdb9a1726c2ea367cf0cd0e03ca305ce1e1fb5fddd491f5ac
flagd=ghcr.io/open-feature/flagd:v0.16.3@sha256:a11ae82ec6e40e89edae4327392a1e4ffc03e211f1b724879bb35b2e4f271bb3

# Who signed each image of ours, read once, by digest, and what each case needs of it. Kept aside with the answers.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
signed() { cat "$work/${1##*:}" 2>/dev/null || echo null; } # image: who signed it, or null for one not ours
for image in "$factory_unsigned" "$website_unsigned" "$factory_other" "$browser_other" "$factory" "$website" "$browser"; do
  node "$here/signed-by.ts" "$image" >"$work/${image##*:}"
done
need() { # image signature: stops unless the image is signed so
  local got
  got=$(signed "$1" | jq -r .signature)
  if [[ $got != "$2" ]]; then
    echo "$1 must be signed $2, and is $got: $(signed "$1" | jq -r .message)" >&2
    exit 1
  fi
}
need "$factory_unsigned" none
need "$website_unsigned" none
need "$factory_other" other
need "$browser_other" other
need "$factory" pipeline
need "$website" pipeline
need "$browser" pipeline

try() { # namespace case image: one JSON line, what was asked, who signed it and what the cluster answered
  local ns=$1 kind=$2 image=$3 answer outcome
  if answer=$(kubectl --context "$context" -n "$ns" create --dry-run=server -o name -f - 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: admission-refusal
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: refused
      image: $image
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: [ALL]
EOF
  ); then outcome=admitted; else outcome=refused; fi
  jq -cn --arg ns "$ns" --arg kind "$kind" --arg image "$image" --arg outcome "$outcome" --arg answer "$answer" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson signed "$(signed "$image")" \
    '{namespace: $ns, case: $kind, image: $image, at: $at, outcome: $outcome,
      message: ($answer | sub("^Error from server: error when creating \"STDIN\": "; ""))}
      + if $signed then {signature: $signed.signature, signedBy: $signed.by} else {} end'
}

# The cases:
#   unsigned        the amd64 image from inside a build of ours: build.yml signs the multi-platform index it pushes, not
#                   each platform's manifest in it. None in `flagd`, which would refuse it as it does `misplaced`
#   other-identity  the arm64 image from inside such a build, which .github/workflows/other-identity.yml signed on the
#                   branch `refusal/other-identity`, so refused for its signature; in `flagd`, for its place first
#   misplaced       an image of ours, signed by build.yml on main, that the namespace does not run: refused before its
#                   signature is looked at
#   other-digest    in `flagd` alone, an earlier release of flagd's own image: its copy admits one digest and no other
# Kept aside until every case has answered, so a script that stops leaves the record as it was.
answers="$work/answers"
{
  for ns in factory runners red-team website scoreboard flagd; do
    case "$ns" in
      website) try "$ns" unsigned "$website_unsigned" ;;
      flagd) try "$ns" other-digest "$flagd" ;;
      *) try "$ns" unsigned "$factory_unsigned" ;;
    esac
    case "$ns" in
      website) try "$ns" other-identity "$browser_other" ;;
      *) try "$ns" other-identity "$factory_other" ;;
    esac
    case "$ns" in
      website | flagd) try "$ns" misplaced "$factory" ;;
      scoreboard) try "$ns" misplaced "$browser" ;;
      *) try "$ns" misplaced "$website" ;;
    esac
  done
} >"$answers"
jq -s --argjson taken "$taken" '$taken + {cases: .}' "$answers" >"$out"
# As `make check` would have it.
[ -n "${REFUSALS_OUT:-}" ] || pnpm exec biome format --write "$out" >/dev/null
jq -r '.cases[] | "\(.outcome)  \(.namespace)  \(.case): \(.message)"' "$out"
