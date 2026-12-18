---
tags: ofelia, scheduler, cron, docker, automation, socket-proxy, web-ui
---

# Ofelia Job Scheduler

[Ofelia](https://github.com/netresearch/ofelia) est un planificateur de tâches « Docker natif » : les tâches se
déclarent par **labels** sur les conteneurs, sans crontab sur l'hôte. On utilise le fork maintenu
**netresearch/ofelia** (`ghcr.io/netresearch/ofelia`), qui ajoute une **interface web** et accepte le cron standard.

!!! warning "mcuadros/ofelia vs netresearch/ofelia"
    - L'image d'origine `mcuadros/ofelia` **n'a pas d'interface web** (certains tutoriels affirment le contraire, avec
      un port 8080 : c'est faux).
    - `mcuadros/ofelia` lit le cron **avec secondes obligatoires** : `0 20 * * *` = « seconde 0, minute 20, **toutes
      les heures** ». Une tâche prévue « chaque jour à 20 h » tourne donc 24 fois par jour.
    - `netresearch/ofelia` : secondes optionnelles → `0 20 * * *` = chaque jour à 20 h ; `@daily`, `@every 5m` aussi.

## Fonctionnement

- **Labels** : `ofelia.enabled=true` + `ofelia.job-exec.<nom>.schedule` / `.command` sur le conteneur cible.
- **Proxy du socket Docker** : Ofelia ne monte jamais `/var/run/docker.sock` ; il parle à un
  `ofelia-socket-proxy` dédié (`DOCKER_HOST=tcp://ofelia-socket-proxy:2375`), qui n'autorise que ce qu'il faut.
- **Modes** : `job-exec` (commande dans un conteneur existant), `job-run` (conteneur éphémère), `job-local` (dans
  Ofelia ; refusé depuis les labels par défaut), `job-service-run` (service Swarm).
- **Nom des tâches** `job-exec` : préfixé par le service Compose, ex. `umami-reporter.umami-report-daily`
  (`job-exec-label-scope`, défaut `service` ; `container` si deux projets réutilisent un même nom de service).
- **Fuseau** : variable `TZ` du conteneur Ofelia (sinon UTC).

```
 docker.sock (lecture seule)
        │
 ┌──────▼────────────────┐   réseau interne    ┌────────────────────────┐   Traefik (HTTPS)
 │ ofelia-socket-proxy   │◄────── :2375 ───────│ ofelia :8081 (web UI)  │◄── + TinyAuth ── navigateur
 │ CONTAINERS EVENTS EXEC│                     │ login Ofelia (bcrypt)  │
 │ POST INFO VERSION PING│                     └───────────┬────────────┘
 └───────────────────────┘                                 │ exec selon les labels
                                                    conteneurs cibles
```

## Interface web

Activée dans `config.ini` (`[global]`) ou par variables d'environnement :

| `config.ini` | Variable | Rôle |
|---|---|---|
| `enable-web = true` | `OFELIA_ENABLE_WEB` | active l'interface et l'API JSON |
| `web-address = :8081` | `OFELIA_WEB_ADDRESS` | adresse d'écoute (défaut `:8081`) |
| `web-auth-enabled = true` | `OFELIA_WEB_AUTH_ENABLED` | exige une connexion |
| `web-username` / `web-password-hash` | `OFELIA_WEB_USERNAME` / `OFELIA_WEB_PASSWORD_HASH` | identifiant, hash bcrypt |
| `web-token-expiry = 24` | `OFELIA_WEB_TOKEN_EXPIRY` | durée de session (heures) |
| `web-max-login-attempts = 5` | `OFELIA_WEB_MAX_LOGIN_ATTEMPTS` | limite des essais par IP |

!!! danger "Ne jamais l'exposer sans authentification"
    Sans `web-auth-enabled`, l'API peut **créer et lancer des tâches** (y compris des commandes sur l'hôte). Garder
    l'écoute en local (`127.0.0.1:8081`) ou derrière un reverse proxy avec authentification, **et** le login Ofelia.

Hash du mot de passe (bcrypt) :

```bash
docker run --rm -it ghcr.io/netresearch/ofelia:1.2.1 hash-password     # saisie masquée, coût 12
# ou : htpasswd -nbBC 12 x 'mot-de-passe' | cut -d: -f2
```

L'API : `GET /api/csrf-token`, `POST /api/login` (en-tête `X-CSRF-Token`), puis `GET /api/jobs`,
`/api/jobs/removed`, `/api/jobs/disabled` ; santé : `GET /health`. Sessions en mémoire (perdues au redémarrage).

## Démarrage rapide (Compose)

```bash
cd compose/01-infrastructure/ofelia
cp config.ini.example config.ini     # remplacer le hash
docker compose up -d
# interface : http://127.0.0.1:8081 (tunnel SSH : ssh -L 8081:127.0.0.1:8081 <serveur>)
```

## Derrière Traefik (rôle Ansible)

```bash
make check TAGS=ofelia && make deploy TAGS=ofelia
```

Le rôle `ofelia` : image épinglée (`ofelia_image`), `config.ini` généré (hash lu dans un fichier de secrets),
conteneur relié au réseau `traefik-public` sans port publié, labels Traefik (`ofelia_web_hostname`, middlewares
`crowdsec-bouncer@file,tinyauth-auth@docker` par défaut), conteneur en lecture seule, sans capacités.
Désactiver l'interface : `ofelia_web_enabled: false`.

## Exemple de labels

```yaml
services:
  umami-reporter:
    labels:
      - "ofelia.enabled=true"
      - "ofelia.job-exec.umami-report-daily.schedule=0 20 * * *"     # chaque jour à 20 h (TZ d'Ofelia)
      - "ofelia.job-exec.umami-report-daily.command=node /app/scripts/umami-ntfy-report.js --daily"
      - "ofelia.job-exec.umami-report-weekly.schedule=0 9 * * 1"     # lundi 9 h
      - "ofelia.job-exec.umami-report-weekly.command=node /app/scripts/umami-ntfy-report.js --weekly"
```

## Migrer depuis mcuadros/ofelia

1. Image `ghcr.io/netresearch/ofelia:<version>` (tags **sans** `v`, ex. `1.2.1`).
2. `command: daemon` (ou `daemon --config=...`) : retirer `--docker`.
3. Relire les horaires : un cron à 6 champs garde le sens « secondes en premier » ; un cron à 5 champs devient du
   cron standard (c'est généralement ce qu'on voulait).
4. Les noms de tâches `job-exec` prennent le préfixe du service (journaux, références `depends-on`).

## Ressources

- [netresearch/ofelia](https://github.com/netresearch/ofelia) — README, `docs/CONFIGURATION.md`, `docs/API.md`
- [Proxy du socket Docker : permissions](../../reference/socket-proxy-permissions.md)
