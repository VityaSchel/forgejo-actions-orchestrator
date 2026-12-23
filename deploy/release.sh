#!/bin/bash
set -euo pipefail

readonly key=036F7D224297D873A4FCE9DA299E9A450132A28C
readonly forge=https://git.hloth.dev/hloth/forgejo-actions-orchestrator
readonly api=https://git.hloth.dev/api/v1/repos/hloth/forgejo-actions-orchestrator
readonly mirror=VityaSchel/forgejo-actions-orchestrator
readonly tag=${1:?usage: deploy/release.sh <tag>}

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
out=$root/releases/$tag

fail() {
	echo "$1" >&2
	exit 1
}

signature=$(git -C "$root" verify-tag --raw "refs/tags/$tag" 2>&1) || true
grep -q "^\[GNUPG:\] GOODSIG [0-9A-F]*${key: -16} " <<<"$signature" || fail "$tag has no good signature"
grep -q "^\[GNUPG:\] VALIDSIG $key " <<<"$signature" || fail "$tag is not signed with $key"
[ "$(git -C "$root" for-each-ref --format='%(tag)' "refs/tags/$tag")" = "$tag" ] || fail "the signed tag behind $tag has another name"
commit=$(git -C "$root" rev-parse "refs/tags/$tag^{commit}")
version=$(git -C "$root" show "$commit:Cargo.toml" | sed -n 's/^version = "\(.*\)"$/\1/p' | head -n 1)
[ "v$version" = "$tag" ] || fail "Cargo.toml is at $version, not $tag"

work=$(mktemp -d)
cleanup() {
	git -C "$root" worktree remove --force "$work/source" 2>/dev/null || true
	rm -rf "$work"
}
trap cleanup EXIT

hetzner_run=$(curl -fsS "$api/actions/runs?workflow_id=release.yml&status=success&head_sha=$commit" | jq -r '.workflow_runs[0] // empty')
[ -n "$hetzner_run" ] || fail "release.yml has no finished build of $commit"
hetzner_id=$(jq -r .id <<<"$hetzner_run")
hetzner_url=$(jq -r .html_url <<<"$hetzner_run")
artifact=$(curl -fsS "$api/actions/runs/$hetzner_id/artifacts" | jq -r '[.[] | select(.name == "SHA256SUMS")][0].archive_download_url // empty')
[ -n "$artifact" ] || fail "$hetzner_url offers no SHA256SUMS"
curl -fsSLo "$work/hetzner.zip" "$artifact"
unzip -p "$work/hetzner.zip" SHA256SUMS >"$work/hetzner"

github_id=$(gh run list --repo "$mirror" --workflow reproduce.yml --branch "$tag" --commit "$commit" --json databaseId,conclusion --jq '[.[] | select(.conclusion != "cancelled")][0].databaseId // empty')
[ -n "$github_id" ] || fail "GitHub hasn't built $tag"
gh run download "$github_id" --repo "$mirror" --name SHA256SUMS --dir "$work/github"

git -C "$root" worktree add --quiet --detach "$work/source" "$commit"
"$work/source/deploy/build.sh"
built=$work/source/target/dist

diff "$built/SHA256SUMS" "$work/hetzner" || fail "Hetzner built other files from $tag"
diff "$built/SHA256SUMS" "$work/github/SHA256SUMS" || fail "GitHub built other files from $tag"

rm -rf "$out"
mkdir -p "$out"
cp "$built"/forgejo-actions-orchestrator-* "$out/"
rust=$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$work/source/rust-toolchain.toml")
{
	cat "$built/SHA256SUMS"
	echo "built $commit with Rust $rust"
} >"$work/sums"
gpg --local-user "$key" --digest-algo SHA512 --clearsign --output "$out/SHA256SUMS.asc" "$work/sums"
cat >"$out/notes.md" <<NOTES
---

<details>
<summary>PGP signature</summary>

Signed with [hloth.dev/pgp](https://hloth.dev/pgp)

\`\`\`
$(cat "$out/SHA256SUMS.asc")
\`\`\`

</details>

> Builds were independently [reproduced]($forge/src/branch/main/CONTRIBUTING.md#releases) by: [Hetzner]($hetzner_url), [GitHub Actions](https://github.com/$mirror/actions/runs/$github_id) ([provenance attestation](https://github.com/$mirror/attestations)).
NOTES
echo "This machine, Hetzner and GitHub built the same $tag. Attach the binary and SHA256SUMS.asc from $out, and end the release notes with notes.md."
