# import-ssh-keys.sh — shared SSH key-import helper (NOT a numbered step; sourced by
# 10-ssh-mode.sh). Chip-wrap + password modes differ only in the keys.json "mode" field and
# what happens after import, so the loop itself lives here once (HR #16).
#
# _import_ssh_keys <json_mode>: find ~/.ssh/id_* → pick → back up ~/.ssh → import each into
# the kdbx → write keys.json with the given mode → optionally delete the plaintext.
# Returns 1 only on a wrong-passphrase abort. Uses SCRIPT_DIR/DB_PATH/PUB_DIR/KEYS_JSON.
# _vault_key_pub <pw> <name> — "type base64" public half of the vault's SSH/<name> key, or
# empty when the entry doesn't exist. Staged in a 0600 temp file (ssh-keygen refuses a pipe).
_vault_key_pub() {
 local tmp out
 tmp="$(mktemp)"; chmod 600 "$tmp"
 echo "$1" | keepassxc-cli attachment-export "$DB_PATH" "SSH/$2" "$2" --stdout -q 2>/dev/null > "$tmp"
 [[ -s "$tmp" ]] && out=$(ssh-keygen -y -P '' -f "$tmp" 2>/dev/null | awk '{print $1" "$2}')
 rm -f "$tmp"   # scratch copy of a PRIVATE key — delete for good, never to the Trash
 printf '%s' "$out"
}

