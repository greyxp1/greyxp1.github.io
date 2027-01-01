#!/usr/bin/env bash
set -euo pipefail
umask 022
export NIX_CONFIG='extra-experimental-features = nix-command flakes'

REPO="${NIXCONF_REPO:-https://github.com/greyxp1/nixconf.git}"
HOST=${1:-}
if [[ -z $HOST ]]; then
  PS3="Select a host: "
  select HOST in desktop generic server; do
    [[ -n $HOST ]] && break
  done < /dev/tty
fi
case "$HOST" in
  desktop|generic|server) ;;
  *) echo "Unknown host: $HOST" >&2; exit 1 ;;
esac
if [[ ! -d /sys/firmware/efi/efivars ]]; then
  echo "UEFI required for $HOST" >&2
  exit 1
fi

# Exclude loop devices and the ISO boot disk.
ISO_DISK=$(findmnt -nro SOURCE /iso 2>/dev/null | xargs -r lsblk -snro NAME,TYPE 2>/dev/null | awk '$2 == "disk" { print $1 }' || true)
mapfile -t DISKS < <(lsblk -dn -o NAME,TYPE -e 7 | awk -v iso="$ISO_DISK" '$2 == "disk" && $1 != iso { print $1 }')
[[ ${#DISKS[@]} -gt 0 ]] || { echo "No disks found"; exit 1; }

if [[ ${#DISKS[@]} -eq 1 ]]; then
  DEV="/dev/${DISKS[0]}"
  echo "==> Disk: $DEV $(lsblk -dno SIZE,MODEL "$DEV")"
else
  echo "Select a disk to install on:"
  for i in "${!DISKS[@]}"; do
    printf "  [%d] /dev/%s  %s\n" "$i" "${DISKS[$i]}" \
      "$(lsblk -dno SIZE,MODEL "/dev/${DISKS[$i]}")"
  done
  read -rp "Choice (WILL BE WIPED): " i < /dev/tty
  if ! [[ "$i" =~ ^[0-9]+$ ]] || ((i >= ${#DISKS[@]})); then
    echo "Invalid choice"
    exit 1
  fi
  DEV="/dev/${DISKS[$i]}"
fi

read -rp "Type WIPE to erase $DEV: " confirm < /dev/tty
[[ $confirm == WIPE ]] || { echo "Aborted"; exit 1; }

WORK_DIR=$(mktemp -d -t nixconf.XXXXXX)
INSTALL_MANAGES_MNT=false
target_mounts() {
  findmnt -rn -o TARGET | awk '$0 == "/mnt" || index($0, "/mnt/") == 1'
}
cleanup() {
  if [[ $INSTALL_MANAGES_MNT == true ]]; then
    target_mounts | sort -r | xargs -r sudo umount || true
    sudo rm -f /dev/nixos-disk
  fi
  rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT

# The repository and some flake inputs are private.
GITHUB_TOKEN=$(nix shell nixpkgs#gh -c sh -ec '
  gh config set clipboard disabled
  gh auth token >/dev/null 2>&1 || gh auth login --hostname github.com --git-protocol https --web </dev/null >&2
  gh auth setup-git --hostname github.com
  gh auth token
')
git clone -q --depth 1 "$REPO" "$WORK_DIR"
caches=$(nix eval --json --file "$WORK_DIR/modules/core/_cache.nix")
# Settings go through the environment to keep the token out of process arguments.
NIX_CONFIG+="
download-buffer-size = 536870912
access-tokens = github.com=$GITHUB_TOKEN
extra-substituters = $(jq -r '.substituters | join(" ")' <<< "$caches")
extra-trusted-public-keys = $(jq -r '."trusted-public-keys" | join(" ")' <<< "$caches")"

# The passphrase unlocks the age key that decrypts secrets and the login password on first boot.
echo "==> Unlocking secrets"
# shellcheck disable=SC2016
AGE_KEY=$(nix shell nixpkgs#age -c sh -c 'until age -d "$1"; do :; done' sh "$WORK_DIR/.secrets/age.key.age")

if [[ -n $(target_mounts) ]]; then
  echo "Refusing to replace existing mounts under /mnt" >&2
  exit 1
fi
sudo ln -s "$DEV" /dev/nixos-disk
INSTALL_MANAGES_MNT=true
# Format first so nixos-install builds on disk instead of in the ISO's RAM.
sudo --preserve-env=NIX_CONFIG nix run "$WORK_DIR#disko" -- \
  --flake "$WORK_DIR#$HOST" --mode destroy,format,mount --yes-wipe-all-disks
# /tmp bind-mounts this at boot, before tmpfiles could create it.
sudo install -d -m1777 /mnt/persistent/tmp
sudo install -d -m700 /mnt/persistent/secrets
printf '%s\n' "$AGE_KEY" | sudo install -m600 /dev/stdin /mnt/persistent/secrets/age.key
unset AGE_KEY
sudo --preserve-env=NIX_CONFIG nixos-install --root /mnt --flake "$WORK_DIR#$HOST" --no-root-passwd --no-channel-copy
sudo install -d -o 1000 -g 100 /mnt/home/grey/Projects
sudo cp -rT "$WORK_DIR" /mnt/home/grey/Projects/nixconf
sudo chown -R 1000:100 /mnt/home/grey/Projects/nixconf
cleanup
trap - EXIT
sudo reboot
