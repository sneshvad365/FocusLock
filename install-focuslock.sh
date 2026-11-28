#!/bin/zsh
# Installs FocusLock's protected parts. Run after every ./build.sh:
#   sudo ./install-focuslock.sh              install / update
#   sudo ./install-focuslock.sh --uninstall  remove everything (works even during a lock)
#
# What it installs (all owned by root, so they can't be changed or removed without an admin password):
#   /Library/Application Support/FocusLock/FocusLock.app   the app (~/Applications/FocusLock.app links to it)
#   /usr/local/libexec/focuslock-helper                    lock state + website block; ends a lock only with the code
#   /usr/local/libexec/focuslock-watchdog                  reopens FocusLock, still locked, if it is stopped
#   /usr/local/libexec/focuslock-dns                       website filter: during a lock only ChatGPT/OpenAI
#                                                          and Apple addresses resolve
#   /Library/LaunchDaemons/local.focuslock.watchdog.plist  runs the watchdog
#   /Library/LaunchDaemons/local.focuslock.dns.plist       runs the website filter
#   /etc/sudoers.d/focuslock                               lets your user run focuslock-helper without a password
set -e
[[ $EUID -eq 0 ]] || { echo "Run it with sudo: sudo $0 $*"; exit 1; }
U=${SUDO_USER:?Run it with sudo from your own account}
cd "$(dirname "$0")"

LIB=/usr/local/libexec
DIR="/Library/Application Support/FocusLock"
PLIST=/Library/LaunchDaemons/local.focuslock.watchdog.plist
DNSPLIST=/Library/LaunchDaemons/local.focuslock.dns.plist
RULE=/etc/sudoers.d/focuslock
USERAPP="/Users/$U/Applications/FocusLock.app"

launchctl bootout system/local.focuslock.watchdog 2>/dev/null || true
# Put DNS back to normal before the filter is stopped or replaced (the watchdog re-applies it if locked).
[[ -x $LIB/focuslock-helper ]] && grep -q dns_off $LIB/focuslock-helper && {
  mv "$DIR/lock.state" "$DIR/lock.state.keep" 2>/dev/null || true
  $LIB/focuslock-helper sync
  mv "$DIR/lock.state.keep" "$DIR/lock.state" 2>/dev/null || true
}
launchctl bootout system/local.focuslock.dns 2>/dev/null || true
# Remove the older website-blocker-only setup if present.
[[ -x $LIB/focuslock-sites ]] && $LIB/focuslock-sites off || true
rm -f $LIB/focuslock-sites

if [[ "$1" == "--uninstall" ]]; then
  rm -f "$DIR/lock.state"
  [[ -x $LIB/focuslock-helper ]] && $LIB/focuslock-helper sync
  rm -f $LIB/focuslock-helper $LIB/focuslock-watchdog $LIB/focuslock-dns $PLIST $DNSPLIST $RULE
  rm -f "$DIR/dns.upstream"
  rm -rf "$DIR/FocusLock.app"
  [[ -L "$USERAPP" ]] && rm -f "$USERAPP"
  echo "FocusLock protection removed. Run 'cp -R build/FocusLock.app ~/Applications/' to keep using the app."
  exit 0
fi

[[ -d build/FocusLock.app ]] || { echo "Build first: ./build.sh"; exit 1; }

mkdir -p $LIB "$DIR"
chown root:wheel "$DIR"; chmod 755 "$DIR"
install -o root -g wheel -m 755 focuslock-helper $LIB/focuslock-helper
install -o root -g wheel -m 755 focuslock-watchdog $LIB/focuslock-watchdog
install -o root -g wheel -m 755 focuslock-dns $LIB/focuslock-dns
touch /Library/Logs/FocusLock-dns.log; chmod 644 /Library/Logs/FocusLock-dns.log

rm -rf "$DIR/FocusLock.app"
cp -R build/FocusLock.app "$DIR/FocusLock.app"
chown -R root:wheel "$DIR/FocusLock.app"
chmod -R go-w "$DIR/FocusLock.app"

# ~/Applications/FocusLock.app becomes a link to the protected copy (for Raycast / Finder).
mkdir -p "/Users/$U/Applications"
rm -rf "$USERAPP"
ln -s "$DIR/FocusLock.app" "$USERAPP"
chown -h "$U" "$USERAPP"

TMP=$(mktemp)
echo "$U ALL=(root) NOPASSWD: $LIB/focuslock-helper" > $TMP
visudo -cf $TMP >/dev/null
install -o root -g wheel -m 440 $TMP $RULE
rm -f $TMP

cat > $PLIST <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.focuslock.watchdog</string>
  <key>ProgramArguments</key><array><string>$LIB/focuslock-watchdog</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict></plist>
EOF
chown root:wheel $PLIST; chmod 644 $PLIST

cat > $DNSPLIST <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.focuslock.dns</string>
  <key>ProgramArguments</key><array><string>/usr/bin/python3</string><string>-I</string><string>$LIB/focuslock-dns</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict></plist>
EOF
chown root:wheel $DNSPLIST; chmod 644 $DNSPLIST
launchctl bootstrap system $DNSPLIST
sleep 1
launchctl bootstrap system $PLIST

echo "FocusLock protection installed for user $U."
