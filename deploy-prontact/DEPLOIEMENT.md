# Déploiement en production — BillionMail sur messagerie.prontact.com

Guide complet pour mettre en ligne le serveur mail Prontact (BillionMail : envoi,
réception, emailing, webmail Roundcube) sur un serveur Ubuntu.

- Dépôt : https://github.com/wahidfkiri/mail-server (branche `main`)
- Base : BillionMail officiel (https://github.com/Billionmail/BillionMail) + les
  ajouts Prontact listés ci-dessous.

## Architecture

```
                       ┌──────────────────────── serveur Ubuntu ────────────────────────┐
Internet ──80/443────▶ │ nginx (hôte) ── messagerie.prontact.com ──▶ 127.0.0.1:5678      │
                       │                  prontact.com (Laravel)        core-billionmail │
                       │                                                (panneau, /roundcube)
Internet ──25/465/587─▶│ postfix-billionmail   (SMTP : réception + envoi)                │
Internet ──993/143────▶│ dovecot-billionmail   (IMAP/POP3)                               │
                       │ rspamd · postgres · redis · roundcube  (réseau Docker interne)  │
                       └────────────────────────────────────────────────────────────────┘
```

nginx garde 80/443 (il sert déjà `prontact.com`). Le panneau BillionMail n'écoute
qu'en local et nginx le publie sur `messagerie.prontact.com` en HTTPS. Les ports mail
sont exposés directement par les conteneurs.

Ajouts Prontact dans le dépôt :

| Fichier | Rôle |
|---|---|
| `docker-compose.override.yml` | Lie le panneau à `127.0.0.1:5678/5679` au lieu de 80/443 |
| `deploy-prontact/install-prontact.sh` | Installation complète et relançable |
| `deploy-prontact/nginx/messagerie.prontact.com.conf` | vhost nginx (HTTPS, WebSocket) |
| `deploy-prontact/certbot-deploy-hook.sh` | Recopie le certificat renouvelé pour SMTP/IMAP |

---

## Étape 1 — Vérifier le serveur

| Élément | Minimum |
|---|---|
| Système | Ubuntu 22.04 ou 24.04 LTS, 64 bits (x86_64 ou arm64) |
| RAM | 2 Go (4 Go conseillés, rspamd + postgres + clamav éventuel) |
| Disque | 20 Go libres + l'espace des boîtes mail |
| Réseau | IPv4 fixe, **port 25 sortant ouvert** |
| Accès | root ou un utilisateur sudo, SSH |

**Port 25 sortant** : bloqué par défaut chez beaucoup d'hébergeurs (OVH Public Cloud,
Scaleway, Hetzner Cloud, AWS, GCP, Azure…). Demandez le déblocage au support **avant**
de commencer, sinon aucun mail ne partira vers Gmail/Outlook. Test depuis le serveur :

```bash
timeout 8 bash -c 'exec 3<>/dev/tcp/gmail-smtp-in.l.google.com/25' && echo "25 OUVERT" || echo "25 BLOQUÉ"
```

**Aucun serveur mail sur l'hôte** : il ne doit pas y avoir de Postfix/Exim installé
hors Docker (certains paquets en installent un).

```bash
sudo ss -ltnp | grep -E ':(25|465|587|110|143|993|995)\s' || echo "ports mail libres"
# si postfix apparaît :
sudo systemctl disable --now postfix
```

Si le serveur a moins de 4 Go de RAM, ajoutez un swap :

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

Mettez le système à jour :

```bash
sudo apt update && sudo apt -y upgrade && sudo apt -y install git
```

## Étape 2 — DNS (avant l'installation)

Chez le registrar de `prontact.com`, créez :

| Type | Nom | Valeur | TTL |
|---|---|---|---|
| A | `messagerie` | IP publique du serveur | 3600 |

N'ajoutez pas d'enregistrement AAAA tant que l'IPv6 n'est pas configurée pour le mail.

Chez **l'hébergeur du serveur** (console du VPS, pas le registrar), réglez le
**DNS inverse (PTR)** de l'IP sur `messagerie.prontact.com`. Sans PTR cohérent,
Gmail et Outlook refusent ou classent en spam.

Attendez la propagation, puis vérifiez :

```bash
dig +short A messagerie.prontact.com @1.1.1.1     # doit donner l'IP du serveur
dig +short -x <IP_DU_SERVEUR> @1.1.1.1            # doit donner messagerie.prontact.com.
```

## Étape 3 — Récupérer le dépôt sur le serveur

