#!/bin/bash
# Starts the Phone Farm web remote and its Cloudflare tunnel in tmux session "phone-web" (restarts both).
# Cloudflare Access (optional): put CF_ACCESS_TEAM=<team>.cloudflareaccess.com and CF_ACCESS_AUD=<AUD tag>
# in ~/.config/phone-farm-remote/env; the server then also accepts an Access login.
set -euo pipefail
cd "$(dirname "$0")"
env_file="$HOME/.config/phone-farm-remote/env"
extra=()
if [[ -f "$env_file" ]]; then
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^(CF_ACCESS_TEAM|CF_ACCESS_AUD|REQUIRE_PASSWORD|PORT)$ ]] && extra+=(-e "$key=$value")
    done < "$env_file"
fi
tunnel_config="${TUNNEL_CONFIG:-$HOME/.cloudflared/phonefarm-web.yml}"
tmux kill-session -t phone-web 2>/dev/null || true
tmux new-session -d -s phone-web -n server "${extra[@]}" "node server.mjs 2>&1 | tee -a $HOME/phone-farm-web.log"
if [[ -f "$tunnel_config" ]]; then
    tmux new-window -t phone-web -n tunnel "cloudflared tunnel --no-autoupdate --config $tunnel_config run 2>&1 | tee -a $HOME/phone-farm-web-tunnel.log"
fi
sleep 2
tail -n 1 "$HOME/phone-farm-web.log"
