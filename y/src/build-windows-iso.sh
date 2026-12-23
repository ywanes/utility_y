#!/usr/bin/env bash
#
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/ywanes/utility_y/master/y/src/build-windows-iso.sh)'
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/ywanes/utility_y/master/y/src/build-windows-iso.sh) RC'
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/ywanes/utility_y/master/y/src/build-windows-iso.sh) DEV'
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/ywanes/utility_y/master/y/src/build-windows-iso.sh) CANARY'
#   sudo bash -c 'bash <(curl -fsSL https://raw.githubusercontent.com/ywanes/utility_y/master/y/src/build-windows-iso.sh) list'
#   ou
#   chmod +x build-windows-iso.sh
#   sudo ./build-windows-iso.sh                 # canal oficial (Retail, estável), Pro pt-BR
#   sudo ./build-windows-iso.sh RC              # canal Release Preview
#   sudo ./build-windows-iso.sh DEV             # canal Dev (Insider na MESMA base do RC, ex: 26340.x)
#   sudo ./build-windows-iso.sh CANARY          # Experimental/vNext (rs_prerelease, ex: 29xxx) — ver aviso
#   sudo ./build-windows-iso.sh list            # só mostra o build do canal e sai
#   sudo ./build-windows-iso.sh <uuid>          # força um id específico do uupdump
#
#   baixando o chrome offline
#   curl.exe -L -o chrome_offline.msi "https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi"
#
# Builder de ISO do Windows 11 (Pro, pt-BR) rodando 100% no Linux.
# NÃO baixa uma ISO pronta: o uupdump entrega um PACOTE DE SCRIPTS que puxa os
# pacotes UUP direto dos servidores da Microsoft e CONVERTE em ISO localmente
# (aria2c + wimlib + cabextract + chntpw + genisoimage). Este script é um wrapper:
#   1) descobre o build mais novo do CANAL via API do uupdump (listid.php): lê quais
#      versões (24H2/25H2/26H2...) EXISTEM na lista e decide a partir disso — nada de
#      versão fixa no código
#   2) baixa o pacote de conversão daquele build, já filtrado p/ Pro + pt-BR
#   3) instala as dependências de conversão no host
#   4) dispara o conversor oficial e coleta a ISO
#
# Variáveis: EDITION=Professional  LANG_WIN=pt-br  ARCH=amd64
#            APPS=0|1 (1 = inclui apps da Store; 0 = sem apps, ISO menor)
#            CHROME=0|1 (1 = Google Chrome instala no 1º boot, padrão 1)
#            WINGET=0|1 (1 = winget/App Installer provisionado no 1º boot, padrão 1)
#            VERSION_OFICIAL=25H2 / VERSION_RC=26H2 (forçam a versão; vazio = automático)
#            IGNORE_VERSIONS="26H1" (versões a pular na escolha automática)
#            BOOTWIM_ALL_SOURCES=auto|1|0 (completa o Setup do boot.wim com tudo de sources/;
#              auto = só no CANARY — contorna a lista fixa de arquivos do convert.sh)
#            WORK=/caminho   OUT=/caminho.iso
#
# Chrome + winget entram OFFLINE dentro da install.wim e são instalados no PRIMEIRO
# boot por um SetupComplete.cmd (roda como SYSTEM no fim do Setup, antes do logon,
# SEM precisar de rede). Chrome via msiexec; winget provisionado via DISM.
# O mesmo SetupComplete.cmd garante o WinRE habilitado (reagentc /enable): sem ele o
# servicing stack do 24H2+ recusa fechar a transação e o Windows Update falha (visto
# em 2026-09 numa instalação em ReFS sem partição de recuperação).
# Log no Windows: C:\Windows\Setup\Scripts\buildiso-postinstall.log
#
# obs: requer ~25 GB livres em $WORK (pacotes UUP + WIM + ISO). O download
#      vem da Microsoft; a velocidade depende da sua rede, não do uupdump.
# status de validação (2026-06):
#   - api.uupdump.net listid/listlangs/listeditions: testado, 200 OK
#   - uupdump.net/get.php?...&autodl=2: testado, devolve o ZIP de conversão
#   - uup_download_linux.sh em si (download MS + conversão p/ ISO): NÃO testado
#     ponta a ponta — depende da rede do host de build (servidores da Microsoft)
# status de validação (2026-09):
#   - api.uupdump.net fetchupd.php (ring=Retail/ReleasePreview/Dev): TESTADO e DESCARTADO.
#     Instável (WU_REQUEST_FAILED, USER_RATE_LIMITED/429) e, pior, com build base ele
#     devolve o update que o WU INSTALARIA naquele build (KB4023057, Autopilot...), não
#     a versão mais nova do Windows. Não serve p/ descobrir "o build do canal".
#   - listid.php + escolha de versão pela própria lista: rápido e determinístico.
set -euo pipefail

# Diretório de invocação ANTES de qualquer cd — usado p/ resolver OUT no final.
ORIG_PWD="$(pwd)"

# ----------------------------- configuração ---------------------------------
ARCH="${ARCH:-amd64}"
EDITION="${EDITION:-PROFESSIONAL}"     # MAIÚSCULAS! o get.php exige o nome exato do editionList (PROFESSIONAL/CORE)
LANG_WIN="${LANG_WIN:-pt-br}"          # idioma no formato do uupdump (minúsculo)
APPS="${APPS:-1}"                      # 1 = com apps da Store; 0 = sem (menor)
# Apps offline enxertados na install.wim — instalam no 1º boot via SetupComplete.cmd
# (roda como SYSTEM no fim do Setup, ANTES do logon e SEM precisar de rede):
CHROME="${CHROME:-1}"                  # 1 = inclui Google Chrome (MSI enterprise offline)
WINGET="${WINGET:-1}"                  # 1 = inclui winget/App Installer (provisionado via DISM)
WINGET_REPO="${WINGET_REPO:-microsoft/winget-cli}"   # release de onde sai o App Installer
CHROME_URL="${CHROME_URL:-https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi}"
# Canal: oficial (Retail, estável) | RC (Release Preview) | DEV (Insider Dev, mesma base
# do RC) | CANARY (Experimental/vNext, rs_prerelease — build mais alto de todos).
# NOTA CANARY (2026-09, build 29648): sem correção, a ISO gerada pelo convert.sh (Linux)
# cai na tela de recuperação "Escolha uma opção" em vez de abrir o Setup. Causa raiz
# (achada comparando os hives do boot.wim Linux vs Windows): o WinRE do vNext lança a
# recuperação pela chave SOFTWARE\...\WinPE\CustomShell=RecEnv.exe, que o convert.sh
# não remove (ele só apaga o winpeshl.ini). O injetor deste script remove a chave — ver
# passo (0b) em inject_extras_into_convert. Vale reportar à uupdump (uup-dump/converter).
# Via argumento posicional (RC/DEV/CANARY) ou env CHANNEL=. Compat: RC=1 / DEV=1 também funcionam.
CHANNEL="${CHANNEL:-oficial}"
[ "${RC:-0}"  = "1" ] && CHANNEL="RC"
[ "${DEV:-0}" = "1" ] && CHANNEL="DEV"
# Escolha da VERSÃO por canal é automática (ver "descoberta do build"): entre as
# versões "Windows 11, version NNHN" presentes na lista do uupdump p/ esta arch,
# a MAIS NOVA vira RC e a SEGUNDA mais nova vira oficial. Overrides:
VERSION_OFICIAL="${VERSION_OFICIAL:-}"   # ex: 25H2 (vazio = automático)
VERSION_RC="${VERSION_RC:-}"             # ex: 26H2 (vazio = automático)
# Versões a IGNORAR na escolha automática, separadas por espaço (escape manual;
# lançamentos especiais como o 26H1/Snapdragon já são descartados sozinhos pela
# regra da linha de manutenção — ver "descoberta do build"). Vazio = nenhuma.
IGNORE_VERSIONS="${IGNORE_VERSIONS:-}"
# boot.wim completo: o convert.sh (v0.7.3, 2024) monta o índice 2 do boot.wim (o Setup)
# a partir de uma LISTA FIXA de ~150 arquivos de sources/ (bootSourcesList). Ramos novos
# (vNext 29xxx) podem exigir DLLs que não estão nela -> setup.exe não carrega e o WinPE
# cai na tela de recuperação "Escolha uma opção". Com 1, depois do convert.sh montar o
# índice 2, o injetor adiciona TUDO de ISODIR/sources/ que ainda não está no boot.wim
# (exceto boot.wim/install.*/.swm/.esd) e imprime a lista do que faltava. auto = liga só
# no CANARY (é onde o problema apareceu); 1 = sempre; 0 = nunca.
BOOTWIM_ALL_SOURCES="${BOOTWIM_ALL_SOURCES:-auto}"
# WORK_BASE é a base; o WORK real vira WORK_BASE/<uuid> (1 pasta por build).
# Assim cada canal/build fica isolado e o download de cada build persiste na sua
# própria pasta (é o "cache" do download — re-rodar reaproveita).
WORK_BASE="${WORK:-$ORIG_PWD/win-iso-build}"
CACHE="${CACHE:-1}"                    # 1 = cache de conversores (content-addressed, compartilhado)
# Cache dos conversores no mesmo FS do WORK p/ 'mv' ser rename atômico.
CACHE_DIR="${UUP_CACHE:-${WORK_BASE%/*}/.uup-cache}"
API="https://api.uupdump.net"
SITE="https://uupdump.net"
# OFFLINE=1: não toca no uupdump/GitHub; usa só o que já está em cache (listid, ZIP do conversor,
# conversores, payloads) e no WORK (UUPs já baixados). Sem OFFLINE, o cache vale como fallback
# quando o site/API estiver fora do ar.
OFFLINE="${OFFLINE:-0}"
# Exige root: apt-get e algumas etapas do conversor (mount/loop) só rodam como root.
if [ "$(id -u)" -ne 0 ]; then
  echo "ERRO: rode como root (use: sudo $0 $*)" >&2
  exit 1
fi

# Argumentos posicionais: 'RC'/'DEV' escolhem o canal. 'list' é tratado adiante.
# O que sobrar (se houver) é interpretado como UUID.
_args=()
for _a in "$@"; do
  case "$_a" in
    RC|rc)         CHANNEL="RC" ;;
    DEV|dev)       CHANNEL="DEV" ;;
    CANARY|canary) CHANNEL="CANARY" ;;
    *)       _args+=("$_a") ;;
  esac
done
set -- "${_args[@]}"

# ----------------------------- pré-requisitos do HOST ------------------------
# O conversor oficial precisa destas ferramentas. Em Debian/Ubuntu:
need_pkgs="curl jq aria2 cabextract wimtools genisoimage chntpw unzip"
echo ">> Verificando dependências de conversão no host..."
missing=""
# Lista de binários espelha need_pkgs (os .bat entram via ISODIR, sem xorriso).
for c in curl jq aria2c cabextract wimlib-imagex genisoimage chntpw hivexsh hivexregedit unzip; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
if [ -n "$missing" ]; then
  # binário -> pacote apt (wimlib-imagex vem de 'wimtools'; hivexsh/hivexregedit de 'libhivex-bin')
  miss_pkgs=""
  for c in $missing; do
    case "$c" in
      aria2c) p="aria2" ;; wimlib-imagex) p="wimtools" ;; hivexsh|hivexregedit) p="libhivex-bin" ;;
      *) p="$c" ;;
    esac
    case " $miss_pkgs " in *" $p "*) ;; *) miss_pkgs="$miss_pkgs $p" ;; esac
  done
  echo ">> FALTAM no host (binários):$missing"
  echo ">> pacotes apt correspondentes:$miss_pkgs"
  echo ">> Instalando dependências..."
  # nomes de PACOTE (não de binário). Falha de rede/apt: avisa CEDO, antes de qualquer download.
  if ! { apt-get update -y && apt-get install -y $need_pkgs libhivex-bin libwin-hivex-perl; }; then
    echo "ERRO: não consegui instalar as dependências (apt sem rede/repositório?)."
    echo "      Faltam:$miss_pkgs"
    echo "      Instale com a rede no ar:  sudo apt-get install -y$miss_pkgs"
    echo "      (o modo OFFLINE só funciona com TODAS as ferramentas já instaladas)"
    exit 1
  fi