```bash
sudo git clone https://github.com/wahidfkiri/mail-server.git /opt/billionmail
cd /opt/billionmail
```

Si le dépôt GitHub est **privé**, le serveur doit s'authentifier. Le plus propre est
une *deploy key* en lecture seule :

```bash
sudo ssh-keygen -t ed25519 -f /root/.ssh/mail_server_deploy -N ""
sudo cat /root/.ssh/mail_server_deploy.pub
# GitHub → wahidfkiri/mail-server → Settings → Deploy keys → Add (lecture seule)
sudo tee -a /root/.ssh/config >/dev/null <<'EOF'
Host github-mail-server
    HostName github.com
    User git
    IdentityFile /root/.ssh/mail_server_deploy
EOF
sudo git clone git@github-mail-server:wahidfkiri/mail-server.git /opt/billionmail
```

Contrôle : les scripts doivent être en fins de ligne Unix.

```bash
file /opt/billionmail/install.sh   # ne doit PAS afficher « with CRLF line terminators »
```

## Étape 4 — Installer

```bash
cd /opt/billionmail
sudo bash deploy-prontact/install-prontact.sh --email admin@prontact.com
```

Options :

- `--tz Europe/Paris` : fuseau horaire des conteneurs (défaut `Europe/Paris`)
- `--skip-dns-check` : ne pas vérifier que `messagerie.prontact.com` pointe sur le serveur

Déroulé (5 à 15 minutes selon le réseau) :

1. vérifie root, DNS, ports mail libres, port 25 sortant ;
2. installe nginx et certbot, obtient le certificat Let's Encrypt de `messagerie.prontact.com` ;
3. installe le vhost nginx ;
4. lance l'installeur officiel BillionMail (installe Docker, télécharge les images, génère `.env`) ;
5. fixe `HTTP_PORT=5678`, `HTTPS_PORT=5679`, le hostname et le fuseau dans `.env` ;
6. donne le certificat Let's Encrypt à Postfix/Dovecot, installe le hook de renouvellement ;
7. ouvre dans ufw les ports 22, 80, 443, 25, 465, 587, 143, 993, 110, 995 ;
8. affiche l'URL du panneau et les identifiants admin.

Notez l'affichage final :

```
 Panneau    : https://messagerie.prontact.com/<SafePath>
 Identifiant: <ADMIN_USERNAME>
 Mot de passe: <ADMIN_PASSWORD>
```

Ces valeurs sont aussi dans `/opt/billionmail/.env` et via `sudo bm default`.
`.env` contient les mots de passe de la base et de Redis : ne le commitez jamais
(il est dans `.gitignore`).

Si ufw est inactif sur le serveur, activez-le seulement après avoir vérifié que
votre port SSH est autorisé :

```bash
sudo ufw status
sudo ufw enable
```

Pare-feu de l'hébergeur (security group, firewall réseau) : ouvrez les mêmes ports
en entrée (22, 80, 443, 25, 465, 587, 993, et 143/110/995 si besoin).

## Étape 5 — Configurer le panneau

Connectez-vous sur `https://messagerie.prontact.com/<SafePath>`.

1. **Changer le mot de passe admin** (Settings → compte), ou en ligne de commande :
   `sudo bm change-password`.
2. **Settings → General → Reverse Proxy Domain** : `https://messagerie.prontact.com`.
   Sans ça, les liens de suivi (ouverture/clic) pointent sur le port interne `:5678`.
3. **Domains → Add domain**
   - **Domain** : `prontact.com` → adresses en `@prontact.com`
   - **Hostname** : `messagerie.prontact.com` ← obligatoire, sinon BillionMail
     suppose `mail.prontact.com`
   - quotas et nombre de boîtes selon le besoin
4. Ouvrez le domaine : le panneau affiche les enregistrements DNS attendus, dont la
   **clé DKIM** (étape 6) et l'état de chacun.
5. **Mailboxes** : créez les boîtes, par exemple `no-reply@prontact.com` (envoi de la
   plateforme), `contact@prontact.com`, `support@prontact.com`.

## Étape 6 — DNS du domaine d'envoi

À créer chez le registrar, en recopiant les valeurs exactes affichées par le panneau :

| Type | Nom | Valeur |
|---|---|---|
| MX | `@` | priorité `10`, cible `messagerie.prontact.com` |
| TXT | `@` | `v=spf1 a:messagerie.prontact.com mx ~all` |
| TXT | `default._domainkey` | `v=DKIM1;k=rsa;p=MIGfMA0…` (clé DKIM du panneau) |
| TXT | `_dmarc` | `v=DMARC1;p=quarantine;rua=mailto:dmarc@prontact.com` |

