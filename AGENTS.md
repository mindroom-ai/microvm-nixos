# Deployment Runbook

This file is the canonical, machine-followable runbook for deploying MindRoom as a standalone QEMU microVM (`microvm.nix`).
Follow steps 1–9 in order; every code block is self-contained and can be run verbatim in a fresh shell.

For a high-level overview, read [README.md](README.md); full architecture, security, TLS, customization, and verification details are in [Reference](#reference) below.

## Preconditions

- An `x86_64-linux` host with `/dev/kvm` readable and writable by your user (`[ -r /dev/kvm ] && [ -w /dev/kvm ]`; otherwise QEMU silently falls back to software TCG emulation).
- `git`, `ssh-keygen`, `ssh`, `curl`, `setsid`, and `nix` with flakes enabled (on stock Nix, add `experimental-features = nix-command flakes` to `~/.config/nix/nix.conf` once so every fresh shell and inner `nix eval` call has flakes enabled).
- At least 8 GiB free RAM (for the first-boot MindRoom Chat web UI build and `uv` installs).
- An operator SSH public key at `~/.ssh/id_ed25519.pub` with its matching private key loaded in `ssh-agent` (`ssh-add -l` lists it) so non-interactive `ssh -o BatchMode=yes` succeeds (change `OP_KEY_FILE` in steps 1 and 3 if your key is elsewhere; must be `ssh-ed25519` or `ssh-rsa` for `ragenix`).
- Outbound access to GitHub (the guest clones MindRoom and MindRoom Chat on first boot).
- **Host isolation note:** Default QEMU user (SLIRP) networking allows the guest to reach host `127.0.0.1` loopback services via `10.0.2.2`, and the 9p `ro-store` share exposes the entire host `/nix/store`.
  Run the defaults only on a host without sensitive loopback-only services or secrets in `/nix/store` (see [Security Model and Hardening](#security-model-and-hardening) for `storeOnDisk` + removing the `ro-store` share, and `tap` hardening).

## 1. Clone and Configure the Host

Clone the repo to `~/microvm-nixos` and add your operator SSH public key to `hosts/mindroom/default.nix`:

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  OP_KEY_FILE=~/.ssh/id_ed25519.pub
  OP_KEY="$(awk 'NR==1 {print $1, $2}' "$OP_KEY_FILE")"
  [ -n "$OP_KEY" ] || { echo "Missing operator public key in $OP_KEY_FILE" >&2; exit 1; }
  git clone https://github.com/mindroom-ai/microvm-nixos.git "$REPO"
  sed -i "s|# \"ssh-ed25519 AAAA\.\.\. you@example\"|\"$OP_KEY\"|" "$REPO/hosts/mindroom/default.nix"
  grep -qF "\"$OP_KEY\"" "$REPO/hosts/mindroom/default.nix"
)
```

Expect exit 0 and your key present in `hosts/mindroom/default.nix`.

- **Runtime toggles (optional):** edit [hosts/mindroom/default.nix](hosts/mindroom/default.nix) if you want to change the defaults:
  - `mindroom.runtime.lab.enable = true` (default): self-contained agents talking to the local Tuwunel homeserver inside the VM.
  - `mindroom.runtime.chat.enable = false` (default): agents connecting to hosted `mindroom.chat` (requires pairing credentials; if enabled, append `--with-chat` in step 4).
- If host loopback ports `127.0.0.1:8080` (Caddy) or `127.0.0.1:2222` (SSH) are already in use, edit `microvm.forwardPorts` in [modules/microvm-guest.nix](modules/microvm-guest.nix) and substitute your ports in steps 7–8.
- If you run more than one microVM from this repo, give each VM its own `microvm.machineId` in [modules/microvm-guest.nix](modules/microvm-guest.nix) (`systemd-id128 --uuid new`).

## 2. Create the Private State Directory and Guest SSH Host Key

Keep VM state **outside** any git work tree (a `path:` flake ref copies untracked files inside a repo into the world-readable `/nix/store`):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  install -d -m 700 "$STATE_DIR"
  if [ "$(git -C "$STATE_DIR" rev-parse --is-inside-work-tree 2>/dev/null || true)" = "true" ]; then
    echo "Refusing to place VM state inside a git work tree: $STATE_DIR" >&2
    exit 1
  fi
  install -d -m 700 "$STATE_DIR/ssh"
  ssh-keygen -q -t ed25519 -N "" -C "root@mindroom" -f "$STATE_DIR/ssh/ssh_host_ed25519_key"
  cat "$STATE_DIR/ssh/ssh_host_ed25519_key.pub"
)
```

Expect an `ssh-ed25519 AAAA... root@mindroom` public key line.
The runner mounts `$STATE_DIR/ssh` read-only early in boot (`neededForBoot = true`), so `agenix` decrypts secrets on first boot and `sshd` keeps a stable host identity across reboots.

## 3. Configure Secret Recipients

Insert BOTH your operator SSH public key (`~/.ssh/id_ed25519.pub`) and the guest host public key (`$STATE_DIR/ssh/ssh_host_ed25519_key.pub`) into both recipient files ([secrets/shared/secrets.nix](secrets/shared/secrets.nix) and [hosts/mindroom/secrets/secrets.nix](hosts/mindroom/secrets/secrets.nix)):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  OP_KEY_FILE=~/.ssh/id_ed25519.pub
  OP_KEY="$(awk 'NR==1 {print $1, $2}' "$OP_KEY_FILE")"
  HOST_KEY="$(awk 'NR==1 {print $1, $2}' "$STATE_DIR/ssh/ssh_host_ed25519_key.pub")"
  [ -n "$OP_KEY" ] && [ -n "$HOST_KEY" ] || { echo "Missing operator or host public key" >&2; exit 1; }
  for f in "$REPO/secrets/shared/secrets.nix" "$REPO/hosts/mindroom/secrets/secrets.nix"; do
    sed -i \
      -e "s|# \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA\.\.\. you@example\"|\"$OP_KEY\"|" \
      -e "s|# \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA\.\.\. root@mindroom\"|\"$HOST_KEY\"|" \
      "$f"
    grep -qF "\"$OP_KEY\"" "$f" && grep -qF "\"$HOST_KEY\"" "$f"
  done
)
```

Expect exit 0. The repo ships empty recipient arrays and placeholder `.age` files; the bootstrap script refuses to run until recipients are configured.

## 4. Bootstrap Secrets

Encrypt all secrets non-interactively using the repo-pinned `ragenix`.
Use `--fresh-install` only before the first boot of a new deployment with no existing lab state, never when restoring secrets or changing recipients for an existing deployment.
If `OPENAI_API_KEY` is already exported in your environment, it is used directly; otherwise `read -rsp` prompts silently on a TTY (or fails with a clear message if stdin is not a TTY) so the key never enters shell history.
Plaintext staging requires a filesystem verified as `tmpfs` (`$XDG_RUNTIME_DIR` then `/dev/shm`, failing closed otherwise) and is deleted on subshell exit:

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  cd "$REPO"
  if [ -z "${OPENAI_API_KEY:-}" ]; then
    if [ ! -t 0 ]; then
      echo "OPENAI_API_KEY is not set and stdin is not a TTY; export OPENAI_API_KEY and re-run." >&2
      exit 1
    fi
    read -rsp "OPENAI_API_KEY: " OPENAI_API_KEY
    echo
  fi
  TMPFS_BASE=""
  for candidate in "${XDG_RUNTIME_DIR:-}" /dev/shm; do
    if [ -n "$candidate" ] && [ -d "$candidate" ] && [ -w "$candidate" ] \
      && [ "$(stat -f -c %T "$candidate" 2>/dev/null || true)" = "tmpfs" ]; then
      TMPFS_BASE="$candidate"
      break
    fi
  done
  [ -n "$TMPFS_BASE" ] || { echo "Neither \$XDG_RUNTIME_DIR nor /dev/shm is a writable tmpfs; refusing to stage plaintext secrets on disk." >&2; exit 1; }
  SECRETS_TMP="$(umask 077 && mktemp -d "$TMPFS_BASE/mindroom-secrets.XXXXXX")"
  trap 'rm -rf "$SECRETS_TMP"' EXIT
  (umask 077 && printf 'OPENAI_API_KEY=%s\n' "$OPENAI_API_KEY" > "$SECRETS_TMP/agent-integrations.env")
  nix shell .#ragenix -c ./scripts/bootstrap-secrets.sh --non-interactive --fresh-install --values-dir "$SECRETS_TMP"
)
```

**Runtime toggle (`chat.enable = true`):** add a line inside the step-4 block before `nix shell …` to write `$SECRETS_TMP/chat-runtime.env`, and append `--with-chat`.

Expect `Secrets bootstrapped for host 'mindroom'.` and these encrypted files:

| Secret | Content |
| --- | --- |
| `secrets/shared/agent-integrations.env.age` | LLM provider API keys shared by all runtimes |
| `secrets/shared/agent-tooling.env.age` | Tool credentials (GitHub, search, ...) |
| `hosts/mindroom/secrets/agent-runtime.env.age` | Host-local settings shared by all runtimes |
| `hosts/mindroom/secrets/lab-runtime.env.age` | Lab runtime env (local Tuwunel URL, server name, synced registration token) |
| `hosts/mindroom/secrets/registration-token.age` | Tuwunel registration token (bare token only) |

Notes:

- Supported filenames in `--values-dir` (no `.age` suffix): `agent-integrations.env`, `agent-tooling.env`, `agent-runtime.env`, `lab-runtime.env`, `chat-runtime.env`, `registration-token`. Missing files fall back to `templates/`.
- On first bootstrap, the same Tuwunel registration token goes into `registration-token.age` and `MATRIX_REGISTRATION_TOKEN` in `lab-runtime.env.age`.
  If recreating only one, stage the original `registration-token` in `--values-dir` or restore the original secret so the two still match.
- Keep `MATRIX_HOMESERVER=http://127.0.0.1:8008` and `MATRIX_SERVER_NAME=mindroom.lab.mindroom.chat` from the lab template unless you also change [hosts/mindroom/constants.nix](hosts/mindroom/constants.nix).
- `templates/lab-runtime.env.example` sets `MINDROOM_OWNER_USER_ID=@you:mindroom.lab.mindroom.chat`, which `mindroom config init` reads on first boot to populate `administrators` and `room_defaults` without editing `config.yaml` (change the localpart in `lab-runtime.env` before first boot if you want a different username). agenix provides the runtime env; config init's starter `.env` is removed.
- Fresh bootstrap generates a `MINDROOM_CREDENTIALS_ENCRYPTION_KEY` in the lab template before encryption, but never if a real `.age` file already exists or you supplied your own `lab-runtime.env` file.
  If supplying that file or resuming an interrupted first bootstrap, ensure the key is set before the first boot as described in [Matrix Account Sign-In](#matrix-account-sign-in).
- Upgrading an existing deployment: agenix values now win over any local `.env`; put overrides in the encrypted runtime env (`lab-runtime.env.age` / `chat-runtime.env.age`), add `MINDROOM_OWNER_USER_ID` to `lab-runtime.env.age`, and replace `__MINDROOM_OWNER_USER_ID_FROM_PAIRING__` in `/var/lib/mindroom/lab/config.yaml` once with your YAML-quoted Matrix user ID (for example `"@you:mindroom.lab.mindroom.chat"`).
- Non-interactive re-runs keep existing `.age` files and verify their recipients match `secrets.nix`.
  Rekey existing secrets if the recipients changed.
  If recreating secrets, omit `--fresh-install` and restore the original values from your backup.

## 5. Preflight Check and Build the GC-Rooted Runner

Verify flake evaluation (eval-only, catches Nix errors and missing SSH key warnings) and build the runner with `--out-link runner` inside `$STATE_DIR` so host Nix garbage collection cannot remove store paths the live guest mounts over 9p:

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  cd "$REPO"
  nix flake check
  cd "$STATE_DIR"
  nix build --out-link runner "$REPO"
)
```

Expect `all checks passed!` (a `warning: Git tree ... is dirty` message is expected after steps 1–4; go back to step 1 if Nix warns that no SSH authorized keys are configured) and a `$STATE_DIR/runner` symlink pointing into `/nix/store`.
(`"$REPO"` selects `packages.x86_64-linux.default`, which is identical to `"$REPO#mindroom-microvm"`.)

## 6. Start the MicroVM

Start the microVM detached in its own session (`setsid -f`) so the shell returns immediately.
Serial console output is written to `$STATE_DIR/console.log` (mode `0600`):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  cd "$STATE_DIR"
  umask 077
  setsid -f ./runner/bin/microvm-run > "$STATE_DIR/console.log" 2>&1 < /dev/null
)
```

`microvm-run` refuses to start inside a git work tree, enforces `chmod 0700 .` and `umask 077`, and creates `0600` sparse ext4 images (`var.img`, `srv.img`, `nix-store.img`) plus `control.sock` in `$STATE_DIR`.
SSH comes up in ~30–40 seconds; first-boot git checkouts, the MindRoom Chat web UI build, and `mindroom-lab` `uv` environment install take ~2 minutes on a fast connection.
Inspect `$STATE_DIR/console.log` (`tail -n 50 "$STATE_DIR/console.log"`) if boot fails.

## 7. Verify Services and Endpoints

Pin the VM host key (clearing any stale `[127.0.0.1]:2222` entry via `ssh-keygen -R '[127.0.0.1]:2222'` when redeploying), wait for first-boot services, and verify systemd status plus forwarded HTTP endpoints (adjust `2222`/`8080` or the runtime unit list if you changed `forwardPorts` or the runtime toggles):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  install -d -m 700 ~/.ssh
  ssh-keygen -R '[127.0.0.1]:2222' >/dev/null 2>&1 || true
  echo "[127.0.0.1]:2222 $(cat "$STATE_DIR/ssh/ssh_host_ed25519_key.pub")" >> ~/.ssh/known_hosts

  # Wait for SSH and all first-boot services (checkouts + UI build + mindroom-lab uv install).
  SSH_ERR="$(mktemp)"
  trap 'rm -f "$SSH_ERR"' EXIT
  if ! timeout 600 bash -c '
    until ssh -n -o BatchMode=yes -o ConnectTimeout=5 -p 2222 mindroom@127.0.0.1 \
      "systemctl is-active -q tuwunel && systemctl is-active -q caddy && systemctl is-active -q mindroom-chat-ui && systemctl is-active -q mindroom-lab" 2>"$1" \
      && curl -sf -H "Host: chat.lab.mindroom.chat" http://127.0.0.1:8080/ >/dev/null; do
      grep -qE "Connection refused|Connection reset|Connection closed|kex_exchange_identification|timed out" "$1" 2>/dev/null || cat "$1" >&2
      sleep 10
    done
  ' _ "$SSH_ERR"; then
    echo "Timed out waiting for microVM services. Last SSH error:" >&2
    cat "$SSH_ERR" >&2
    echo "See $STATE_DIR/console.log for boot output." >&2
    exit 1
  fi

  ssh -o BatchMode=yes -p 2222 mindroom@127.0.0.1 'systemctl --failed --no-pager && systemctl is-active tuwunel caddy mindroom-chat-ui mindroom-lab'
  printf '%.200s\n' "$(curl -fsS -H 'Host: mindroom.lab.mindroom.chat' http://127.0.0.1:8080/_matrix/client/versions)"
  curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: chat.lab.mindroom.chat' http://127.0.0.1:8080/
)
```

Expect:

- `0 loaded units listed.`
- Four `active` lines (`tuwunel`, `caddy`, `mindroom-chat-ui`, `mindroom-lab`)
- Matrix version JSON (`{"versions":[...]}`)
- `200`

Inspect logs or retry a transient network failure if any unit fails:

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
tail -n 50 "$STATE_DIR/console.log"
ssh -o BatchMode=yes -p 2222 mindroom@127.0.0.1 'journalctl -u mindroom-lab -u mindroom-chat-ui-build -u tuwunel -n 100 --no-pager'
ssh -o BatchMode=yes -p 2222 mindroom@127.0.0.1 'sudo systemctl restart git-checkout-mindroom-chat.service mindroom-chat-ui-build.service mindroom-chat-ui.service'
```