fi

# ----------------------------- descoberta do build --------------------------
# Mesmo espírito do discover_suite do builder Ubuntu: pergunta à API qual é o
# build 11 amd64 mais novo e pega o uuid. (Seu alvo, parametrizado.)
# Fonte: listid.php (banco do uupdump, alimentado por quem clica "Fetch latest"
# no site — sempre perto do atual, instantâneo, sem rate-limit).
# Como NÃO ter versão fixa no código:
#   - RC      -> maior build da versão MAIS NOVA presente ("Windows 11, version NNHN").
#   - oficial -> maior build da SEGUNDA versão mais nova (a que já está em varejo).
#   - DEV     -> Insider ("Windows 11 Insider Preview ...") do ramo IMEDIATAMENTE acima
#                da linha principal: entre os Insider com major > major do RC, o MENOR
#                major, e nele o maior build. O Dev channel é sempre "base + 40"
#                (26100->26120, 26200->26220, 26300->26340); o Experimental salta longe
#                (28xxx, 29xxx). Prefere "Feature Update" a "Quality Update" (a Quality
#                é só o cumulativo; a Feature tem o conjunto completo). Ignora "Server".
#   - CANARY  -> maior build Insider de todos (rs_prerelease / vNext). Ver AVISO na config.
#   Versões fora da linha de manutenção principal (lançamentos especiais de
#   hardware) são descartadas automaticamente — ver versions_table.
# Se ainda assim errar, use IGNORE_VERSIONS="NNHN" ou force VERSION_OFICIAL/VERSION_RC.
fetch_listid() {
  # Cache do JSON: se o uupdump estiver fora do ar (ou OFFLINE=1), usa o último que deu certo.
  local j="" cf="$CACHE_DIR/listid.json"
  if [ "$OFFLINE" != "1" ]; then
    j="$(curl -fsSL -m 30 "$API/listid.php?search=windows%2011" 2>/dev/null || true)"
  fi
  if [ -n "$j" ] && printf '%s' "$j" | jq -e '.response.builds' >/dev/null 2>&1; then
    mkdir -p "$CACHE_DIR" 2>/dev/null \
      && printf '%s' "$j" > "$cf.tmp.$$" 2>/dev/null && mv -f "$cf.tmp.$$" "$cf" 2>/dev/null || true
    printf '%s' "$j"
  elif [ -s "$cf" ]; then
    echo ">> AVISO: uupdump indisponível; usando o listid em cache ($(date -r "$cf" +%F))." >&2
    cat "$cf"
  fi
}
# Tabela das versões NNHN presentes p/ $ARCH: v<TAB>minor<TAB>in|out<TAB>major
#   minor = parte depois do ponto do MAIOR build daquela versão; major = antes do ponto.
#   Versões "normais" do Win11 compartilham a mesma linha de manutenção (mesmo
#   minor: 26100.9278 / 26200.9278 / 26300.9278 — é o mesmo código + enablement
#   package). Um lançamento especial de hardware (ex: 26H1 = 28000.2804, só
#   Snapdragon) fica em OUTRA linha. Regra: a linha com MAIS versões é a principal
#   ("in"); quem está fora dela é "out" e não entra na escolha automática. Assim
#   nenhum "26H1" precisa existir no código — o próximo especial cai fora sozinho.
#   Empate no número de versões: vence a linha que contém a versão mais nova.
versions_table() { # $1 = json do listid
  printf '%s' "$1" \
    | jq -r --arg arch "$ARCH" '
        [ .response.builds[]
          | select(.arch==$arch)
          | (.title | capture("^Windows 11, version (?<v>[0-9]{2}H[0-9])")) as $c
          | {v: $c.v, b: (.build | split(".") | map(tonumber))} ]
        | group_by(.v) | map({v: .[0].v, minor: (map(.b) | max | .[1]), major: (map(.b) | max | .[0])})
        | ( group_by(.minor)
            | map({minor: .[0].minor, n: length, newest: (map(.v) | max)})
            | max_by([.n, .newest]) | .minor ) as $ml
        | .[] | "\(.v)\t\(.minor)\t\(if .minor == $ml then "in" else "out" end)\t\(.major)"' 2>/dev/null \
    || true
}
# Versões elegíveis, da mais nova p/ a mais antiga (ordem lexical funciona:
# "24H2" < "25H2" < "26H1" < "26H2"): só as da linha principal ("in") e fora
# das IGNORE_VERSIONS.
list_versions() { # $1 = json do listid
  versions_table "$1" \
    | awk -F'\t' -v ign=" $IGNORE_VERSIONS " '$3=="in" && index(ign, " " $1 " ")==0 { print $1 }' \
    | sort -ur \
    || true
}
# Versões descartadas automaticamente (fora da linha principal) — só p/ mostrar no 'list'.
outlier_versions() { # $1 = json
  versions_table "$1" | awk -F'\t' '$3=="out" { print $1 " (" $2 ")" }' | sort -ur | paste -sd' ' - || true
}
# major (antes do ponto) da versão RC — base p/ localizar o ramo Dev logo acima.
rc_major() { # $1 = json
  local v; v="$(version_for_channel RC "$1")"
  [ -n "$v" ] || return 0
  versions_table "$1" | awk -F'\t' -v v="$v" '$1==v { print $4 }' | head -1
}
version_for_channel() { # $1 = canal  $2 = json
  local v=""
  case "$1" in
    RC)  v="$VERSION_RC";      [ -n "$v" ] || v="$(list_versions "$2" | sed -n 1p)" ;;
    DEV|CANARY) return 0 ;;
    *)   v="$VERSION_OFICIAL"; [ -n "$v" ] || v="$(list_versions "$2" | sed -n 2p)"
         # só existe UMA versão na lista? então ela é a oficial também.
         [ -n "$v" ] || v="$(list_versions "$2" | sed -n 1p)" ;;
  esac
  printf '%s' "$v"
}
# Normaliza o canal atual e define o rótulo do build em andamento.
case "$CHANNEL" in RC) canal="RC" ;; DEV) canal="DEV" ;; CANARY) canal="CANARY" ;; *) canal="oficial"; CHANNEL="oficial" ;; esac
# Registro da última execução OK (uuid/título/build) por arch+canal; vide "coletar a ISO".
LAST_FILE="$CACHE_DIR/last/${ARCH}_${canal}_${LANG_WIN}_$(printf '%s' "$EDITION" | tr '[:lower:]' '[:upper:]').tsv"

# Acha o build mais novo do canal. Arg1 opcional = canal (default: $CHANNEL).
# Pode receber o JSON já baixado em $2 p/ evitar baixar de novo (usado no 'list').
# Saída: uuid<TAB>title<TAB>build: N.N  (vazio se a API falhar / nada casar).
discover_uuid() {
  local ch="${1:-$CHANNEL}" json="${2:-}" v="" rcm=0
  [ -n "$json" ] || json="$(fetch_listid)"
  [ -n "$json" ] || return 0
  case "$ch" in
    DEV)    rcm="$(rc_major "$json")"; [ -n "$rcm" ] || return 0 ;;
    CANARY) ;;
    *)      v="$(version_for_channel "$ch" "$json")"; [ -n "$v" ] || return 0 ;;
  esac
  # Insider: exclui Server e prefere Feature Update (Quality só como último recurso).
  # DEV: menor major acima do RC; CANARY: sem filtro de major (pega o mais alto).
  printf '%s' "$json" \
    | jq -r --arg arch "$ARCH" --arg ch "$ch" --arg v "$v" --argjson rcm "${rcm:-0}" '
        [ .response.builds[]
          | select(.arch==$arch)
          | . + {bn: (.build | split(".") | map(tonumber))}
          | select(
              if ($ch=="DEV" or $ch=="CANARY") then
                (.title | contains("Insider Preview"))
                and (.title | contains("Server") | not)
                and (if $ch=="DEV" then .bn[0] > $rcm else true end)
              else (.title | startswith("Windows 11, version " + $v)) end) ]
        | if $ch=="DEV" and length > 0 then (map(.bn[0]) | min) as $dm | map(select(.bn[0]==$dm)) else . end
        | if ($ch=="DEV" or $ch=="CANARY") and any(.title | contains("Quality Update") | not)
            then map(select(.title | contains("Quality Update") | not)) else . end
        | max_by(.bn)
        | select(. != null)
        | "\(.uuid)\t\(.title)\tbuild: \(.build)"' 2>/dev/null \
    || true
}

case "${1:-}" in
  list|-l|--list)
    echo ">> Builds mais novos por canal ($ARCH) no uupdump:"
    echo
    _json="$(fetch_listid)"
    [ -n "$_json" ] || { echo "ERRO: API não respondeu (sem rede para $API?)."; exit 1; }
    _vers="$(list_versions "$_json" | paste -sd' ' -)"
    _out="$(outlier_versions "$_json")"
    echo "   versões na linha principal (mais nova primeiro): ${_vers:-nenhuma}"
    [ -n "$_out" ] && echo "   fora da linha de manutenção, descartadas: $_out"
    [ -n "$IGNORE_VERSIONS" ] && echo "   ignoradas por IGNORE_VERSIONS: $IGNORE_VERSIONS"
    echo "   regra: RC = mais nova, oficial = segunda mais nova, DEV = Insider do ramo logo acima do RC,"
    echo "          CANARY = Insider mais alto (vNext/rs_prerelease — converta no WINDOWS; o conversor Linux não boota)"
    echo "   (errou? use IGNORE_VERSIONS=\"NNHN\" ou VERSION_OFICIAL=/VERSION_RC=)"
    echo
    for _ch in oficial RC DEV CANARY; do
      _info="$(discover_uuid "$_ch" "$_json" || true)"
      _cmd="sudo ./build-windows-iso.sh"; [ "$_ch" != "oficial" ] && _cmd="$_cmd $_ch"
      if [ -n "$_info" ] && [ "$_info" != "null" ]; then
        printf '  %-9s %s\n            %s\n            uuid:  %s\n            build: %s\n\n' \
          "[$_ch]" "$(printf '%s' "$_info" | cut -f2)" "$_cmd" \
          "$(printf '%s' "$_info" | cut -f1)" "$(printf '%s' "$_info" | cut -f3 | sed 's/^build: //')"
      else
        printf '  %-9s (nenhum build encontrado)\n\n' "[$_ch]"
      fi
    done
    exit 0
    ;;
esac

