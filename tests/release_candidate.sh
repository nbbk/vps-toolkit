#!/usr/bin/env bash
set -euo pipefail

apt-get update
apt-get install -y curl ca-certificates openssl
VMT_VERSION="$PREVIOUS_TAG" bash /src/bootstrap.sh
[[ "$(nb version)" == "${PREVIOUS_TAG#v}" ]]

# Point only the stable metadata request at the candidate. All assets still
# come from GitHub and pass through the installed updater's signature checks.
shim="$(mktemp -d)"
trap 'rm -rf -- "$shim"' EXIT
cat >"$shim/curl" <<'EOF'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
  case "$arg" in
    https://api.github.com/repos/nbbk/vps-toolkit/releases/latest)
      arg="https://api.github.com/repos/nbbk/vps-toolkit/releases/tags/$RELEASE_TAG" ;;
  esac
  args+=("$arg")
done
exec /usr/bin/curl "${args[@]}"
EOF
chmod +x "$shim/curl"
export PATH="$shim:$PATH" VMT_ASSUME_YES=1 VMT_NO_LAUNCH=1
nb update stable
[[ "$(nb version)" == "${RELEASE_TAG#v}" ]]
for id in https-assistant relay-node landing-node; do
  grep -q "^${id}[[:space:]]" /opt/vps-toolkit/config/extensions.tsv
done
nb update rollback
[[ "$(nb version)" == "${PREVIOUS_TAG#v}" ]]