## 8. Register a Local Lab User and Verify an Agent Reply

On first boot, `mindroom-lab` runs `mindroom config init --no-input --matrix-server self-hosted --provider openai` (filling your owner ID from `MINDROOM_OWNER_USER_ID` in `lab-runtime.env.age`), registers its agents (`@mindroom_user`, `@mindroom_router`, `@mindroom_mind`) on local Tuwunel, and initializes `/var/lib/mindroom/lab` as a Git repository, with an initial commit on fresh deployments (an upgraded state dir is left unstaged for review).
Register the owner Matrix account, restart `mindroom-lab` so it invites you to the `personal` room, accept the invite, and verify a live reply from `@mindroom_mind` (requires a valid LLM provider key from step 4):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
ssh -o BatchMode=yes -p 2222 mindroom@127.0.0.1 bash -s <<'EOF'
set -euo pipefail
strip_quotes() {
  local v="$1"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "$v"
}
SERVER_NAME=$(strip_quotes "$(sudo awk -F= '$1=="MATRIX_SERVER_NAME"{sub(/^[^=]*=/,""); print; exit}' /run/agenix/lab-runtime-env | tr -d '\r')")
SERVER_NAME="${SERVER_NAME:-mindroom.lab.mindroom.chat}"
OWNER_ID=$(strip_quotes "$(sudo awk -F= '$1=="MINDROOM_OWNER_USER_ID"{sub(/^[^=]*=/,""); print; exit}' /run/agenix/lab-runtime-env | tr -d '\r')")
if [ -z "$OWNER_ID" ] || [ "$OWNER_ID" = "__MINDROOM_OWNER_USER_ID_FROM_PAIRING__" ]; then
  echo "MINDROOM_OWNER_USER_ID is unset or still a placeholder in /run/agenix/lab-runtime-env; set it to @<user>:$SERVER_NAME and re-deploy before registering." >&2
  exit 1