# Detecta uupdump TOTALMENTE fora do ar (API e site: sem resposta ou HTTP >= 500) e PERGUNTA se continua
# 100% offline (usa só cache + UUPs já baixados). OFFLINE=1 pula a pergunta.
if [ "$OFFLINE" != "1" ]; then
  _down=""; _ndown=0; _api_bad=0
  # API "no ar" = devolve JSON de builds VÁLIDO (HTTP 200 com página de erro/bloqueio não conta)
  _j="$(curl -s -m 15 "$API/listid.php?search=windows%2011" 2>/dev/null || true)"
  if ! printf '%s' "$_j" | jq -e '.response.builds | length > 0' >/dev/null 2>&1; then
    _down="$_down $API(sem JSON de builds válido)"; _ndown=$((_ndown + 1)); _api_bad=1
  fi
  # site "no ar" = HTTP 2xx/3xx (403/429/5xx/sem resposta = fora)
  _c="$(curl -s -m 15 -o /dev/null -w '%{http_code}' "$SITE/" 2>/dev/null || true)"
  case "$_c" in 2??|3??) ;; *) _down="$_down $SITE(HTTP ${_c:-sem resposta})"; _ndown=$((_ndown + 1)) ;; esac
  # pergunta se API E site estiverem fora, OU se a API (única fonte da descoberta do build) está
  # inutilizável e nenhum uuid foi passado (senão o script morreria na descoberta).
  if [ "$_ndown" -ge 2 ] || { [ "$_api_bad" = "1" ] && [ -z "${1:-}" ]; }; then
    echo ">> uupdump FORA DO AR:$_down"
    echo ">> Dá p/ montar a ISO totalmente offline SE já houver cache de uma execução anterior"
    echo ">> (listid, pacote do conversor, conversores, payloads) e os UUPs baixados em $WORK_BASE."
    _ans=""
    if [ -r /dev/tty ]; then
      read -r -p ">> Digite sim para continuar montando com o site totalmente offline: " _ans </dev/tty || true
    fi
    case "$(printf '%s' "$_ans" | tr '[:upper:]' '[:lower:]')" in
      sim|s) OFFLINE=1; echo ">> Modo OFFLINE ligado." ;;
      *) echo "ERRO: abortado. (sem terminal? rode com OFFLINE=1 p/ forçar o modo offline.)"; exit 1 ;;
    esac
  fi
fi

# uuid: do argumento, ou descoberto automaticamente
# BUILD = número do build (ex: 28000.2269), usado no nome da ISO. Pode ficar
# vazio se o uuid veio por argumento — resolvemos um fallback mais adiante.
BUILD=""
if [ -n "${1:-}" ]; then
  UUID="$1"
  echo ">> Usando uuid informado: $UUID"
elif [ "$OFFLINE" = "1" ] && [ -s "$LAST_FILE" ]; then
  # Offline: vale o build da ÚLTIMA execução que deu certo (tem pacote em cache e UUPs no WORK).
  info="$(head -1 "$LAST_FILE")"
  UUID="$(printf '%s' "$info" | cut -f1)"
  BUILD="$(printf '%s' "$info" | cut -f3 | sed 's/^build: //')"
  echo ">> OFFLINE: usando o build da última execução ($canal): $(printf '%s' "$info" | cut -f2-)"
  echo ">> uuid: $UUID"
