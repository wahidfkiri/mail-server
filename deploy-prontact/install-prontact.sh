#!/usr/bin/env bash
# =============================================================================
# Déploiement de BillionMail sur Ubuntu (22.04 / 24.04) pour Prontact
# Panneau + webmail : https://messagerie.prontact.com
#
# À lancer en root depuis la racine du dépôt BillionMail sur le serveur :
#   sudo bash deploy-prontact/install-prontact.sh --email admin@prontact.com
#
# Options :
#   --email <adresse>   adresse pour Let's Encrypt (obligatoire)
#   --tz <zone>         fuseau horaire des conteneurs (défaut : Europe/Paris)
#   --skip-dns-check    ne pas vérifier que le DNS pointe sur ce serveur
#
# Ce que fait le script :
#   1. vérifie le système, le DNS et les ports mail ;
#   2. installe nginx + certbot (si absents) et obtient le certificat ;
#   3. lance l'installeur officiel BillionMail (Docker, conteneurs, .env) ;
#   4. lie le panneau à 127.0.0.1:5678 derrière nginx (80/443 restent à nginx) ;
#   5. donne le vrai certificat à Postfix/Dovecot + hook de renouvellement ;
#   6. ouvre les ports mail dans ufw et affiche identifiants + DNS à créer.
# Relançable : les étapes déjà faites sont sautées.
# =============================================================================
set -euo pipefail

MAIL_DOMAIN="messagerie.prontact.com"
HTTP_PORT_LOCAL=5678
HTTPS_PORT_LOCAL=5679
TZ_NAME="Europe/Paris"
LE_EMAIL=""
SKIP_DNS=0

BM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HERE="${BM_DIR}/deploy-prontact"

info()  { echo -e "\e[1;34m==>\e[0m $*"; }
ok()    { echo -e "\e[1;32m ✓\e[0m $*"; }
warn()  { echo -e "\e[1;33m !\e[0m $*"; }
die()   { echo -e "\e[1;31m ✗ $*\e[0m" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --email) LE_EMAIL="${2:-}"; shift 2 ;;
        --tz) TZ_NAME="${2:-}"; shift 2 ;;
        --skip-dns-check) SKIP_DNS=1; shift ;;
        -h|--help) sed -n 2,22p "$0"; exit 0 ;;
        *) die "Option inconnue : $1" ;;
    esac
done

# --- 1. Vérifications ---------------------------------------------------------
[ "$(id -u)" -eq 0 ] || die "À lancer en root (sudo)."
[ -n "${LE_EMAIL}" ] || die "--email est obligatoire (compte Let's Encrypt)."
[ -f "${BM_DIR}/install.sh" ] && [ -f "${BM_DIR}/docker-compose.yml" ] \
    || die "Dépôt BillionMail introuvable dans ${BM_DIR}."
. /etc/os-release
[ "${ID}" = "ubuntu" ] || warn "Système ${PRETTY_NAME} : script prévu pour Ubuntu."

if grep -q $'\r' "${BM_DIR}/install.sh"; then
    die "Fins de ligne Windows (CRLF) détectées. Lancez : cd ${BM_DIR} && git config core.autocrlf false && git rm --cached -r -q . && git reset --hard"
fi

info "Outils de base"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl dnsutils openssl ca-certificates >/dev/null
ok "curl, dig, openssl"

SERVER_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me || true)"
info "IP publique du serveur : ${SERVER_IP:-inconnue}"
if [ "${SKIP_DNS}" -eq 0 ]; then
    DNS_IP="$(dig +short A "${MAIL_DOMAIN}" @1.1.1.1 | tail -n1)"
    [ -n "${DNS_IP}" ] || die "${MAIL_DOMAIN} n'a pas d'enregistrement A. Créez-le (→ ${SERVER_IP}) puis relancez."
    [ "${DNS_IP}" = "${SERVER_IP}" ] \
        || die "${MAIL_DOMAIN} pointe sur ${DNS_IP}, pas sur ${SERVER_IP}. Corrigez le DNS (ou --skip-dns-check)."
    ok "DNS ${MAIL_DOMAIN} → ${DNS_IP}"
fi

# Un Postfix/Exim/Dovecot de l'hôte bloquerait les ports des conteneurs.
BUSY="$(ss -ltnp | grep -E ':(25|465|587|110|143|993|995)\s' | grep -v docker-proxy || true)"
if [ -n "${BUSY}" ]; then
    echo "${BUSY}"
    die "Des ports mail sont déjà pris par un service de l'hôte (souvent postfix/exim). Arrêtez-le : systemctl disable --now postfix"
fi
ok "Ports mail libres"

if timeout 8 bash -c 'exec 3<>/dev/tcp/gmail-smtp-in.l.google.com/25' 2>/dev/null; then
    ok "Port 25 sortant ouvert"
else
    warn "Port 25 sortant bloqué : l'envoi vers l'extérieur échouera tant que l'hébergeur ne l'a pas débloqué."
fi

# --- 2. nginx + certificat ------------------------------------------------------
info "nginx et certbot"
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx certbot >/dev/null
systemctl enable --now nginx >/dev/null
mkdir -p /var/www/certbot