fi
if grep -qF "__MINDROOM_OWNER_USER_ID_FROM_PAIRING__" /var/lib/mindroom/lab/config.yaml; then
  echo "/var/lib/mindroom/lab/config.yaml still contains __MINDROOM_OWNER_USER_ID_FROM_PAIRING__; replace it with \"$OWNER_ID\" and restart mindroom-lab before registering." >&2
  exit 1
fi
case "$OWNER_ID" in
  @*:* ) ;;
  *)
    echo "Invalid MINDROOM_OWNER_USER_ID '$OWNER_ID' (expected @<user>:$SERVER_NAME)." >&2
    exit 1
    ;;
esac
OWNER_DOMAIN="${OWNER_ID#*:}"
if [ "$OWNER_DOMAIN" != "$SERVER_NAME" ]; then
  echo "MINDROOM_OWNER_USER_ID domain '$OWNER_DOMAIN' does not match MATRIX_SERVER_NAME '$SERVER_NAME'." >&2
  exit 1
fi
USER_LOCALPART="${OWNER_ID#@}"
USER_LOCALPART="${USER_LOCALPART%%:*}"
PASSWORD=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
TOKEN=$(sudo cat /run/agenix/registration-token)
SESSION=$(curl -sS -X POST http://127.0.0.1:8008/_matrix/client/v3/register \
  -H 'Content-Type: application/json' \
  -d "$(jq -cn --arg u "$USER_LOCALPART" --arg p "$PASSWORD" '{username:$u,password:$p}')" | jq -r .session)