elif [ "$OFFLINE" = "1" ] && _last_dir="$(
        ls -1dt "$WORK_BASE"/*/ 2>/dev/null | while read -r _x; do
          if [ -f "${_x}uup_pack.zip" ] && [ -f "${_x}uup_download_linux.sh" ] && [ -d "${_x}UUPs" ]; then
            basename "$_x"; break
          fi
        done)" && [ -n "$_last_dir" ]; then
  # Offline SEM registro (execuções feitas por versões antigas do script): assume o build mais
  # recente de $WORK_BASE que tem pacote + UUPs. Canal/idioma/edição não dá p/ conferir.
  UUID="$_last_dir"
  echo ">> OFFLINE: sem registro da última execução; usando a pasta mais recente com pacote e UUPs: $UUID"
  echo ">> (confira se é o build/canal esperado; a edição/idioma são os do pacote já baixado)"
else
  [ "$OFFLINE" = "1" ] && echo ">> AVISO: OFFLINE sem registro de última execução ($LAST_FILE) e sem pasta de build em $WORK_BASE; tentando pelo listid em cache."
  echo ">> Descobrindo o build 11 ($ARCH) no uupdump (canal: $canal)..."
  info="$(discover_uuid || true)"          # validado contra a API
  [ -n "$info" ] || { echo "ERRO: API não respondeu ou nenhum build casou p/ o canal '$canal' (rode '$0 list')."; exit 1; }
  UUID="$(printf '%s' "$info" | cut -f1)"
  BUILD="$(printf '%s' "$info" | cut -f3 | sed 's/^build: //')"
  echo ">> Alvo: $(printf '%s' "$info" | cut -f2-)"
  echo ">> uuid: $UUID"
fi

# 1 pasta por build: cada UUID tem seu próprio WORK. Builds/canais diferentes não
# colidem e cada download persiste no seu diretório, reaproveitado em re-runs.
WORK="$WORK_BASE/$UUID"
echo ">> Pasta deste build: $WORK"

# ----------------------------- preparação do WORK ----------------------------
# Blindagem do rm -rf, no mesmo molde do builder Ubuntu: recusa caminhos perigosos.
_WORK_RP="$(readlink -m "$WORK")"
case "$_WORK_RP" in
  /|"$HOME"|/root|/home|/etc|/usr|/bin|/sbin|/lib|/lib64|/boot|/dev|/proc|/run|/sys|/var|/opt|/srv|/mnt|/media)
    echo "ERRO: WORK aponta para um caminho perigoso ('$_WORK_RP')."
    echo "      Use um diretório dedicado, ex: WORK=\$HOME/win-build"
    exit 1
    ;;
esac
# Lock: impede duas execuções simultâneas sobre o MESMO WORK (mesmo build), que
# se atrapalhariam escrevendo nos mesmos arquivos. flock segura um fd exclusivo;
# se outro processo já tem o lock, abortamos com mensagem clara em vez de colidir.
# (builds de UUIDs diferentes têm WORK/lock distintos e podem rodar em paralelo.)
LOCK="${TMPDIR:-/tmp}/win-iso-build$(printf '%s' "$_WORK_RP" | tr '/ ' '__').lock"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "ERRO: já existe um build em andamento usando WORK='$_WORK_RP'."
  echo "      Espere ele terminar ou aborte-o antes de iniciar outro."
  echo "      (lock: $LOCK)"
  exit 1
fi
# Nunca destrói $WORK: o download UUP é caro e cada build tem pasta própria, então
# re-rodar reaproveita o que já baixou (aria2 -c). Para zerar um build, apague a
# pasta manualmente: rm -rf "$WORK_BASE/<uuid>".
mkdir -p "$WORK"
cd "$WORK"

# ----------------------------- baixar o pacote de conversão ------------------
# O endpoint get.php gera um .zip com o uup_download_linux.sh + ConvertConfig.ini
# JÁ FILTRADOS pelos parâmetros: edition (Pro), lang (pt-br), e a flag de apps.
#   pack=<lang>  edition=<edição>  autodl=2 (baixa+converte)  updates/apps via ConvertConfig
# Montamos a URL com os filtros; assim o pacote já vem só com Pro pt-BR.
echo ">> Validando idioma e edição contra a API (evita o erro 400)..."
# A API expõe os idiomas (listlangs) e, por idioma, as edições (listeditions).
# Conferimos ANTES de montar o get.php: o 400 acontecia por edição com nome
# fora do catálogo (precisa ser MAIÚSCULA, ex: PROFESSIONAL — não "Professional").
# `|| true` em cada pipe: com pipefail, curl falhando aborta a cmdsub.
# Tratamos a string vazia logo depois (validação só dispara se a API respondeu).
_langs=""; _eds=""
if [ "$OFFLINE" != "1" ]; then
_langs="$(curl -fsSL -m 30 "$API/listlangs.php?id=${UUID}" 2>/dev/null \
          | jq -r '.response.langList[]?' 2>/dev/null || true)"
fi
if [ -n "$_langs" ] && ! printf '%s\n' "$_langs" | grep -qxF "$LANG_WIN"; then
  echo "ERRO: idioma '$LANG_WIN' não existe neste build. Disponíveis:"
  printf '%s\n' "$_langs" | paste -sd' ' -
  exit 1
fi
if [ "$OFFLINE" != "1" ]; then
_eds="$(curl -fsSL -m 30 "$API/listeditions.php?id=${UUID}&lang=${LANG_WIN}" 2>/dev/null \
        | jq -r '.response.editionList[]?' 2>/dev/null || true)"
fi
# normaliza a edição pedida p/ MAIÚSCULA e confere contra o catálogo
EDITION="$(printf '%s' "$EDITION" | tr '[:lower:]' '[:upper:]')"
if [ -n "$_eds" ] && ! printf '%s\n' "$_eds" | grep -qxF "$EDITION"; then
  echo "ERRO: edição '$EDITION' não existe p/ $LANG_WIN neste build. Disponíveis:"
  printf '%s\n' "$_eds" | paste -sd' ' -
  exit 1
fi
echo ">> OK: $LANG_WIN + $EDITION confirmados no catálogo do build."

echo ">> Baixando o pacote de conversão ($EDITION $LANG_WIN) do uupdump..."
ZIP="$WORK/uup_pack.zip"
# IMPORTANTE: o ZIP do conversor é gerado pelo SITE (uupdump.net), NÃO pela API
# (api.uupdump.net — esta só serve JSON de metadados). Parâmetros confirmados:
#   pack=<idioma>  edition=<edição>  autodl=2  → Content-Type: archive/zip
PACK_URL="$SITE/get.php?id=${UUID}&pack=${LANG_WIN}&edition=${EDITION}&autodl=2"
PACK_CACHE="$CACHE_DIR/pack/${UUID}_${LANG_WIN}_${EDITION}.zip"
_pack_ok=0
if [ "$OFFLINE" != "1" ]; then
  if curl -fSL -m 120 -o "$ZIP.new" "$PACK_URL" && unzip -tq "$ZIP.new" >/dev/null 2>&1; then
    mv -f "$ZIP.new" "$ZIP"; _pack_ok=1
    mkdir -p "$CACHE_DIR/pack" 2>/dev/null && cp -f "$ZIP" "$PACK_CACHE.tmp.$$" 2>/dev/null \
      && mv -f "$PACK_CACHE.tmp.$$" "$PACK_CACHE" 2>/dev/null \
      && echo ">> cache SAVE: pacote do conversor -> $PACK_CACHE" || true
  else
    rm -f "$ZIP.new"
    echo ">> AVISO: não consegui baixar o pacote do uupdump (site fora do ar?)."
  fi
fi
if [ "$_pack_ok" != "1" ]; then
  if [ -s "$PACK_CACHE" ] && unzip -tq "$PACK_CACHE" >/dev/null 2>&1; then
    cp -f "$PACK_CACHE" "$ZIP"; _pack_ok=1
    echo ">> usando o pacote do conversor em CACHE: $PACK_CACHE"
  elif [ -s "$ZIP" ] && unzip -tq "$ZIP" >/dev/null 2>&1; then
    _pack_ok=1
    echo ">> usando o pacote já existente em $ZIP (de uma execução anterior)"
  fi
fi
if [ "$_pack_ok" != "1" ]; then
  echo "ERRO: sem o pacote de conversão (site fora do ar/OFFLINE=1 e nada em cache)."
  echo "      URL: $PACK_URL"
  echo "      Cache esperado: $PACK_CACHE"
  echo "      Rode uma vez com o site no ar (mesmo UUID/LANG_WIN/EDITION) p/ popular o cache."
  exit 1
fi
unzip -o "$ZIP" -d "$WORK" >/dev/null
[ -f "$WORK/uup_download_linux.sh" ] || {
  echo "ERRO: pacote sem uup_download_linux.sh (zip inesperado)."
  echo "      Conteúdo:"; ls -la "$WORK"
  exit 1
}
chmod +x "$WORK/uup_download_linux.sh"

# ----------------------------- pré-baixar os conversores ---------------------
# O conversor oficial usa aria2c (-x16, timeout curto) p/ baixar convert.sh e
# convert_ve_plugin de git.uupdump.net — um mirror Cloudflare LENTO e instável
# (já vimos 522 e respostas de ~20s). O aria2 desiste e derruba o build inteiro.
# Solução: buscamos esses arquivos ANTES com curl paciente (--retry, http1.1),
# conferimos o sha-256, e ZERAMOS files/converter_multi. Com a lista vazia o
# aria2c sai com código 0 ("No files to download") e o convert.sh já está no
# lugar. Isso NÃO afeta o download pesado da Microsoft (etapa seguinte, intacta).
prefetch_converters() {
  local list="$WORK/files/converter_multi"
  [ -f "$list" ] || { echo ">> (sem converter_multi; nada a pré-baixar)"; return 0; }
  local url out sum got cdir cfile dst tmp
  cdir="$CACHE_DIR/converter"
  # awk agrupa cada stanza (URL / out= / checksum=) numa linha url<TAB>out<TAB>sum
  while IFS="$(printf '\t')" read -r url out sum; do
    [ -n "$url" ] && [ -n "$out" ] || continue
    dst="$WORK/files/$out"
    # já está em files/ e confere? (re-run / offline) -> não toca em nada
    if [ -n "$sum" ] && [ -s "$dst" ] && [ "$(sha256sum "$dst" | cut -d' ' -f1)" = "$sum" ]; then
      echo ">> já presente: '$out' (checksum confere)."
      continue
    fi
    # Cache content-addressed: o nome do arquivo no cache É o sha256. Se existe,
    # é íntegro por definição — copia e pula o mirror lento.
    cfile="$cdir/$sum"
    if [ "$CACHE" = "1" ] && [ -n "$sum" ] && [ -f "$cfile" ]; then
      cp -f "$cfile" "$dst"
      echo ">> cache HIT: '$out' (sha ${sum:0:12}…) — sem tocar no mirror."
      continue
    fi
    echo ">> pré-baixando '$out' via curl (mirror lento, com retry)..."
    tmp="$dst.partial"
    if curl -fsSL --http1.1 -m 120 --retry 5 --retry-delay 5 -o "$tmp" "$url"; then
      if [ -n "$sum" ]; then
        got="$(sha256sum "$tmp" | cut -d' ' -f1)"
        if [ "$got" != "$sum" ]; then
          echo "ERRO: checksum de '$out' não confere (got=$got want=$sum)."
          rm -f "$tmp"
          # convert_ve_plugin é opcional (convert.sh só faz 'source' se existir);
          # qualquer outro arquivo é obrigatório.
          [ "$out" = "convert_ve_plugin" ] && { echo ">> (opcional; seguindo sem ele)"; continue; }
          return 1
        fi
      fi
      mv -f "$tmp" "$dst"   # finalize atômico: só vira o nome real depois de OK
      echo ">> OK: '$out' ($(wc -c < "$dst") bytes, checksum confere)."
      # popula o cache (tmp -> rename); content-addressed só faz sentido com sum.
      if [ "$CACHE" = "1" ] && [ -n "$sum" ]; then
        mkdir -p "$cdir"
        cp -f "$dst" "$cfile.tmp.$$" && mv -f "$cfile.tmp.$$" "$cfile" \
          && echo ">> cache SAVE: '$out' -> $cdir/${sum:0:12}…" \
          || { rm -f "$cfile.tmp.$$"; echo ">> (aviso: não consegui cachear '$out')"; }
      fi
    else
      rm -f "$tmp"
      echo ">> aviso: falhou baixar '$out' após retries."
      [ "$out" = "convert_ve_plugin" ] && { echo ">> (opcional; seguindo sem ele)"; continue; }
      return 1
    fi
  done < <(awk '
      /^https?:\/\// { if (url) print url"\t"out"\t"sum; url=$0; out=""; sum="" }
      /^[[:space:]]*out=/ { sub(/^[[:space:]]*out=/,""); out=$0 }
      /^[[:space:]]*checksum=sha-256=/ { sub(/^[[:space:]]*checksum=sha-256=/,""); sum=$0 }
      END { if (url) print url"\t"out"\t"sum }
    ' "$list")
  # lista zerada: aria2c vira no-op (exit 0); os arquivos já estão em files/.
  : > "$list"
  echo ">> Conversores prontos em $WORK/files (lista do aria2 zerada)."
}
echo ">> Pré-baixando os scripts do conversor (contorna o mirror lento)..."
prefetch_converters

# ------------------- arquivos extras embutidos (.bat na raiz) ----------------
# Os .bat ficam EMBUTIDOS aqui (heredoc), não dependem de arquivo local. São
# escritos em $WORK/_extras e copiados p/ ISODIR ANTES do genisoimage rodar —
# assim entram na raiz da ISO (no UDF, que o Windows lê) pela mesma ferramenta
# que monta o boot. NÃO usamos xorriso (não relê o UDF da ISO do Windows).
EXTRAS_DIR="$WORK/_extras"
# Instaladores offline (Chrome/winget) que vão p/ DENTRO da install.wim. Cache
# compartilhado entre builds (por nome de arquivo) p/ não rebaixar ~370MB toda vez.
PAYLOAD_DIR="$WORK/_payload"
PAYLOAD_CACHE="${PAYLOAD_CACHE:-$CACHE_DIR/payload}"
write_embedded_extras() {
  mkdir -p "$EXTRAS_DIR"
  cat > "$EXTRAS_DIR/notpm.bat" <<'NOTPM_EOF'
reg add "HKLM\SYSTEM\Setup\LabConfig" /v "BypassTPMCheck" /t REG_DWORD /d 1 /f
reg add "HKLM\SYSTEM\Setup\LabConfig" /v "BypassSecureBootCheck" /t REG_DWORD /d 1 /f
reg add "HKLM\SYSTEM\Setup\LabConfig" /v "BypassRAMCheck" /t REG_DWORD /d 1 /f
reg add "HKLM\SYSTEM\Setup\LabConfig" /v "BypassCPUCheck" /t REG_DWORD /d 1 /f
reg add "HKLM\SYSTEM\Setup\LabConfig" /v "BypassStorageCheck" /t REG_DWORD /d 1 /f
NOTPM_EOF
  # bypass problema sid clonado maquina recebendo mstsc - diz a microsoft que vai permitir isso até final de 2027
  # o comando reg add abaixo é um paliativo para nao alterar o sid
  # reg add "HKLM\SYSTEM\CurrentControlSet\Policies\Microsoft\FeatureManagement\Overrides" /v 1517186191 /t REG_DWORD /d 0 /f
  cat > "$EXTRAS_DIR/tira_sid.bat" <<'TIRASID_EOF'
"%SystemRoot%\System32\Sysprep\sysprep.exe" /generalize /oobe /shutdown
TIRASID_EOF
  # olha_sid.bat — mostra o SID da maquina. No Windows: o SID do sistema em execucao.
  # No WinPE: procura os Windows nos discos, le o SAM offline e mostra SID + estado
  # (GENERALIZE_RESEAL_TO_OOBE = generalizado pelo sysprep, ainda sem 1o boot).
  cat > "$EXTRAS_DIR/olha_sid.bat" <<'OLHASID_EOF'
@echo off
rem olha_sid.bat - mostra o SID da maquina.
rem  - Dentro do Windows: mostra o SID do Windows em execucao.
rem  - No WinPE (pendrive/ISO): procura todos os Windows nos discos e mostra o SID
rem    e o estado (GENERALIZE_RESEAL_TO_OOBE = generalizado pelo sysprep).
setlocal EnableDelayedExpansion
reg query HKLM\SYSTEM\CurrentControlSet\Control\MiniNT >nul 2>&1 && goto :winpe

rem ---------------- Windows em execucao ----------------
set "SID="
for /f "usebackq delims=" %%s in (`powershell -NoProfile -Command "((Get-LocalUser | Where-Object { $_.SID.Value -like '*-500' }).SID.Value) -replace '-500$',''"`) do set "SID=%%s"
echo.
if defined SID (echo SID desta maquina: !SID!) else (echo Nao consegui ler o SID.)
echo.
pause
exit /b

rem ---------------- WinPE: le o SAM de cada Windows offline ----------------
:winpe
set "ACHOU=0"
for %%d in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do (
  if exist "%%d:\Windows\System32\config\SAM" call :offline %%d
)
echo.
if "!ACHOU!"=="0" (
  echo Nenhum Windows encontrado.
  echo Se ele estiver dentro de um VHDX, anexe antes pelo diskpart:
  echo    select vdisk file=D:\win.vhdx
  echo    attach vdisk
)
echo.
pause
exit /b

:offline
set "L=%~1"
reg load HKLM\OLHASID "%L%:\Windows\System32\config\SAM" >nul 2>&1 || (echo %L%: nao consegui abrir o SAM& exit /b)
set "V="
for /f "tokens=3" %%v in ('reg query "HKLM\OLHASID\SAM\Domains\Account" /v V 2^>nul ^| find "REG_BINARY"') do set "V=%%v"
reg unload HKLM\OLHASID >nul 2>&1
if not defined V (echo %L%: valor V nao encontrado& exit /b)
rem SID da maquina = ultimos 12 bytes de V (3 numeros de 4 bytes, little-endian)
set "H=!V:~-24!"
call :u32 !H:~6,2!!H:~4,2!!H:~2,2!!H:~0,2! A
call :u32 !H:~14,2!!H:~12,2!!H:~10,2!!H:~8,2! B
call :u32 !H:~22,2!!H:~20,2!!H:~18,2!!H:~16,2! C
set "EST=(sem State.ini)"
for /f "tokens=2 delims==" %%e in ('findstr /i "ImageState" "%L%:\Windows\Setup\State\State.ini" 2^>nul') do set "EST=%%e"
echo.
echo Windows em %L%:
echo    SID da maquina: S-1-5-21-!A!-!B!-!C!
echo    Estado:         !EST!
set "ACHOU=1"
exit /b

rem Converte 8 digitos hex em decimal sem sinal (o set /a do cmd e 32 bits com sinal).
rem valor = hi*65536 + lo = (hi*6)*10000 + (hi*5536 + lo)
:u32
set "x=%~1"
set /a hi=0x!x:~0,4!, lo=0x!x:~4,4!
set /a low=hi*5536+lo, high=hi*6
set /a high+=low/10000, low=low%%10000
set "p=0000!low!"
set "p=!p:~-4!"
if !high! gtr 0 (set "%~2=!high!!p!") else (set "%~2=!low!")
exit /b
OLHASID_EOF
  # refs_formata_automatico.bat — layout EFI + Windows (ReFS) + Recovery (NTFS 1GB).
  # A partição de recuperação é OBRIGATÓRIA na prática: o servicing stack do 24H2+
  # exige WinRE habilitado p/ fechar a transação; sem ela o Windows Update falha.
  # ReFS NÃO encolhe depois de formatado -> o 'shrink' fica ANTES do 'format fs=refs'.
  # set id + gpt attributes = partição de recuperação "de verdade" (reagentc a acha
  # sozinho; o Windows instalado a mantém oculta, sem letra).
  cat > "$EXTRAS_DIR/refs_formata_automatico.bat" <<'REFS_EOF'
@echo off
echo ========================================
echo    FORMATADOR AUTOMATICO DE DISCO
echo ========================================
echo.
echo ATENCAO: Este script ira APAGAR TODOS OS DADOS
echo do Disco 0. Certifique-se de fazer backup!
echo.
echo NOTA: ReFS NAO e bootavel. O volume C: (ReFS)
echo serve apenas como volume de DADOS, nao para
echo instalar o Windows nele.
echo.
pause
echo.

echo Executando Diskpart...
(
echo sel dis 0
echo clean
echo conv gpt
echo cre par efi size=512
echo format fs=fat32 quick
echo assign letter w
echo cre par msr size=16
echo cre par pri size=1024
echo format fs=ntfs quick
echo assign letter r
echo set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
echo gpt attributes=0x8000000000000001
echo cre par pri
echo format fs=refs quick
echo assign letter c
echo exit
) | diskpart

echo.
echo ========================================
echo Processo concluido com sucesso!
echo Particoes criadas (nesta ordem no disco):
echo - W: (EFI, FAT32, 512MB)
echo - MSR (16MB, sem letra)
echo - R: (RECOVERY, NTFS, 1GB)
echo - C: (PRIMARY, ReFS, restante do disco)
echo.
echo O ReFS (C:) e a ULTIMA particao, entao pode ser
echo estendido depois se o disco crescer (ex.: Resize-VHD).
echo ========================================
echo.
echo Com o Windows instalado, verifique o WinRE assim:
echo    reagentc /info
echo    (esperado: Status do Windows RE: Enabled)
echo.
echo Caso o WinRE nao esteja presente, aplique assim:
echo    reagentc /enable
echo    reagentc /info
echo ========================================
pause
REFS_EOF
  # add_user.bat — cria a conta local "base" (admin) e reinicia. Rodado pelo
  # operador via Shift+F10 durante o Setup/OOBE. (msoobe é legado: em Win10/11
  # pode não existir; o && garante que o shutdown só roda se o msoobe existir.)
  cat > "$EXTRAS_DIR/add_user.bat" <<'ADDUSER_EOF'
net user base /add
net user base base
rem tentativa br
net localgroup administradores base /add
rem tentativa en
net localgroup administrators base /add
rem & (nao &&): no cmd e' sequencial - roda o msoobe e ESPERA, depois reinicia
rem SEMPRE (mesmo num errorlevel inesperado). -t 0 = reinicia na hora (sem os 30s).
oobe\msoobe & shutdown -r -t 0
ADDUSER_EOF
  # SetupComplete.cmd: o Windows roda este arquivo automaticamente no FIM do Setup,
  # como SYSTEM, antes do primeiro logon. Ideal p/ instalar apps offline (sem rede)
  # e p/ garantir o WinRE habilitado (o Setup costuma fazer, mas aqui fica auditável).
  # Vai p/ \Windows\Setup\Scripts\ dentro da install.wim (ver inject_extras...).
  cat > "$EXTRAS_DIR/SetupComplete.cmd" <<'SETUPC_EOF'
@echo off
setlocal
set "LOG=%SystemRoot%\Setup\Scripts\buildiso-postinstall.log"
set "SRC=%SystemRoot%\Setup\Files"
echo [buildiso] SetupComplete iniciado %DATE% %TIME%>>"%LOG%"

rem ---- WinRE: garante habilitado (necessario p/ o Windows Update no 24H2+) ----
rem  Sem WinRE o SSU falha em "WinRE is not enabled, cannot proceed with commit" e
rem  nenhum cumulativo entra (nem pelo WU, nem por DISM). O Setup normalmente habilita
rem  sozinho quando existe particao Recovery (refs_formata_automatico.bat cria uma);
rem  este passo cobre o caso em que nao habilitou. O status sai em ingles
rem  (Enabled/Disabled) mesmo no Windows pt-BR.
reagentc /info | find /i "Enabled" >nul
if errorlevel 1 (
  echo [buildiso] WinRE desabilitado; habilitando...>>"%LOG%"
  reagentc /enable>>"%LOG%" 2>&1
)
reagentc /info>>"%LOG%" 2>&1

rem ---- menu Novo: Documento de Texto / Bitmap / RTF ----
echo [buildiso] Corrigindo ShellNew (Novo -^> Documento de Texto)...>>"%LOG%"
call "%SystemRoot%\Setup\Scripts\fix-shellnew.cmd">>"%LOG%" 2>&1

rem ---- Google Chrome (MSI enterprise offline, instala por maquina) ----
if exist "%SRC%\chrome.msi" (
  echo [buildiso] Instalando Google Chrome...>>"%LOG%"
  msiexec /i "%SRC%\chrome.msi" /qn /norestart>>"%LOG%" 2>&1
  echo [buildiso] Chrome terminou %DATE% %TIME%>>"%LOG%"
)

rem ---- winget / App Installer ----
rem  O SetupComplete roda DEPOIS do OOBE, quando o 1o usuario JA existe. Provisionar
rem  (DISM) so registra p/ usuarios criados DEPOIS disso -> nao pega o 1o usuario.
rem  Por isso: (1) provisiona p/ usuarios FUTUROS e (2) agenda um RunOnce que, no
rem  1o logon, registra o winget p/ o usuario ATUAL via Add-AppxPackage (por-usuario,
rem  sem timing nem licenca). O passo (2) e' o que faz o winget "vir" de verdade.
if exist "%SRC%\winget\AppInstaller.msixbundle" (
  echo [buildiso] Provisionando winget p/ usuarios futuros (DISM)...>>"%LOG%"
  powershell -NoProfile -ExecutionPolicy Bypass -File "%SystemRoot%\Setup\Scripts\install-winget.ps1">>"%LOG%" 2>&1
  echo [buildiso] Agendando registro do winget p/ o 1o logon (RunOnce)...>>"%LOG%"
  reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce" /v "BuildisoWinget" /t REG_SZ /d "powershell -NoProfile -ExecutionPolicy Bypass -File \"%SystemRoot%\Setup\Scripts\register-winget.ps1\"" /f>>"%LOG%" 2>&1
)
rem ---- cache do menu Novo: fica em HKCU, por usuario ----
rem  Aqui ninguem logou ainda. O momento certo e' o 1o logon de CADA usuario, antes do
rem  Explorer montar o menu: Active Setup roda o StubPath 1x por usuario, antes do shell.
set "AS=HKLM\SOFTWARE\Microsoft\Active Setup\Installed Components\BuildisoShellNewCache"
reg add "%AS%" /ve /d "buildiso - limpa cache do menu Novo" /f>>"%LOG%" 2>&1
reg add "%AS%" /v "Version" /d "1,0,0,0" /f>>"%LOG%" 2>&1
reg add "%AS%" /v "StubPath" /d "reg.exe delete \"HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Discardable\PostSetup\ShellNew\" /f" /f>>"%LOG%" 2>&1

rem ---- pagefile.sys: desligado ja na imagem - offline, hive SYSTEM; aqui so reforca ----
rem  Log do valor encontrado: se vier ?:\pagefile.sys, o Setup regravou o da imagem.
reg query "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" /v PagingFiles>>"%LOG%" 2>&1
if exist "%SystemDrive%\pagefile.sys" echo [buildiso] ATENCAO: pagefile.sys presente - o Setup criou um.>>"%LOG%"
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" /v PagingFiles /t REG_MULTI_SZ /d "" /f>>"%LOG%" 2>&1
echo [buildiso] SetupComplete concluido %DATE% %TIME%>>"%LOG%"
endlocal
exit /b 0
SETUPC_EOF

  # fix-shellnew.cmd: restaura "Clique direito -> Novo -> Documento de Texto" (e Bitmap /
  # RTF). Em imagens UUP montadas fora do Windows as chaves ShellNew de .txt/.bmp/.rtf
  # podem vir incompletas -> o menu Novo perde essas entradas. Roda pelo SetupComplete
  # (SYSTEM), gravando em HKLM\SOFTWARE\Classes (= HKCR machine-wide). %%X%% vira %X%
  # literal no arquivo final; ItemName/command precisam do %SystemRoot% NAO expandido.
  cat > "$EXTRAS_DIR/fix-shellnew.cmd" <<'SHELLNEW_EOF'
@echo off
set "CLS=HKLM\SOFTWARE\Classes"

rem ---- .txt -> Documento de Texto ----
reg add "%CLS%\.txt" /ve /d "txtfile" /f
reg add "%CLS%\.txt" /v "Content Type" /d "text/plain" /f
reg add "%CLS%\.txt" /v "PerceivedType" /d "text" /f
reg add "%CLS%\.txt\ShellNew" /v "NullFile" /d "" /f
reg add "%CLS%\.txt\ShellNew" /v "ItemName" /t REG_EXPAND_SZ /d "@%%SystemRoot%%\system32\notepad.exe,-470" /f
reg add "%CLS%\txtfile" /ve /d "Documento de Texto" /f
reg add "%CLS%\txtfile\shell\open\command" /ve /t REG_EXPAND_SZ /d "%%SystemRoot%%\system32\NOTEPAD.EXE %%1" /f

rem ---- .bmp -> Imagem de bitmap (so define o ProgID se estiver vazio) ----
reg query "%CLS%\.bmp" /ve 2>nul | find /i "Paint" >nul || reg add "%CLS%\.bmp" /ve /d "Paint.Picture" /f
reg add "%CLS%\.bmp\ShellNew" /v "NullFile" /d "" /f
reg add "%CLS%\.bmp\ShellNew" /v "ItemName" /t REG_EXPAND_SZ /d "@%%SystemRoot%%\system32\mspaint.exe,-59414" /f

rem ---- .rtf -> Documento RTF (WordPad saiu no 24H2; a entrada fica, abre no app que estiver associado) ----
reg query "%CLS%\.rtf" /ve 2>nul | find /i "Document" >nul || reg add "%CLS%\.rtf" /ve /d "Wordpad.Document.1" /f
reg add "%CLS%\.rtf\ShellNew" /v "Data" /d "{\rtf1}" /f

exit /b 0
SHELLNEW_EOF

  # Provisiona o App Installer (winget) p/ todos os usuarios, com suas dependencias.
  # Add-AppxProvisionedPackage aceita o array de deps direto — bem mais limpo que cmd.
  cat > "$EXTRAS_DIR/install-winget.ps1" <<'WINGETPS_EOF'
$ErrorActionPreference = 'Continue'
$wg      = Join-Path $env:SystemRoot 'Setup\Files\winget'
$bundle  = Join-Path $wg 'AppInstaller.msixbundle'
$license = Join-Path $wg 'License.xml'
$deps = @(Get-ChildItem -Path (Join-Path $wg 'deps') -Recurse -Include *.appx,*.msix -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
if (Test-Path $bundle) {
  try {
    if (Test-Path $license) {
      Add-AppxProvisionedPackage -Online -PackagePath $bundle -DependencyPackagePath $deps -LicensePath $license | Out-Null
    } else {
      Add-AppxProvisionedPackage -Online -PackagePath $bundle -DependencyPackagePath $deps -SkipLicense | Out-Null
    }
    Write-Output "winget/App Installer provisionado com sucesso ($($deps.Count) dependencias)."
  } catch {
    Write-Output "ERRO ao provisionar winget: $($_.Exception.Message)"
  }
} else {
  Write-Output "AVISO: bundle do App Installer nao encontrado em $bundle"
}
WINGETPS_EOF

  # register-winget.ps1: roda no 1º LOGON do usuário (via RunOnce do SetupComplete),
  # no contexto DELE. Add-AppxPackage registra o winget p/ o usuário atual — é o que
  # garante o winget no PATH (provisionar via DISM não pega o 1º usuário do OOBE).
  cat > "$EXTRAS_DIR/register-winget.ps1" <<'REGWG_EOF'
$ErrorActionPreference = 'SilentlyContinue'
$log = Join-Path $env:TEMP 'buildiso-winget-register.log'
$wg  = Join-Path $env:SystemRoot 'Setup\Files\winget'
"[buildiso] register-winget iniciado $(Get-Date)" | Out-File -FilePath $log -Append
# Dependências PRIMEIRO (VCLibs / UI.Xaml / WindowsAppRuntime), depois o bundle.
Get-ChildItem -Path (Join-Path $wg 'deps') -Recurse -Include *.appx,*.msix -ErrorAction SilentlyContinue | ForEach-Object {
  try { Add-AppxPackage -Path $_.FullName -ForceApplicationShutdown; "  dep OK: $($_.Name)" | Out-File -FilePath $log -Append }
  catch { "  dep ERRO: $($_.Name) :: $($_.Exception.Message)" | Out-File -FilePath $log -Append }
}
$bundle = Join-Path $wg 'AppInstaller.msixbundle'
if (Test-Path $bundle) {
  try { Add-AppxPackage -Path $bundle -ForceApplicationShutdown; "  bundle OK -> winget registrado p/ $env:USERNAME" | Out-File -FilePath $log -Append }
  catch { "  bundle ERRO: $($_.Exception.Message)" | Out-File -FilePath $log -Append }
}
REGWG_EOF

  # pagefile desligado OFFLINE no hive SYSTEM da install.wim: o 1º boot já sobe sem
  # pagefile.sys. Offline não há CurrentControlSet -> ControlSet001. hex(7):00,00 = MULTI_SZ vazio.
  cat > "$EXTRAS_DIR/nopagefile-system.reg" <<'NOPF_EOF'
Windows Registry Editor Version 5.00

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Control\Session Manager\Memory Management]
"PagingFiles"=hex(7):00,00
NOPF_EOF

  # Windows espera CRLF em .bat/.cmd/.ps1 (idempotente: colapsa \r* p/ um \r só).
  sed -i 's/\r*$/\r/' "$EXTRAS_DIR"/*.bat "$EXTRAS_DIR"/*.cmd "$EXTRAS_DIR"/*.ps1
  echo ">> extras embutidos gerados (CRLF): $(ls "$EXTRAS_DIR" | paste -sd' ' -)"
}

# Baixa os instaladores offline p/ $PAYLOAD_DIR (cache compartilhado por nome de
# arquivo). Chrome = MSI enterprise. winget = bundle + license + deps (VCLibs /
# UI.Xaml / WindowsAppRuntime) extraídas do DesktopAppInstaller_Dependencies.zip da
# release oficial. Falhas são NÃO-fatais: apenas pula o app que não baixou.
fetch_payloads() {
  [ "$CHROME" = "1" ] || [ "$WINGET" = "1" ] || { echo ">> Chrome e winget desativados; sem payloads."; return 0; }
  mkdir -p "$PAYLOAD_DIR"
  mkdir -p "$PAYLOAD_CACHE" 2>/dev/null || true   # cache é best-effort (pode ser read-only)
  # baixa url -> cache/<nome> (se faltar) e copia p/ destino. Sem cache, baixa direto.
  _dl_cached() { # url  cachename  dest
    local url="$1" cname="$2" dest="$3" cf="$PAYLOAD_CACHE/$2"
    mkdir -p "$(dirname "$dest")"
    if [ -w "$PAYLOAD_CACHE" ] && [ -s "$cf" ]; then
      echo ">> cache HIT: $cname"; cp -f "$cf" "$dest"; return 0
    fi
    echo ">> baixando $cname ..."
    curl -fSL --http1.1 -m 1800 --retry 5 --retry-delay 5 -o "$dest.partial" "$url" \
      || { rm -f "$dest.partial"; return 1; }
    mv -f "$dest.partial" "$dest"
    [ -w "$PAYLOAD_CACHE" ] && cp -f "$dest" "$cf" 2>/dev/null || true
    return 0
  }

  if [ "$CHROME" = "1" ]; then
    _dl_cached "$CHROME_URL" "chrome.msi" "$PAYLOAD_DIR/chrome.msi" \
      || { echo ">> AVISO: falha ao baixar o Chrome; seguindo SEM ele."; rm -f "$PAYLOAD_DIR/chrome.msi"; }
  fi

  if [ "$WINGET" = "1" ]; then
    # arch do zip de deps: amd64->x64, arm64->arm64 (o uupdump é amd64 por padrão).
    local zarch; case "$ARCH" in arm64) zarch="arm64" ;; *) zarch="x64" ;; esac
    local rel burl lurl durl tag
    rel=""
    [ "$OFFLINE" = "1" ] || rel="$(curl -fsSL -m 60 "https://api.github.com/repos/$WINGET_REPO/releases/latest" 2>/dev/null || true)"
    burl="$(printf '%s' "$rel" | jq -r '.assets[]?|select(.name|endswith(".msixbundle"))|.browser_download_url' 2>/dev/null | head -1)"
    lurl="$(printf '%s' "$rel" | jq -r '.assets[]?|select(.name|endswith("_License1.xml"))|.browser_download_url' 2>/dev/null | head -1)"
    durl="$(printf '%s' "$rel" | jq -r '.assets[]?|select(.name=="DesktopAppInstaller_Dependencies.zip")|.browser_download_url' 2>/dev/null | head -1)"
    tag="$(printf '%s' "$rel" | jq -r '.tag_name // "latest"' 2>/dev/null)"
    if [ -z "$burl" ] || [ "$burl" = "null" ]; then
      # sem API (offline/GitHub fora): usa a versão mais nova do winget que já está em cache
      local cb; cb="$(ls -1 "$PAYLOAD_CACHE"/winget_*_AppInstaller.msixbundle 2>/dev/null | sort -V | tail -1)"
      if [ -n "$cb" ]; then
        tag="$(basename "$cb" | sed 's/^winget_//; s/_AppInstaller\.msixbundle$//')"
        burl="cache"; lurl=""; durl=""
        [ -s "$PAYLOAD_CACHE/winget_${tag}_License.xml" ] && lurl="cache"
        [ -s "$PAYLOAD_CACHE/winget_${tag}_deps.zip" ] && durl="cache"
        echo ">> AVISO: API do GitHub indisponível; usando o winget $tag do cache."
      fi
    fi
    if [ -n "$burl" ] && [ "$burl" != "null" ]; then
      echo ">> winget release: $tag (deps: $zarch)"
      local ok=1
      _dl_cached "$burl" "winget_${tag}_AppInstaller.msixbundle" "$PAYLOAD_DIR/winget/AppInstaller.msixbundle" || ok=0
      if [ -n "$lurl" ] && [ "$lurl" != "null" ]; then
        _dl_cached "$lurl" "winget_${tag}_License.xml" "$PAYLOAD_DIR/winget/License.xml" \
          || echo ">> (sem License.xml; uso -SkipLicense no provisionamento)"
      fi
      if [ -n "$durl" ] && [ "$durl" != "null" ]; then
        if _dl_cached "$durl" "winget_${tag}_deps.zip" "$PAYLOAD_DIR/winget/_deps.zip"; then
          rm -rf "$PAYLOAD_DIR/winget/deps"; mkdir -p "$PAYLOAD_DIR/winget/deps"
          # -j: descarta a pasta arch; pega só os pacotes da arquitetura do build.
          unzip -o -j "$PAYLOAD_DIR/winget/_deps.zip" "$zarch/*" -d "$PAYLOAD_DIR/winget/deps" >/dev/null 2>&1 \
            || { echo ">> AVISO: não extraí deps '$zarch'; tentando todas."; unzip -o -j "$PAYLOAD_DIR/winget/_deps.zip" -d "$PAYLOAD_DIR/winget/deps" >/dev/null 2>&1 || ok=0; }
          rm -f "$PAYLOAD_DIR/winget/_deps.zip"
        else
          ok=0
        fi
      fi
      if [ "$ok" != "1" ] || [ ! -s "$PAYLOAD_DIR/winget/AppInstaller.msixbundle" ]; then
        echo ">> AVISO: payload do winget incompleto; seguindo SEM winget."; rm -rf "$PAYLOAD_DIR/winget"
      fi
    else
      echo ">> AVISO: não descobri o asset do winget (API GitHub indisponível?); seguindo SEM winget."
    fi
  fi

  echo ">> Payloads prontos:"; find "$PAYLOAD_DIR" -type f -printf '   %p (%s bytes)\n' 2>/dev/null || true
}

# Injeta no convert.sh, logo antes da criação da ISO: (1) os .bat na raiz da ISO e
# (2) Chrome/winget DENTRO da install.wim (todos os índices) + SetupComplete.cmd.
# A lógica fica num arquivo separado ($WORK/buildiso_inject.sh) que o convert.sh
# faz 'source' em runtime — assim ele enxerga as variáveis do conversor ($type,
# $tempDir, $indexesExported, ISODIR) com aspas/escapes normais, sem inferno de awk.
# Idempotente E atualizável: remove qualquer injeção anterior (bloco novo entre
# sentinelas OU o formato antigo só-.bat já presente no cache) antes de reaplicar.
inject_extras_into_convert() {
  local cs="$WORK/files/convert.sh"
  [ -f "$cs" ] || { echo "ERRO: convert.sh ausente — não dá p/ injetar os extras."; exit 1; }
  # Falha CEDO (antes da conversão longa) se o ponto-âncora não existir.
  grep -q 'Creating ISO image' "$cs" || {
    echo "ERRO: âncora 'Creating ISO image' não encontrada no convert.sh."
    echo "      A versão do conversor mudou — ajuste inject_extras_into_convert."
    exit 1
  }
  # Limpa injeções anteriores: bloco novo (sentinelas) + formato antigo (.bat inline).
  sed -i \
    -e '/# BUILDISO_INJECT_BEGIN/,/# BUILDISO_INJECT_END/d' \
    -e '/BUILDISO_EXTRA_INJECT/d' \
    -e '\#_extras/notpm.bat.*ISODIR/#d' \
    "$cs"

  # Arquivo de injeção (sourced em runtime). Heredoc QUOTED: $type/$tempDir/etc.
  # ficam literais p/ o convert.sh avaliar; @@EXTRAS@@/@@PAYLOAD@@ são placeholders.
  local inj="$WORK/buildiso_inject.sh"
  cat > "$inj" <<'INJ_EOF'
# extras do build-windows-iso.sh — rodado via 'source' pelo convert.sh
__EX="@@EXTRAS@@"
__PL="@@PAYLOAD@@"
__ALLSRC="@@ALLSRC@@"

# (0) boot.wim índice 2 (Setup) completo — ver BOOTWIM_ALL_SOURCES na config.
#     Roda ANTES de tudo: o boot.wim já está pronto aqui (convert.sh o monta antes do
#     install.wim) e ainda não foi para a ISO.
if [ "$__ALLSRC" = "1" ] && [ -f ISODIR/sources/boot.wim ]; then
  __have="${tempDir:-/tmp}/buildiso_boot2_have.txt"
  __add="${tempDir:-/tmp}/buildiso_boot2_add.txt"
  # o que já existe no índice 2 (caminhos em minúsculas p/ comparar sem case)
  wimlib-imagex dir ISODIR/sources/boot.wim 2 2>/dev/null | tr '\\' '/' | tr '[:upper:]' '[:lower:]' | sort -u > "$__have"
  : > "$__add"
  while IFS= read -r __f; do
    __rel="${__f#ISODIR/}"
    case "$__rel" in
      sources/boot.wim|sources/install.*|*.swm|*.esd) continue ;;
    esac
    __low="$(printf '/%s' "$__rel" | tr '[:upper:]' '[:lower:]')"
    grep -qxF "$__low" "$__have" || printf 'add "%s" "/%s"\n' "$__f" "$__rel" >> "$__add"
  done < <(find ISODIR/sources -type f)
  __n="$(wc -l < "$__add")"
  if [ "$__n" -gt 0 ]; then
    if wimlib-imagex update ISODIR/sources/boot.wim 2 < "$__add" >/dev/null 2>&1; then
      echo "  [extra] boot.wim índice 2 (Setup): +$__n arquivos de sources/ que a lista fixa do convert.sh não incluía:"
      sed -n 's/^add "ISODIR\/\([^"]*\)".*/     \1/p' "$__add" | head -60
      [ "$__n" -gt 60 ] && echo "     ... (+$((__n - 60)))" || true
    else
      echo "  [extra] AVISO: falhou adicionar arquivos extras ao boot.wim índice 2 (seguindo assim mesmo)"
    fi
  else
    echo "  [extra] boot.wim índice 2 já contém tudo de sources/ (nada a adicionar)"
  fi
