#!/bin/sh
set -eu
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C

fail() {
    printf '%s\n' "$2" >&2
    exit "$1"
}

action=${1:-}
uid=${2:-}
case "$action" in install|uninstall) ;; *) fail 21 "Invalid service action." ;; esac
case "$uid" in ''|0|*[!0-9]*) fail 21 "Invalid installing user." ;; esac
[ "$uid" -le 4294967294 ] 2>/dev/null || fail 21 "Invalid installing user."

stage=$(/bin/realpath "$(/usr/bin/dirname "$0")")
root=${PARROT_INSTALL_ROOT:-}
owner=0
if [ -n "$root" ]; then
    owner=$(/usr/bin/id -u)
    [ "$owner" != 0 ] && [ -d "$root" ] && [ "$(/bin/realpath "$root")" = "$root" ] ||
        fail 21 "Use a real, canonical fake-root directory as a regular user."
else
    [ "$(/usr/bin/id -u)" = 0 ] || fail 21 "Administrator permission is required."
    case "$stage" in /private/var/tmp/parrot-install.*) ;; *) fail 21 "The installer must run from its protected staging folder." ;; esac
fi

check_owner_and_mode() {
    [ ! -L "$1" ] && [ "$(/usr/bin/stat -f '%u' "$1")" = "$owner" ] &&
        [ "$((0$(/usr/bin/stat -f '%Lp' "$1") & 022))" -eq 0 ]
}

check_node() {
    check_owner_and_mode "$1" &&
        [ "$(/bin/ls -lde "$1" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" = 1 ]
}

check_dir() {
    [ -d "$1" ] && check_node "$1" || fail 21 "Unsafe installation folder: $1"
}

make_dir() {
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then
        /bin/mkdir -m "$2" "$1" 2>/dev/null || [ -d "$1" ]
    fi
    check_dir "$1"
}

check_dir "${root:-/}"
if [ -n "$root" ]; then
    make_dir "$root/Library" 755
    make_dir "$root/Library/Application Support" 755
    make_dir "$root/Library/LaunchDaemons" 755
    make_dir "$root/Library/Logs" 755
fi
check_dir "$root/Library"
check_dir "$root/Library/Application Support"
check_dir "$root/Library/LaunchDaemons"
check_dir "$root/Library/Logs"
if [ -z "$root" ]; then
    check_dir "$stage"
    [ "$(/usr/bin/stat -f '%Lp' "$stage")" = 700 ] || fail 21 "Unsafe installer staging permissions."
fi

support="$root/Library/Application Support/Parrot"
daemon_dir="$root/Library/LaunchDaemons"
plist="$daemon_dir/app.parrot.tunneld.plist"
logs="$root/Library/Logs/Parrot"
job=system/app.parrot.tunneld
run="$support/run"
socket_dir="$run/$uid"
state="$support/state"
current="$support/runtime"

service_command=/bin/launchctl
if [ -n "$root" ]; then service_command=${PARROT_TEST_SERVICE_COMMAND:-}; fi

job_info() {
    [ -n "$service_command" ] || return 1
    if "$service_command" print "$job" 2>/dev/null; then
        return 0
    else
        case $? in 3|113) return 1 ;; *) return 2 ;; esac
    fi
}

wait_for_stop() {
    stop_pid=$1
    stop_attempts=$2
    retry_print_errors=$3
    while :; do
        if job_info >/dev/null; then
            :
        elif [ "$?" != 1 ]; then
            [ "$retry_print_errors" = 1 ] || return 1
        elif [ -z "$stop_pid" ] || ! kill -0 "$stop_pid" 2>/dev/null; then
            return 0
        fi
        [ "$stop_attempts" -gt 0 ] || return 1
        stop_attempts=$((stop_attempts - 1))
        /bin/sleep 0.25
    done
}

stop_job() {
    if details=$(job_info); then
        if [ "${1:-}" = repair ]; then previous_job=1; fi
    else
        [ "$?" = 1 ]
        return
    fi
    pid=$(printf '%s\n' "$details" | /usr/bin/awk '$1 == "pid" && $2 == "=" && $3 ~ /^[1-9][0-9]*$/ { print $3; exit }')
    if [ "${1:-}" = repair ]; then previous_pid=$pid; fi
    if "$service_command" bootout "$job"; then
        if [ "${1:-}" = repair ]; then previous_bootout_accepted=1; fi
    else
        if job_info >/dev/null || [ "$?" != 1 ]; then return 1; fi
    fi
    # launchd can acknowledge bootout before unloading the job and reaping its process.
    wait_for_stop "$pid" 72 0
}

