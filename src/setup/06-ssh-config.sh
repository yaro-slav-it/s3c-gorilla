# 06-ssh-config.sh — sanity-check ~/.ssh/config against the layout in docs/01-SETUP_GUIDE.md §4.
section "[6/11] SSH config"

SSH_CONFIG="$HOME/.ssh/config"
_ssh_cfg_ok=true

_ssh_cfg_recommend() {
 item "Recommended (store it in the vault as SSH/ssh-config, attachment 'config'):"
 item "Host github.com            # specific hosts FIRST"
 item "    User git"
 item "Host *                     # catch-all LAST"
 item "    User root"
 item "    IdentityAgent SSH_AUTH_SOCK"
 item "    HashKnownHosts yes"
 item "    ServerAliveInterval 60"
 item "    ServerAliveCountMax 3"
 item "Then: s3c-gorilla ssh-config install — and open a new terminal tab."
 item "Step by step: docs/01-SETUP_GUIDE.md → '4. SSH config'"
}

if [[ ! -f "$SSH_CONFIG" ]]; then
 warn "No ~/.ssh/config yet"
 _ssh_cfg_recommend
else
 # The key lives in the vault — these lines point ssh at disk keys / the macOS Keychain instead.
 if grep -qiE '^[[:space:]]*(AddKeysToAgent|UseKeychain|IdentityFile)[[:space:]]' "$SSH_CONFIG"; then
 warn "Remove AddKeysToAgent / UseKeychain / IdentityFile lines — your key is in the vault"
 _ssh_cfg_ok=false
 fi
 # A fixed agent path works on one Mac only; the literal SSH_AUTH_SOCK follows each Mac's agent.
 if grep -iE '^[[:space:]]*IdentityAgent[[:space:]]' "$SSH_CONFIG" | grep -qvi 'SSH_AUTH_SOCK'; then
 warn "IdentityAgent points at a fixed path — change it to: IdentityAgent SSH_AUTH_SOCK"
 _ssh_cfg_ok=false
 fi
 # ssh keeps the first value it finds: a catch-all with a User placed above other hosts overrides theirs.
 if awk 'tolower($1)=="host" { inStar = ($2=="*" && NF==2); if (starUser) later=1; next }
 inStar && tolower($1)=="user" { starUser=1 }
 END { exit !later }' "$SSH_CONFIG"; then
 warn "'Host *' with a User is above other hosts — move it to the bottom, or it overrides their User"
 _ssh_cfg_ok=false
 fi
 if $_ssh_cfg_ok; then success "Looks good"; else _ssh_cfg_recommend; fi
fi
unset _ssh_cfg_ok
true
