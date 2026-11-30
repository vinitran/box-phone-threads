#!/bin/bash
# Keeps the headless "Luân phiên nhiều profile" run going: phone-farm-supervise.sh SERIAL USER [USER …]
# (no arguments: the profiles of the last run, kept in $APP_DIR/last-run). The web page starts it in tmux with the
# profiles picked there. The app password is read once from stdin and kept only in this shell.
#
# - PhoneFarm is only started while the phone answers over ADB. When ADB is lost (cable, USB hub, adb server),
#   this waits as long as it takes (it tries `adb reconnect offline` after 3 minutes and restarts the adb server
#   every 15), notes the gap in the log and carries on as soon as the phone is back. The schedules live in SQLite,
#   so the run resumes where it was: rests keep their clock, a sent comment is never sent again.
# - A PhoneFarm that exits while ADB is down is not counted as a failed restart.
# - Any other exit or hang (status not updated for 10 minutes) restarts it after a growing pause. At most 8 such
#   restarts in a row; a run that lasted 15 minutes or more starts the count again.
# - $APP_DIR/supervisor-state.json says what this is doing ("running", "waiting_adb", "restarting") for the web page.
# To stop for good: touch $APP_DIR/STOP, then kill -INT the PhoneFarm process.
APP_DIR="${PHONE_FARM_DIR:-$HOME/phone-farm-browse}"
TURNS="${PHONE_FARM_TURNS:-auto}"   # auto: 45–60 min turns for 1–2 profiles, 25–40 for 3–4, 15–25 from 5
LOG="${PHONE_FARM_LOG:-$HOME/phone-farm-run-browse.log}"
STATUS="${PHONE_FARM_STATUS:-$HOME/.local/share/Phone Farm/automatic-run-status.json}"
export ADB="${ADB:-$HOME/.local/share/rom-profiles/platform-tools/adb}"
# Timings (seconds); the defaults are the real ones, tests shorten them.
ADB_POLL="${PHONE_FARM_ADB_POLL:-10}"            # between checks while ADB is down
ADB_SETTLE="${PHONE_FARM_ADB_SETTLE:-20}"        # after ADB is back, before starting
ADB_RECONNECT_AFTER="${PHONE_FARM_ADB_RECONNECT_AFTER:-180}"
ADB_SERVER_RESTART_EVERY="${PHONE_FARM_ADB_SERVER_RESTART_EVERY:-900}"
START_GRACE="${PHONE_FARM_START_GRACE:-60}"      # after starting PhoneFarm, before watching it
WATCH_EVERY="${PHONE_FARM_WATCH_EVERY:-30}"
LONG_RUN="${PHONE_FARM_LONG_RUN:-900}"           # a run this long clears the restart count
cd "$APP_DIR" || exit 1
command -v timeout >/dev/null || timeout() { shift; "$@"; }

