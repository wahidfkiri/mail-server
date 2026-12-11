#!/usr/bin/env bash
# Hook certbot : installe le certificat Let's Encrypt de messagerie.prontact.com
# pour Postfix/Dovecot, puis recharge les services. Lancé :
#   - par certbot après chaque renouvellement (/etc/letsencrypt/renewal-hooks/deploy/) ;
#   - par install-prontact.sh ;
#   - à la main si SMTP/IMAP sert un mauvais certificat :
#       sudo bash /etc/letsencrypt/renewal-hooks/deploy/billionmail.sh
#
# Deux emplacements sont lus par les conteneurs (./ssl = /etc/ssl/mail) :
#   ssl/cert.pem + ssl/key.pem                   certificat par défaut
#   ssl/<hostname>/fullchain.pem + privkey.pem   certificat SNI par domaine, écrit
#                                                par le panneau ; prioritaire quand
#                                                le client annonce ce nom (PHP le fait)
set -euo pipefail

MAIL_DOMAIN="messagerie.prontact.com"
BM_DIR="$(cat /opt/PWD-Billion-Mail.txt 2>/dev/null || echo /opt/billionmail)"
LIVE="/etc/letsencrypt/live/${MAIL_DOMAIN}"

# certbot fournit RENEWED_LINEAGE ; on ignore les autres certificats (prontact.com…)
if [ -n "${RENEWED_LINEAGE:-}" ] && [ "${RENEWED_LINEAGE}" != "${LIVE}" ]; then
    exit 0
fi

SSL_DIR="${BM_DIR}/ssl"
mkdir -p "${SSL_DIR}/${MAIL_DOMAIN}"

install -m 644 "${LIVE}/fullchain.pem" "${SSL_DIR}/cert.pem"
install -m 600 "${LIVE}/privkey.pem"   "${SSL_DIR}/key.pem"
install -m 644 "${LIVE}/fullchain.pem" "${SSL_DIR}/${MAIL_DOMAIN}/fullchain.pem"
install -m 600 "${LIVE}/privkey.pem"   "${SSL_DIR}/${MAIL_DOMAIN}/privkey.pem"

cd "${BM_DIR}"
# Recompiler la table SNI de Postfix si elle existe (elle met les certificats en cache)
if [ -f conf/postfix/conf/vmail_ssl.map ]; then
    docker compose exec -T postfix-billionmail postmap -F hash:/etc/postfix/conf/vmail_ssl.map >/dev/null 2>&1 \
        || docker compose exec -T postfix-billionmail postmap /etc/postfix/conf/vmail_ssl.map >/dev/null 2>&1 || true
fi
docker compose restart postfix-billionmail dovecot-billionmail >/dev/null
systemctl reload nginx
echo "BillionMail : certificat ${MAIL_DOMAIN} installé pour Postfix/Dovecot."
