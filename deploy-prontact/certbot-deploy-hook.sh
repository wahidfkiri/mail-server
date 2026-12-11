#!/usr/bin/env bash
# Hook certbot : après chaque renouvellement du certificat de
# messagerie.prontact.com, le recopie pour Postfix/Dovecot (dossier ./ssl
# monté en /etc/ssl/mail) puis recharge les services.
# Installé dans /etc/letsencrypt/renewal-hooks/deploy/ par install-prontact.sh.
set -euo pipefail

MAIL_DOMAIN="messagerie.prontact.com"
BM_DIR="$(cat /opt/PWD-Billion-Mail.txt 2>/dev/null || echo /opt/billionmail)"
LIVE="/etc/letsencrypt/live/${MAIL_DOMAIN}"

# certbot fournit RENEWED_LINEAGE ; on ignore les autres certificats (prontact.com…)
if [ -n "${RENEWED_LINEAGE:-}" ] && [ "${RENEWED_LINEAGE}" != "${LIVE}" ]; then
    exit 0
fi

install -m 644 "${LIVE}/fullchain.pem" "${BM_DIR}/ssl/cert.pem"
install -m 600 "${LIVE}/privkey.pem"   "${BM_DIR}/ssl/key.pem"

cd "${BM_DIR}"
docker compose restart postfix-billionmail dovecot-billionmail >/dev/null
systemctl reload nginx
echo "BillionMail : certificat ${MAIL_DOMAIN} mis à jour pour Postfix/Dovecot."
