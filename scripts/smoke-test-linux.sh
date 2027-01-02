#!/bin/bash
# Runs inside a freshly booted Linux image, the way My Compute Cloud starts a job: through the
# Tart guest agent, in a shell that reads no profile, and then /etc/mcc/job-env as the agent's
# entry command does. Fails if a job would not find its tools.
set -euo pipefail

[ -r /etc/mcc/job-env ] || { echo "no /etc/mcc/job-env"; exit 1; }
# shellcheck disable=SC1091
. /etc/mcc/job-env

fail=0
for tool in \
	git git-lfs gh jq yq curl wget zstd gpg 7zz aria2c openssl pkgconf ninja cmake make \
	node npm yarn python3 pip3 pipx ruby gem bundle go cargo rustc java mvn gradle ant \
	kotlin dotnet gcc g++ perl pwsh aws sam az bicep bazelisk vcpkg docker nix; do
	if ! command -v "$tool" >/dev/null; then
		echo "missing: $tool"
		fail=1
	fi
done

# Ubuntu's own tools must still be the ones a job gets.
for tool in cc gcc g++ ld ar make bash sh tar sed; do
	got=$(command -v "$tool" || true)
	[ "$got" = "/usr/bin/$tool" ] || { echo "$tool is $got, expected /usr/bin/$tool"; fail=1; }
done
[ "$(command -v python3)" = "$HOME/.python/bin/python3" ] || { echo "python3 is not the default environment"; fail=1; }
[ "$(command -v pip3)" = "$HOME/.python/bin/pip3" ] || { echo "pip3 does not belong to python3"; fail=1; }
# Builds find Ubuntu's development headers through Ubuntu's pkg-config, as on ubuntu-latest.
[ "$(command -v pkg-config)" = /usr/bin/pkg-config ] || { echo "pkg-config is not Ubuntu's"; fail=1; }
for lib in openssl zlib sqlite3 libcurl libffi yaml-0.1 libxml-2.0; do
	pkg-config --exists "$lib" || { echo "pkg-config does not find $lib"; fail=1; }
done

git --version
node --version
python3 --version
ruby --version
go version
java -version 2>&1 | head -1
dotnet --version
nix --version
nix --version | grep -q 'Determinate Nix' || { echo "Nix is not Determinate Nix"; fail=1; }

[ -x "${JAVA_HOME:-}/bin/java" ] || { echo "JAVA_HOME does not point at a JDK"; fail=1; }
[ -d "${DOTNET_ROOT:-}" ] || { echo "DOTNET_ROOT does not point at a directory"; fail=1; }
git ls-remote https://github.com/actions/checkout HEAD >/dev/null || { echo "git cannot reach github.com over HTTPS"; fail=1; }

# Docker works for the job's user without sudo, which container jobs and services need.
docker version --format '{{.Server.Version}}' || { echo "the job's user cannot use docker"; fail=1; }
(docker run --rm --quiet hello-world >/dev/null 2>&1 && docker rmi --force hello-world >/dev/null) || { echo "docker cannot run a container"; fail=1; }

# A process killed for memory ends alone; the runner and the guest agent stay (provision-linux.sh).
[ "$(systemctl show --property=DefaultOOMPolicy --value)" = continue ] || { echo "systemd stops a whole service when one process runs out of memory"; fail=1; }
if systemctl cat tart-guest-agent.service >/dev/null 2>&1; then
	for want in OOMPolicy=continue Restart=always; do
		systemctl show --property="${want%%=*}" tart-guest-agent.service | grep -qx "$want" || { echo "the guest agent's service does not have $want"; fail=1; }
	done
fi

# Nothing updates the system behind a job's back (provision-linux.sh).
for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service; do
	[ "$(systemctl is-enabled "$unit" 2>/dev/null)" = masked ] || { echo "$unit is not masked"; fail=1; }
	[ "$(systemctl is-active "$unit" 2>/dev/null)" = inactive ] || { echo "$unit is active"; fail=1; }
done

# Installing a package works and restarts no service. The process started here runs a file that is
# then deleted, which is what makes needrestart want to restart the service it belongs to: under
# Tart the guest agent's, which would end this check. apt runs in a unit of its own, since
# needrestart never restarts the service it was itself called from.
stale=$(mktemp -d)
cp /usr/bin/sleep "$stale/sleep"
"$stale/sleep" 300 &
stale_pid=$!
rm -rf "$stale"
agent_before=$(systemctl show --property=MainPID,ActiveEnterTimestampMonotonic tart-guest-agent.service)
echo "Installing a package; if the check ends here, that restarted the guest agent."
(sudo apt-get update -qq && sudo systemd-run --quiet --wait --pipe --setenv=DEBIAN_FRONTEND=noninteractive apt-get install -y hello && hello) >"/tmp/mcc-apt.log" 2>&1 || { echo "apt-get install does not work"; cat /tmp/mcc-apt.log; fail=1; }
[ "$(systemctl show --property=MainPID,ActiveEnterTimestampMonotonic tart-guest-agent.service)" = "$agent_before" ] || { echo "apt-get install restarted the guest agent"; fail=1; }
if systemctl cat tart-guest-agent.service >/dev/null 2>&1; then
	# Without this line needrestart did not look, and the check above shows nothing.
	grep -q 'tart-guest-agent' /tmp/mcc-apt.log || { echo "needrestart did not notice the outdated process"; cat /tmp/mcc-apt.log; fail=1; }
fi
kill "$stale_pid" 2>/dev/null || true
sudo apt-get purge -y -qq hello >/dev/null 2>&1 || true
sudo apt-get clean
sudo rm -rf /var/lib/apt/lists/* /tmp/mcc-apt.log

[ -z "${npm_config_cache:-}" ] || { echo "npm's cache is redirected although there is no host cache"; fail=1; }
(MCC_CACHE_DIR=$(mktemp -d) && . /etc/mcc/job-env && [ "$npm_config_cache" = "$MCC_CACHE_DIR/npm" ]) || { echo "/etc/mcc/job-env does not point npm at the host cache"; fail=1; }

scratch=$(mktemp -d)
trap 'pip3 uninstall --quiet --yes cowsay >/dev/null 2>&1; rm -rf "$scratch" ~/.npm-global ~/.npm ~/.gem ~/.cache/pip' EXIT
(cd "$scratch" && npm install -g --silent semver >/dev/null && semver 1.2.3 >/dev/null) || { echo "npm install -g does not work"; fail=1; }
(gem install --silent --no-document rake -v 13.2.1 >/dev/null && [ -x ~/.gem/bin/rake ]) || { echo "gem install does not work"; fail=1; }
(pip3 install --quiet --disable-pip-version-check cowsay >/dev/null && cowsay -t ok >/dev/null) || { echo "pip3 install does not work"; fail=1; }
printf 'int main(void) { return 0; }\n' > "$scratch/a.c"
(cc "$scratch/a.c" -o "$scratch/a" && "$scratch/a") || { echo "cc cannot build a program"; fail=1; }

[ -f /etc/mcc-image.json ] && cat /etc/mcc-image.json || { echo "no /etc/mcc-image.json"; fail=1; }
sudo -n true || { echo "sudo asks for a password"; fail=1; }

[ "$fail" = 0 ] && echo "The image looks right." || { echo "The image is not usable as it is."; exit 1; }
