#!/bin/bash
# B.Link OS performance policy 2. Run only through the existing OS updater.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
MODEL=/proc/device-tree/model
STATE=/var/lib/blink-sysupdate/applied
PREVIOUS=cfc5c9ab2b0924e650a5fb975f4b544515b936d6d727a6bcda43851e21f5afdf
[ "$(id -u)" = 0 ] || { echo 'B.Link OS updater authority required'; exit 1; }
[ -r "$MODEL" ] && grep -aq 'Raspberry Pi' "$MODEL" && [ -f /var/lib/blink-firstboot.done ] && [ -f /etc/systemd/system/blink-kiosk.service ] || { echo 'Not a provisioned Raspberry Pi B.Link OS'; exit 1; }
# Preserve the original first-install OS configuration for newly provisioned cards.
# Existing systems with the prior recorded update do not run apt or alter settings.
prior=$(cat "$STATE" 2>/dev/null || true)
if [ "$prior" != "$PREVIOUS" ]; then
  if [ -n "$prior" ]; then echo 'Unrecognized prior OS update; refusing to overwrite it'; exit 1; fi
  t=$(mktemp)
  trap 'rm -f "$t"' EXIT
  curl -fsSL --connect-timeout 8 --max-time 20 'https://raw.githubusercontent.com/MissSpock-OddFM/public/85f9b6ce6711232e0ec3e1d3bfff74c8a15a87da/b-link/os-update.sh' -o "$t"
  printf '%s  %s\n' "$PREVIOUS" "$t" | sha256sum -c -
  bash "$t"
  rm -f "$t"; trap - EXIT
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/blink-perf" <<'PERF'
#!/bin/bash
# Stock performance governors; never change clock, voltage or thermal limits.
set -u
shopt -s nullglob
policies=(/sys/devices/system/cpu/cpufreq/policy*/scaling_governor)
if ((${#policies[@]} == 0)); then policies=(/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor); fi
if ((${#policies[@]} == 0)); then echo 'CPU governor not available' >&2; exit 1; fi
failed=0
for f in "${policies[@]}"; do
  if [ "$(cat "$f" 2>/dev/null)" != performance ]; then
    if ! printf 'performance\n' > "$f"; then failed=1; continue; fi
  fi
  if [ "$(cat "$f" 2>/dev/null)" != performance ]; then failed=1; fi
done
# Some Pi kernels expose a V3D/VC4 devfreq governor; others do not.
# Only touch identified graphics devices that explicitly offer performance.
for d in /sys/class/devfreq/*; do
  [ -f "$d/governor" ] && [ -r "$d/available_governors" ] || continue
  driver=$(readlink -f "$d/device/driver" 2>/dev/null || true)
  case "${d##*/} ${driver##*/}" in *v3d*|*vc4*) ;; *) continue;; esac
  grep -qw performance "$d/available_governors" || continue
  if [ "$(cat "$d/governor" 2>/dev/null)" != performance ]; then
    if ! printf 'performance\n' > "$d/governor"; then failed=1; continue; fi
  fi
  if [ "$(cat "$d/governor" 2>/dev/null)" != performance ]; then failed=1; fi
done
exit "$failed"
PERF
cat > "$work/blink-perf.service" <<'UNIT'
[Unit]
Description=B.Link OS stock CPU and graphics performance policy
After=systemd-modules-load.service
Before=blink-kiosk.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/blink-perf
TimeoutStartSec=10

[Install]
WantedBy=multi-user.target
UNIT
cat > "$work/blink-perf.timer" <<'UNIT'
[Unit]
Description=Keep B.Link OS performance governors selected

[Timer]
OnBootSec=15s
OnUnitInactiveSec=30s
AccuracySec=5s
Unit=blink-perf.service

[Install]
WantedBy=timers.target
UNIT
# Preserve exact previous policy files; restore on detected installation failure.
paths=(/usr/local/sbin/blink-perf /etc/systemd/system/blink-perf.service /etc/systemd/system/blink-perf.timer)
backup=/var/lib/blink-sysupdate/perf-backup-$(date -u +%Y%m%dT%H%M%S)-$$
mkdir -m 700 "$backup"
for f in "${paths[@]}"; do
  [ ! -L "$f" ] || { echo "Unexpected policy symlink: $f"; exit 1; }
  if [ -e "$f" ]; then [ -f "$f" ] || exit 1; cp -p "$f" "$backup/${f##*/}"; fi
done
service_enabled=$(systemctl is-enabled blink-perf.service 2>/dev/null || true)
timer_enabled=$(systemctl is-enabled blink-perf.timer 2>/dev/null || true)
rollback() {
  set +e
  systemctl stop blink-perf.timer 2>/dev/null
  systemctl disable blink-perf.timer blink-perf.service 2>/dev/null
  for f in "${paths[@]}"; do
    if [ -f "$backup/${f##*/}" ]; then cp -p "$backup/${f##*/}" "$f"; else rm -f "$f"; fi
  done
  systemctl daemon-reload
  [ "$service_enabled" != enabled ] || systemctl enable blink-perf.service
  [ "$timer_enabled" != enabled ] || systemctl enable --now blink-perf.timer
  echo "Performance policy installation failed; prior policy files restored from $backup" >&2
}
install_policy() {
  install -m 755 "$work/blink-perf" "${paths[0]}" || return 1
  install -m 644 "$work/blink-perf.service" "${paths[1]}" || return 1
  install -m 644 "$work/blink-perf.timer" "${paths[2]}" || return 1
  systemctl daemon-reload || return 1
  systemctl enable blink-perf.service || return 1
  systemctl restart blink-perf.service || return 1
  systemctl enable --now blink-perf.timer || return 1
  systemctl is-enabled --quiet blink-perf.service || return 1
  systemctl is-enabled --quiet blink-perf.timer || return 1
  systemctl is-active --quiet blink-perf.timer || return 1
  for f in "${paths[@]}"; do cmp -s "$work/${f##*/}" "$f" || return 1; done
}
if ! install_policy; then rollback; exit 1; fi
echo 'B.Link OS performance policy installed and verified; stock limits retained.'
