#!/bin/sh
# One-time setup, run by the user in Terminal (it asks for their Mac password once):
#   sudo sh ~/Applications/Ollie.app/Contents/Resources/allow_pmset.sh   (Ollie gives the exact path)
# Lets this Mac account run /usr/bin/pmset as root without a password, so Ollie can change sleep settings and set
# scheduled wakes (`sudo -n /usr/bin/pmset …`; -n never asks for a password). Nothing else gets sudo.
# Ollie's power guard still blocks sleeping, shutting down or restarting the Mac (now or scheduled) unless asked.
# Undo: sudo rm /etc/sudoers.d/ollie-pmset
set -e
if [ "$(id -u)" != "0" ]; then echo "Run it with sudo: sudo sh $0"; exit 1; fi
U="${SUDO_USER:-}"
if [ -z "$U" ] || [ "$U" = "root" ]; then echo "Run it from your own account with sudo (not as root)."; exit 1; fi
TMP="$(mktemp /tmp/ollie-pmset.XXXXXX)"
printf '%s ALL=(root) NOPASSWD: /usr/bin/pmset\n' "$U" > "$TMP"
/usr/sbin/visudo -cf "$TMP" >/dev/null
install -m 0440 -o root -g wheel "$TMP" /etc/sudoers.d/ollie-pmset
rm -f "$TMP"
echo "Done: Ollie can change sleep settings and wake times for $U (only pmset)."