start_job() {
    if [ -n "$service_command" ]; then
        "$service_command" enable "$job" && "$service_command" bootstrap system "$plist"
    fi
}

restore_job() {
    can_verify_previous=1
    if [ "$previous_bootout_accepted" = 1 ]; then
        # A successful print can still describe the old job being unloaded.
        wait_for_stop "$previous_pid" 20 1 || return 1
        can_verify_previous=0
    fi
    restore_attempts=20
    while :; do
        if details=$(job_info); then
            if [ "$can_verify_previous" = 1 ] &&
                printf '%s\n' "$details" | /usr/bin/awk '$1 == "state" && $2 == "=" && $3 == "running" { running=1 } END { exit !running }'; then
                return 0
            fi
        elif [ "$?" = 1 ] && [ "$had_plist" = 1 ] && start_job; then
            can_verify_previous=1
        fi
        [ "$restore_attempts" -gt 0 ] || return 1
        restore_attempts=$((restore_attempts - 1))
        /bin/sleep 0.25
    done
}

make_dir "$support" 755
if [ -z "$root" ]; then /usr/sbin/chown root:wheel "$support"; fi
/bin/chmod 755 "$support"
lock="$support/.install.lock"
# Keep this root-only inode across Uninstall so every action locks the same file.
(set -C; : > "$lock") 2>/dev/null || :
[ -f "$lock" ] && check_node "$lock" && [ "$(/usr/bin/stat -f '%Lp:%l' "$lock")" = 600:1 ] ||
    fail 27 "Unsafe Parrot installer lock."
if [ -z "$root" ]; then /usr/sbin/chown root:wheel "$lock"; fi
exec 9<"$lock"
if ! /usr/bin/lockf -t 2 9; then fail 27 "Another Parrot service change is in progress."; fi

if [ -e "$plist" ] || [ -L "$plist" ]; then
    [ -f "$plist" ] && check_node "$plist" || fail 21 "Unsafe Parrot launch configuration."
fi
if [ -e "$logs" ] || [ -L "$logs" ]; then check_dir "$logs"; fi

if [ "$action" = uninstall ]; then
    stop_job || fail 26 "macOS could not confirm the connection service stopped."
    /bin/rm -f "$plist" && /bin/rm -rf "$logs" &&
        /usr/bin/find -P "$support" -mindepth 1 -maxdepth 1 ! -name .install.lock -exec /bin/rm -rf {} + ||
        fail 26 "macOS could not remove all connection service files."
    exit 0
fi

for file in tunnel_daemon.py requirements.lock; do
    [ -f "$stage/$file" ] || fail 20 "The app bundle is missing installer resources."
done

old_runtime=
if [ -L "$current" ]; then
    old_runtime=$(/usr/bin/readlink "$current")
    case "$old_runtime" in runtime.??????) ;; *) fail 21 "Unsafe runtime link." ;; esac
    case "$old_runtime" in */*) fail 21 "Unsafe runtime link." ;; esac
elif [ -e "$current" ]; then
    fail 21 "Unexpected item at the Parrot runtime path."
fi
make_dir "$run" 755
if [ ! -e "$socket_dir" ] && [ ! -L "$socket_dir" ]; then /bin/mkdir -m 700 "$socket_dir"; fi
[ -d "$socket_dir" ] && check_owner_and_mode "$socket_dir" || fail 21 "Unsafe socket folder."
account=$(/usr/bin/id -un "$uid") || fail 21 "The installing user no longer exists."
make_dir "$state" 700
make_dir "$logs" 750
if [ -z "$root" ]; then /usr/sbin/chown root:wheel "$run" "$socket_dir" "$state" "$logs"; fi
/bin/chmod 755 "$run"
/bin/chmod 700 "$socket_dir"
printf 'user:%s allow search\n' "$account" | /bin/chmod -E "$socket_dir" ||
    fail 21 "Could not grant the installing user access to the connection service."
/bin/chmod 700 "$state"
/bin/chmod 750 "$logs"

# Build a new generation completely before interrupting the running service. Its
# absolute path never moves, so the venv keeps its original base and script paths.
runtime=
new_plist=
replacing=0
previous_job=0
previous_pid=
previous_bootout_accepted=0
had_plist=0
finished=0
old_plist="$stage/previous.plist"
next_link="$support/.runtime-next"
rollback() {
    if [ "$replacing" = 1 ]; then
        stop_job || return 1
        if [ "$(/usr/bin/readlink "$current" 2>/dev/null || :)" = "${runtime##*/}" ]; then
            if [ -n "$old_runtime" ]; then
                /bin/ln -s "$old_runtime" "$next_link" && /bin/mv -fh "$next_link" "$current" || return 1
            else
                /bin/rm -f "$current" || return 1
            fi
        fi
        if [ "$had_plist" = 1 ]; then
            /bin/mv -f "$old_plist" "$plist" || return 1
        else
            /bin/rm -f "$plist" || return 1
        fi
    fi
    if [ "$previous_job" = 1 ]; then
        restore_job
    fi
}

cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    if [ "$finished" = 0 ]; then
        if rollback; then
            [ -z "$runtime" ] || /bin/rm -rf "$runtime"
        else
            printf '%s\n' "macOS could not restore the previous connection service." >&2
            status=28
        fi
    fi
    [ -z "$new_plist" ] || /bin/rm -f "$new_plist"
    /bin/rm -f "$next_link" "$old_plist"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 25' HUP INT TERM
runtime=$(/usr/bin/mktemp -d "$support/runtime.XXXXXX")
base="$runtime/python"
python="$runtime/venv/bin/python3.14"
/usr/bin/install -m 0644 "$stage/tunnel_daemon.py" "$runtime/tunnel_daemon.py"
/usr/bin/install -m 0644 "$stage/requirements.lock" "$runtime/requirements.lock"

secure_tree() {
    # Don't follow archive/venv symlinks when changing mode or owner.
    /usr/sbin/chown -Rh root:wheel "$runtime" &&
        /bin/chmod -RN "$runtime" &&
        /bin/chmod -R a+rX,go-w,u-s,g-s "$runtime" ||
        fail 23 "Could not protect the installed Python files."
}

verify_tree() {
    unsafe=$(/usr/bin/find -P "$runtime" \( ! -user root -o ! -group wheel -o \
        \( ! -type l \( -perm -020 -o -perm -002 -o \( ! -type d ! -type f \) \) \) \) -print)
    [ -z "$unsafe" ] || fail 23 "Python contains files with unsafe ownership or permissions."
    /usr/bin/find -P "$runtime" -type l -print | while IFS= read -r link; do
        target=$(/bin/realpath "$link") || fail 23 "Python contains an invalid symbolic link."
        case "$target" in "$runtime"/*) ;; *) fail 23 "Python contains a symbolic link outside its runtime." ;; esac
    done || fail 23 "Could not verify Python links."
}

if [ -n "$root" ]; then
    # The fake root exercises the real filesystem and plist transactions without
    # downloading Python/packages or executing a placeholder interpreter.
    umask 022
    /bin/mkdir -p "$base/bin" "$base/lib/python3.14" "$runtime/venv/bin" \
        "$runtime/venv/lib/python3.14/site-packages"
    /usr/bin/install -m 0755 /usr/bin/false "$base/bin/python3.14"
    /usr/bin/install -m 0755 /usr/bin/false "$python"
else
    # Select the host architecture, including when Parrot itself runs under Rosetta.
    if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || :)" = 1 ]; then
        arch=aarch64
        sha=ade4bddbbe48904b26c1ac6fd2f54e68e6a33c90ff8dc3f2d45e441a8a950937
    else
        arch=x86_64
        sha=a64526ad7a225fc47b48b299f537f9abccbc615709c6fa4eb0c4d97d4543af03
    fi
    url="https://github.com/astral-sh/python-build-standalone/releases/download/20261201/cpython-3.14.10%2B20261201-${arch}-apple-darwin-install_only.tar.gz"
    /bin/mkdir -m 700 "$stage/home" "$stage/tmp"
    export HOME="$stage/home" TMPDIR="$stage/tmp" PIP_CONFIG_FILE=/dev/null
    /usr/bin/curl -q --fail --silent --show-error --location --proto '=https' \
        --proto-redir '=https' --connect-timeout 15 --max-time 240 \
        --output "$stage/python.tar.gz" "$url" || fail 22 "Could not download the pinned Python runtime."
    printf '%s  %s\n' "$sha" "$stage/python.tar.gz" | /usr/bin/shasum -a 256 -c - >/dev/null ||
        fail 23 "The downloaded Python runtime failed its SHA-256 check."
    umask 022
    /usr/bin/tar -xzf "$stage/python.tar.gz" --no-same-owner -C "$runtime" ||
        fail 23 "Could not unpack the pinned Python runtime."
    secure_tree
    verify_tree
    [ -f "$base/bin/python3.14" ] && [ -x "$base/bin/python3.14" ] &&
        [ -d "$base/lib/python3.14" ] || fail 23 "The pinned Python was missing files."
    "$base/bin/python3.14" -I -B -S -c 'import sys; assert sys.version_info[:3] == (3, 14, 10)' ||
        fail 23 "The pinned Python failed its version check."
    "$base/bin/python3.14" -I -B -m venv --copies --without-pip "$runtime/venv" ||
        fail 23 "Could not create the isolated Python environment."
    # A copied macOS executable can use a loader path relative to venv/bin.
    # Expose only the pinned base's libraries at that path.
    for library in "$base"/lib/*.dylib; do
        if [ -f "$library" ]; then
            /bin/ln -s "../../python/lib/${library##*/}" "$runtime/venv/lib/${library##*/}"
        fi
    done
    verify_tree
    "$python" -I -B -S "$runtime/tunnel_daemon.py" --check-paths ||
        fail 23 "The isolated Python environment has unexpected import paths."
    "$python" -I -B -m ensurepip --default-pip ||
        fail 23 "Could not start the Python package installer."
    "$python" -I -B -m pip --isolated --disable-pip-version-check install --no-cache-dir \
        --no-input --retries 2 --timeout 20 --index-url https://pypi.org/simple \
        --require-hashes --no-deps --only-binary=:all: -r "$runtime/requirements.lock" ||
        fail 24 "Could not install the verified iPhone connection packages."
    secure_tree
    verify_tree
    [ ! -L "$python" ] && [ -x "$python" ] || fail 23 "The Python environment did not create an interpreter copy."
    [ -z "$(/usr/bin/find -P "$runtime/venv/lib/python3.14/site-packages" -maxdepth 1 -name '*.pth' -print)" ] ||
        fail 23 "Unexpected automatic import configuration in the installed packages."
    "$python" -I -B -m pip --isolated --disable-pip-version-check check ||
        fail 24 "The installed packages have incompatible dependencies."
    "$python" -I -B "$runtime/tunnel_daemon.py" --check ||
        fail 23 "The installed Python environment could not load the connection service."
fi
/bin/chmod 755 "$runtime"

xml_path() { printf '%s' "$1" | /usr/bin/sed 's/\&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
new_plist=$(/usr/bin/mktemp "$daemon_dir/.parrot.XXXXXX")
cat > "$new_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>app.parrot.tunneld</string>
    <key>ProgramArguments</key>
    <array>
        <string>$(xml_path "$python")</string>
        <string>-I</string><string>-B</string>
        <string>$(xml_path "$runtime/tunnel_daemon.py")</string>
        <string>$(xml_path "$socket_dir/tunnels.sock")</string>
        <string>$(xml_path "$logs/tunneld.log")</string>
        <string>$uid</string>
    </array>
    <key>UserName</key><string>root</string>
    <key>GroupName</key><string>wheel</string>
    <key>WorkingDirectory</key><string>$(xml_path "$runtime")</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key><string>$(xml_path "$state")</string>
        <key>XDG_DATA_HOME</key><string>$(xml_path "$state")</string>
    </dict>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>ExitTimeOut</key><integer>15</integer>
    <key>Umask</key><integer>63</integer>
</dict>
</plist>
PLIST
/usr/bin/plutil -lint "$new_plist" >/dev/null || fail 23 "Could not create the launch configuration."
/bin/chmod 644 "$new_plist"
if [ -z "$root" ]; then /usr/sbin/chown root:wheel "$new_plist"; fi
if [ -f "$plist" ]; then
    /bin/cp -p "$plist" "$old_plist"
    had_plist=1
fi
/bin/rm -f "$next_link"
/bin/ln -s "${runtime##*/}" "$next_link"
stop_job repair || fail 25 "macOS could not confirm the previous connection service stopped."
replacing=1
/bin/mv -f "$new_plist" "$plist" && start_job || fail 25 "macOS could not start the connection service."
/bin/mv -fh "$next_link" "$current" || fail 25 "Could not switch to the new Python runtime."
finished=1

# Remove old or interrupted generations after the new launch and runtime link succeed.
for previous in "$support"/runtime.??????; do
    [ "$previous" = "$runtime" ] || /bin/rm -rf "$previous"
done
/usr/bin/find -P "$run" -mindepth 1 -maxdepth 1 ! -name "$uid" -exec /bin/rm -rf {} +
