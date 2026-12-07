#!/usr/bin/env bash
# Banc d'essai SSE-KMS (OpenBao transit) + Object Lock — préparation.
#   ./setup-kms.sh
# - .env : SEAWEEDFS_IMAGE épinglée, BAO_DEV_TOKEN aléatoire (jamais affiché, .env gitignoré)
# - config/s3.kms.json : config/s3.json + section kms (gitignoré : contient le jeton)
# - démarre master, volume, filer, s3, admin + openbao (-dev, en mémoire)
# - active transit et crée une clé par bucket
set -euo pipefail
cd "$(dirname "$0")"

[ -f .env ] || cp .env.example .env
grep -q '^SEAWEEDFS_IMAGE=' .env && sed -i.bak 's|^SEAWEEDFS_IMAGE=.*|SEAWEEDFS_IMAGE=chrislusf/seaweedfs:4.55|' .env && rm -f .env.bak
grep -q '^BAO_DEV_TOKEN=' .env || echo "BAO_DEV_TOKEN=$(openssl rand -hex 24)" >> .env
grep -qx 'config/s3.kms.json' .gitignore || echo 'config/s3.kms.json' >> .gitignore
set -a; . ./.env; set +a

# Fournisseur KMS : OpenBao transit. cache_ttl court pour que la rotation et la panne du coffre se voient.
jq --arg token "$BAO_DEV_TOKEN" '. + {kms: {
      default_provider: "openbao",
      providers: { openbao: {
        type: "openbao", address: "http://openbao:8200", token: $token,
        transit_path: "transit", cache_enabled: true, cache_ttl: "1m" } } }}' \
   config/s3.json > config/s3.kms.json
chmod 600 config/s3.kms.json

docker compose -f compose.yml -f compose.kms.yml up -d

bao() { docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN="$BAO_DEV_TOKEN" seaweedfs-openbao bao "$@"; }
for i in $(seq 1 30); do bao status >/dev/null 2>&1 && break; sleep 1; done
bao secrets list -format=json | jq -e 'has("transit/")' >/dev/null || bao secrets enable transit >/dev/null
for key in asone-attachments-dev asone-audit-archive-dev; do
  bao read "transit/keys/$key" >/dev/null 2>&1 || bao write -f "transit/keys/$key" >/dev/null
  echo "clé transit prête : $key"
done
# Jeton de la passerelle S3 : politique restreinte (chiffrer / déchiffrer / clés de données sur asone-*,
# sans droit de création). Avec le jeton racine, transit CRÉE une clé inconnue au premier dépôt
# (--ssekms-key-id arbitraire accepté) : constaté sur le banc le 2026-11-27.
cat <<'EOF' | docker exec -i -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN="$BAO_DEV_TOKEN" seaweedfs-openbao bao policy write seaweedfs-s3 - >/dev/null
path "transit/encrypt/asone-*"   { capabilities = ["update"] }
path "transit/decrypt/asone-*"   { capabilities = ["update"] }
path "transit/datakey/*/asone-*" { capabilities = ["update"] }
path "transit/rewrap/asone-*"    { capabilities = ["update"] }
path "transit/keys/asone-*"      { capabilities = ["read"] }
EOF
S3_TOKEN=$(bao token create -policy=seaweedfs-s3 -no-default-policy -period=24h -format=json | jq -r .auth.client_token)
jq --arg t "$S3_TOKEN" '.kms.providers.openbao.token = $t' config/s3.kms.json > config/s3.kms.json.tmp
mv config/s3.kms.json.tmp config/s3.kms.json && chmod 600 config/s3.kms.json
unset S3_TOKEN
docker restart seaweedfs-s3 >/dev/null
echo "passerelle S3 sur un jeton restreint (politique seaweedfs-s3)"

for i in $(seq 1 30); do curl -s -o /dev/null http://localhost:8333 && break; sleep 1; done
echo "SeaweedFS $(docker exec seaweedfs-s3 weed version 2>/dev/null | grep -o 'version [^ ]* [^ ]* [^ ]*')"
echo "Prêt : ./test-kms-objectlock.sh"