REG=$(jq -cn --arg u "$USER_LOCALPART" --arg p "$PASSWORD" --arg s "$SESSION" --arg t "$TOKEN" \
  '{username:$u,password:$p,auth:{type:"m.login.registration_token",token:$t,session:$s}}' | \
  curl -sS -X POST http://127.0.0.1:8008/_matrix/client/v3/register -H 'Content-Type: application/json' -d @-)
unset TOKEN
USER_ID=$(printf '%s' "$REG" | jq -r '.user_id // empty')
ACCESS_TOKEN=$(printf '%s' "$REG" | jq -r '.access_token // empty')
if [ "$USER_ID" != "$OWNER_ID" ] || [ -z "$ACCESS_TOKEN" ]; then
  echo "Registration failed (got '${USER_ID:-<empty>}')" >&2
  exit 1
fi
(umask 077 && printf '%s\n' "$PASSWORD" > "$HOME/.lab-user-password")
unset PASSWORD
printf 'Registered %s (password saved in ~/.lab-user-password, mode 0600)\n' "$USER_ID"

# Restart mindroom-lab so it invites the newly registered owner to the personal room.
sudo systemctl restart mindroom-lab

# Wait for the invite to the personal room, join it, and send a test prompt.
ROOM_ID=""
for _ in $(seq 1 60); do
  ROOM_ID=$(curl -sS -H "Authorization: Bearer $ACCESS_TOKEN" \
    'http://127.0.0.1:8008/_matrix/client/v3/sync?timeout=2000' | \
    jq -r '
      ((.rooms.invite // {}) | to_entries | map(select(any(.value.invite_state.events[]?; .type == "m.room.name" and (.content.name // "" | ascii_downcase) == "personal"))) | .[0].key)
      // empty
    ')
  [ -n "$ROOM_ID" ] && break
  sleep 2
done
[ -n "$ROOM_ID" ] || { echo "Timed out waiting for personal room invite" >&2; exit 1; }

ENC_ROOM=$(jq -rn --arg r "$ROOM_ID" '$r|@uri')
curl -sfS -X POST -H "Authorization: Bearer $ACCESS_TOKEN" -H 'Content-Type: application/json' \
  -d '{}' "http://127.0.0.1:8008/_matrix/client/v3/join/$ENC_ROOM" >/dev/null
sleep 2
curl -sfS -X PUT -H "Authorization: Bearer $ACCESS_TOKEN" -H 'Content-Type: application/json' \
  -d '{"msgtype":"m.text","body":"@mindroom_mind reply with exactly: MICROVM-OK","m.mentions":{"user_ids":["@mindroom_mind:mindroom.lab.mindroom.chat"]}}' \
  "http://127.0.0.1:8008/_matrix/client/v3/rooms/$ENC_ROOM/send/m.room.message/test-$(date +%s)" >/dev/null

# Poll for @mindroom_mind's reply (handles both initial messages and streaming edits).
REPLY=""
for _ in $(seq 1 45); do
  REPLY=$(curl -sS -H "Authorization: Bearer $ACCESS_TOKEN" \
    "http://127.0.0.1:8008/_matrix/client/v3/rooms/$ENC_ROOM/messages?dir=b&limit=20" | \
    jq -r '.chunk[]
      | select(.type == "m.room.message" and .sender == "@mindroom_mind:mindroom.lab.mindroom.chat")
      | (.content."m.new_content".body // .content.body // "")
      | select(contains("MICROVM-OK"))' | head -n 1)
  [ -n "$REPLY" ] && break
  sleep 2
done
unset ACCESS_TOKEN
[ -n "$REPLY" ] || { echo "Timed out waiting for @mindroom_mind reply" >&2; exit 1; }
printf 'Reply from @mindroom_mind: %s\n' "$REPLY"
EOF
```

Expect `Registered @you:mindroom.lab.mindroom.chat ...` followed by `Reply from @mindroom_mind: MICROVM-OK`.

Notes for browser login and TLS:

- When signing in through MindRoom Chat (which defaults to hosted `mindroom.chat`), enter the lab homeserver `https://mindroom.lab.mindroom.chat` (served through your TLS proxy) before logging in.
  The raw forwarded `http://127.0.0.1:8080` is not a homeserver URL: Caddy routes by hostname.
- The site domain serves Matrix, Tuwunel sign-in, discovery, and (with only the lab runtime enabled) the Connections portal, but never the lab dashboard.
- Nothing inside this VM terminates TLS, so put a TLS-terminating reverse proxy in front of `127.0.0.1:8080` (see [TLS Model](#tls-model)).

## 9. Stop, Reboot, and Update

Shut down cleanly so the ext4 volumes (`var.img`, `srv.img`, `nix-store.img`) unmount cleanly (`microvm-shutdown` blocks until QEMU exits):

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  cd "$STATE_DIR"
  ./runner/bin/microvm-shutdown
)
```

Re-running step 6 from `$STATE_DIR` reuses all persistent volumes: SSH host key, git checkouts, built MindRoom Chat UI (no rebuild on second boot), Tuwunel database/accounts, guest-installed Nix store paths and DB, and multi-boot journals survive intact.

Pinned versions live in [hosts/mindroom/constants.nix](hosts/mindroom/constants.nix) (bumped daily by `.github/workflows/update-pins.yml`, or locally via `./scripts/update-pins.sh`).
To apply updates:

```bash
REPO=~/microvm-nixos STATE_DIR=~/.local/state/mindroom-microvm
(
  set -euo pipefail
  git -C "$REPO" pull
  cd "$STATE_DIR"
  ./runner/bin/microvm-shutdown
  nix build --out-link runner "$REPO"
  umask 077
  setsid -f ./runner/bin/microvm-run > "$STATE_DIR/console.log" 2>&1 < /dev/null
)
```

Checkouts with uncommitted local changes are never touched by updates.

## Reference

### Services and Ports

| Service | Purpose | Port |
| --- | --- | --- |
| `tuwunel` | Local Matrix homeserver (MindRoom Tuwunel fork, pinned release binary) | 8008 (loopback) |
| `caddy` | HTTP reverse proxy / routing for the public hostnames | 80 |
| `mindroom-chat-ui` | MindRoom Chat web client (built in-guest on first boot) | 8090 (all interfaces; not open in the guest firewall) |
| `mindroom-lab` | MindRoom agent runtime — local homeserver (optional, default on) | 8765 (loopback; only Connections and OAuth callback and success pages are proxied in lab-only mode) |
| `mindroom-chat` | MindRoom agent runtime — hosted mindroom.chat (optional, default off) | 8766 (loopback; proxied by Caddy when enabled) |
| `git-checkout-*` | Keep the MindRoom and MindRoom Chat checkouts at the pinned revisions | — |

### Guest Architecture and Storage

The microVM is configured in [modules/microvm-guest.nix](modules/microvm-guest.nix) and ships Docker, Incus, distrobox, and a CLI/dev toolbox for the operator account and the agents:

- **Compute:** QEMU hypervisor, 4 vCPU, 8 GiB RAM (sized for the first-boot MindRoom Chat Vite build and `uv` installs alongside the tmpfs root).
- **Nix store:** Shares the host `/nix/store` read-only over 9p with an 8 GiB sparse ext4 writable overlay (`nix-store.img`, label `mindroom-rw`, mounting `/nix/.rw-store` and bind-mounting `/nix/.rw-store/var` onto `/nix/var/nix`) so `nix shell` / `nix develop` work inside the guest and guest-built store paths remain registered across reboots. After host Nix garbage collection, run `nix-store --verify` inside the guest if guest `nix` commands report missing paths.
- **Persistent storage:** `/var` (20 GiB sparse ext4: Tuwunel DB, MindRoom state/venvs, MindRoom Chat checkout/build, journals, Docker/Incus) and `/srv` (4 GiB sparse ext4: MindRoom source checkout) live as `0600` images inside your private `0700` state directory outside the repo, with a pinned `microvm.machineId` so journals survive reboots.
- **Identity & secrets:** A pre-generated SSH host key in `$STATE_DIR/ssh` is mounted read-only early in boot (`neededForBoot = true`), so `agenix` decrypts secrets on first boot and `sshd` keeps a stable host identity across reboots without placing key material in the git checkout.
- **Networking:** QEMU user networking forwarding host loopback `127.0.0.1:8080 -> 80` (Caddy) and `127.0.0.1:2222 -> 22` (SSH).
- **Virtualization inside the VM:** Docker, Incus, and distrobox from [modules/virtualization.nix](modules/virtualization.nix) are enabled; nested KVM/libvirt is disabled by default (`virtualisation.libvirtd.enable = true` can be added if nested KVM is enabled on the host and QEMU guest).
- **Flake outputs:** `flake.nix` is a single-target flake exposing `nixosConfigurations.mindroom`, `packages.x86_64-linux.{default,mindroom-microvm,ragenix}`, and eval-only `checks.x86_64-linux.mindroom`.

### Runtimes and Secrets

MindRoom runs as up to two independent instances of the same application, toggled in [hosts/mindroom/default.nix](hosts/mindroom/default.nix):

- **lab** (`mindroom.runtime.lab.enable`, default `true`): agents that register and log in on the **local Tuwunel homeserver inside this VM**, using the registration token created during secret bootstrap. Self-contained — this is the default.
- **chat** (`mindroom.runtime.chat.enable`, default `false`): agents that connect out to the **hosted mindroom.chat homeserver**. Requires pairing credentials (`MINDROOM_LOCAL_CLIENT_ID/SECRET`) in `chat-runtime.env.age`, so it is off by default.

Each enabled runtime gets its own state directory, `config.yaml` (generated on first boot by `mindroom config init --no-input --matrix-server <preset> --provider openai`, filling the owner from `MINDROOM_OWNER_USER_ID`), `uv` environment, and encrypted env file; both share the two org-wide secret bundles (`agent-integrations`, `agent-tooling`).
agenix provides the runtime env; `config init`'s starter `.env` is removed on fresh init without deleting any pre-existing operator `.env`.
On first boot, the state directory is also initialized as a Git repo with a deny-by-default `.gitignore` tracking only `config.yaml`, `.gitignore`, and agent workspaces (committing a freshly generated setup, while leaving upgraded state directories unstaged for review), and the agent's workspace `AGENTS.md` instructs it to commit every setup change in the owning repo without secrets.
Secrets are only required for runtimes you enable.
Encrypted secrets and their recipient lists live in `secrets/shared/` and `hosts/mindroom/secrets/` (the repo ships placeholders only), seeded from plaintext templates in `templates/`.

### Matrix Account Sign-In

With `lab.enable = true` and `chat.enable = false`, sign in to MindRoom Chat on the lab homeserver, then go to **Settings → Agents & servers → Advanced → Computer service URL**, enter `https://mindroom.lab.mindroom.chat`, and save.
Select **Open Connections** on the **Connected accounts** tile, or open `https://mindroom.lab.mindroom.chat/connections/` in your browser.
When an agent offers `matrix_user`, select **Connect** in **Agents & tools** and approve the device code on the lab homeserver as the same Matrix user.
The current pins provide the Connections portal but predate the Matrix account controls; those controls require a MindRoom and MindRoom Chat version that support them and an agent configured with `matrix_user`.

Fresh template-based installs get a random key in `lab-runtime.env.age` because the `.env` from `mindroom config init` is removed on first boot.
The lab unit defaults `MATRIX_PUBLIC_HOMESERVER` to the HTTPS site origin in both runtime modes.
Only when the chat runtime is disabled does it default `MINDROOM_PUBLIC_URL` to the HTTPS site origin and `MINDROOM_CONNECTIONS_ALLOWED_ORIGINS` to the HTTPS Chat origin.
The agenix env files can override these defaults.
To opt in on an existing install, first plan to migrate or reconnect saved credentials and, if applicable, migrate the egress broker's CA key: enabling encryption makes existing plaintext records unreadable.
If no key is set, generate a base64-encoded 32-byte random key (`head -c 32 /dev/urandom | base64`) directly into your secret workflow without logging it.
Set `MINDROOM_CREDENTIALS_ENCRYPTION_KEY` in `hosts/mindroom/secrets/lab-runtime.env.age` with `nix shell .#ragenix -c ragenix --rules hosts/mindroom/secrets/secrets.nix --edit hosts/mindroom/secrets/lab-runtime.env.age` from the repo root, then apply the updated secret.
Keep the original key if already configured, including when restoring ciphertext or rekeying `.age` files.

The lab dashboard remains reachable locally or over an SSH tunnel to port 8765 without an API key; do not publicly forward that port.
With only the lab runtime enabled, OAuth authorize and reset links on the site redirect to `http://localhost:8765` with their query intact, so they work only from a browser on the guest or through an SSH tunnel listening on local port 8765.
Register `https://mindroom.lab.mindroom.chat/api/oauth/<provider>/callback` with the provider for new lab connections that use the public callback, and check any existing provider-specific redirect URI overrides.
Keep the TLS proxy trusted and omit URL queries and the `Referer` and `Location` headers from logs and traces for both the site and chat domains because sign-in URLs can carry codes and tokens.
With `chat.enable = true`, the chat runtime retains its catch-all on port 8766, so the site does not serve the lab Connections portal or lab OAuth routes.
In this mode lab dashboard OAuth keeps its local default; do not override it to use the site domain for lab callbacks.

### Security Model and Hardening

The microVM is the security boundary, and everything inside it is deliberately trusted:
the agents run as the operator account, which has passwordless sudo, Docker, and Incus access (with `/run/wrappers/bin` on `PATH` so the agent shell tool can run `sudo` directly), so **agents have full root inside the guest by design**.
Treat the VM as expendable, and do not put anything inside it that the agents must not touch.

- **Network exposure:** The guest firewall opens TCP 80 (Caddy), TCP 22 (SSH), and UDP 60000–61000 (mosh); Tuwunel and the runtime APIs listen on loopback. On the host, QEMU forwards only host loopback `127.0.0.1:8080 -> 80` and `127.0.0.1:2222 -> 22`.
- **Default host-isolation caveats:**
  - QEMU user (SLIRP) networking lets the guest reach the host's `127.0.0.1` loopback services via `10.0.2.2`.
  - The 9p `ro-store` share exposes the host's entire `/nix/store` to the guest.
  - Run the defaults only on a host without sensitive loopback-only services or secrets in `/nix/store`.
- **Hardening options:** To isolate the guest from host loopback services and the host `/nix/store`, edit [modules/microvm-guest.nix](modules/microvm-guest.nix) to:
  1. Set `microvm.storeOnDisk = true` **and remove the `ro-store` entry from `microvm.shares` (keeping `ssh-host-key`)** so `/nix/.ro-store` is not defined twice (the writable overlay uses label `mindroom-rw`, avoiding collision with `storeOnDisk`'s `nix-store` label).
  2. Switch `microvm.interfaces` from `type = "user"` to `tap` networking (eliminating SLIRP `10.0.2.2` access): remove `microvm.forwardPorts` (which requires a `user` interface), configure the host-side TAP device/bridge, and connect to the VM's network address instead of the loopback `127.0.0.1:8080`/`2222` `curl`/`ssh` commands in the runbook above.

### TLS Model

Caddy binds **port 80 only**, and QEMU only forwards host loopback `127.0.0.1:8080 -> 80` and `127.0.0.1:2222 -> 22`.
An external TLS-terminating reverse proxy (such as Traefik or Caddy on the host) owns the public certificates for `*.lab.mindroom.chat` and forwards plain HTTP to `127.0.0.1:8080`; the Matrix `.well-known` responses advertise `https://` URLs on that assumption.
Preserve the public Host header and forward `/_matrix/*`, `/_tuwunel/*`, `/.well-known/openid-configuration`, `/.well-known/matrix/client`, and `/.well-known/matrix/server` on the site domain to Caddy.
For lab Connections, also forward `/connections`, `/connections/*`, `/api/connections`, `/api/connections/*`, and `GET` for `/api/oauth/<provider>/callback` and `/api/oauth/<provider>/success` to Caddy.
Forward `GET` and `HEAD` for `/api/oauth/<provider>/authorize` and `/api/oauth/<provider>/reset` to Caddy so it can redirect them to loopback without serving any dashboard content.
Do not expose other lab API routes.
The browser must reach the public HTTPS issuer for device approval.
When the issuer matches `MATRIX_PUBLIC_HOMESERVER`, MindRoom versions that support this setting send device registration and polling requests to `MATRIX_HOMESERVER` on loopback.
Versions with Matrix device login that predate this setting also need the lab runtime to reach the public HTTPS issuer.
Do not expose the forwarded HTTP port directly to the internet without a TLS-terminating reverse proxy in front.

### Version Pinning and Updates

Everything that runs is pinned in [hosts/mindroom/constants.nix](hosts/mindroom/constants.nix): the Tuwunel release (`tuwunelVersion` + `tuwunelArchiveHash`) and the exact commits of the MindRoom and MindRoom Chat checkouts (`mindroomRev`, `mindroomChatRev`).
The daily [update-pins](.github/workflows/update-pins.yml) GitHub workflow bumps all three to the latest upstream and pushes only after `nix flake check` passes; run [scripts/update-pins.sh](scripts/update-pins.sh) to do the same locally.

Applying an update is `git pull`, `./runner/bin/microvm-shutdown`, `nix build --out-link runner "$REPO"`, and restarting detached with `setsid -f ./runner/bin/microvm-run > "$STATE_DIR/console.log" 2>&1 < /dev/null` (see [step 9](#9-stop-reboot-and-update)).
On the next boot, clean checkouts move to the new pinned commits and a MindRoom Chat pin bump rebuilds the web UI automatically.
When the MindRoom checkout moves, its ignored `frontend/dist` is cleared so the runtime rebuilds it using Bun on startup.
Checkouts with uncommitted local changes and their frontend assets are left untouched.

### Customization Points

- [hosts/mindroom/default.nix](hosts/mindroom/default.nix): runtime toggles, operator SSH keys, state paths
- [modules/microvm-guest.nix](modules/microvm-guest.nix): vCPU/RAM, forwarded host ports, volume sizes, `machineId`, `storeOnDisk`/`tap` hardening
- [hosts/mindroom/constants.nix](hosts/mindroom/constants.nix): public domains, Tuwunel release pin, and MindRoom/MindRoom Chat commit pins
- Per-service host configuration in `hosts/mindroom/`: `caddy.nix`, `mindroom-chat.nix`, `mindroom.nix`, `networking.nix`, `tuwunel.nix`

Changing the public domains in `constants.nix` is not enough by itself: `MATRIX_SERVER_NAME` and `MINDROOM_OWNER_USER_ID` inside `lab-runtime.env.age` must match, and MindRoom Chat bakes its homeserver defaults into its own build, so a full domain change also needs a matching client-side change.

### What Was Verified

Verified end-to-end on 2026-11-23 by booting a fresh microVM on an `x86_64-linux` NixOS host with `/dev/kvm`, executing each runbook block as it stood then in a separate fresh shell (with `microvm.forwardPorts` adjusted because `8080`/`2222` were bound on the test host):

- Flake evaluation (`nix flake check`), Nix formatting (`nixfmt --check`), `shellcheck`, and `microvm.storeOnDisk = true` evaluation (with the `ro-store` share removed)
- Private state directory creation outside the git work tree, git work-tree guards, `0700`/`0600` permissions, tmpfs-only non-interactive secret bootstrap, and first-boot `agenix` decryption
- GC-rooted runner build, detached launch via `setsid -f` logging to `console.log`, and all guest services (`tuwunel`, `caddy`, the MindRoom Chat web UI service, `mindroom-lab`, `docker`, `incus`, `sshd`) active with `systemctl --failed` empty
- Forwarded HTTP access to the Matrix client API, cross-origin `/.well-known/matrix/client` discovery (`Access-Control-Allow-Origin: *`), and MindRoom Chat web UI (HTTP 200, plus headless Chromium rendering the UI and reading `/.well-known/matrix/client` cross-origin)
- Local Tuwunel agent registration, local lab user registration, and a live LLM reply from `@mindroom_mind`
- Clean shutdown and offline-safe reboot persistence: same SSH host key, git checkout units skipping fetch when already at the pinned commit, no MindRoom Chat UI rebuild, multi-boot persistent journal, persisted Tuwunel user/room history, and offline `nix path-info` for a store path built on boot 1
- Pin-bump update across reboot: changing `mindroomRev` to an older commit, rebuilding the runner, and rebooting moved `/srv/mindroom` to the new pin

Not verified: the optional `chat` runtime against hosted `mindroom.chat`, an external TLS-terminating reverse proxy, and booting with `storeOnDisk`/`tap` hardening (only `storeOnDisk` evaluation was checked).