_import_ssh_keys() {
 local json_mode="$1"
 info "Importing existing SSH keys into kdbx (mode: $json_mode)."
 local -a KEYS=()
 local f
 for f in "$HOME/.ssh/id_"*; do
 [[ -f "$f" ]] || continue
 [[ "$f" == *.pub ]] && continue
 KEYS+=("$f")
 done
 if [[ ${#KEYS[@]} -eq 0 ]]; then
 skip "No SSH private keys in ~/.ssh/ — generate one with: ssh-keygen -t ed25519"
 return 0
 fi
 item "Found SSH keys:"
 local i
 for i in "${!KEYS[@]}"; do
 printf "%b%s%b   %d) %s\n" "$C7" "$TREE_MID" "$RESET" $((i+1)) "$(basename "${KEYS[$i]}")"
 done
 local sel
 ask_line "Import which? [comma-sep, 'a'=all, 's'=skip, Enter=1]:" sel 1
 local -a SELECTED=()
 if [[ "$sel" == "s" ]]; then
 skip "SSH key import skipped"; return 0
 elif [[ "$sel" == "a" ]]; then
 SELECTED=("${KEYS[@]}")
 else
 local idx
 IFS=',' read -ra indices <<< "$sel"
 for idx in "${indices[@]}"; do
 idx="${idx// /}"
 if [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx <= ${#KEYS[@]} )); then
 SELECTED+=("${KEYS[$((idx-1))]}")
 fi
 done
 fi
 [[ ${#SELECTED[@]} -eq 0 ]] && return 0

 # Prompt master pw interactively (no blob-retrieve anymore).
 source "$SCRIPT_DIR/src/lib/godfather.sh" 2>/dev/null
 command -v show_godfather &>/dev/null && show_godfather master
 local GORILLA_PW
 printf "%b%s %b🔐 KeePass master password: " "$C7" "$TREE_MID" "$RESET"
 read -rs GORILLA_PW
 echo ""

 echo "$GORILLA_PW" | keepassxc-cli mkdir "$DB_PATH" "SSH" -q &>/dev/null || true

 # I-c: don't pile up timestamped backups on re-runs. If every selected key is already in the
 # vault AND a prior backup exists, reuse it instead of copying ~/.ssh again.
 local _already=1 _k _n _prev BACKUP_DIR
 for _k in "${SELECTED[@]}"; do
 _n=$(basename "$_k")
 echo "$GORILLA_PW" | keepassxc-cli show "$DB_PATH" "SSH/$_n" -q &>/dev/null || { _already=0; break; }
 done
 _prev=$(ls -dt "$HOME"/.ssh.bak-* 2>/dev/null | head -1)
 if (( _already )) && [[ -n "$_prev" ]]; then
 BACKUP_DIR="$_prev"
 info "Selected keys already in the vault — reusing backup $BACKUP_DIR (no new copy)."
 else
 BACKUP_DIR="$HOME/.ssh.bak-$(date +%Y%m%d-%H%M%S)"
 # 2>/dev/null: ~/.ssh often holds agent sockets that cp can't copy — the warning would
 # break the tree, and we don't need the sockets in the backup anyway (keys still copy).
 cp -R "$HOME/.ssh" "$BACKUP_DIR" 2>/dev/null
 chmod -R go-rwx "$BACKUP_DIR"
 success "Backed up ~/.ssh/ → $BACKUP_DIR"
 fi

 local entries_for_json=""
 local key name entry key_type _up newkey
 local -a UPGRADED_PUBS=()
 for key in "${SELECTED[@]}"; do
 name=$(basename "$key")
 local _mode _err _disk_pub _vault_pub
 # Never silently replace a key already in the vault: same key → skip, different → ask.
 # Runs BEFORE the RSA + passphrase prompts and compares via the .pub file, so a key restored from
 # the pre-import backup (still passphrase-protected) is recognised without any prompt.
 _vault_pub=$(_vault_key_pub "$GORILLA_PW" "$name")
 if [[ -n "$_vault_pub" ]]; then
 _disk_pub=$(awk '{print $1" "$2}' "${key}.pub" 2>/dev/null)
 if [[ "$_vault_pub" == "$_disk_pub" ]]; then
 info "'$name' is already in the vault (same key) — kept as is."
 printf '%s\n' "$_vault_pub" > "$PUB_DIR/$name.pub"   # the agent lists keys from this file
 entries_for_json+="  {\"name\": \"$name\", \"mode\": \"$json_mode\", \"keyType\": \"$(awk '{print $1}' <<< "$_vault_pub")\"},"
 continue
 fi
 warn "The vault already holds a DIFFERENT key as SSH/$name."
 if ! confirm "Replace the vault key with ~/.ssh/$name?" n; then
 info "Kept the vault's SSH/$name."
 printf '%s\n' "$_vault_pub" > "$PUB_DIR/$name.pub"
 entries_for_json+="  {\"name\": \"$name\", \"mode\": \"$json_mode\", \"keyType\": \"$(awk '{print $1}' <<< "$_vault_pub")\"},"
 continue
 fi
 fi
 # RSA keep-or-upgrade (#RSA). The agent signs RSA fine now, but Ed25519 is smaller +
 # faster, so offer a one-shot in-place upgrade. Upgrade = generate a fresh Ed25519 and
 # import THAT instead; you then ssh-copy-id its pubkey (printed at the end) to each server.
 if [[ "$(awk '{print $1}' "${key}.pub" 2>/dev/null)" == "ssh-rsa" ]]; then
 warn "'$name' is an RSA key. It works as-is (the agent signs RSA), but Ed25519 is smaller + faster."
 local _up
 ask_line "Keep RSA (k) or upgrade to a new Ed25519 (u)? [k/u, Enter=k]" _up k
 if [[ "$_up" =~ ^[Uu]$ ]]; then
 newkey="$HOME/.ssh/id_s3c_ed25519"
 [[ -e "$newkey" ]] && newkey="$HOME/.ssh/id_s3c_ed25519_$(date +%s)"
 if ssh-keygen -t ed25519 -N '' -C "s3c-gorilla upgrade from $name" -f "$newkey" &>/dev/null; then
 key="$newkey"; name=$(basename "$newkey")
 UPGRADED_PUBS+=("$newkey.pub")
 success "Generated $name — add its pubkey to each server (printed at the end)."
 else
 warn "ssh-keygen failed — keeping the RSA key."
 fi
 fi
 fi
 entry="SSH/$name"
 # ssh-keygen refuses a key others can read ("bad permissions") — that used to be misreported
 # as a passphrase. ssh needs 0600 anyway, so tighten it and say so.
 _mode=$(stat -f '%Lp' "$key" 2>/dev/null)
 if [[ -n "$_mode" && "$_mode" != 600 && "$_mode" != 400 ]]; then
 chmod 600 "$key"
 info "'$name' was readable by others ($_mode) — set to 600 (ssh refuses it otherwise)."
 fi
 # Strip passphrase only when ssh-keygen actually says it's a passphrase; any other load
 # failure (corrupt / not a key) is reported as-is and the key is skipped.
 if ! _err=$(ssh-keygen -y -P '' -f "$key" 2>&1 >/dev/null); then
 if [[ "$_err" != *passphrase* ]]; then
 error "Can't read '$name': ${_err:-unknown error} — skipped"
 continue
 fi
 warn "Key '$name' has a passphrase — strip it now (kdbx is the new guard)?"
 if confirm "Strip?" y; then
 # >/dev/null hides ssh-keygen's "Your identification has been saved" chatter; the
 # interactive "Enter old passphrase:" still shows (it has to — you type into it).
 ssh-keygen -p -N '' -f "$key" >/dev/null || { error "wrong passphrase"; unset GORILLA_PW; return 1; }
 fi
 fi
 cp "${key}.pub" "$PUB_DIR/$name.pub" 2>/dev/null || true
 key_type=$(awk '{print $1}' "${key}.pub" 2>/dev/null)
 [[ -z "$key_type" ]] && key_type="ssh-rsa"
 echo "$GORILLA_PW" | keepassxc-cli add "$DB_PATH" "$entry" -q &>/dev/null || true
 if echo "$GORILLA_PW" | keepassxc-cli attachment-import "$DB_PATH" "$entry" "$name" "$key" -q -f &>/dev/null; then
 success "Imported $name → $entry"
 entries_for_json+="  {\"name\": \"$name\", \"mode\": \"$json_mode\", \"keyType\": \"$key_type\"},"
 else
 error "Failed to import $name"
 fi
 done
 unset GORILLA_PW

 entries_for_json="${entries_for_json%,}"
 printf '[\n%s\n]\n' "$entries_for_json" > "$KEYS_JSON"
 chmod 600 "$KEYS_JSON"
 success "Registry: $KEYS_JSON (mode: $json_mode)"

 if confirm "Delete plaintext private keys from ~/.ssh/? Backup at $BACKUP_DIR" n; then
 for key in "${SELECTED[@]}"; do
 trash "$key" &>/dev/null || mv "$key" "$HOME/.ssh/.$(basename "$key").removed.$(date +%s)"
 done
 info "Plaintext keys removed. Backup: $BACKUP_DIR"
 fi

 # Upgraded RSA → Ed25519: the new pubkey must be added to every server's authorized_keys.
 if (( ${#UPGRADED_PUBS[@]} > 0 )); then
 warn "You upgraded ${#UPGRADED_PUBS[@]} key(s) to Ed25519. Add the new pubkey to each server:"
 local pub
 for pub in "${UPGRADED_PUBS[@]}"; do
 item "  ssh-copy-id -i $pub user@yourhost   # repeat per server"
 done
 item "Until you do, those servers still expect the old RSA key."
 fi
 return 0
}

# _verify_vault_ssh_keys — confirm the vault actually holds a USABLE SSH private key the agent
# can serve. Catches the trap the user hit: a dead/half-deleted key on disk while the vault has
# nothing loadable, so `ssh` silently falls back and gets Permission denied. Prints each key's
# fingerprint so it can be matched against the server's authorized_keys.
_verify_vault_ssh_keys() {
 local pw n line fp ok=0 names=()
 printf "%b%s %b🔐 KeePass master password (verify SSH keys): " "$C7" "$TREE_MID" "$RESET"
 read -rs pw; echo ""
 [[ -z "$pw" ]] && { warn "Skipped SSH key verification (no password)."; return 0; }
 while IFS= read -r n; do [[ -n "$n" ]] && names+=("$n"); done \
 < <(echo "$pw" | keepassxc-cli ls "$DB_PATH" "SSH/" -q 2>/dev/null | grep -v '/$')
 if (( ${#names[@]} == 0 )); then
 unset pw
 warn "Vault group SSH/ is EMPTY — 'ssh' has no key to serve and will be denied."
 item "Import a real private key:  keepassxc-cli attachment-import \"\$DB\" SSH/id_rsa id_rsa ~/.ssh/id_rsa"
 return 1
 fi
 local tmp
 for n in "${names[@]}"; do
 # SSH/ also holds ssh_config attachments (env-gorilla injects them per project).
 # They are not keys — skip instead of reporting a bogus failure.
 if [[ "$n" == *ssh-config || "$n" == config ]]; then
 item "vault SSH/$n → ssh_config entry (not a key), skipped"
 continue
 fi
 # ssh-keygen -y refuses a world-readable stdin, so stage the key in a 0600 temp file.
 tmp="$(mktemp)"; chmod 600 "$tmp"
 echo "$pw" | keepassxc-cli attachment-export "$DB_PATH" "SSH/$n" "$n" --stdout -q 2>/dev/null > "$tmp"
 if line=$(ssh-keygen -yf "$tmp" 2>/dev/null) && [[ -n "$line" ]]; then
 fp=$(ssh-keygen -lf "$tmp" 2>/dev/null | awk '{print $2}')
 success "vault SSH/$n → usable private key ($fp)"
 ok=$((ok+1))
 else
 error "vault SSH/$n is NOT a usable private key (empty / public-only / corrupt) — ssh will fail."
 fi
 rm -f "$tmp"   # scratch copy of a PRIVATE key — delete for good, never to the Trash
 done
 unset pw
 if (( ok == 0 )); then
 warn "No usable SSH private key in the vault — fix this or 'ssh' won't authenticate."
 return 1
 fi
 item "Confirm each fingerprint above matches a line in the server's ~/.ssh/authorized_keys."
 return 0
}
