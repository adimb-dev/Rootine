#!/usr/bin/env bash
set -euo pipefail

check_cmd() { command -v "$1" &>/dev/null; }

if ! check_cmd wg; then
  echo "Error: wireguard-tools is required."
  case "$(uname -s)" in
    Darwin) echo "  brew install wireguard-tools" ;;
    Linux)  echo "  apt install wireguard-tools" ;;
    *)      echo "  See: https://www.wireguard.com/install/" ;;
  esac
  exit 1
fi

HAS_QRENCODE=false
check_cmd qrencode && HAS_QRENCODE=true

SEP="─────────────────────────────────────────────────────────────────"

echo "Peer type:"
echo "  1) admin      — SSH + private apps + monitoring  (10.0.1.x)"
echo "  2) guest      — private apps only                (10.0.2.x)"
echo "  3) ci_deploy  — CI/CD pipeline peer, with its own SSH keypair (10.0.3.x)"
read -rp "Type [1/2/3]: " ROLE_CHOICE

case "$ROLE_CHOICE" in
  1) ROLE=admin; SUBNET_HINT="10.0.1" ;;
  2) ROLE=guest; SUBNET_HINT="10.0.2" ;;
  3) ROLE=ci_deploy; SUBNET_HINT="10.0.3" ;;
  *) echo "Invalid choice."; exit 1 ;;
esac

if [[ "$ROLE" == ci_deploy ]]; then
  read -rp "Site name (e.g. myapp): " SITE_NAME
  read -rp "Environment (e.g. staging, production): " ENV_NAME
  PEER_NAME="ci-${SITE_NAME}-${ENV_NAME}"
  RESULT_NAME="${SITE_NAME}-${ENV_NAME}"
  VAR_SITE="${SITE_NAME//-/_}"
  VAR_ENV="${ENV_NAME//-/_}"
else
  read -rp "Peer name (e.g. alice, phone): " PEER_NAME
  RESULT_NAME="$PEER_NAME"
fi

echo ""
read -rp "Peer IP (e.g. ${SUBNET_HINT}.2): " PEER_IP
read -rp "Server public key: " SERVER_PUBKEY
read -rp "Server endpoint (e.g. vps.example.com:51820): " SERVER_ENDPOINT
if [[ "$ROLE" == ci_deploy ]]; then
  read -rp "VPS WireGuard IP [10.0.0.1]: " VPS_VPN_IP
  VPS_VPN_IP="${VPS_VPN_IP:-10.0.0.1}"
fi

RESULT_DIR="result/${RESULT_NAME}"
mkdir -p "$RESULT_DIR"

PRIVATE_KEY=$(wg genkey)
PUBLIC_KEY=$(echo "$PRIVATE_KEY" | wg pubkey)

if [[ "$ROLE" == ci_deploy ]]; then
  PSK=$(wg genpsk)

  CLIENT_CONF="[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = ${PEER_IP}/32

[Peer]
PublicKey = ${SERVER_PUBKEY}
PresharedKey = ${PSK}
Endpoint = ${SERVER_ENDPOINT}
AllowedIPs = ${VPS_VPN_IP}/32
PersistentKeepalive = 25"

  SSH_KEY_PATH="${RESULT_DIR}/ssh_${RESULT_NAME}"
  ssh-keygen -q -t ed25519 -N '' -C "ci-${SITE_NAME}-${ENV_NAME}" -f "$SSH_KEY_PATH"
  SSH_PUBKEY=$(cat "${SSH_KEY_PATH}.pub")
  SSH_PRIVKEY_INDENTED=$(sed 's/^/  /' "$SSH_KEY_PATH")

  YAML_FILE="${RESULT_DIR}/${RESULT_NAME}.yml"
  cat > "$YAML_FILE" <<YAML
# Paste into inventory/group_vars/all/vault.yml (ansible-vault edit):
vault_ci_deploy_ssh_pubkey_${VAR_SITE}_${VAR_ENV}: "${SSH_PUBKEY}"
vault_ci_deploy_ssh_privkey_${VAR_SITE}_${VAR_ENV}: |
${SSH_PRIVKEY_INDENTED}
vault_ci_deploy_wg_pubkey_${VAR_SITE}_${VAR_ENV}: "${PUBLIC_KEY}"
vault_ci_deploy_wg_privkey_${VAR_SITE}_${VAR_ENV}: "${PRIVATE_KEY}"
vault_ci_deploy_wg_psk_${VAR_SITE}_${VAR_ENV}: "${PSK}"

# Paste into vars/wireguard.yml (wireguard_peers):
  - name: ${PEER_NAME}
    public_key: "{{ vault_ci_deploy_wg_pubkey_${VAR_SITE}_${VAR_ENV} }}"
    psk: "{{ vault_ci_deploy_wg_psk_${VAR_SITE}_${VAR_ENV} }}"
    allowed_ip: "${PEER_IP}/32"
YAML

  # Raw key files only needed to build the YAML above — never commit them.
  rm -f "$SSH_KEY_PATH" "${SSH_KEY_PATH}.pub"

  echo ""
  echo "$SEP"
  echo " vault + wireguard.yml snippet:"
  echo "$SEP"
  cat "$YAML_FILE"
else
  CLIENT_CONF="[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = ${PEER_IP}/32
DNS = 10.0.0.1

[Peer]
PublicKey = ${SERVER_PUBKEY}
Endpoint = ${SERVER_ENDPOINT}
AllowedIPs = 10.0.0.0/16
PersistentKeepalive = 25"

  YAML_FILE="${RESULT_DIR}/${RESULT_NAME}.yml"
  cat > "$YAML_FILE" <<YAML
# Paste into vars/wireguard.yml (wireguard_peers, role: ${ROLE}):
  - name: ${PEER_NAME}
    public_key: "${PUBLIC_KEY}"
    allowed_ip: "${PEER_IP}/32"
YAML

  echo ""
  echo "$SEP"
  echo " Add to vars/wireguard.yml (role: ${ROLE}):"
  echo "$SEP"
  cat "$YAML_FILE"
fi

echo ""
echo "$SEP"
echo " Client config:"
echo "$SEP"
echo "$CLIENT_CONF"

CONF_FILE="${RESULT_DIR}/${RESULT_NAME}.conf"
echo "$CLIENT_CONF" > "$CONF_FILE"
echo ""
echo "Saved to: ${CONF_FILE}"

if $HAS_QRENCODE; then
  PNG_FILE="${RESULT_DIR}/${RESULT_NAME}.png"
  qrencode -t png -o "$PNG_FILE" < "$CONF_FILE"
  echo "QR code saved to: ${PNG_FILE}"
  echo ""
  echo "$SEP"
  echo " QR code:"
  echo "$SEP"
  qrencode -t ansiutf8 < "$CONF_FILE"
else
  echo ""
  echo "Tip: install qrencode to also generate a QR code."
  case "$(uname -s)" in
    Darwin) echo "  brew install qrencode" ;;
    Linux)  echo "  apt install qrencode" ;;
  esac
fi

echo ""
echo "Everything saved under: ${RESULT_DIR}/"
if [[ "$ROLE" == ci_deploy ]]; then
  echo "This folder holds plaintext secrets (SSH + WG private keys, PSK)."
  echo "Paste ${RESULT_NAME}.yml into vault.yml / wireguard.yml, then delete the folder:"
  echo "  rm -rf ${RESULT_DIR}"
else
  echo "Run ansible-playbook after adding the peer to vars/wireguard.yml."
fi