fi

# (0b) CAUSA RAIZ do CANARY (vNext 29648) cair no menu de recuperação, achada em 2026-09
#      comparando os hives do boot.wim gerado no Linux vs no Windows:
#        SOFTWARE\Microsoft\Windows NT\CurrentVersion\WinPE\CustomShell = X:\sources\recovery\RecEnv.exe
#      RecEnv.exe É a tela "Escolha uma opção". No WinRE do vNext a recuperação é lançada
#      por essa chave, não mais só pelo winpeshl.ini. O convert.sh apaga o .ini e pronto ->
#      o RecEnv sobe antes do setup.exe. O conversor Windows remove a chave; fazemos igual,
#      nos 2 índices, com o mesmo chntpw -e que o convert.sh já usa. Só age se a chave
#      existir (no 25H2 não existe -> no-op), por isso vale p/ todos os canais.
if [ -f ISODIR/sources/boot.wim ] && command -v hivexget >/dev/null 2>&1 && command -v chntpw >/dev/null 2>&1; then
  __idx=1
  while [ "$__idx" -le 2 ]; do
    __hd="${tempDir:-/tmp}/buildiso_hive_$__idx"; rm -rf "$__hd"; mkdir -p "$__hd"
    __cs=""
    if wimlib-imagex extract ISODIR/sources/boot.wim "$__idx" /Windows/System32/config/SOFTWARE --dest-dir="$__hd" --no-acls >/dev/null 2>&1; then
      __cs="$(hivexget "$__hd/SOFTWARE" 'Microsoft\Windows NT\CurrentVersion\WinPE' CustomShell 2>/dev/null || true)"
    fi
    if [ -n "$__cs" ]; then
      printf 'cd Microsoft\\Windows NT\\CurrentVersion\\WinPE\ndv CustomShell\nq\ny\n' | chntpw -e "$__hd/SOFTWARE" >/dev/null 2>&1 || true
      if [ -z "$(hivexget "$__hd/SOFTWARE" 'Microsoft\Windows NT\CurrentVersion\WinPE' CustomShell 2>/dev/null || true)" ] \
         && wimlib-imagex update ISODIR/sources/boot.wim "$__idx" --command "add $__hd/SOFTWARE /Windows/System32/config/SOFTWARE" >/dev/null 2>&1; then
        echo "  [extra] boot.wim índice $__idx: removido WinPE\\CustomShell ($__cs) -> o WinRE não sequestra mais o boot; setup.exe roda"
      else
        echo "  [extra] AVISO: não consegui remover WinPE\\CustomShell do índice $__idx (ISO pode cair na recuperação)"
      fi
    fi
    __idx=$((__idx + 1))
  done