SITE=/etc/nginx/sites-available/${MAIL_DOMAIN}.conf
if [ ! -f "/etc/letsencrypt/live/${MAIL_DOMAIN}/fullchain.pem" ]; then
    # vhost HTTP seul, le temps d'obtenir le certificat
    cat > "${SITE}" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${MAIL_DOMAIN};
    location ^~ /.well-known/acme-challenge/ { root /var/www/certbot; default_type "text/plain"; }
    location / { return 404; }
}
EOF
    ln -sf "${SITE}" /etc/nginx/sites-enabled/
    nginx -t && systemctl reload nginx
    certbot certonly --webroot -w /var/www/certbot -d "${MAIL_DOMAIN}" \
        --email "${LE_EMAIL}" --agree-tos --no-eff-email --non-interactive
fi
ok "Certificat Let's Encrypt pour ${MAIL_DOMAIN}"

install -m 644 "${HERE}/nginx/${MAIL_DOMAIN}.conf" "${SITE}"
ln -sf "${SITE}" /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx
ok "vhost nginx ${MAIL_DOMAIN} → 127.0.0.1:${HTTP_PORT_LOCAL}"

# --- 3. Installeur officiel BillionMail ----------------------------------------
cd "${BM_DIR}"
if [ ! -f .env ]; then
    info "Installation BillionMail (Docker + conteneurs) — quelques minutes"
    # 80/443 sont déjà pris par nginx : install.sh choisit 5678/5679.
    bash install.sh --domain "${MAIL_DOMAIN}" --TZ "${TZ_NAME}"
else
    ok ".env existant : installation déjà faite, on reconfigure seulement"
fi
[ -f .env ] || die "install.sh n'a pas créé .env, voir la sortie ci-dessus."

# --- 4. Panneau lié à la boucle locale -----------------------------------------
set_env() {  # set_env CLE valeur
    if grep -q "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}
set_env BILLIONMAIL_HOSTNAME "${MAIL_DOMAIN}"
set_env HTTP_PORT  "${HTTP_PORT_LOCAL}"
set_env HTTPS_PORT "${HTTPS_PORT_LOCAL}"
set_env TZ "${TZ_NAME}"
cp -f .env billionmail.conf

docker compose version --short | awk -F. '{ exit !($1>2 || ($1==2 && ($2>24 || ($2==24 && $3>=4)))) }' \
    || die "Docker Compose >= 2.24.4 requis (pour docker-compose.override.yml)."

# --- 5. Vrai certificat pour Postfix / Dovecot ---------------------------------
mkdir -p ssl
[ -f ssl/dh.pem ] || cp ssl-self-signed/dh.pem ssl/dh.pem
install -m 755 "${HERE}/certbot-deploy-hook.sh" /etc/letsencrypt/renewal-hooks/deploy/billionmail.sh
install -m 644 "/etc/letsencrypt/live/${MAIL_DOMAIN}/fullchain.pem" ssl/cert.pem
install -m 600 "/etc/letsencrypt/live/${MAIL_DOMAIN}/privkey.pem"   ssl/key.pem
ok "Certificat copié dans ./ssl (SMTP/IMAP) + hook de renouvellement"

info "Redémarrage des conteneurs"
docker compose up -d --remove-orphans
docker compose restart postfix-billionmail dovecot-billionmail core-billionmail >/dev/null

for i in $(seq 1 30); do
    curl -fsS -o /dev/null "http://127.0.0.1:${HTTP_PORT_LOCAL}/" && break
    sleep 2
done
curl -fsS -o /dev/null "http://127.0.0.1:${HTTP_PORT_LOCAL}/" \
    && ok "Panneau joignable en local" \
    || warn "Le panneau ne répond pas encore sur 127.0.0.1:${HTTP_PORT_LOCAL} — voir : bm status / docker compose logs core-billionmail"

# --- 6. Pare-feu -----------------------------------------------------------------
if command -v ufw >/dev/null; then
    for p in 22 80 443 25 465 587 143 993 110 995; do ufw allow "${p}/tcp" >/dev/null; done
    # install.sh a ouvert 5678/5679 : inutile, le panneau passe par nginx
    ufw delete allow "${HTTP_PORT_LOCAL}/tcp"  >/dev/null 2>&1 || true
    ufw delete allow "${HTTPS_PORT_LOCAL}/tcp" >/dev/null 2>&1 || true
    ok "ufw : ports web et mail autorisés (ufw $(ufw status | head -n1 | awk '{print $2}'))"
fi

# --- Récapitulatif ------------------------------------------------------------
get_env() { grep -m1 "^$1=" .env | cut -d= -f2-; }
cat <<EOF

=====================================================================
 BillionMail est déployé
---------------------------------------------------------------------
 Panneau    : https://${MAIL_DOMAIN}/$(get_env SafePath)
 Identifiant: $(get_env ADMIN_USERNAME)
 Mot de passe: $(get_env ADMIN_PASSWORD)
 Webmail    : https://${MAIL_DOMAIN}/roundcube/
 SMTP       : ${MAIL_DOMAIN}  587 (STARTTLS) / 465 (SSL)
 IMAP       : ${MAIL_DOMAIN}  993 (SSL)
---------------------------------------------------------------------
 Ces identifiants sont dans ${BM_DIR}/.env — changez le mot de passe
 dès la première connexion. Suite : deploy-prontact/DEPLOIEMENT.md
 (DNS MX/SPF/DKIM/DMARC, PTR, ajout du domaine prontact.com).
=====================================================================
EOF