if [ $# -eq 0 ] && [ -s last-run ]; then
  read -r -a saved < last-run
  set -- "${saved[@]}"
fi
valid=1
[ $# -ge 2 ] || valid=0
[[ "${1:-}" =~ ^[A-Za-z0-9_.:-]{1,128}$ ]] || valid=0
for user in "${@:2}"; do [[ "$user" =~ ^[0-9]{1,4}$ ]] || valid=0; done
if [ $valid = 0 ]; then
  echo "Dùng: $0 SERIAL USER [USER …]"; echo "Nhấn Enter để đóng."; read -r; exit 2
fi
printf '%s\n' "$*" > last-run
SERIAL="$1"

read -r -s -p "Mật khẩu mở app: " PW; echo
rm -f STOP
note() { echo "$(date -u +%FT%TZ) [supervisor] $*" | tee -a "$LOG"; }
set_state() { # set_state STATE NOTE
  printf '{"state":"%s","since":"%s","note":"%s"}\n' "$1" "$(date -u +%FT%TZ)" "$2" > supervisor-state.json.tmp \
    && mv supervisor-state.json.tmp supervisor-state.json
}
age() { python3 -c "
import json,datetime,sys
try:
    d=json.load(open(sys.argv[1])); t=datetime.datetime.strptime(d[\"updatedAt\"],\"%Y-%m-%dT%H:%M:%SZ\")
    print(int((datetime.datetime.utcnow()-t).total_seconds()), d[\"phase\"])
except Exception: print(0, \"unknown\")" "$STATUS"; }
adb_ready() { [ "$(timeout 10 "$ADB" -s "$SERIAL" get-state 2>/dev/null | tr -d '\r\n')" = device ]; }

# Returns 0 when the phone answers over ADB and has kept answering through a settling pause (waiting as long as
# needed, a flapping connection included), 1 only when STOP appears meanwhile.
wait_adb() {
  adb_ready && return 0
  local since now reconnected=0 server_restart
  since=$(date +%s); server_restart=$since
  note "ADB mất kết nối với $SERIAL · chờ, tự chạy tiếp ngay khi kết nối lại (lịch nghỉ và bình luận đã gửi được giữ)"
  set_state waiting_adb "ADB mất kết nối với điện thoại"
  while true; do
    [ -e STOP ] && return 1
    if adb_ready; then
      note "ADB đã kết nối lại sau $(( $(date +%s) - since ))s · chờ ${ADB_SETTLE}s cho ổn định rồi chạy tiếp"
      sleep "$ADB_SETTLE"
      [ -e STOP ] && return 1
      adb_ready && return 0
      note "ADB lại rớt trong lúc chờ ổn định · tiếp tục chờ"
      continue
    fi
    now=$(date +%s)
    if [ $reconnected = 0 ] && [ $((now - since)) -ge "$ADB_RECONNECT_AFTER" ]; then
      reconnected=1; "$ADB" reconnect offline >/dev/null 2>&1; note "đã thử adb reconnect sau $((now - since))s"
    fi
    if [ $((now - server_restart)) -ge "$ADB_SERVER_RESTART_EVERY" ]; then
      server_restart=$now; "$ADB" kill-server >/dev/null 2>&1; "$ADB" start-server >/dev/null 2>&1
      note "đã khởi động lại adb server sau $((now - since))s"
    fi
    sleep "$ADB_POLL"
  done
}

restarts=0
note "luân phiên ${*:2} trên $SERIAL (lượt: $TURNS)"
while true; do
  wait_adb || { note "có file STOP · không chạy lại"; break; }
  set_state running "PhoneFarm đang chạy"
  note "bắt đầu PhoneFarm (lần chạy $((restarts + 1)))"
  started=$(date +%s)
  printf "%s\n" "$PW" | ./PhoneFarm --rotate-profiles "$TURNS" "$@" >> "$LOG" 2>&1 &
  pid=$!
  sleep "$START_GRACE"
  while kill -0 $pid 2>/dev/null; do
    read -r seconds phase < <(age)
    if [ "$phase" = running -o "$phase" = preparing ] && [ "$seconds" -gt 600 ]; then
      note "trạng thái không cập nhật ${seconds}s (có thể bị treo) · dừng để chạy lại"
      kill -INT $pid; sleep 20; kill -0 $pid 2>/dev/null && kill -TERM $pid; sleep 5
      kill -0 $pid 2>/dev/null && kill -KILL $pid
    fi
    sleep "$WATCH_EVERY"
  done
  wait $pid; code=$?
  ran=$(( $(date +%s) - started ))
  note "PhoneFarm thoát (mã $code, trạng thái $(age | cut -d" " -f2), chạy được ${ran}s)"
  [ -e STOP ] && { note "có file STOP · không chạy lại"; break; }
  if ! adb_ready; then
    note "ADB đang mất kết nối nên đây không tính là lần chạy lại lỗi · chờ ADB rồi chạy tiếp"
    continue # the top of the loop waits for ADB
  fi
  [ "$ran" -ge "$LONG_RUN" ] && restarts=0
  restarts=$((restarts + 1))
  [ $restarts -gt 8 ] && { note "đã chạy lại 8 lần liên tiếp · dừng hẳn"; set_state stopped "đã chạy lại 8 lần liên tiếp"; break; }
  pause=$(( restarts < 5 ? restarts * 60 : 300 ))
  note "chạy lại sau ${pause}s"
  set_state restarting "chạy lại sau ${pause}s"
  sleep $pause
  [ -e STOP ] && { note "có file STOP · không chạy lại"; break; }
done
set_state stopped "supervisor đã dừng"
unset PW
echo "Supervisor đã dừng. Nhấn Enter để đóng."; read -r
