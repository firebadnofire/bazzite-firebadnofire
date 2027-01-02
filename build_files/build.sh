#!/usr/bin/bash

set -Eeuo pipefail

: "${IMAGE_BUILD_DATE:?IMAGE_BUILD_DATE build argument is required}"
if [[ ! "${IMAGE_BUILD_DATE}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
    [[ "$(date --utc --date="${IMAGE_BUILD_DATE}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)" != "${IMAGE_BUILD_DATE}" ]]; then
    echo "error: IMAGE_BUILD_DATE must be a valid YYYY-MM-DDTHH:MM:SSZ timestamp" >&2
    exit 1
fi

readonly HYPRLAND_COPR="lionheartp/Hyprland"

desktop_packages=(
    blueman brightnessctl cliphist dolphin foot fuzzel grim network-manager-applet
    pavucontrol playerctl qt5-qtwayland qt6-qtwayland slurp
    SwayNotificationCenter waybar wl-clipboard xdg-desktop-portal
    xdg-desktop-portal-gtk xdg-user-dirs
)

admin_packages=(
    bat dmidecode fd-find gh git-lfs hwinfo iperf3 iotop lsscsi minicom
    mosh ncdu nmap-ncat pv ripgrep screen strace sysstat tree wget
    wireshark-cli
)

development_packages=(
    cmake gcc gcc-c++ make meson ninja-build pkgconf-pkg-config python3-pip
)

virtualization_packages=(
    libguestfs-tools libvirt libvirt-client libvirt-daemon-kvm
    qemu-kvm spice-gtk swtpm swtpm-tools virt-install virt-manager virt-viewer
    python3 python3-dbus
)

looking_glass_build_packages=(
    binutils-devel cmake dejavu-sans-mono-fonts fontconfig-devel
    libdecor-devel libglvnd-devel libsamplerate-devel libXcursor-devel
    libXi-devel libXinerama-devel libXpresent-devel libXrandr-devel
    libXScrnSaver-devel libxkbcommon-x11-devel make nettle-devel patch
    pipewire-devel pkgconf-pkg-config pulseaudio-libs-devel spice-protocol wayland-devel
    wayland-protocols-devel
)

# Enable the narrowly scoped, GPG-checked COPR only for the packages Bazzite
# needs, then disable it so installed systems do not receive unreviewed
# packages from it implicitly. Repository compatibility is validated by the
# transaction against the Fedora release inherited from Bazzite stable.
# Bazzite currently swaps Fedora's Xwayland for Terra's package. Terra omits
# the arch-qualified provide required by the Hyprland COPR, so swap back only
# while that incompatibility exists. Fail closed if Fedora's provider is not
# installed successfully.
if rpm -q terra-xorg-x11-server-Xwayland >/dev/null 2>&1 &&
        ! rpm -q --whatprovides 'xorg-x11-server-Xwayland(x86-64)' >/dev/null 2>&1; then
    dnf5 -y --refresh swap \
        terra-xorg-x11-server-Xwayland \
        xorg-x11-server-Xwayland
fi
rpm -q --whatprovides 'xorg-x11-server-Xwayland(x86-64)'

dnf5 -y copr enable "${HYPRLAND_COPR}"
dnf5 -y --refresh install \
    hypridle \
    hyprland \
    hyprland-guiutils \
    hyprlock \
    hyprpaper \
    hyprpolkitagent \
    xdg-desktop-portal-hyprland
dnf5 -y copr disable "${HYPRLAND_COPR}"

dnf5 -y --refresh install \
    "${desktop_packages[@]}" \
    "${admin_packages[@]}" \
    "${development_packages[@]}" \
    "${virtualization_packages[@]}" \
    "${looking_glass_build_packages[@]}"

# Keep repository-root include.txt as the single source of truth for optional
# base-image RPMs. This is a normal image-build transaction: resolver or install
# failures are fatal, and an empty manifest is a valid no-op.
install -D -m 0644 \
    /ctx/include.txt \
    /usr/share/bazzite-firebadnofire/include.txt
install -D -m 0755 \
    /ctx/include-packages.sh \
    /usr/libexec/bazzite-firebadnofire-include-packages
/usr/libexec/bazzite-firebadnofire-include-packages install \
    /usr/share/bazzite-firebadnofire/include.txt

# Build the reviewed stable Looking Glass source archive (which includes its
# submodules) after checking
# its pinned digest. Do not install the optional kvmfr kernel module: IVSHMEM,
# SELinux policy, PCI binding, and guest/host pairing are machine-specific.
readonly LOOKING_GLASS_VERSION="B7"
readonly LOOKING_GLASS_SHA256="09e506660ccc1b9691d06caa70179b52ffb4393299895cff3c2f0e74fcd69985"
readonly looking_glass_archive="/tmp/looking-glass-${LOOKING_GLASS_VERSION}.tar.gz"

curl --fail --location --silent --show-error \
    --output "${looking_glass_archive}" \
    https://looking-glass.io/artifact/stable/source
printf '%s  %s\n' "${LOOKING_GLASS_SHA256}" "${looking_glass_archive}" |
    sha256sum --check --strict
tar --extract --gzip --file "${looking_glass_archive}" --directory /tmp
patch --batch --forward --strip=1 \
    --directory="/tmp/looking-glass-${LOOKING_GLASS_VERSION}/repos/PureSpice" \
    < /ctx/looking-glass-b7-nettle4.patch
cmake \
    -S "/tmp/looking-glass-${LOOKING_GLASS_VERSION}/client" \
    -B "/tmp/looking-glass-${LOOKING_GLASS_VERSION}/client/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-Wno-error=maybe-uninitialized" \
    -DCMAKE_INSTALL_PREFIX=/usr \
    -DENABLE_BACKTRACE=OFF \
    -DENABLE_LIBDECOR=ON \
    -DOPTIMIZE_FOR_NATIVE=OFF
cmake --build "/tmp/looking-glass-${LOOKING_GLASS_VERSION}/client/build" \
    --parallel "$(nproc)"
cmake --install "/tmp/looking-glass-${LOOKING_GLASS_VERSION}/client/build"
install -D -m 0644 \
    "/tmp/looking-glass-${LOOKING_GLASS_VERSION}/LICENSE" \
    /usr/share/licenses/looking-glass-client/LICENSE

# Copy after package installation so intentional session and system defaults in
# the repository win over package defaults.
cp -avf /ctx/system_files/. /

# Customize the human-facing image name in the authoritative os-release file.
# Preserve ID, ID_LIKE, VARIANT_ID, and upstream release/support metadata so
# software continues to recognize the image as Bazzite/Fedora compatible.
sed -i \
    -e 's/^NAME=.*/NAME="firebadnofire-bazzite"/' \
    -e 's/^PRETTY_NAME=.*/PRETTY_NAME="firebadnofire-bazzite"/' \
    /usr/lib/os-release

# Keep the complete upstream os-release metadata while replacing any existing
# build-date field with the timestamp supplied by the CI invocation.
os_release_tmp="$(mktemp /usr/lib/os-release.XXXXXX)"
awk '!/^IMAGE_BUILD_DATE=/' /usr/lib/os-release > "${os_release_tmp}"
printf 'IMAGE_BUILD_DATE=%s\n' "${IMAGE_BUILD_DATE}" >> "${os_release_tmp}"
cat "${os_release_tmp}" > /usr/lib/os-release
rm -f "${os_release_tmp}"

chmod 0755 \
    /usr/libexec/bazzite-firebadnofire-verify-hyprland \
    /usr/libexec/bazzite-firebadnofire-rotate-wallpaper \
    /usr/libexec/bazzite-firebadnofire-screenshot \
    /usr/libexec/bazzite-firebadnofire-start-hyprland

# Package scriptlets may create deployment-time state while building the image.
# /boot and /run must be clean in a bootc container; persistent /var directory
# ownership is declared in the tmpfiles overlay copied above.
rm -rf \
    /boot/extlinux \
    /run/dnf \
    /run/gluster \
    /run/screen \
    /run/selinux-policy

# Current Fedora clients use the modular QEMU socket. Do not enable the
# conflicting monolithic service alongside Fedora's modular preset. No running
# host changes.
systemctl disable libvirtd.service libvirtd.socket libvirtd-ro.socket libvirtd-admin.socket
systemctl enable virtqemud.service virtqemud.socket \
    virtnetworkd.socket virtnodedevd.socket virtsecretd.socket virtstoraged.socket \
    virtlogd.socket virtlockd.socket virtproxyd.socket \
    podman.socket bazzite-firebadnofire-vfio-reconcile.timer

# Stable /etc adapter delegates to the immutable implementation. Never overwrite
# local hooks at runtime; bootc merges this single new default on deployment.
chmod 0755 /etc/libvirt/hooks/qemu.d/90-bazzite-firebadnofire-vfio \
    /usr/libexec/bazzite-firebadnofire-vfio-run /usr/bin/vfio-host-recover \
    /usr/bin/vfio-host-check
chmod 0644 \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-inhibit.service \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-reconcile.service \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-reconcile.timer \
    /usr/lib/tmpfiles.d/bazzite-firebadnofire.conf
/usr/libexec/bazzite-firebadnofire-vfio-run check-deployment
python3 -I -c 'import ast, dbus; from pathlib import Path; ast.parse(Path("/usr/libexec/bazzite-firebadnofire-vfio/v1/vfio.py").read_text())'
systemd-analyze verify \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-inhibit.service \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-reconcile.service \
    /usr/lib/systemd/system/bazzite-firebadnofire-vfio-reconcile.timer
# systemd-analyze creates a runtime-only unit-load sentinel; do not ship it.
rm -f /run/systemd/systemd-units-load
rmdir --ignore-fail-on-non-empty /run/systemd
# Record the version-sensitive lifecycle/deployment dependencies in build logs.
rpm -q libvirt-daemon libvirt-daemon-driver-qemu bootc systemd selinux-policy-targeted python3-dbus
matchpathcon /etc/libvirt/hooks/qemu.d/90-bazzite-firebadnofire-vfio
test -s /usr/share/licenses/bazzite-firebadnofire-vfio/COPYING
test -s /usr/share/licenses/bazzite-firebadnofire-vfio/NOTICE

# Fail the image build if the user-facing workstation contract is incomplete.
# Trace this bounded, non-secret assertion block so a missing path or changed
# upstream identity is reported as the exact failing contract, rather than only
# as an opaque Containerfile RUN failure.
set -x
rpm -q \
    dolphin \
    foot \
    hyprland \
    hyprland-guiutils \
    hypridle \
    hyprlock \
    hyprpaper \
    hyprpolkitagent \
    libvirt-daemon-kvm \
    plasma-login-manager \
    qemu-kvm \
    virt-manager \
    xdg-desktop-portal \
    xdg-desktop-portal-gtk \
    xdg-desktop-portal-hyprland \
    xdg-user-dirs
/usr/libexec/bazzite-firebadnofire-include-packages verify \
    /usr/share/bazzite-firebadnofire/include.txt
test -x /usr/libexec/bazzite-firebadnofire-start-hyprland
test -x /usr/libexec/bazzite-firebadnofire-verify-hyprland
test -x /usr/bin/foot
test -x /usr/bin/start-hyprland
test -x /usr/bin/hyprland-dialog
test -x /usr/libexec/bazzite-firebadnofire-screenshot
test -x /usr/libexec/bazzite-firebadnofire-rotate-wallpaper
test -x /usr/bin/looking-glass-client
test -x /usr/libexec/xdg-desktop-portal-hyprland
test -x /usr/libexec/xdg-desktop-portal-gtk
test -x /usr/libexec/xdg-desktop-portal
test -x /usr/libexec/hyprpolkitagent
test -x /usr/bin/xdg-user-dirs-update
test -x /usr/bin/dolphin
test -L /etc/os-release
test "$(readlink /etc/os-release)" = ../usr/lib/os-release
grep -Fqx 'NAME="firebadnofire-bazzite"' /etc/os-release
grep -Fqx 'PRETTY_NAME="firebadnofire-bazzite"' /etc/os-release
grep -Fqx 'ID=bazzite' /etc/os-release
grep -Fqx 'ID_LIKE="fedora"' /etc/os-release
test -f /usr/share/wayland-sessions/hyprland.desktop
test -f /usr/share/bazzite-firebadnofire/hyprland.lua
test -f /usr/share/bazzite-firebadnofire/hypridle.conf
test -f /usr/share/bazzite-firebadnofire/hyprlock.conf
test -f /usr/share/bazzite-firebadnofire/hyprpaper.conf
test -f /usr/share/bazzite-firebadnofire/waybar/config.jsonc
test -f /usr/lib/systemd/user/hyprland-session.target
test -f /usr/lib/systemd/user/graphical-session.target
test -f /usr/lib/systemd/user/xdg-desktop-portal.service
test -f /usr/lib/systemd/user/xdg-desktop-portal-hyprland.service
test -f /usr/lib/systemd/user/plasma-dolphin.service
test -f /usr/share/xdg-desktop-portal/hyprland-portals.conf
test -f /usr/share/xdg-desktop-portal/portals/hyprland.portal
test -f /usr/share/dbus-1/services/org.kde.dolphin.FileManager1.service
test -f /usr/lib/tmpfiles.d/bazzite-firebadnofire.conf
test -f /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf
grep -Fqx 'prefix = "pubcode.archuser.org/universalblue/bazzite-firebadnofire"' \
    /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf
grep -Fqx 'location = "ghcr.io/firebadnofire/bazzite-firebadnofire"' \
    /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf
grep -Fqx 'location = "pubcode.archuser.org/universalblue/bazzite-firebadnofire"' \
    /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf
grep -A4 -F "[[registry]]" \
    /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf | \
    grep -Fqx 'location = "pubcode.archuser.org/universalblue/bazzite-firebadnofire"'
grep -A4 -F "[[registry.mirror]]" \
    /etc/containers/registries.conf.d/20-bazzite-firebadnofire-mirror.conf | \
    grep -Fqx 'location = "ghcr.io/firebadnofire/bazzite-firebadnofire"'
grep -qx 'Exec=/usr/libexec/bazzite-firebadnofire-start-hyprland' \
    /usr/share/wayland-sessions/hyprland.desktop
grep -qx 'DesktopNames=Hyprland' \
    /usr/share/wayland-sessions/hyprland.desktop
grep -Fqx 'BindsTo=graphical-session.target' \
    /usr/lib/systemd/user/hyprland-session.target
grep -Fqx 'After=graphical-session-pre.target graphical-session.target' \
    /usr/lib/systemd/user/hyprland-session.target
if grep -Fq 'PropagatesStopTo=graphical-session.target' \
        /usr/lib/systemd/user/hyprland-session.target; then
    printf 'error: Hyprland target must not force-stop another graphical session\n' >&2
    exit 1
fi
grep -Fqx 'StopWhenUnneeded=yes' \
    /usr/lib/systemd/user/graphical-session.target
grep -Fqx 'Requisite=graphical-session.target' \
    /usr/lib/systemd/user/xdg-desktop-portal.service
grep -Fqx 'After=graphical-session.target' \
    /usr/lib/systemd/user/xdg-desktop-portal.service
grep -Fqx 'default=hyprland;gtk' \
    /usr/share/xdg-desktop-portal/hyprland-portals.conf
grep -Fqx 'org.freedesktop.impl.portal.FileChooser=gtk' \
    /usr/share/xdg-desktop-portal/hyprland-portals.conf
grep -Fq 'org.freedesktop.impl.portal.ScreenCast' \
    /usr/share/xdg-desktop-portal/portals/hyprland.portal
grep -Fqx 'Name=org.freedesktop.FileManager1' \
    /usr/share/dbus-1/services/org.kde.dolphin.FileManager1.service
grep -Fqx 'DOWNLOAD=Downloads' /etc/xdg/user-dirs.defaults
test "$(systemctl is-enabled virtqemud.service)" = "enabled"
test "$(systemctl is-enabled virtqemud.socket)" = "enabled"
test "$(systemctl is-enabled libvirtd.service)" = "disabled"
test "$(systemctl is-enabled podman.socket)" = "enabled"
test "$(systemctl is-enabled plasmalogin.service)" = "enabled"
test "$(readlink -f /etc/systemd/system/display-manager.service)" = \
    /usr/lib/systemd/system/plasmalogin.service

# Run after all RPM transactions and overlays so package updates cannot undo
# the solver-compatible URLs. Keep the packaged public keys in the image.
bash /ctx/fix-terra-mesa-keys.sh
python3 /ctx/validate-repo-keys.py

dnf5 clean all
# Fedora's libselinux tmpfiles rule creates the mcstransd socket directory.
# Drop the build-time copy after all package operations. The rule recreates it on boot.
rm -rf -- /run/setrans
set +x