fi

# (1) .bat na raiz da ISO (gravados no UDF pelo genisoimage logo a seguir)
cp -f "$__EX/notpm.bat" "$__EX/refs_formata_automatico.bat" "$__EX/add_user.bat" "$__EX/tira_sid.bat" "$__EX/olha_sid.bat" ISODIR/ 2>/dev/null \
  && echo "  [extra] notpm.bat + refs_formata_automatico.bat + add_user.bat + tira_sid.bat + olha_sid.bat -> raiz da ISO" || true

# (2) Chrome + winget DENTRO da install.$type (todos os índices) + SetupComplete.cmd.
#     Instalam no 1º boot (SetupComplete.cmd roda como SYSTEM, sem rede).
#     O SetupComplete.cmd entra SEMPRE (garante o WinRE), mesmo sem payloads.
__wim="ISODIR/sources/install.$type"
if [ -f "$__wim" ] && [ -f "$__EX/SetupComplete.cmd" ]; then
  __u="${tempDir:-/tmp}/buildiso_payload_update.txt"
  {
    echo "add \"$__EX/SetupComplete.cmd\"    /Windows/Setup/Scripts/SetupComplete.cmd"
    echo "add \"$__EX/fix-shellnew.cmd\"      /Windows/Setup/Scripts/fix-shellnew.cmd"
    echo "add \"$__EX/install-winget.ps1\"   /Windows/Setup/Scripts/install-winget.ps1"
    echo "add \"$__EX/register-winget.ps1\"  /Windows/Setup/Scripts/register-winget.ps1"
    # tira_sid/olha_sid também DENTRO do Windows (C:\Windows está no PATH): na tela de
    # criar usuário de um vhdx copiado, sem ISO plugada, basta Shift+F10 -> tira_sid
    echo "add \"$__EX/tira_sid.bat\"         /Windows/tira_sid.bat"
    echo "add \"$__EX/olha_sid.bat\"          /Windows/olha_sid.bat"
    [ -f "$__PL/chrome.msi" ] && echo "add \"$__PL/chrome.msi\" /Windows/Setup/Files/chrome.msi"
    if [ -f "$__PL/winget/AppInstaller.msixbundle" ]; then
      echo "add \"$__PL/winget/AppInstaller.msixbundle\" /Windows/Setup/Files/winget/AppInstaller.msixbundle"
      [ -f "$__PL/winget/License.xml" ] && echo "add \"$__PL/winget/License.xml\" /Windows/Setup/Files/winget/License.xml"
      for __d in "$__PL"/winget/deps/*; do
        [ -f "$__d" ] && echo "add \"$__d\" /Windows/Setup/Files/winget/deps/$(basename "$__d")"
      done
    fi
  } > "$__u"
  __i=1
  while [ "$__i" -le "${indexesExported:-1}" ]; do
    if wimlib-imagex update "$__wim" "$__i" < "$__u" >/dev/null 2>&1; then
      echo "  [extra] SetupComplete.cmd (WinRE) + Chrome/winget -> install.$type (índice $__i)"
    else
      echo "  [extra] AVISO: falhou enxertar SetupComplete/payloads no índice $__i de install.$type"
    fi
    __i=$((__i + 1))
  done
else
  echo "  [extra] (install.$type ou SetupComplete.cmd ausente — enxerto pulado)"
fi

# (2c) pagefile desligado já na IMAGEM (SYSTEM\ControlSet001): o 1º boot não cria pagefile.sys.
if [ -f "$__wim" ]; then
  __i=1
  while [ "$__i" -le "${indexesExported:-1}" ]; do
    __hd="${tempDir:-/tmp}/buildiso_syshive_$__i"; rm -rf "$__hd"; mkdir -p "$__hd"
    if wimlib-imagex extract "$__wim" "$__i" /Windows/System32/config/SYSTEM --dest-dir="$__hd" --no-acls >/dev/null 2>&1 \
       && hivexregedit --merge --prefix 'HKEY_LOCAL_MACHINE\SYSTEM' "$__hd/SYSTEM" "$__EX/nopagefile-system.reg" >/dev/null 2>&1 \
       && wimlib-imagex update "$__wim" "$__i" --command "add \"$__hd/SYSTEM\" /Windows/System32/config/SYSTEM" >/dev/null 2>&1; then
      echo "  [extra] pagefile desligado já na imagem (índice $__i) -> o 1º boot não cria pagefile.sys"
    else
      echo "  [extra] AVISO: não consegui desligar o pagefile offline no índice $__i (fica só o reforço do SetupComplete)"
    fi
    rm -rf "$__hd"
    __i=$((__i + 1))
  done
fi

# (3) install.wim > 4GiB-1 não cabe no ISO9660. O -allow-limited-size faz o
#     genisoimage aceitar, mas grava tamanho TRUNCADO no lado ISO9660 — e se a
#     mídia for lida por ISO9660 (Ventoy/USB, várias BIOS) o Setup não abre a WIM e
#     cai na tela "Escolha uma opção" (recuperação) em vez de instalar. Solução
#     limpa: dividir em install.swm + install2.swm (pedaços de 3800 MB). O Setup lê
#     .swm nativamente, sem configurar nada. Roda DEPOIS do enxerto (2), p/ o
#     payload já estar dentro.
if [ "$type" = "wim" ] && [ -f "$__wim" ]; then
  __sz="$(stat -c %s "$__wim" 2>/dev/null || echo 0)"
  if [ "$__sz" -ge 4294967295 ]; then
    echo "  [extra] install.wim tem $__sz bytes (>4GiB): dividindo em .swm de 3800MB..."
    rm -f ISODIR/sources/install*.swm
    if wimlib-imagex split "$__wim" "ISODIR/sources/install.swm" 3800 >/dev/null 2>&1; then
      rm -f "$__wim"
      echo "  [extra] OK: $(ls ISODIR/sources/install*.swm 2>/dev/null | xargs -n1 basename | paste -sd' ' -)"
    else
      rm -f ISODIR/sources/install*.swm
      echo "  [extra] AVISO: split falhou; mantendo install.wim (ISO vai depender do -allow-limited-size)"
    fi
  fi
fi
true
INJ_EOF
  # Resolve os placeholders p/ caminhos absolutos (# como delim: paths têm /).
  # BOOTWIM_ALL_SOURCES: auto -> 1 só no CANARY.
  local allsrc="$BOOTWIM_ALL_SOURCES"
  [ "$allsrc" = "auto" ] && { [ "$canal" = "CANARY" ] && allsrc=1 || allsrc=0; }
  sed -i -e "s#@@EXTRAS@@#$EXTRAS_DIR#g" -e "s#@@PAYLOAD@@#$PAYLOAD_DIR#g" -e "s#@@ALLSRC@@#$allsrc#g" "$inj"
  [ "$allsrc" = "1" ] && echo ">> boot.wim: índice 2 (Setup) será completado com TUDO de sources/ (BOOTWIM_ALL_SOURCES=$BOOTWIM_ALL_SOURCES, canal $canal)."

  # Injeta UMA linha de 'source' antes de "Creating ISO image", entre sentinelas.
  awk -v inj="$inj" '
    /Creating ISO image/ && !done {
      print "# BUILDISO_INJECT_BEGIN"
      print ". \"" inj "\""
      print "# BUILDISO_INJECT_END"
      done=1
    }
    { print }
  ' "$cs" > "$cs.new" && mv "$cs.new" "$cs"

  # install.wim > 4GiB: o genisoimage aborta ("larger than 4GiB-1 ... -allow-limited-size
  # was not specified"). A solução PRINCIPAL é o split em .swm no buildiso_inject.sh
  # (passo 3). A flag fica só como rede de segurança se o split falhar — CUIDADO: com
  # ela o ISO9660 grava tamanho truncado; se a mídia for lida por ISO9660 (Ventoy/USB)
  # o Setup não abre a WIM e cai na tela de recuperação. Idempotente: só adiciona se faltar.
  # Só mexe em linhas onde a chamada é seguida de opção (-...), p/ não tocar em
  # 'command -v genisoimage' nem em textos de echo. O convert.sh chama pela
  # variável: "$genisoimage" -b ... (2 chamadas: EFI-only e BIOS+EFI).
  sed -i -E '/-allow-limited-size/! s/("\$genisoimage"|(^|[^[:alnum:]_$-])genisoimage) (-)/\1 -allow-limited-size \3/' "$cs"
  grep -qE 'genisoimage"? -allow-limited-size' "$cs" \
    && echo ">> convert.sh: genisoimage com -allow-limited-size (install.wim pode passar de 4GiB)." \
    || echo ">> AVISO: não achei a chamada do genisoimage no convert.sh p/ adicionar -allow-limited-size."
  chmod +x "$cs"
  echo ">> convert.sh ajustado: .bat na raiz + SetupComplete/Chrome/winget na install.wim (antes do genisoimage)."
}
write_embedded_extras
fetch_payloads
inject_extras_into_convert

# ----------------------------- ajustar ConvertConfig -------------------------
# O ConvertConfig.ini controla o que entra na ISO. Forçamos:
#   wim->esd off (mantém install.wim), e a flag de apps conforme $APPS.
# (As edições/idioma já vieram filtrados no pacote.)
CFG="$WORK/ConvertConfig.ini"
if [ -f "$CFG" ]; then
  # [NÃO TESTADO] — chaves do ConvertConfig podem mudar entre builds do uupdump;
  # estes sed são best-effort e não quebram o build se a chave não existir.
  if [ "$APPS" = "0" ]; then
    sed -i 's/^AddDesktopApps.*/AddDesktopApps=0/' "$CFG" 2>/dev/null || true
    sed -i 's/^AddTeamsApp.*/AddTeamsApp=0/'       "$CFG" 2>/dev/null || true
  fi
  sed -i 's/^wim2esd.*/wim2esd=0/' "$CFG" 2>/dev/null || true
fi

# NOTA: não há "cache de UUPs" separado. Como o WORK é por-UUID, o download
# (UUPs/) já persiste na pasta do build; re-rodar o MESMO build reaproveita
# (aria2 -c verifica e pula). Trocar de canal usa outra pasta — sem colisão.

# ----------------------------- converter -> ISO ------------------------------
echo ">> Baixando pacotes UUP da Microsoft e convertendo em ISO (demora)..."
echo "   (esta etapa é do conversor OFICIAL do uupdump; pode levar bem tempo)"
# O convert.sh oficial usa `mktemp -d`, que cai em /tmp. Aqui /tmp é tmpfs de
# ~1.7G (RAM) e a extração de FODs grandes (ex: Edge-WebView ~227MB comprimido)
# estoura isso -> "Failed to extract ...cab". mktemp respeita $TMPDIR, então
# apontamos pro disco grande do $WORK. Não precisa editar o script oficial.
export TMPDIR="$WORK/tmp"
rm -rf "$TMPDIR"; mkdir -p "$TMPDIR"   # limpo: cada tentativa do mktemp deixa sobra
echo ">> TMPDIR do conversor -> $TMPDIR (evita estouro do /tmp tmpfs)."

# Daqui pra frente quem trabalha é o script oficial do uupdump. Os conversores
# já foram pré-baixados acima; o retry aqui cobre blips no download dos pacotes
# UUP da Microsoft. aria2 usa -c (continue), então retoma de onde parou.
# OFFLINE: o conversor oficial baixa do uupdump a lista de arquivos (aria2_script.<pid>.txt) a CADA
# execução; com a API fora ele recebe UNSUPPORTED_COMBINATION. Um "shim" de aria2c, só neste modo:
#  (1) ao ser pedido o aria2_script, entrega a lista mais recente VÁLIDA já existente no WORK;
#  (2) ao ser pedido p/ baixar essa lista, confere os UUPs por sha1: se todos presentes e íntegros,
#      pula o download (links da Microsoft podem ter expirado); senão chama o aria2c de verdade.
# Qualquer outra chamada (converter_multi etc.) passa direto ao aria2c real.
if [ "$OFFLINE" = "1" ]; then
  SHIM_DIR="$WORK/_offline_bin"; mkdir -p "$SHIM_DIR"
  export UUP_REAL_ARIA2C="$(command -v aria2c)" UUP_OFFLINE_WORK="$WORK"
  cat > "$SHIM_DIR/aria2c" <<'SHIM_EOF'
#!/usr/bin/env bash
real="$UUP_REAL_ARIA2C"; work="$UUP_OFFLINE_WORK"
args=("$@"); out=""; inp=""; dir=""; i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
    -o) i=$((i+1)); out="${args[$i]:-}" ;;
    --out=*) out="${a#--out=}" ;;
    -o?*) out="${a#-o}" ;;
    -i) i=$((i+1)); inp="${args[$i]:-}" ;;
    --input-file=*) inp="${a#--input-file=}" ;;
    -i?*) inp="${a#-i}" ;;
    -d) i=$((i+1)); dir="${args[$i]:-}" ;;
    --dir=*) dir="${a#--dir=}" ;;
    -d?*) dir="${a#-d}" ;;
  esac
  i=$((i+1))
