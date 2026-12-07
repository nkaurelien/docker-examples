#!/usr/bin/env bash
# Banc d'essai SeaweedFS (image libre) — critères décisifs de la spec 032 asone4health (US-4) :
#   A. SSE-KMS sur OpenBao transit : une clé par bucket, rotation, pas de clair sur disque
#   B. Object Lock : COMPLIANCE (suppression refusée, même admin), GOVERNANCE, legal hold
#   C. Panne du coffre (en dernier : OpenBao -dev perd ses clés au redémarrage)
# Prérequis : ./setup-kms.sh. AWS CLI via son image Docker (rien à installer).
# Aucun secret affiché. Résultat : tableau OK / ÉCHEC / INFO.
set -uo pipefail
cd "$(dirname "$0")"
set -a; . ./.env; set +a

AWS_IMAGE="${AWS_IMAGE:-amazon/aws-cli:2.17.0}"
RUN="kms-$(date +%s)"
ATT="att-$RUN"            # bucket documents (SSE-KMS)
AUD="audit-$RUN"          # bucket archives d'audit (object lock + SSE-KMS)
K_ATT=asone-attachments-dev
K_AUD=asone-audit-archive-dev
WORK=$(mktemp -d)
RESULTS=()

aws_() { docker run --rm --network seaweedfs -v "$WORK:/w" -w /w \
          -e AWS_ACCESS_KEY_ID=asone_poc_access -e AWS_SECRET_ACCESS_KEY=asone_poc_secret_change_me \
          -e AWS_DEFAULT_REGION=us-east-1 "$AWS_IMAGE" --endpoint-url http://s3:8333 "$@"; }
bao()  { docker exec -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN="$BAO_DEV_TOKEN" seaweedfs-openbao bao "$@"; }
ok()   { RESULTS+=("OK     | $1"); echo "  OK     $1"; }
ko()   { RESULTS+=("ÉCHEC  | $1 — $2"); echo "  ÉCHEC  $1 — $2"; }
info() { RESULTS+=("INFO   | $1 — $2"); echo "  INFO   $1 — $2"; }
expect_fail() { # libellé, commande… : OK seulement si le SERVEUR S3 refuse (code d'erreur S3 dans la réponse)
  local label=$1; shift; local out
  if out=$("$@" 2>&1); then ko "$label" "accepté alors qu'il devait être refusé"
  elif code=$(echo "$out" | grep -oE 'An error occurred \([A-Za-z0-9]+\)' | head -1) && [ -n "$code" ]; then ok "$label ${code#An error occurred }"
  else ko "$label" "erreur côté client, pas un refus S3 : $(echo "$out" | tail -1)"; fi; }
put_kms() { # bucket clé fichier keyid
  aws_ s3api put-object --bucket "$1" --key "$2" --body "$3" --server-side-encryption aws:kms --ssekms-key-id "$4"; }

docker pull -q "$AWS_IMAGE" >/dev/null
MARK="MARQUEUR-CLAIR-$RUN"
printf 'document médical factice %s\n' "$MARK" > "$WORK/doc.txt"
printf 'archive audit factice %s\n' "$MARK" > "$WORK/audit.txt"

echo "== A. SSE-KMS (OpenBao transit) =="
aws_ s3 mb "s3://$ATT" >/dev/null
if put_kms "$ATT" doc.txt doc.txt "$K_ATT" >/dev/null 2>"$WORK/err"; then
  H=$(aws_ s3api head-object --bucket "$ATT" --key doc.txt)
  [ "$(echo "$H" | jq -r .ServerSideEncryption)" = "aws:kms" ] && ok "A1 dépôt SSE-KMS, en-tête aws:kms" || ko "A1 en-tête SSE" "$(echo "$H" | jq -c '{ServerSideEncryption,SSEKMSKeyId}')"
  [ "$(echo "$H" | jq -r .SSEKMSKeyId)" = "$K_ATT" ] && ok "A2 clé du bucket documents = $K_ATT" || info "A2 clé renvoyée" "$(echo "$H" | jq -r .SSEKMSKeyId)"
  aws_ s3 cp "s3://$ATT/doc.txt" doc.get >/dev/null && cmp -s "$WORK/doc.txt" "$WORK/doc.get" && ok "A3 relecture identique" || ko "A3 relecture" "contenu différent ou erreur"
else ko "A1 dépôt SSE-KMS" "$(tail -1 "$WORK/err")"; fi

aws_ s3 mb "s3://$AUD-k" >/dev/null
if put_kms "$AUD-k" audit.txt audit.txt "$K_AUD" >/dev/null 2>"$WORK/err"; then
  K=$(aws_ s3api head-object --bucket "$AUD-k" --key audit.txt | jq -r .SSEKMSKeyId)
  [ "$K" = "$K_AUD" ] && ok "A4 2e bucket chiffré avec SA clé ($K_AUD)" || info "A4 clé du 2e bucket" "$K"
else ko "A4 2e bucket, autre clé" "$(tail -1 "$WORK/err")"; fi

expect_fail "A5 clé inexistante refusée" put_kms "$ATT" x.txt doc.txt cle-inexistante


# Chiffrement par défaut du bucket (non documenté pour KMS) : dépôt SANS en-tête
CFG='{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms","KMSMasterKeyID":"'"$K_ATT"'"}}]}'
if aws_ s3api put-bucket-encryption --bucket "$ATT" --server-side-encryption-configuration "$CFG" >/dev/null 2>"$WORK/err"; then
  aws_ s3 cp doc.txt "s3://$ATT/defaut.txt" >/dev/null
  H=$(aws_ s3api head-object --bucket "$ATT" --key defaut.txt)
  if [ "$(echo "$H" | jq -r .ServerSideEncryption)" = "aws:kms" ]; then ok "A7 chiffrement KMS par défaut du bucket (clé $(echo "$H" | jq -r .SSEKMSKeyId))"
  else ko "A7 chiffrement KMS par défaut du bucket" "objet déposé sans chiffrement KMS ($(echo "$H" | jq -c '{ServerSideEncryption}'))"; fi
else ko "A7 put-bucket-encryption aws:kms" "$(tail -1 "$WORK/err")"; fi

# Rotation de la clé transit : l'ancien objet reste lisible, le nouveau utilise la v2
bao write -f "transit/keys/$K_ATT/rotate" >/dev/null
V=$(bao read -format=json "transit/keys/$K_ATT" | jq -r .data.latest_version)
sleep 65   # cache_ttl 1m
aws_ s3 cp "s3://$ATT/doc.txt" doc.rot >/dev/null 2>&1 && cmp -s "$WORK/doc.txt" "$WORK/doc.rot" \
  && ok "A8 après rotation (v$V) : objet ancien lisible" || ko "A8 lecture après rotation" "échec"
put_kms "$ATT" apres-rotation.txt doc.txt "$K_ATT" >/dev/null 2>&1 \
  && aws_ s3 cp "s3://$ATT/apres-rotation.txt" doc.rot2 >/dev/null 2>&1 && ok "A9 après rotation : nouvel objet déposé et relu" || ko "A9 dépôt après rotation" "échec"

sleep 2
if docker exec seaweedfs-volume sh -c "grep -rl '$MARK' /data 2>/dev/null" | grep -q .; then
  ko "A6 pas de clair sur le disque des volumes" "marqueur trouvé en clair"
else ok "A6 aucun clair sur le disque des volumes"; fi

echo "== B. Object Lock =="
if aws_ s3api create-bucket --bucket "$AUD" --object-lock-enabled-for-bucket >/dev/null 2>"$WORK/err"; then
  ok "B1 bucket créé avec object lock"
  VS=$(aws_ s3api get-bucket-versioning --bucket "$AUD" | jq -r '.Status // "absent"')
  [ "$VS" = "Enabled" ] && ok "B2 versioning activé d'office" || { info "B2 versioning" "$VS → activation"; aws_ s3api put-bucket-versioning --bucket "$AUD" --versioning-configuration Status=Enabled >/dev/null; }
  if aws_ s3api put-object-lock-configuration --bucket "$AUD" --object-lock-configuration \
       '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":1}}}' >/dev/null 2>"$WORK/err"; then
    ok "B3 rétention par défaut COMPLIANCE 1 jour"
  else ko "B3 rétention par défaut" "$(tail -1 "$WORK/err")"; fi

  put_kms "$AUD" audit.txt audit.txt "$K_AUD" >/dev/null || ko "B4 dépôt chiffré dans le bucket verrouillé" "refusé"
  H=$(aws_ s3api head-object --bucket "$AUD" --key audit.txt)
  VID=$(echo "$H" | jq -r .VersionId)
  [ "$(echo "$H" | jq -r .ObjectLockMode)" = "COMPLIANCE" ] && ok "B4 objet hérite de COMPLIANCE (jusqu'au $(echo "$H" | jq -r .ObjectLockRetainUntilDate)), et SSE-KMS $(echo "$H" | jq -r .ServerSideEncryption)" \
    || ko "B4 rétention héritée" "$(echo "$H" | jq -c '{ObjectLockMode,ObjectLockRetainUntilDate}')"
  expect_fail "B5 COMPLIANCE : suppression de la version refusée (identité Admin)" aws_ s3api delete-object --bucket "$AUD" --key audit.txt --version-id "$VID"
  expect_fail "B6 COMPLIANCE : contournement --bypass-governance-retention refusé" aws_ s3api delete-object --bucket "$AUD" --key audit.txt --version-id "$VID" --bypass-governance-retention
  expect_fail "B7 COMPLIANCE : raccourcir la rétention refusé" aws_ s3api put-object-retention --bucket "$AUD" --key audit.txt --version-id "$VID" \
     --retention '{"Mode":"COMPLIANCE","RetainUntilDate":"2020-01-01T00:00:00Z"}'
  expect_fail "B8 COMPLIANCE : passer en GOVERNANCE refusé" aws_ s3api put-object-retention --bucket "$AUD" --key audit.txt --version-id "$VID" \
     --retention '{"Mode":"GOVERNANCE","RetainUntilDate":"2030-01-01T00:00:00Z"}' --bypass-governance-retention
  aws_ s3api delete-object --bucket "$AUD" --key audit.txt >/dev/null 2>&1
  N=$(aws_ s3api list-object-versions --bucket "$AUD" --prefix audit.txt | jq '[.Versions[]?] | length')
  [ "$N" -ge 1 ] && ok "B9 suppression simple = marqueur ; la version verrouillée reste ($N)" || ko "B9 version conservée" "$N version(s)"
  expect_fail "B10 suppression du bucket non vide refusée" aws_ s3api delete-bucket --bucket "$AUD"

  # GOVERNANCE explicite : refus sans contournement, accepté avec (droit Admin)
  aws_ s3api put-object --bucket "$AUD" --key gov.txt --body audit.txt --object-lock-mode GOVERNANCE \
     --object-lock-retain-until-date 2030-01-01T00:00:00Z >/dev/null
  GV=$(aws_ s3api head-object --bucket "$AUD" --key gov.txt | jq -r .VersionId)
  expect_fail "B11 GOVERNANCE : suppression refusée sans contournement" aws_ s3api delete-object --bucket "$AUD" --key gov.txt --version-id "$GV"
  aws_ s3api delete-object --bucket "$AUD" --key gov.txt --version-id "$GV" --bypass-governance-retention >/dev/null 2>&1 \
    && ok "B12 GOVERNANCE : suppression acceptée avec contournement (Admin)" || info "B12 GOVERNANCE + contournement" "refusé aussi"

  # Legal hold
  aws_ s3api put-object --bucket "$AUD" --key hold.txt --body audit.txt --object-lock-mode GOVERNANCE \
     --object-lock-retain-until-date 2020-01-02T00:00:00Z >/dev/null 2>&1 || aws_ s3api put-object --bucket "$AUD" --key hold.txt --body audit.txt >/dev/null
  HV=$(aws_ s3api head-object --bucket "$AUD" --key hold.txt | jq -r .VersionId)
  aws_ s3api put-object-legal-hold --bucket "$AUD" --key hold.txt --version-id "$HV" --legal-hold Status=ON >/dev/null 2>&1 \
    && ok "B13 legal hold posé" || ko "B13 legal hold" "refusé"
  expect_fail "B14 legal hold : suppression refusée même avec contournement" aws_ s3api delete-object --bucket "$AUD" --key hold.txt --version-id "$HV" --bypass-governance-retention
else ko "B1 création avec object lock" "$(tail -1 "$WORK/err")"; fi

echo "== C. Panne du coffre (OpenBao arrêté) =="
docker stop seaweedfs-openbao >/dev/null
sleep 65   # au-delà du cache_ttl 1m
expect_fail "C1 coffre arrêté : nouveau dépôt SSE-KMS refusé" put_kms "$ATT" panne.txt doc.txt "$K_ATT"
if aws_ s3 cp "s3://$ATT/doc.txt" doc.panne >/dev/null 2>&1; then info "C2 coffre arrêté : lecture d'un objet KMS" "encore possible (clé de données en cache ou stockée enveloppée côté filer)"
else ok "C2 coffre arrêté : lecture d'un objet KMS refusée"; fi
docker start seaweedfs-openbao >/dev/null
info "C3 OpenBao -dev redémarré" "clés transit perdues : relancer ./setup-kms.sh après down -v pour un nouveau passage"

echo; echo "== Résultats (SeaweedFS $(docker exec seaweedfs-s3 weed version 2>/dev/null | grep -o 'version [^ ]* [^ ]*'), run $RUN) =="
printf '%s\n' "${RESULTS[@]}"
rm -rf "$WORK"
