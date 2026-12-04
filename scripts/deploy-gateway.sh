#!/bin/bash
# Put the cloud gateway on a Linux server, so AI conversations that run in the cloud (claude.ai,
# ChatGPT) can reach this Mac's devices:
#
#   ./scripts/deploy-gateway.sh <ssh-host> <domain>
#   ./scripts/deploy-gateway.sh my-vps magi.example.com
#
# Run it on the Mac that runs MagiHost. The domain must already point at the server. It builds
# magi-mcp for Linux, gives the gateway its own pass on this Mac, installs it on the server as a
# service behind Caddy (the one already there, in Docker or not; installs Caddy if there is none),
# and saves the connector address and the sign-in passphrase for MagiHost's "AI 接入" menu.
# Safe to run again: it updates the program and keeps the passphrase and who is signed in.
#
#   --site        also publish the project's web page (site/) at the root of the domain
#   --site-only   publish the page and leave the gateway as it is
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
USAGE="usage: deploy-gateway.sh <ssh-host> <domain> [--site | --site-only]"
SSH_HOST="${1:?$USAGE}"
DOMAIN="${2:?$USAGE}"
SITE=0; GATEWAY=1
case "${3:-}" in "") ;; --site) SITE=1 ;; --site-only) SITE=1; GATEWAY=0 ;; *) echo "$USAGE"; exit 1 ;; esac
PORT=7790
R() { ssh -o BatchMode=yes -o ConnectTimeout=20 "$SSH_HOST" "$@"; }

echo "==> Looking at $SSH_HOST"
case "$(R uname -sm)" in
  "Linux x86_64") TARGET=x86_64-unknown-linux-gnu ;;
  "Linux aarch64") TARGET=aarch64-unknown-linux-gnu ;;
  *) echo "Only Linux servers (x86_64 or arm64) are supported."; exit 1 ;;
esac
R 'sudo -n true' || { echo "The ssh user needs sudo without a password."; exit 1; }

if [ "$GATEWAY" = 1 ]; then
echo "==> Building magi-mcp for $TARGET"
command -v zig >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 brew install zig
command -v cargo-zigbuild >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 brew install cargo-zigbuild
rustup target add "$TARGET" >/dev/null
(cd "$ROOT/mcp" && cargo zigbuild --release --target "$TARGET.2.31")
BIN="$ROOT/mcp/target/$TARGET/release/magi-mcp"

echo "==> Giving the gateway its own pass on this Mac"
(cd "$ROOT/mcp" && cargo build --release)
LINK="$("$ROOT/mcp/target/release/magi-mcp" grant --name "云端网关" | grep -o 'magi:?[^ ]*' | head -1)"
[ -n "$LINK" ] || { echo "MagiHost did not give a pass. Is it running (and up to date)?"; exit 1; }

echo "==> Installing on $SSH_HOST"
scp -q -o BatchMode=yes "$BIN" "$SSH_HOST:/tmp/magi-mcp.new"
printf 'MAGI_LINK=%s\n' "$LINK" | R 'sudo mkdir -p /etc/magi-mcp /var/lib/magi-mcp && sudo tee /etc/magi-mcp/env >/dev/null && sudo chmod 600 /etc/magi-mcp/env'
fi
if [ "$SITE" = 1 ]; then
  echo "==> Uploading the web page"
  R 'rm -rf /tmp/magi-site && mkdir -p /tmp/magi-site'
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT/site" -cf - . | R 'tar -C /tmp/magi-site -xf -'
fi
R "DOMAIN='$DOMAIN' PORT='$PORT' GATEWAY='$GATEWAY' bash -s" <<'REMOTE'
set -euo pipefail

# Where Caddy runs decides where the gateway listens: next to a Caddy in Docker it listens on that
# Docker network's own address (reachable from the container, not from the internet).
CADDY_CT="$(sudo docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | awk '$2 ~ /caddy/ {print $1; exit}' || true)"
if [ -n "$CADDY_CT" ]; then
  NET="$(sudo docker inspect "$CADDY_CT" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' | awk '{print $1}')"
  ADDR="$(sudo docker network inspect "$NET" --format '{{(index .IPAM.Config 0).Gateway}}')"
  AFTER="docker.service"
else
  ADDR=127.0.0.1
  AFTER="network-online.target"
fi

if [ "$GATEWAY" = 1 ]; then
sudo install -m 755 /tmp/magi-mcp.new /usr/local/bin/magi-mcp && rm -f /tmp/magi-mcp.new

sudo tee /etc/systemd/system/magi-mcp.service >/dev/null <<UNIT
[Unit]
Description=MagiControl cloud gateway (magi-mcp)
After=network-online.target $AFTER
Wants=network-online.target

[Service]
EnvironmentFile=/etc/magi-mcp/env
Environment=MAGI_DATA=/var/lib/magi-mcp HOME=/var/lib/magi-mcp
ExecStart=/usr/local/bin/magi-mcp serve --listen $ADDR:$PORT --public-url https://$DOMAIN
Restart=always
RestartSec=5
DynamicUser=no
User=magi-mcp
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/magi-mcp

[Install]
WantedBy=multi-user.target
UNIT
id magi-mcp >/dev/null 2>&1 || sudo useradd --system --home /var/lib/magi-mcp --shell /usr/sbin/nologin magi-mcp
sudo chown -R magi-mcp: /var/lib/magi-mcp && sudo chmod 700 /var/lib/magi-mcp
sudo chown root:magi-mcp /etc/magi-mcp/env && sudo chmod 640 /etc/magi-mcp/env
sudo systemctl daemon-reload
sudo systemctl enable -q magi-mcp
sudo systemctl restart magi-mcp
fi