done
valid_list() { [ -s "$1" ] && grep -q '^http' "$1" && ! grep -q 'UUPDUMP_ERROR' "$1"; }
case "$(basename "${out:-x}")" in
  aria2_script.*.txt)
    for f in $(ls -1t "$work"/aria2_script.*.txt 2>/dev/null); do
      [ "$(basename "$f")" = "$(basename "$out")" ] && continue
      if valid_list "$f"; then
        cp -f "$f" "$out"
        echo "(OFFLINE) lista de arquivos reaproveitada: $(basename "$f")"
        exit 0
      fi
    done
    echo "(OFFLINE) nenhuma lista aria2_script válida no WORK; chamando o aria2c real." >&2
    ;;
esac
case "$(basename "${inp:-x}")" in
  aria2_script.*.txt)
    d="${dir:-UUPs}"; ok=1; n=0
    while IFS="$(printf '\t')" read -r name sum; do
      [ -n "$name" ] || continue
      n=$((n+1))
      if [ ! -f "$d/$name" ]; then echo "(OFFLINE) falta: $d/$name"; ok=0; break; fi
      if [ -n "$sum" ] && [ "$(sha1sum "$d/$name" | cut -d' ' -f1)" != "$sum" ]; then
        echo "(OFFLINE) checksum não confere: $d/$name"; ok=0; break
      fi
    done < <(awk '
      /^https?:\/\// { if (o) print o"\t"s; o=""; s="" }
      /^[[:space:]]*out=/ { sub(/^[[:space:]]*out=/,""); o=$0 }
      /^[[:space:]]*checksum=sha-1=/ { sub(/^[[:space:]]*checksum=sha-1=/,""); s=$0 }
      END { if (o) print o"\t"s }' "$inp")
    if [ "$ok" = "1" ] && [ "$n" -gt 0 ]; then
      echo "(OFFLINE) $n UUPs presentes e íntegros em $d; pulando o download da Microsoft."
      exit 0
    fi
    echo "(OFFLINE) UUPs incompletos; tentando o aria2c real (os links da Microsoft podem ter expirado)." >&2
    ;;
esac
exec "$real" "$@"
SHIM_EOF
  chmod +x "$SHIM_DIR/aria2c"
  export PATH="$SHIM_DIR:$PATH"
  echo ">> OFFLINE: shim de aria2c ativo ($SHIM_DIR): lista de arquivos do WORK + UUPs conferidos por sha1."
fi
MAX_TRIES="${RETRIES:-3}"
SLEEP_BETWEEN="${SLEEP_BETWEEN:-10}"
attempt=1
while : ; do
  echo ">> Tentativa $attempt/$MAX_TRIES do conversor..."
  # IMPORTANTE: capturar rc no ELSE. Um `if cmd; then..; fi` SEM else retorna 0
  # quando cmd falha, então `rc=$?` após o `fi` pegaria 0 e mascararia a falha.
  if "$WORK/uup_download_linux.sh"; then
    echo ">> Conversor terminou OK (tentativa $attempt)."
    break
  else
    rc=$?
  fi
  if [ "$attempt" -ge "$MAX_TRIES" ]; then
    echo "ERRO: conversor falhou em todas as $MAX_TRIES tentativas (último rc=$rc)."
    exit "$rc"
  fi
  echo ">> Falhou (rc=$rc). Aguardando ${SLEEP_BETWEEN}s antes de tentar de novo..."
  sleep "$SLEEP_BETWEEN"
  attempt=$((attempt + 1))
done

# ----------------------------- coletar a ISO ---------------------------------
ISO_FOUND="$(ls -1t "$WORK"/*.ISO "$WORK"/*.iso 2>/dev/null | head -1 || true)"
if [ -z "$ISO_FOUND" ]; then
  echo "ERRO: a conversão terminou mas não achei .iso em $WORK."
  echo "      Verifique a saída do conversor acima (download da MS pode ter falhado)."
  exit 1
fi

# BUILD pode estar vazio se o uuid veio por argumento; tenta extrair do nome do
# .iso que o conversor gerou (costuma começar com o número do build).
if [ -z "$BUILD" ]; then
  BUILD="$(basename "$ISO_FOUND" | grep -oE '^[0-9]+\.[0-9]+' || true)"
  [ -n "$BUILD" ] || BUILD="desconhecido"
fi

# Os .bat já foram embutidos na raiz da ISO ANTES do genisoimage (ver
# inject_extras_into_convert) — a ISO crua aqui JÁ os contém. Verificação não-fatal
# via mount UDF (os arquivos ficam no UDF; ISO9660 está com --hide "*").
_mp="$(mktemp -d)"
if mount -t udf -o loop,ro "$ISO_FOUND" "$_mp" 2>/dev/null \
   || mount -o loop,ro "$ISO_FOUND" "$_mp" 2>/dev/null; then
  if [ -f "$_mp/notpm.bat" ] && [ -f "$_mp/refs_formata_automatico.bat" ]; then
    echo ">> confirmado: notpm.bat e refs_formata_automatico.bat estão na raiz da ISO."
  else
    echo ">> AVISO: não encontrei os .bat na raiz montada — verifique antes de gravar."
  fi
  umount "$_mp" 2>/dev/null
else
  echo ">> (não consegui montar p/ verificar; injeção é determinística, deve estar ok)"
fi
rmdir "$_mp" 2>/dev/null || true

# Registra a ÚLTIMA execução que deu certo (por arch+canal): no modo offline o script usa este
# uuid em vez de adivinhar um build mais novo (que não teria pacote nem UUPs baixados).
if [ "$BUILD" != "desconhecido" ]; then
  mkdir -p "$(dirname "$LAST_FILE")" 2>/dev/null \
    && printf '%s\t%s\tbuild: %s\n' "$UUID" "$(printf '%s' "${info:-}" | cut -f2)" "$BUILD" > "$LAST_FILE" 2>/dev/null \
    && echo ">> última execução registrada: $LAST_FILE" || true
fi

# ----------------------------- nomear e mover --------------------------------
# Padrão: win11_pro_ptbr_<build>_<canal>_com_script_anti_tpm_e_refs.iso
# ($canal = oficial|RC|DEV, definido na seção de descoberta por canal)
DEFAULT_NAME="win11_pro_ptbr_${BUILD}_${canal}_com_script_anti_tpm_e_refs.iso"
OUT="${OUT:-$ORIG_PWD/$DEFAULT_NAME}"
mv -f "$ISO_FOUND" "$OUT" 2>/dev/null || OUT="$ISO_FOUND"

echo "ISO gerada em: $OUT"