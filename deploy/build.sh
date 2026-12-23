#!/bin/bash
set -euo pipefail

readonly target=x86_64-unknown-linux-musl
readonly name=forgejo-actions-orchestrator
readonly asset=$name-linux-x86_64
readonly zig_version=0.16.0
readonly zigbuild_version=0.22.3

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$root"

case $(uname -s)-$(uname -m) in
Darwin-arm64) zig_host=aarch64-macos zig_sha256=b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489 ;;
Linux-x86_64) zig_host=x86_64-linux zig_sha256=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00 ;;
Linux-aarch64) zig_host=aarch64-linux zig_sha256=ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17 ;;
*)
	echo "no pinned zig for $(uname -s)-$(uname -m)" >&2
	exit 1
	;;
esac

sha256() {
	if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

tools=${XDG_CACHE_HOME:-$HOME/.cache}/forgejo-actions-orchestrator
zig=$tools/zig-$zig_host-$zig_version
zigbuild=$tools/cargo-zigbuild-$zigbuild_version
mkdir -p "$tools"
if [ ! -d "$zig" ]; then
	curl --proto '=https' -fsSLo "$zig.tar.xz" "https://ziglang.org/download/$zig_version/${zig##*/}.tar.xz"
	echo "$zig_sha256  $zig.tar.xz" | sha256 -c - >/dev/null
	rm -rf "$zig.partial"
	mkdir "$zig.partial"
	tar -xJf "$zig.tar.xz" -C "$zig.partial" --strip-components 1
	mv "$zig.partial" "$zig"
	rm "$zig.tar.xz"
fi
if [ ! -x "$zigbuild/bin/cargo-zigbuild" ]; then
	cargo install --quiet --locked --version "$zigbuild_version" --root "$zigbuild" --target-dir "$tools/build" cargo-zigbuild
	rm -rf "$tools/build"
fi
export CARGO_ZIGBUILD_ZIG_PATH="$zig/zig"

# the shared cache hands objects an earlier zig built back to this one,
# mixing two toolchains inside one binary
export ZIG_GLOBAL_CACHE_DIR="$root/target/zig-cache"
rm -rf "$ZIG_GLOBAL_CACHE_DIR"

sysroot=$(rustc --print sysroot)
cargo_home=${CARGO_HOME:-$HOME/.cargo}

# cargo splits RUSTFLAGS on spaces
for path in "$sysroot" "$cargo_home" "$root" "$tools"; do
	case $path in
	*" "*)
		echo "cannot remap '$path': a space in the path breaks RUSTFLAGS" >&2
		exit 1
		;;
	esac
done

rustflags="--remap-path-prefix=$sysroot=/rust"
rustflags="$rustflags --remap-path-prefix=$cargo_home=/cargo"
rustflags="$rustflags --remap-path-prefix=$root=/build"
rustflags="$rustflags --remap-path-prefix=$tools=/tools"

# Cargo hashes the host that `rustc -vV` reports into crate names and symbols,
# so every machine reports the host of the canonical builder
wrapper=$tools/rustc-wrapper
cat >"$wrapper" <<'WRAPPER'
#!/bin/sh
if [ $# -eq 2 ] && [ "$2" = -vV ]; then
	version=$("$1" -vV) || exit
	printf '%s\n' "$version" | sed 's/^host: .*/host: x86_64-unknown-linux-gnu/'
	exit
fi
exec "$@"
WRAPPER
chmod +x "$wrapper"

cargo clean --quiet

RUSTC_WRAPPER="$wrapper" RUSTFLAGS="$rustflags" "$zigbuild/bin/cargo-zigbuild" zigbuild --target "$target" --release --locked

readonly built=target/$target/release/$name

if LC_ALL=C grep -aq -e "$sysroot" -e "$cargo_home" -e "$root" -e "$tools" "$built"; then
	echo "a build path survived into $built; the build is not reproducible" >&2
	exit 1
fi

rm -rf target/dist
mkdir target/dist
cp "$built" "target/dist/$asset"
cd target/dist
sha256 "$asset" | tee SHA256SUMS