if [ -n "$CADDY_CT" ]; then
  FILE="$(sudo docker inspect "$CADDY_CT" --format '{{range .Mounts}}{{if eq .Destination "/etc/caddy/Caddyfile"}}{{.Source}}{{end}}{{end}}')"
  [ -n "$FILE" ] || { echo "Caddy runs in Docker but its Caddyfile is not a mounted file; point $DOMAIN at $ADDR:$PORT yourself."; exit 1; }
  # The page has to be somewhere that container can read: under what it has mounted as /data.
  DATA="$(sudo docker inspect "$CADDY_CT" --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}')"
  SITE_DIR="${DATA:+$DATA/sites/magicontrol}"; SITE_ROOT=/data/sites/magicontrol
else
  if ! command -v caddy >/dev/null; then
    sudo apt-get update -qq && sudo apt-get install -y -qq caddy >/dev/null
  fi
  FILE=/etc/caddy/Caddyfile
  SITE_DIR=/var/www/magicontrol; SITE_ROOT=$SITE_DIR
fi
if [ -d /tmp/magi-site ]; then
  [ -n "$SITE_DIR" ] || { echo "This Caddy has no /data folder mounted, so there is nowhere to put the page."; exit 1; }
  sudo mkdir -p "$SITE_DIR" && sudo cp -R /tmp/magi-site/. "$SITE_DIR/" && sudo chmod -R a+rX "$SITE_DIR" && rm -rf /tmp/magi-site
fi

# With a page published, the gateway keeps its own paths and everything else is the page.
if [ -n "$SITE_DIR" ] && sudo test -f "$SITE_DIR/index.html"; then
  BLOCK="# BEGIN magi-mcp-managed
$DOMAIN {
    @gateway path /mcp /authorize /token /register /.well-known/oauth-* /.well-known/openid-configuration
    handle @gateway {
        reverse_proxy $ADDR:$PORT {
            flush_interval -1
        }
    }
    handle {
        root * $SITE_ROOT
        encode zstd gzip
        header Cache-Control \"no-cache\"
        file_server
    }
}
# END magi-mcp-managed"
else
  BLOCK="# BEGIN magi-mcp-managed
$DOMAIN {
    reverse_proxy $ADDR:$PORT {
        flush_interval -1
    }
}
# END magi-mcp-managed"
fi
if [ "$(sudo sed -n '/^# BEGIN magi-mcp-managed/,/^# END magi-mcp-managed/p' "$FILE")" != "$BLOCK" ]; then
  sudo cp -p "$FILE" "$FILE.before-magi-mcp"
  # Same file, new contents: a Caddyfile mounted into a container must keep its inode.
  { sudo sed '/^# BEGIN magi-mcp-managed/,/^# END magi-mcp-managed/d' "$FILE.before-magi-mcp"; printf '\n%s\n' "$BLOCK"; } | sudo tee "$FILE.new" >/dev/null
  sudo sh -c "cat '$FILE.new' > '$FILE' && rm -f '$FILE.new'"
  if [ -n "$CADDY_CT" ]; then
    if ! sudo docker exec "$CADDY_CT" caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
      sudo sh -c "cat '$FILE.before-magi-mcp' > '$FILE'"; echo "Caddy rejected the new site; its config was put back."; exit 1
    fi
    sudo docker exec "$CADDY_CT" caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1
  else
    sudo caddy validate --config "$FILE" >/dev/null 2>&1 || { sudo cp -p "$FILE.before-magi-mcp" "$FILE"; echo "Caddy rejected the new site; its config was put back."; exit 1; }
    sudo systemctl reload caddy
  fi
fi

[ "$GATEWAY" = 1 ] || exit 0
for i in $(seq 1 20); do sudo test -s /var/lib/magi-mcp/passphrase && break; sleep 1; done
sudo systemctl is-active -q magi-mcp || { sudo journalctl -u magi-mcp -n 20 --no-pager; exit 1; }
REMOTE
[ "$GATEWAY" = 1 ] || { echo "The page is at https://$DOMAIN"; exit 0; }

PASS="$(R 'sudo cat /var/lib/magi-mcp/passphrase')"
CONF="$HOME/Library/Application Support/MagiControl/gateway.json"
python3 - "$CONF" "https://$DOMAIN/mcp" "$PASS" "$SSH_HOST" <<'PY'
import json, os, sys
path, url, secret, host = sys.argv[1:5]
with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
    json.dump({"url": url, "passphrase": secret, "server": host}, f, ensure_ascii=False, indent=2)
PY

echo "==> Checking https://$DOMAIN"
for i in $(seq 1 30); do
  if curl -fsS -m 10 "https://$DOMAIN/.well-known/oauth-authorization-server" >/dev/null 2>&1; then OK=1; break; fi
  sleep 4
done
if [ "${OK:-}" = 1 ]; then
  echo "The gateway is up."
else
  echo "The gateway is installed, but https://$DOMAIN does not answer yet (DNS or the certificate may need a few minutes)."
fi
echo
echo "Connector address:  https://$DOMAIN/mcp"
echo "Sign-in passphrase: saved for MagiHost's menu (AI 接入 > 云端对话 > 复制口令)"