> ⚠️ **Le MX décide où arrivent les mails `@prontact.com`.** Si le domaine reçoit
> déjà ses mails ailleurs (Google Workspace, OVH, Zoho…), changer le MX coupe cette
> réception. Deux options dans ce cas :
> - garder le MX actuel et n'utiliser BillionMail que pour **l'envoi** (SPF + DKIM + DMARC suffisent) ;
> - utiliser un sous-domaine dédié, par exemple le domaine `news.prontact.com`
>   avec `MX news → messagerie.prontact.com`.
>
> **SPF** : un seul enregistrement `v=spf1` par nom. S'il en existe déjà un, ajoutez
> `a:messagerie.prontact.com` dedans au lieu d'en créer un second.
>
> **DMARC** : commencez éventuellement par `p=none` le temps de vérifier les rapports,
> puis passez à `p=quarantine`.

Vérification :

```bash
dig +short MX prontact.com
dig +short TXT prontact.com
dig +short TXT default._domainkey.prontact.com
dig +short TXT _dmarc.prontact.com
```

## Étape 7 — Tester

**Web**

```bash
curl -I https://messagerie.prontact.com/          # 200 ou 302
curl -I https://messagerie.prontact.com/roundcube/
```

**Certificats SMTP / IMAP** (doivent afficher Let's Encrypt et `CN = messagerie.prontact.com`) :

```bash
openssl s_client -connect messagerie.prontact.com:465 -servername messagerie.prontact.com </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer -dates
openssl s_client -starttls smtp -connect messagerie.prontact.com:587 </dev/null 2>/dev/null | openssl x509 -noout -subject
openssl s_client -connect messagerie.prontact.com:993 </dev/null 2>/dev/null | openssl x509 -noout -subject
```

**Envoi / réception**

1. Connectez-vous au webmail `https://messagerie.prontact.com/roundcube/` avec une boîte créée.
2. Envoyez un mail vers une adresse Gmail : il doit arriver en boîte de réception.
   Dans Gmail, « Afficher l'original » doit montrer `SPF: PASS`, `DKIM: PASS`, `DMARC: PASS`.
3. Répondez depuis Gmail : la réponse doit arriver dans Roundcube (si le MX pointe ici).
4. Envoyez un mail vers l'adresse donnée par https://www.mail-tester.com : visez **9/10 ou plus**.

Contrôle des listes noires de l'IP : https://mxtoolbox.com/blacklists.aspx

## Étape 8 — Brancher la plateforme Prontact (Laravel)

Dans `/var/www/prontact/backend/.env` :

```dotenv
MAIL_MAILER=smtp
MAIL_HOST=messagerie.prontact.com
MAIL_PORT=587
MAIL_SCHEME=null
MAIL_USERNAME=no-reply@prontact.com
MAIL_PASSWORD=<mot de passe de la boîte no-reply>
MAIL_FROM_ADDRESS="no-reply@prontact.com"
MAIL_FROM_NAME="Prontact"
```

Puis :

```bash
cd /var/www/prontact/backend
php artisan config:cache
sudo systemctl restart prontact-worker-default prontact-worker-imports
```

Test : déclencher un mail de la plateforme (mot de passe oublié par exemple) et
vérifier `docker compose -f /opt/billionmail/docker-compose.yml logs --tail=50 postfix-billionmail`.

## Étape 9 — Montée en charge (IP neuve)

Une IP qui n'a jamais envoyé de mails n'a pas de réputation. Pour les campagnes :

- commencez par quelques dizaines de mails par jour vers des contacts engagés, puis
  augmentez progressivement sur 2 à 4 semaines (module **Warmup** du panneau) ;
- inscrivez le domaine sur Google Postmaster Tools et Microsoft SNDS pour suivre la réputation ;
- envoyez les campagnes uniquement à des contacts qui ont consenti, avec lien de désinscription.

---

## Exploitation

### Commandes courantes

```bash
cd /opt/billionmail
sudo bm default                 # URL + identifiants du panneau
sudo bm status                  # état des conteneurs
sudo bm restart                 # redémarrer toute la pile
sudo bm show-domain             # domaines
sudo bm show-email              # boîtes mail
sudo docker compose ps
sudo docker compose logs -f postfix-billionmail     # SMTP
sudo docker compose logs -f dovecot-billionmail     # IMAP
sudo docker compose logs -f core-billionmail        # panneau
sudo tail -f /var/log/nginx/messagerie.prontact.com.error.log
```

Les conteneurs redémarrent seuls au boot (`restart: always`, Docker activé au démarrage).

### Certificat

Renouvelé automatiquement par `certbot.timer`. Le hook
`/etc/letsencrypt/renewal-hooks/deploy/billionmail.sh` recopie le certificat dans
`/opt/billionmail/ssl/` et redémarre Postfix/Dovecot.

```bash
sudo certbot renew --dry-run
sudo systemctl list-timers | grep certbot
```

### Sauvegardes

À sauvegarder : la base, les boîtes mail, les clés DKIM, la configuration.

```bash
sudo mkdir -p /var/backups/billionmail
sudo tee /usr/local/bin/billionmail-backup >/dev/null <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/billionmail
. ./.env
D=/var/backups/billionmail/$(date +%F)
mkdir -p "$D"
docker compose exec -T pgsql-billionmail pg_dump -U "$DBUSER" "$DBNAME" | gzip > "$D/postgres.sql.gz"
tar -czf "$D/vmail.tgz"  vmail-data
tar -czf "$D/config.tgz" .env ssl rspamd-data/dkim conf
find /var/backups/billionmail -mindepth 1 -maxdepth 1 -mtime +14 -exec rm -rf {} +
EOF
sudo chmod 700 /usr/local/bin/billionmail-backup
echo '30 3 * * * root /usr/local/bin/billionmail-backup' | sudo tee /etc/cron.d/billionmail-backup
sudo /usr/local/bin/billionmail-backup && ls -lh /var/backups/billionmail/*
```

Copiez ensuite `/var/backups/billionmail` hors du serveur (stockage objet, autre
machine) : une sauvegarde sur le même disque ne protège pas d'une perte du serveur.

### Mettre à jour BillionMail

Le dépôt `wahidfkiri/mail-server` suit le dépôt officiel. Sur le poste de développement :

```bash
cd "D:/My Project/Proxi/Mail Server"
git fetch upstream
git merge upstream/dev        # ou upstream/main pour les versions publiées seulement
git push origin main
```

Sur le serveur :

```bash
cd /opt/billionmail
sudo /usr/local/bin/billionmail-backup
sudo git pull
sudo docker compose pull
sudo docker compose up -d
sudo bash deploy-prontact/install-prontact.sh --email admin@prontact.com   # remet ports/certificat en place
```

N'utilisez pas `update.sh` : il fusionne automatiquement en écrasant les conflits.

### Sécurité

- `.env` n'est lisible que par root : `sudo chmod 600 /opt/billionmail/.env`.
- Fail2ban est actif dans le conteneur `core` (`FAIL2BAN_INIT=y`).
- Restreindre le panneau à des IP : `IP_WHITELIST_ENABLE=true` dans `.env`, puis liste
  blanche dans le panneau, puis `sudo bm restart`.
- Postgres (25432) et Redis (26379) n'écoutent que sur `127.0.0.1`.

## Dépannage

| Symptôme | Piste |
|---|---|
| `502 Bad Gateway` sur messagerie.prontact.com | `sudo docker compose ps` ; `curl -I http://127.0.0.1:5678/` ; `sudo docker compose logs core-billionmail` ; vérifier `HTTP_PORT=5678` dans `.env` |
| Le script s'arrête sur le DNS | A record absent ou pas encore propagé (`dig +short A messagerie.prontact.com @1.1.1.1`) |
| Certbot échoue | port 80 fermé au pare-feu de l'hébergeur, ou DNS pas encore propagé |
| « Docker Compose >= 2.24.4 requis » | `sudo apt install docker-compose-plugin` (dépôt Docker officiel) |
| Mails sortants restent en file | port 25 sortant bloqué ; `sudo docker compose exec postfix-billionmail postqueue -p` |
| Mails reçus en spam | PTR, SPF, DKIM, DMARC ; score mail-tester ; listes noires ; montée en charge trop rapide |
| Client mail : certificat refusé | `ls -l /opt/billionmail/ssl/` ; relancer `sudo /etc/letsencrypt/renewal-hooks/deploy/billionmail.sh` |
| Liens de suivi en `:5678` | Reverse Proxy Domain non renseigné (étape 5.2) |
| Port déjà utilisé au démarrage | un Postfix/Dovecot de l'hôte tourne : `sudo ss -ltnp` puis `systemctl disable --now <service>` |
