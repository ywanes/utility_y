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
#            VIRTIO=0|1 (1 = virtio-win-gt-x64.msi offline instalado no 1º boot: viostor/netkvm/... p/ rodar
#              no QEMU com -device virtio-blk-pci / virtio-net-pci; padrão 1)
#              Dentro do Windows ficam C:\Windows\System32\install_virtio.cmd (instala/re-arma; o
#              SetupComplete chama sozinho, ANTES do Chrome) e check_virtio.cmd (confere; errorlevel 0 = ok,
#              1-99 = falhas, 100 = NAO VALIDADO: o PnP nunca instalou um disco virtio neste Windows).
#              Log: C:\Windows\Setup\Scripts\buildiso-virtio.log. Se o boot em virtio-blk ainda der
#              INACCESSIBLE_BOOT_DEVICE: boote 1x no controlador antigo com um disco virtio extra plugado.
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
# virtio-win (drivers assinados WHQL p/ QEMU/KVM). O MSI instala viostor (boot-start), netkvm, vioscsi,
# balloon etc. Validado 17/12/2026 num Win11 26100: apos instalar, o disco passa a bootar em virtio-blk.
VIRTIO="${VIRTIO:-1}"
VIRTIO_URL="${VIRTIO_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/latest-virtio/virtio-win-gt-x64.msi}"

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

rem ---- virtio-win (viostor/netkvm/...): permite bootar em virtio-blk no QEMU/Yvm ----
rem  PRIMEIRO passo pesado, de proposito: em 21/12/2026 um disco foi copiado/desligado durante o
rem  msiexec do Chrome (que vinha antes) e o virtio nunca chegou a ser instalado.
rem  Toda a logica mora em System32\install_virtio.cmd (pode ser rodado de novo a mao, e' idempotente);
rem  System32\check_virtio.cmd confere o resultado. Log proprio: Setup\Scripts\buildiso-virtio.log
if exist "%SystemRoot%\System32\install_virtio.cmd" (
  echo [buildiso] Instalando virtio-win: install_virtio.cmd...>>"%LOG%"
  call "%SystemRoot%\System32\install_virtio.cmd">>"%LOG%" 2>&1
  echo [buildiso] install_virtio.cmd terminou %DATE% %TIME%>>"%LOG%"
  if exist "%SystemRoot%\System32\check_virtio.cmd" call "%SystemRoot%\System32\check_virtio.cmd">>"%LOG%" 2>&1
)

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

  # install_virtio.cmd + check_virtio.cmd -> \Windows\System32 (no PATH: da p/ rodar a mao, inclusive no
  # Shift+F10 do OOBE). O SetupComplete chama os dois ANTES do Chrome. Motivos (medidos em 22/12/2026 num
  # Win11 26100 instalado em AHCI e depois bootado em virtio-blk):
  #  - a gravacao OFFLINE do Services\viostor no hive SYSTEM NAO sobrevive ao Setup (o PagingFiles vazio,
  #    gravado no mesmo passo, sobrevive; o Services\viostor some) -> o servico tem de nascer no 1o boot;
  #  - o Windows desarma storage boot-start que nao usou (Services\<drv>\StartOverride 0=3; visto no stornvme)
  #    -> "Start virou 3 depois do reboot": por isso a tarefa BuildisoVirtioKeep re-arma a cada boot;
  #  - MSI no DriverStore + Services\viostor Start=0 (so reg import, ImagePath em System32\drivers) deu
  #    INACCESSIBLE_BOOT_DEVICE no 1o boot em virtio-blk; depois de UM boot em AHCI com um disco virtio
  #    extra visivel (PnP instalou o dispositivo) o boot em virtio-blk funcionou. O install_virtio.cmd
  #    deixa o servico como o PnP deixa (ImagePath no DriverStore, Tag, Group, sem StartOverride), mas o
  #    caso "nunca viu disco virtio" com este .cmd AINDA NAO FOI VALIDADO ponta a ponta.
  if [ "$VIRTIO" = "1" ]; then
  cat > "$EXTRAS_DIR/install_virtio.cmd" <<'INSTVIO_EOF'
@echo off
rem install_virtio.cmd [/keep ^| /boot]   (buildiso) - rodar como Administrador/SYSTEM. Idempotente.
rem   sem argumento: instala o virtio-win (MSI offline em Setup\Files), arma viostor/vioscsi como
rem                  boot-start e agenda a tarefa BuildisoVirtioKeep (re-arma a cada boot).
rem   /keep        : so re-arma o boot-start (rapido).
rem   /boot        : usado pela tarefa: re-arma na hora e de novo apos 60s.
rem   Saida: 0 = viostor armado e conferido, 1 = viostor NAO armado, 5 = sem admin
rem   Conferir: check_virtio.cmd     Log: %SystemRoot%\Setup\Scripts\buildiso-virtio.log
setlocal EnableExtensions DisableDelayedExpansion
set "SCR=%SystemRoot%\Setup\Scripts"
set "LOG=%SCR%\buildiso-virtio.log"
set "SRC=%SystemRoot%\Setup\Files"
set "SVC=HKLM\SYSTEM\CurrentControlSet\Services"
set "REPO=%SystemRoot%\System32\DriverStore\FileRepository"
set "ERR=0"
rem  fltmc exige admin e, ao contrario do "net session", nao depende do servico Servidor
fltmc >nul 2>&1
if errorlevel 1 goto noadmin
if not exist "%SCR%" mkdir "%SCR%" >nul 2>&1
if exist "%LOG%" for %%F in ("%LOG%") do if %%~zF GTR 524288 move /y "%LOG%" "%LOG%.old" >nul 2>&1
>>"%LOG%" echo [virtio] ==== install_virtio %* - %DATE% %TIME%
if /i "%~1"=="/keep" goto keep
if /i "%~1"=="/boot" goto boot

rem ---- 1) pacotes no DriverStore: roda o MSI se faltar QUALQUER um dos tres ----
call :missing
if not defined MISS goto task
>>"%LOG%" echo [virtio] faltam no DriverStore:%MISS%
if not exist "%SRC%\virtio-win-gt-x64.msi" goto nomsi
>>"%LOG%" echo [virtio] msiexec virtio-win-gt-x64.msi, log em buildiso-virtio-msi.log
start "" /wait msiexec /i "%SRC%\virtio-win-gt-x64.msi" /qn /norestart /l*v "%SCR%\buildiso-virtio-msi.log"
set "RC=%errorlevel%"
>>"%LOG%" echo [virtio] msiexec terminou rc=%RC% - 0 e 3010 = ok - %TIME%
goto staged
:nomsi
>>"%LOG%" echo [virtio] AVISO: %SRC%\virtio-win-gt-x64.msi ausente
:staged
rem  reforco: o MSI copiou os arquivos mas nao registrou algum pacote
call :missing
if not defined MISS goto task
if not exist "%ProgramFiles%\Virtio-Win" goto stillmiss
>>"%LOG%" echo [virtio] ainda faltam:%MISS% - tentando pnputil /add-driver
pnputil /add-driver "%ProgramFiles%\Virtio-Win\*.inf" /subdirs /install >>"%LOG%" 2>&1
call :missing
if not defined MISS goto task
:stillmiss
>>"%LOG%" echo [virtio] AVISO: continuam fora do DriverStore:%MISS%

:task
rem ---- 2) re-arma a cada boot: o Windows poe StartOverride=3 no storage boot-start que nao usou ----
schtasks /create /tn "BuildisoVirtioKeep" /tr "\"%SystemRoot%\System32\install_virtio.cmd\" /boot" /sc onstart /ru SYSTEM /rl highest /f >>"%LOG%" 2>&1
if errorlevel 1 >>"%LOG%" echo [virtio] AVISO: nao consegui criar a tarefa BuildisoVirtioKeep
rem  o schtasks cria a tarefa sem permissao de iniciar na bateria; libera
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t=Get-ScheduledTask -TaskName 'BuildisoVirtioKeep'; $t.Settings.DisallowStartIfOnBatteries=$false; $t.Settings.StopIfGoingOnBatteries=$false; Set-ScheduledTask -InputObject $t | Out-Null" >>"%LOG%" 2>&1

:keep
call :armall
goto fim

:boot
call :armall
ping -n 61 127.0.0.1 >nul 2>&1
call :armall

:fim
>>"%LOG%" echo [virtio] fim, saida %ERR% - %DATE% %TIME%
endlocal & exit /b %ERR%

:noadmin
echo [virtio] ERRO: rode como Administrador.
endlocal & exit /b 5

rem ================= sub-rotinas =================
:missing
set "MISS="
for %%P in (viostor vioscsi netkvm) do if not exist "%REPO%\%%P.inf_amd64_*" call set "MISS=%%MISS%% %%P"
goto :eof

:armall
set "ERR=0"
call :arm viostor
call :arm vioscsi
goto :eof

:arm
set "N=%~1"
rem  pacote mais recente do DriverStore que tenha o .sys
set "DS="
for /f "delims=" %%D in ('dir /b /ad /o-d "%REPO%\%N%.inf_amd64_*" 2^>nul') do if not defined DS if exist "%REPO%\%%D\%N%.sys" set "DS=%%D"
reg query "%SVC%\%N%" /v Type >nul 2>&1
if not errorlevel 1 goto arm_has
rem  servico ausente: so o viostor e' criado na mao (o vioscsi so interessa se o PnP ja o criou)
if /i not "%N%"=="viostor" goto :eof
>>"%LOG%" echo [virtio] viostor sem servico: criando pelo registro
if not exist "%SystemRoot%\System32\drivers\viostor.sys" if exist "%SRC%\virtio\viostor.sys" copy /y "%SRC%\virtio\viostor.sys" "%SystemRoot%\System32\drivers\viostor.sys" >>"%LOG%" 2>&1
if not exist "%SystemRoot%\System32\drivers\viostor.sys" if defined DS copy /y "%REPO%\%DS%\viostor.sys" "%SystemRoot%\System32\drivers\viostor.sys" >>"%LOG%" 2>&1
if not exist "%SystemRoot%\System32\drivers\viostor.sys" goto arm_fail
reg add "%SVC%\%N%" /v Type /t REG_DWORD /d 1 /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%" /v ErrorControl /t REG_DWORD /d 1 /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%" /v DisplayName /t REG_SZ /d "viostor" /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%\Parameters" /v BusType /t REG_DWORD /d 1 /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%\Parameters" /v DmaRemappingCompatible /t REG_DWORD /d 0 /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%\Parameters\PnpInterface" /v 5 /t REG_DWORD /d 1 /f >>"%LOG%" 2>&1

:arm_has
rem  ImagePath: so troca se o arquivo nao existir ou se for a copia manual em System32\drivers.
rem  Se o PnP ja apontou p/ um pacote valido do DriverStore, NAO mexe.
call :getimg
set "NEW=System32\drivers\%N%.sys"
if defined DS set "NEW=System32\DriverStore\FileRepository\%DS%\%N%.sys"
if not defined IMGF goto arm_img_set
if not exist "%IMGF%" goto arm_img_set
if /i "%IMGF%"=="%SystemRoot%\System32\drivers\%N%.sys" goto arm_img_set
goto arm_img_ok
:arm_img_set
>>"%LOG%" echo [virtio] %N%: ImagePath de "%IMG%" para "%NEW%"
reg add "%SVC%\%N%" /v ImagePath /t REG_EXPAND_SZ /d "\SystemRoot\%NEW%" /f >>"%LOG%" 2>&1
:arm_img_ok
reg query "%SVC%\%N%" /v Tag >nul 2>&1
if errorlevel 1 reg add "%SVC%\%N%" /v Tag /t REG_DWORD /d 64 /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%" /v Group /t REG_SZ /d "SCSI miniport" /f >>"%LOG%" 2>&1
reg add "%SVC%\%N%" /v Start /t REG_DWORD /d 0 /f >>"%LOG%" 2>&1
reg delete "%SVC%\%N%\StartOverride" /f >nul 2>&1
sc config %N% start= boot >nul 2>&1

rem  confere o que ficou gravado antes de dizer "armado"
reg query "%SVC%\%N%" /v Start 2>nul | find "0x0" >nul
if errorlevel 1 goto arm_fail
reg query "%SVC%\%N%\StartOverride" >nul 2>&1
if not errorlevel 1 goto arm_fail
call :getimg
if not defined IMGF goto arm_fail
if not exist "%IMGF%" goto arm_fail
>>"%LOG%" echo [virtio] %N% armado e conferido: %IMGF%
goto :eof
:arm_fail
>>"%LOG%" echo [virtio] ERRO: %N% NAO ficou armado. ImagePath="%IMG%" DriverStore="%DS%"
if /i "%N%"=="viostor" set "ERR=1"
goto :eof

rem  IMG = ImagePath como esta no registro; IMGF = caminho real do arquivo
:getimg
set "IMG="
set "IMGF="
for /f "tokens=2,*" %%A in ('reg query "%SVC%\%N%" /v ImagePath 2^>nul ^| find /i "ImagePath"') do set "IMG=%%B"
if not defined IMG goto :eof
set "IMGF=%IMG%"
if /i "%IMG:~0,12%"=="\SystemRoot\" set "IMGF=%SystemRoot%\%IMG:~12%"
if /i "%IMG:~0,9%"=="System32\" set "IMGF=%SystemRoot%\%IMG%"
if "%IMG:~0,4%"=="\??\" set "IMGF=%IMG:~4%"
goto :eof
INSTVIO_EOF

  cat > "$EXTRAS_DIR/check_virtio.cmd" <<'CHKVIO_EOF'
@echo off
rem check_virtio.cmd   (buildiso) - confere se este Windows esta pronto p/ bootar em virtio-blk.
rem   Saida: 0 = pronto   1..99 = numero de FALHAs   100 = sem falhas, mas NAO VALIDADO
rem   100: o PnP nunca instalou um disco virtio aqui; o boot em virtio-blk pode dar
rem        INACCESSIBLE_BOOT_DEVICE. Boote 1x no controlador antigo com um disco virtio extra.
rem   Consertar FALHA: install_virtio.cmd
setlocal EnableExtensions DisableDelayedExpansion
set "SVC=HKLM\SYSTEM\CurrentControlSet\Services"
set "ENUM=HKLM\SYSTEM\CurrentControlSet\Enum\PCI"
set "REPO=%SystemRoot%\System32\DriverStore\FileRepository"
set /a BAD=0
set "ADM=1"
fltmc >nul 2>&1
if errorlevel 1 set "ADM=0"
echo [check_virtio] %COMPUTERNAME% - %DATE% %TIME%

echo -- pacotes no DriverStore
if exist "%REPO%\viostor.inf_amd64_*" (echo    ok    viostor) else (echo    FALHA viostor fora do DriverStore& set /a BAD+=1)
if exist "%REPO%\netkvm.inf_amd64_*" (echo    ok    netkvm) else (echo    aviso netkvm fora do DriverStore: sem rede virtio)
if exist "%REPO%\vioscsi.inf_amd64_*" (echo    ok    vioscsi) else (echo    aviso vioscsi fora do DriverStore: sem virtio-scsi)

echo -- servico viostor
reg query "%SVC%\viostor" /v Type >nul 2>&1
if errorlevel 1 (echo    FALHA servico viostor nao existe& set /a BAD+=1& goto dev)
reg query "%SVC%\viostor" /v Start 2>nul | find "0x0" >nul
if errorlevel 1 (echo    FALHA Start nao e 0: nao carrega no boot& set /a BAD+=1) else (echo    ok    Start=0, boot-start)
rem  StartOverride so atrapalha se tiver algum valor diferente de 0
reg query "%SVC%\viostor\StartOverride" 2>nul | find "REG_DWORD" | find /v "0x0" >nul
if errorlevel 1 (echo    ok    sem StartOverride ativo) else (echo    FALHA StartOverride ativo: o Windows desarmou o boot-start& set /a BAD+=1)
call :getimg
echo    ImagePath=%IMG%
if not defined IMGF (echo    FALHA ImagePath vazio& set /a BAD+=1& goto dev)
if exist "%IMGF%" (echo    ok    o arquivo do ImagePath existe) else (echo    FALHA o arquivo do ImagePath nao existe& set /a BAD+=1)

:dev
echo -- disco virtio ja instalado pelo PnP alguma vez
set "SEEN="
for /f "delims=" %%K in ('reg query "%ENUM%" 2^>nul ^| findstr /i "VEN_1AF4&DEV_1001 VEN_1AF4&DEV_1042"') do call :inst "%%K"
if defined SEEN (echo    ok    sim) else (echo    aviso NUNCA: boot em virtio-blk nao garantido)

echo -- tarefa que re-arma a cada boot
schtasks /query /tn "BuildisoVirtioKeep" >nul 2>&1
if not errorlevel 1 goto task_ok
if "%ADM%"=="0" (echo    aviso nao deu p/ ver a tarefa: rode como Administrador) else (echo    aviso BuildisoVirtioKeep ausente: um boot sem disco virtio pode desarmar o viostor)
goto now
:task_ok
echo    ok    BuildisoVirtioKeep

:now
echo -- dispositivos virtio vistos agora: vazio = normal em AHCI/VMware
pnputil /enum-devices /connected 2>nul | find /i "VEN_1AF4"
echo.
if not "%BAD%"=="0" goto r_bad
if not defined SEEN goto r_nv
echo [check_virtio] RESULTADO: OK - pronto p/ bootar em virtio-blk
endlocal & exit /b 0
:r_nv
echo [check_virtio] RESULTADO: NAO VALIDADO - sem falhas, mas o PnP nunca instalou um disco virtio.
echo                Boote 1x no controlador antigo com um disco virtio extra e rode de novo.
endlocal & exit /b 100
:r_bad
echo [check_virtio] RESULTADO: FALHA - %BAD% problema(s); rode install_virtio.cmd como Administrador
endlocal & exit /b %BAD%

:inst
for /f "delims=" %%I in ('reg query "%~1" 2^>nul ^| find /i "VEN_1AF4"') do reg query "%%I" /v Service 2>nul | find /i "viostor" >nul && set "SEEN=1"
goto :eof

:getimg
set "IMG="
set "IMGF="
for /f "tokens=2,*" %%A in ('reg query "%SVC%\viostor" /v ImagePath 2^>nul ^| find /i "ImagePath"') do set "IMG=%%B"
if not defined IMG goto :eof
set "IMGF=%IMG%"
if /i "%IMG:~0,12%"=="\SystemRoot\" set "IMGF=%SystemRoot%\%IMG:~12%"
if /i "%IMG:~0,9%"=="System32\" set "IMGF=%SystemRoot%\%IMG%"
if "%IMG:~0,4%"=="\??\" set "IMGF=%IMG:~4%"
goto :eof
CHKVIO_EOF
  fi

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

  # ---- virtio-win viostor EMBUTIDO (base64) p/ injecao OFFLINE antes do OOBE (sem DISM/unattend) ----
  # Arquivos do virtio-win 0.1.302 (viostor w11/amd64, DriverVer 100.103.104.30200, WHQL). O .sys vai p/
  # System32\drivers e o .cat p/ o CatRoot; o hive SYSTEM recebe Services\viostor (boot-start) +
  # CriticalDeviceDatabase do PCI virtio-blk (1af4:1001 legado / 1af4:1042 moderno). O resto do virtio
  # (netkvm etc.) e a instalacao "de verdade" do viostor vem do MSI no SetupComplete. NAO TESTADO ponta a ponta.
  if [ "$VIRTIO" = "1" ]; then
    mkdir -p "$EXTRAS_DIR/virtio"
    base64 -d > "$EXTRAS_DIR/virtio/viostor.sys" <<'VIOSYS_EOF'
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
DxAMEQ8QVBEQDxBcESAPEGQRMA8pQfBIg8FASf/JDylJwA8pUdAPKVngDyjEddFNi8hJwekEdBkP
H4QAAAAAAA8pQfAPEAQRSIPBEEn/yXXvSYPgD3QOTo1cAfBBDxAME0EPEQsPKUHww2ZmZmZmZmYP
H4QAAAAAAA8fgAAAAABNi8hJwekGSYPgPw8YRBFA6y5mZmZmZmZmDx+EAAAAAABmZmZmZmZmDx+E
AAAAAABmZmZmZmZmDx+EAAAAAACQDxAMEQ8QVBEQDxBcESAPEGQRMA8rQfBIg8FADxhEEUBJ/8kP
K0nADytR0A8rWeAPKMR1zA+u+Okz////Dx9AAEkDyA8QRBHwSIPpEEmD6BD2wQ90GEyL2UiD4fAP
EAwRQQ8RAw8owUyLwUwrwE2LyEnB6QZ0OUmD4D/rBA8fQAAPEEwR8A8QVBHgDxBcEdAPEGQRwA8p
AUiD6UBJ/8kPKUkwDylRIA8pWRAPKMR10U2LyEnB6QR0GQ8fhAAAAAAADykBDxBEEfBIg+kQSf/J
de9Jg+APdA9Mi9lNK9hBDxAME0EPEQsPKQHDzMzMzMzMzMzMzMzMzMzMzMzMzMzMzE5VTEwAzMzM
zMzMzMzMzMwwOToxNzo1MgDMzMzMzMzMSnVsIDIyIDIwMjYAzMzMzExldmVsU2Vuc2l0aXZlAMxM
YXRjaGVkAMzMzMzMzMzMUmVkIEhhdCAAzMzMzMzMzFZpcnRJTwDMzMzMzMzMzMwwMDAxAMzMzMzM
zMzMzMzMUmhlbERvVW5NYXAAzMzMzHZpcnRpbzogZGV2aWNlIHJlZnVzZXMgZmVhdHVyZXM6ICV4
CgDMzMzMzMzMzMzMzHZpcnRpbzogdnBfbm90aWZ5IHZxLT5pbmRleCA9ICV4CgDMzMzMzMzMzMzM
zMzMzCVzCgDMzMzMzMzMzMzMzMx2aW9fbGVnYWN5X2dldF9jb25maWcAzMzMzMzMzMzMzHZpb19s
ZWdhY3lfc2V0X2NvbmZpZwDMzMzMzMzMzMzMdmlvX2xlZ2FjeV9nZXRfc3RhdHVzAMzMzMzMzMzM
zMx2aW9fbGVnYWN5X3NldF9zdGF0dXMAzMzMzMzMzMzMzCVzPj4+ICV4CgDMzMzMzMxQQ0kgY29u
ZmlnIHNwYWNlIGlzIG5vdCByZWFkYWJsZSwgcHJvYmFibHkgdGhlIGRldmljZSBpcyByZW1vdmVk
CgDMzMzMzMzMzMzMzMzMzHZpcnRpbzogZGV2aWNlIHVzZXMgbW9kZXJuIGludGVyZmFjZSBidXQg
ZG9lcyBub3QgaGF2ZSBWSVJUSU9fRl9WRVJTSU9OXzEKAMzMzMzMJXA6IGJhZCBxdWV1ZSBzaXpl
ICV1AMzMzMzMzMzMzMwlcDogYmFkIG5vdGlmaWNhdGlvbiBvZmZzZXQgJXUgKHggJXUpIGZvciBx
dWV1ZSAldSA+ICV6ZADMzMzMzMzMYmFyICVpIGNhcCBpcyBub3QgbGFyZ2UgZW5vdWdoIHRvIG1h
cCAlenUgYnl0ZXMgYXQgb2Zmc2V0ICV1CgDMzGJhciAlaSBvZmZzZXQgJXUgbm90IGFsaWduZWQg
dG8gJXUKAMzMzMzMzMzMzMzMzGJhciAlaSBpcyBub3QgbGFyZ2UgZW5vdWdoIHRvIG1hcCAlenUg
Ynl0ZXMgYXQgb2Zmc2V0ICV1CgDMzMzMzMx1bmFibGUgdG8gbWFwICV1IGJ5dGVzIGF0IGJhciAl
aSBvZmZzZXQgJXUKAMzMzMx2aW9fbW9kZXJuX2luaXRpYWxpemUAzMzMzMzMzMzMzCVzKCVwKTog
ZGV2aWNlIG5vdCBmb3VuZAoAzMzMzMzMJXMoJXApOiBtaXNzaW5nIGNhcGFiaWxpdGllcyAlaS8l
aS8laQoAzMzMzMzMzMzMVmlydHF1ZXVlIGxlbmd0aCAldSBpcyBub3QgYSBwb3dlciBvZiAyCgDM
zMzMzMzMQWRkZWQgYnVmZmVyIGhlYWQgJWkgdG8gUSVkCgDMzMxDYW4ndCBhZGQgYnVmZmVyIHRv
IFElZAoAzMzMzMzMzEFkZGVkIGJ1ZmZlciBoZWFkIEAlaSslZCB0byBRJWQKAMzMzMzMzMzMzMzM
zMzMzHZpcnRxdWV1ZV9nZXRfYnVmX3BhY2tlZADMzMzMzMzMJXM6IE5vIG1vcmUgYnVmZmVycyBp
biBxdWV1ZQoAzMwlczogcXVldWUgJWQ6IGlkICV1IG91dCBvZiByYW5nZQoAzMzMzMzMzMzMzMzM
zMwlczogcXVldWUgJWQ6IGlkICV1IGlzIG5vdCBhIGhlYWQhCgAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADABAQAAAAAARAEBAAAAAABkAQEAAAAAAIYBAQAAAAAA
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
DpIHUAILAwABFgAGC4IAAAIGBAACFgAGBjICMAIEAwABFgAGBEIAAAIVCgADFgAGFXQKABVkCQAV
NAgAFVIR4AIPBgACFgAGDzQQAA/SC3ACEgoABRYABhJUDAASNAsAElIO8AxwC2ACFwsADQbwBhfC
E/AR4A/QDcALcApgCVAIMAAAAhIKAAkWAAYSVAsAEjQKABJSDuAMcAtgAgYEAAIWAAYGUgJwAgQD
AAEWAAYEYgAAAgsDAAEWAAYLogAAAgsDAAEWAAYLwgAAAg4EAAEWAAYOAREAAgQDAAEWAAYEggAA
AgoGAAIWAAYKNAwACpIGcAIZDAAJFgAGGWQSABk0EQAZkhLwEOAOwAxwC1ACCAQAAhYABghSBDAa
KQsABhYABht0LwAbNC4AGwEoAA/wDeALUAAAkIAAADgBAAAaLA0ACRYABh5kHAAeNBsAHgEUABLw
EOAOwAxwC1AAAJCAAACQAAAAAhwOAAoWAAYcZBEAHFQQABw0DwAcchjwFuAU0BLAEHACHw4AChYA
Bh90EQAfZBAAHzQPAB9yGPAW4BTQEsAQUBogCgAJFgAGETQPABFSDfAL4AnAB3AGYJCAAAAoAAAA
AgoGAAIWAAYKNAgAClIGcAIKBgACFgAGCjQGAAoyBnACCgYAAhYABgo0CwAKcgZwAh0OAAcGLkYd
dA0AHWQMAB1UCwAdNAoAHVIZ8BfgFdACHQ4ABxYABh10DQAdZAwAHVQLAB00CgAdUhnwF+AVwAIS
CgAFFgAGElQMABI0CwASUg7ADHALYAIQCQACFgAGEGQFABBUBAAQNAMAEHAAAAIZDAADFgAGGXQL
ABlkCgAZVAkAGTQIABlSFeACDwgAAhYABg9kBwAPNAYADzILcAIEAwAFFgAGBEIAAAIfDgAGFgAG
H8QPAB90DgAfZA0AHzQMAB9yGPAW4BRQAhwOAAoWAAYcZBUAHFQUABw0EwAcshjwFuAU0BLAEHAC
FAwADBYABhQ0GQAU0hDwDuAM0ArACHAHYAZQAhkMAA0WAAYZAREADfAL4AnQB8AFcARgAzACUAIG
BAAGFgAGBjICMAIUDAAMFgAGFDQWABSyEPAO4AzQCsAIcAdgBlACFwwADBYABhc0EQAXUhDwDuAM
0ArACHAHYAZQAhIKAAUWAAYSVAsAEjQKABJSDuAMcAtgAgsDAAEWAAYL4gAAAgQDAAEWAAYEogAA
Gh4IAAIGYQYPZBEADzQQAA+yC3CQgAAAUAAAAAIKBgACBgMGCjQGAAoyBnAAAAAAAQAAAAAAAAAB
AAAAAAAAAAIBAwACBgkGAXAAAAAAAAACCwgACBYABgtSBwAGEAUgBIACkAIEAwABBgIGBEIAAAIG
BAACBgMGBhICMAAAAAACFAoAAhYABhRkCAAUVAcAFDQGABQyEHACDwgACBYABg9kBwAPNAYADzIL
cAIGBAAIFgAGBjICMAIcDgAKFgAGHGQOABxUDQAcNAwAHFIY8BbgFNASwBBwAh0OAAcWAAYddA0A
HWQMAB1UCwAdNAoAHVIZ4BfQFcACHgwAAxYABh7kCwAedAoAHlQJAB40CAAeUhrwAgYEAAIWAAYG
UgIwAgoGAAgWAAYKNAYACjIGcAIKBAACFgAGCjIGMAIZDAADFgAGGcQJABl0CAAZZAcAGTQGABky
FeACGAwABhYABhhkEQAYVA8AGDQOABiSFPAS4BBwGiMKAAUWAAYVZBQAFTQTABXSDuAMcAtQkIAA
AGgAAAACDggABxYABg5SB+AFcARgAzACUAIEBQABFiYGRgYABgRCAAACGQwAAxYABhnkCQAZdAgA
GWQHABk0BgAZMhXwAhoMAAwWAAYaNBMAGnIW8BTgEtAQwA5wDWAMUAIOBgACBggGDjQIAA4yCnAC
HQ4ABxYABh10CwAdZAoAHVQJAB00CAAdMhnwF+AVwAITCgABFgAGE3QEAA9kAwALVAIABzQBAAIP
CAACFgAGD2QLAA80CgAPcgtwAgoGAAEWAAYKdAIABTQBAAIZDAAMBp0WGTQOABlSFfAT4BHQD8AN
cAxgC1ACBQQAARYABgU0AQACFQoAAxYABhV0DAAVZAsAFTQKABVyEeAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAQBAAQAEAAACAEABAAQAAAAAQAEABAAAAYBAAQAEAAACgEABAAQAA
ACAQAEABAAAAwBAAQAEAAABQEQBAAQAAAGARAEABAAAAgBEAQAEAAABQEQBAAQAAAJARAEABAAAA
oBEAQAEAAADAEQBAAQAAANARAEABAAAA8BEAQAEAAACgEgBAAQAAANASAEABAAAAkNAAQAEAAAD/
AAAAAQAAABCBAEABAAAAAAAAAAAAAAAyot8tmSsAAM1dINJm1P//AgAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAADAEAAATBEAAFDHAABgEQAAeBEAAFzHAADwEQAAmxIAAGjHAADcEgAA
LxMAADjHAAAwEwAAYxMAAETHAACAEwAAcRcAAMTHAAB0FwAANRgAAFzHAAA4GAAAaBoAAFzIAABo
GgAAYR0AAKjJAABkHQAA/h0AABjJAAAAHgAAeR4AAIDHAAB8HgAArR8AAMTJAACwHwAAeyMAAJDJ
AAB8IwAAcyoAADjJAAB0KgAAUi0AAFjJAABULQAAqS4AAHjJAAAILwAAgjAAAKjJAACEMAAAbzIA
AAjJAABwMgAAkDcAAKjHAACQNwAAFjgAAFDHAAAYOAAAeToAAOTJAACAOgAATzwAAOjIAABQPAAA
FEMAAKjIAAAUQwAA3EMAACjJAADgQwAAmk0AAMjIAACgTQAAc1QAAIDIAAB0VAAAVVUAACjJAABg
VQAA1FYAAJDHAADgVgAA61cAAAjJAADwVwAASFgAABjJAABgWAAAYmQAAKjIAABkZAAAgWQAAOjH
AACEZAAAt2QAAETHAAC4ZAAA+WQAAPTHAAD8ZAAASWUAAADIAABMZQAAt2UAAAzIAAC4ZQAA+WUA
APTHAAD8ZQAATWYAAADIAABQZgAAk2YAAPTHAACUZgAA5WYAAADIAADoZgAAV2cAAAzIAABYZwAA
q2cAABjIAACsZwAATGgAACTIAABQaAAAk2gAANjJAACUaAAAmWkAANDKAACcaQAAfWwAACTKAACA
bAAA/24AAATKAAAAbwAAmXMAAEDKAACccwAA+HcAAITKAACkeQAAf3wAAGjKAACAfAAAwHwAAFzK
AADAfAAAxn0AAKDKAADIfQAApH4AAKjJAACkfgAA534AAPTHAADofgAAOX8AAADIAAA8fwAAmX8A
ALjKAACcfwAA+X8AALjKAAD8fwAAZYAAAMTKAACQgAAAroAAADTLAACwgAAAEIEAADTLAAAggQAA
1YEAAEDLAADggQAAJYIAAGjLAAAoggAA2IIAAKjLAADYggAAT4MAAMjLAABQgwAAsIMAAMTJAACw
gwAAVoQAAFDLAABYhAAAi4QAAHzLAACchAAA1IQAAFDHAADUhAAA3YUAAIjLAAA8hgAAjYYAAOjH
AACghgAAwYYAAOjHAADYhgAAWIcAAMTJAABYhwAAqocAAOjHAACshwAAXogAAMTJAABwiAAAw4gA
AFDHAADQiAAAaIkAAFDLAABwiQAACYoAAFDLAAAQigAAYIoAAHzLAABgigAAwooAAPDLAADwigAA
DIsAAFzHAAAQiwAASIsAAADMAABQiwAAiYsAAHzLAACQiwAA8YsAAPDLAAAAjAAA04wAAAzMAADg
jAAAd44AACjMAACAjgAAGI8AAPDLAAAYjwAAfI8AAOTLAACAjwAABJAAAFDHAAAQkAAAmJAAAHjM
AACgkAAAwZAAAFzHAAAQkQAAvZEAAFDHAADAkQAAOpIAABjJAABAkgAACZMAAADMAAAQkwAAS5MA
AHzLAABQkwAAtpMAAGjLAADAkwAAzpQAAIjMAADQlAAAa5gAAKTMAABwmAAAJJkAAGjLAAAkmQAA
0JkAAMDMAADQmQAA6pwAAETMAADsnAAAtJ4AAGTMAADAngAAa6EAAPDMAABwoQAAXaIAABzNAABg
ogAApaIAAFDHAACwogAAUKMAAFDHAABQowAAyaMAAFDHAADQowAADaUAAMTJAABApQAAWaUAANjJ
AADQpQAAY6YAAAjNAAB4pgAAN6gAANDMAACQqAAAGawAACzNAAAgrAAAqqwAAFDHAADgrAAAq60A
AEjNAACwrQAAZ64AAEjNAABwrgAAU7AAAAjJAACwsAAAybAAANjJAABAsQAAxrEAAFTNAADUsQAA
JLMAAFDLAACAswAAnrMAAADLAACwswAAtbMAAAjLAADQswAA1rMAAAjLAAAAtAAAB7UAAAjLAABA
tQAAg7UAABDLAADAtQAA5rUAACDLAAAAtgAAqrgAAAjLAAAA8AAAZ/AAANzHAABo8AAA7PAAAFDI
AADw8AAAbfMAADTIAAAAAAEALAABAOzKAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAEBXSIPsMDPSSIlMJEBMjUwkQEG46QMAAI1KDugXw///SIsFaeD//0iNPWLg
//9IO8d0LoNkJCwATI1MJCAz0kiJRCQgQbjSBwAAx0QkKAIAAICNSg7o3cL//0iJPS/g//9Ig8Qw
X8PMSIvEU0iD7DBIjR2p4P//SDkdEuD//3Rmg2D0AEyNSOhIiVDoQbjoAwAAM9JIiR313///x0Dw
uwAAwI1KDuiNwv//g3wkKAB1NYNkJCwASI0FMwAAADPSSIkFWuD//0yNTCQgSIlcJCBBuNIHAADH
RCQoAQABgI1KDuhRwv//SIPEMFvDzMzMzEiJXCQQSIl0JBhVV0FUQVZBV0iL7EiD7FBMi2VYM9tJ
i/FED7bJQYvRQYkcJEGD+QUPhygBAAB0LITJD4Q1AQAAg+oBD4QsAQAAg+oBD4QjAQAAg+oBD4Qa
AQAAg/oBD4URAQAASIt9UEiF/3UKu5UCAMDp6gEAAEGD+DAPghsBAACLVhhIi08IORF1GItGHDlB
BHUQi0YgOUEIdQiLRiQ5QQx0CUiLfxBIhf9110iF/3S7QYD5BXUPiF8piV8sSIlfGOmaAQAASItG
CEyNTdBIiUcYM9JIjUUwSMdF0AMAAABIiUXYQb7TBwAASI1FWEjHReAEAAAARI16DkiJRehBi89I
iV34RYvGSIl18Og0wf//OV34dQaKRTCIRylIjUcsSMdF0AIAAABIiUXYTI1N0EiNRVhIx0XgBAAA
AEWLxkiJRegz0kiJXfhBi89IiXXw6PDA//+LXfjpAwEAAIPqBg+E+gAAAIPqAQ+E8QAAAIPqAXQK
uxAAAMDp4gAAAEyLdVCL+0mLxkmLViBIi0AQ/8dIhcB19YP/P3YKuw0AAMDpuwAAAESL/0HB5wVB
g8cYSIXSdQVEi8vrDkWLz0QPtzpBg8cCRQP5RTv4d31FhcB0FEGLyEj/yUgDzogZSP/JQYPA/3X1
RIk+RIlOCIl+EEiF0nQdD7cCQYvJSAPOZokBSIPBAkQPtwJIi1II6PzC//+F/3QuSIPGKIvPSYtG
CA8QAMcGABAIAEiNdiDzD39G0EGIXilBiV4sTYt2EEiD6QF12EWJPCTrFrsjAADAQYP4BHILRIk+
QccEJAQAAABMjVwkUIvDSYtbOEmLc0BJi+NBX0FeQVxfXcMAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAABIiVwkCFdIg+wgSIvaSIv56BcAAABIi9NIi8/oGBj//0iLXCQwSIPEIF/DzEiL
BX3Q//9IhcB0G0i5MqLfLZkrAABIO8F0DEj30EiJBWfQ///DzLkGAAAAzSnMzJgAAQAAAAAAAAAA
AKoBAQAAwAAA0AABAAAAAAAAAAAA1gIBADjAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADABAQAAAAAA
RAEBAAAAAABkAQEAAAAAAIYBAQAAAAAAngEBAAAAAADkAgEAAAAAAAAAAAAAAAAA7gEBAAAAAADQ
AQEAAAAAALgBAQAAAAAAIAIBAAAAAAA2AgEAAAAAAEwCAQAAAAAAbAIBAAAAAACMAgEAAAAAAKoC
AQAAAAAAxgIBAAAAAAAGAgEAAAAAAAAAAAAAAAAA4ARLZUdldEN1cnJlbnRJcnFsAAAnBUtlUXVl
cnlBY3RpdmVQcm9jZXNzb3JDb3VudEV4ADcFS2VRdWVyeU1heGltdW1Qcm9jZXNzb3JDb3VudEV4
AAAFBk1tR2V0UGh5c2ljYWxBZGRyZXNzAAB2AERiZ1ByaW50AABudG9za3JubC5leGUAAA8AU3Rv
clBvcnRHZXREZXZpY2VCYXNlABEAU3RvclBvcnRHZXRQaHlzaWNhbEFkZHJlc3MAABkAU3RvclBv
cnROb3RpZmljYXRpb24AADIAU3RvclBvcnRTdGFsbEV4ZWN1dGlvbgAAFgBTdG9yUG9ydEluaXRp
YWxpemUAAA4AU3RvclBvcnRHZXRCdXNEYXRhAAASAFN0b3JQb3J0R2V0U2NhdHRlckdhdGhlckxp
c3QAABQAU3RvclBvcnRHZXRVbmNhY2hlZEV4dGVuc2lvbgAAMQBTdG9yUG9ydFNldERldmljZVF1
ZXVlRGVwdGgACwBTdG9yUG9ydEV4dGVuZGVkRnVuY3Rpb24AAAUAU3RvclBvcnRCdXN5AABzdG9y
cG9ydC5zeXMAAK4ES2VCdWdDaGVjawAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAoAAAAgAACAEAAAADgAAIAAAAAAAAAAAAAAAAABAAAA
oAAAgFAAAIAAAAAAAAAAAAAAAAAAAAEAAQAAAGgAAIAAAAAAAAAAAAAAAAAAAAEACQQAAIAAAAAA
AAAAAAAAAAAAAAAAAAEACQQAAJAAAACwEAEANwAAAAAAAAAAAAAA6BABAEwDAAAAAAAAAAAAAAcA
UgBFAFMATgBBAE0ARQBTQU1QTEVfSURFTlRJRklFUntkZDM4ZjdmYy1kN2JkLTQ4OGItOTI0Mi03
ZDg3NTRjZGU4MGR9AEwDNAAAAFYAUwBfAFYARQBSAFMASQBPAE4AXwBJAE4ARgBPAAAAAAC9BO/+
AAABAGcAZAD4dWgAZwBkAPh1aAA/AAAACAAAAAQABAADAAAABwAAAAAAAAAAAAAArAIAAAEAUwB0
AHIAaQBuAGcARgBpAGwAZQBJAG4AZgBvAAAAiAIAAAEAMAAwADAAMAAwADQAQgAwAAAAPAAOAAEA
QwBvAG0AcABhAG4AeQBOAGEAbQBlAAAAAABSAGUAZAAgAEgAYQB0ACwAIABJAG4AYwAuAAAAXgAb
AAEARgBpAGwAZQBEAGUAcwBjAHIAaQBwAHQAaQBvAG4AAAAAAFIAZQBkACAASABhAHQAIABWAGkA
cgB0AEkATwAgAFMAQwBTAEkAIABkAHIAaQB2AGUAcgAAAAAARAASAAEARgBpAGwAZQBWAGUAcgBz
AGkAbwBuAAAAAAAxADAAMAAuADEAMAAzAC4AMQAwADQALgAzADAAMgAwADAAAAA4AAwAAQBJAG4A
dABlAHIAbgBhAGwATgBhAG0AZQAAAHYAaQBvAHMAdABvAHIALgBzAHkAcwAAAHAAJgABAEwAZQBn
AGEAbABDAG8AcAB5AHIAaQBnAGgAdAAAAEMAbwBwAHkAcgBpAGcAaAB0ACAAKABDACkAIAAyADAA
MAA4AC0AMgAwADIANgAgAFIAZQBkACAASABhAHQALAAgAEkAbgBjAC4AAABAAAwAAQBPAHIAaQBn
AGkAbgBhAGwARgBpAGwAZQBuAGEAbQBlAAAAdgBpAG8AcwB0AG8AcgAuAHMAeQBzAAAAXgAfAAEA
UAByAG8AZAB1AGMAdABOAGEAbQBlAAAAAABSAGUAZAAgAEgAYQB0ACAAVgBpAHIAdABJAE8AIABT
AEMAUwBJACAAYwBvAG4AdAByAG8AbABsAGUAcgAAAAAASAASAAEAUAByAG8AZAB1AGMAdABWAGUA
cgBzAGkAbwBuAAAAMQAwADAALgAxADAAMwAuADEAMAA0AC4AMwAwADIAMAAwAAAARAAAAAEAVgBh
AHIARgBpAGwAZQBJAG4AZgBvAAAAAAAkAAQAAABUAHIAYQBuAHMAbABhAHQAaQBvAG4AAAAAAAAA
sAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAMAAAFQAAACYoKCgqKCwoLigYKJooniigKKIopCimKKgoqiisKK4osCi0KLYouCi6KLw
oviiAKMIoxCjGKMgoyijMKOYo7CjuKPAo1ikYKRopHCkANAAADAAAAAAoAigEKAYoCCgKKAwoDig
QKBIoFCgWKBgoGigcKB4oICgiKCQoKCgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAACYKAAAAAICADCCKIsGCSqGSIb3DQEHAqCCKHwwgih4AgEBMQ8wDQYJYIZIAWUDBAIBBQAw
XAYKKwYBBAGCNwIBBKBOMEwwFwYKKwYBBAGCNwIBDzAJAwEAoASiAoAAMDEwDQYJYIZIAWUDBAIB
BQAEIOB0nmOsj9/Ev0v0iCGW6XfUNy/ij+GpuR50hMu/Noq+oIINyTCCBnEwggRZoAMCAQICEzMA
AACFAuDGbwtlqTgAAAAAAIUwDQYJKoZIhvcNAQELBQAwgY4xCzAJBgNVBAYTAlVTMRMwEQYDVQQI
EwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9y
YXRpb24xODA2BgNVBAMTL01pY3Jvc29mdCBXaW5kb3dzIFRoaXJkIFBhcnR5IENvbXBvbmVudCBD
QSAyMDE0MB4XDTI2MDUxMzE4MTczNVoXDTI3MDUxMTE4MTczNVowgZExCzAJBgNVBAYTAlVTMRMw
EQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQg
Q29ycG9yYXRpb24xOzA5BgNVBAMTMk1pY3Jvc29mdCBXaW5kb3dzIEhhcmR3YXJlIENvbXBhdGli
aWxpdHkgUHVibGlzaGVyMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArCoQo0gfR5ZD
SidOxzr6nz7kN02hixgtUMeJUiy0SdXToQUkKjZ/nVHOSiDzOV7SBPrZs5KPopCHiBuLRxn752Ys
2Fn8BA0IcNA066cxAt3+nHgmojEO/nLOeXZRD5HyT39EKHX/Dl78xjZKCKxt9uhiCLLnRWZSKOKz
i0+tcbtmoZKHWTdAcMOwemEJEEAMGPkkc9NRsu+h+9TNNnL6dQdthWUR7/rCzS1z9/Z+VQ4zbkz4
oNshar2Rfj+0qJZaVudKeWRtfDQNkOO6QQtq0uDqF53B+BkstRC7QuQxr3Xnind/yI0Ylz1U9WgC
peU934w46zjJs5Yo7QWgacOUewIDAQABo4IBwTCCAb0wLAYDVR0lBCUwIwYKKwYBBAGCNwoDBQYL
KwYBBAGCNwoDBQEGCCsGAQUFBwMDMB0GA1UdDgQWBBRqL4OLbYwDDVVz8oZXt5vPKgwcRDBFBgNV
HREEPjA8pDowODEeMBwGA1UECxMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMRYwFAYDVQQFEw0yMzIx
NDcrNTA4MTAzMB8GA1UdIwQYMBaAFMg6nKdKwyPyJX652qspUw5UAMOhMHQGA1UdHwRtMGswaaBn
oGWGY2h0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvY3JsL01pY3Jvc29mdCUyMFdpbmRv
d3MlMjBUaGlyZCUyMFBhcnR5JTIwQ29tcG9uZW50JTIwQ0ElMjAyMDE0LmNybDCBgQYIKwYBBQUH
AQEEdTBzMHEGCCsGAQUFBzAChmVodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL2NlcnRz
L01pY3Jvc29mdCUyMFdpbmRvd3MlMjBUaGlyZCUyMFBhcnR5JTIwQ29tcG9uZW50JTIwQ0ElMjAy
MDE0LmNydDAMBgNVHRMBAf8EAjAAMA0GCSqGSIb3DQEBCwUAA4ICAQATGcnbjfneVcAKjUvA36BR
TiDRX2onGNr+L/Kjd/fvHNpFozHBAl1vyjr7AVPAjKakxRaMQgTKlggYRd9UmomvQv/Bnhpebtj8
c4DJOGmYQyxd/E1EQyeIFyCTMY8xJr1ZQPo+ors+eNT41CsYvI4BHyp18bDu/cM9Z0rgTxPH36aj
4oySC50uWBaoQubs1A+9PMf3bBAWUkLKhoJAuOAPitIjMQ0Cm3EBX3GmFYa6chqUqJhideiI32GK
vQQdm71T+FF79ovj52lSlozpDLLfIQaC/B6pmKzqDBhBW4shyq1FmjeNqDgFEyrH5avPeBepQ2OE
5F6/kLDNwkXfrRG4Pasi3/hHM/X/ZFh4ulyyVp6+LGZxWfraqt3Xd1PdsvlXZKUNKRkm9kj2z3Zh
Q35zadwsTJ5Zqpyn9UpRTxVQNaW00iM4xbQ5Y6ajpPxHX0cjsmIh9j88FfNq0aN1x2+FDK1qZemO
NK2aIM7V1BwwR+M6G7x++HYBAVQA33U8NpcGrZnWZwktITH2dKK7Te+wkTKhDGLnmR6UYtZ3AFGt
7nB7Rfi+0+4ZSIK4IRXiHcUthkXkPYzskTh+IYwS6BkS0AxUCirFOvEthHiXw4xRhY8ZY2vfyPhj
CtSxjCITeZBxewDS+19fCdGkBgdrbdwii5hngEefLbjrGZCa1UawzjCCB1AwggU4oAMCAQICEzMA
AAANaQ1deJPQdt8AAAAAAA0wDQYJKoZIhvcNAQELBQAwgYgxCzAJBgNVBAYTAlVTMRMwEQYDVQQI
EwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9y
YXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBSb290IENlcnRpZmljYXRlIEF1dGhvcml0eSAyMDEw
MB4XDTE0MTAxNTIwMzEyN1oXDTI5MTAxNTIwNDEyN1owgY4xCzAJBgNVBAYTAlVTMRMwEQYDVQQI
EwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9y
YXRpb24xODA2BgNVBAMTL01pY3Jvc29mdCBXaW5kb3dzIFRoaXJkIFBhcnR5IENvbXBvbmVudCBD
QSAyMDE0MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAy18eq1H0031hLdIZmr0l/Zdc
dc3MI7CZVfK5gAM2am+Axgy1ujwnRQQGFWutDt5+R644A3NrPSgTDSQsLzkYSKdGXgipxFNgyYww
o8Z9YyFG4AiTL7iVl28p/3nYjpc5yDOjVx4wchTut3p//1nbNdB16cmycp1Wwcu3LLfHmx4va53g
STob9DnTvagLp2mZWxMcTmcJN66gqCZlWrp/rbtJyokGZyLF6JIbGY8CcR9bwXQkBqzoeiipaIOk
QrwvJH6B8X8nZI9wZ2jDcvtp1+XwDiwiM+QbxxvXJU0v/Hb7MXzymJ+OH2qZYKu/8TIPyv0zSJ1Z
XFit4j0peCgwdMg1TvLvlhha22Covuf9mqz5wD3jfU5Kzwtl3yGkceQiIoPyU2BSjlGBOjWg6un8
wXXghcIGQyyTDtO3Yq9SJzVzP9sRpEn5u+PfP5XZ+dST6HDZrFsIDEkxc1/GUyybCXVIRDNJmXcw
IhGB1BBWVi4k3IzEm7QVo2GK2MTv5c1E+6106AOibWnAk6d2vxbZeVGyqBCQAdyHNj5Rq3HZ0U6V
jubYW/OpNXCHCTuMVfDVczVxFP5rDlYVs2s0v3QF7qA7bfhuMRLiR/RL57dJDetly6EjhKR7W/Hi
/WRpzrMfG1ufaPB1InhvqDnL8P7kpme5C0Zx/np+dRM+V+FWUJ0CAwEAAaOCAakwggGlMBAGCSsG
AQQBgjcVAQQDAgEAMB0GA1UdDgQWBBTIOpynSsMj8iV+udqrKVMOVADDoTBkBgNVHSAEXTBbMAYG
BFUdIAAwUQYMKwYBBAGCN0yDfQEBMEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cubWljcm9zb2Z0
LmNvbS9wa2lvcHMvRG9jcy9SZXBvc2l0b3J5Lmh0bTAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMA
QTALBgNVHQ8EBAMCAYYwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTV9lbLj+iiXGJo0T2U
kFvXzpoYxDBWBgNVHR8ETzBNMEugSaBHhkVodHRwOi8vY3JsLm1pY3Jvc29mdC5jb20vcGtpL2Ny
bC9wcm9kdWN0cy9NaWNSb29DZXJBdXRfMjAxMC0wNi0yMy5jcmwwWgYIKwYBBQUHAQEETjBMMEoG
CCsGAQUFBzAChj5odHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpL2NlcnRzL01pY1Jvb0NlckF1
dF8yMDEwLTA2LTIzLmNydDANBgkqhkiG9w0BAQsFAAOCAgEAlrXDOzHye2uhH1nddCw3ZLG8oJP5
8zNH6fld8h2J9Fee4z8Qo1lQGAU7FClBtqcOW4GizL2EQsHEvtGEwsS9DIxHvL2IhvtaCJauLC/f
v5NmoysgyoSKaUUnP3MjMpNqI+n//dkY7c7/vWtBc41XnPi0bUmYBeajNanwfm6GwGuoCGclr8CZ
jNunBk1AkxiLqVnmmRS5EheBRKxXw66OrpR7yzuO3Xq0cVu6K8PH0IUjSzcSd6VKL38at2O5RFnt
kjDM5HwJkhIRH1L1HgKRpNfX5Y+AR/8Ym3/RnAZx3PN2GXeQ1SoPvGwSxMUMIGb1Di9Qk9jK+3/l
Vu0J2KdTsccqaXjc8F/nSyC2r2O14bFcgE6ceqkdTfcoRnghBpVNMt1gQuS2GsTyRjbeNXMCwbXl
X7krWUV6kkPXxOlj3TaPdscoyqhEG+gyGmbN5UhcSgpgK0aSBmCWmNzZM9chd3+IbaxHctqiRm6r
ZGgr0k6Y+zXMf+w/E20R5dt37cHDfh9qShT4tKchxnGGZ3DN2BmjXR+gm5p8xV1Nco50B3+nTQD8
3WgkEncqVXUnzaksHY58Ge5pLJ90JTOCCNs4zHzHT2w6a8I3EXhy/lVZZGAzPi7fxC3nLNf7CoIl
b7jXDISl4cR0biqVMp6g/s20GI/TO60ysrGauG0FQ/v/DQ8xgho1MIIaMQIBATCBpjCBjjELMAkG
A1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoT
FU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjE4MDYGA1UEAxMvTWljcm9zb2Z0IFdpbmRvd3MgVGhpcmQg
UGFydHkgQ29tcG9uZW50IENBIDIwMTQCEzMAAACFAuDGbwtlqTgAAAAAAIUwDQYJYIZIAWUDBAIB
BQCggcYwGQYJKoZIhvcNAQkDMQwGCisGAQQBgjcCAQQwHAYKKwYBBAGCNwIBCzEOMAwGCisGAQQB
gjcCARUwLwYJKoZIhvcNAQkEMSIEID5ZRTP4gy9rWhQTeWBSZSN3k+x/1+jTO9i3vl1/NLYrMFoG
CisGAQQBgjcCAQwxTDBKoByAGgBSAGUAZAAgAEgAYQB0ACwAIABJAG4AYwAuoSqAKGh0dHBzOi8v
d3d3Lm1pY3Jvc29mdC5jb20vZW4tdXMvd2luZG93cyAwDQYJKoZIhvcNAQEBBQAEggEAh886+4cu
ZJlm3OXBn+MDPlrxCrVZAm+hr99u0ViS53VhBcMCVTGtbWEog7EWhvH3awVDH0H7UmcvRWllSylb
7Tslpsz2I8Jcz9OKraizTneZXoZoLTV1j1PtzGOa+Vg1JGnDNXD0UMkV75QalE3uaqIkmHZ3wtLB
gVyl+XVQsnpIZrmdF+F3oFNn391jN+zgy8ElBK3O80D8sa35IA7sM8nHDghuTr5qMxoWz+swew8v
IPiKy/bWXLWaqz0rf2KEJp3YuF/rl35SNpoHBsYmLGFXYniEKPaSqd7faJ6R8DLEBuBXtnOZVsL4
vT31NQ8xNCV6RZ+8WppmTTzHaJNZeaGCF5YwgheSBgorBgEEAYI3AwMBMYIXgjCCF34GCSqGSIb3
DQEHAqCCF28wghdrAgEDMQ8wDQYJYIZIAWUDBAIBBQAwggFRBgsqhkiG9w0BCRABBKCCAUAEggE8
MIIBOAIBAQYKKwYBBAGEWQoDATAxMA0GCWCGSAFlAwQCAQUABCAW2PK5NrFWDBfXkVf3ifvtBlVV
L3hDKw4bLRb1nb8g6AIGaloqKfXrGBIyMDI2MDcyMjEzMzc0MS41NFowBIACAfSggdGkgc4wgcsx
CzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYD
VQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1pY3Jvc29mdCBBbWVyaWNhIE9w
ZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo4OTAwLTA1RTAtRDk0NzElMCMGA1UE
AxMcTWljcm9zb2Z0IFRpbWUtU3RhbXAgU2VydmljZaCCEe0wggcgMIIFCKADAgECAhMzAAACIkHS
9qr/yLX/AAEAAAIiMA0GCSqGSIb3DQEBCwUAMHwxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNo
aW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24x
JjAkBgNVBAMTHU1pY3Jvc29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwMB4XDTI2MDIxOTE5Mzk1NloX
DTI3MDUxNzE5Mzk1NlowgcsxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYD
VQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJTAjBgNVBAsTHE1p
Y3Jvc29mdCBBbWVyaWNhIE9wZXJhdGlvbnMxJzAlBgNVBAsTHm5TaGllbGQgVFNTIEVTTjo4OTAw
LTA1RTAtRDk0NzElMCMGA1UEAxMcTWljcm9zb2Z0IFRpbWUtU3RhbXAgU2VydmljZTCCAiIwDQYJ
KoZIhvcNAQEBBQADggIPADCCAgoCggIBALW54om6Qi5SwAAmj8BjkNlGoftuGC/sJYY2UR1tEagh
Ot0Tpayfns1o27UFN2MFsVy/tF+LG17TH4dG9dKqwP5Z5Jf/r/L3ATQzP7FE9MYhjbQrtpANrrw7
LNXJR5QLKnJkL+Bb/fK079k6dT0fauLvuQk/wAGurLLVTFf86x4SC8eyPzKKRZPQBG2uNZtcwcXN
I6jmFBx9SYxcqpZbPr43T5TKeEbLWf52hbhZmCkfxjlbuGlKiRaPUz8u7jCLejoPP29Va6RyBQUa
MsCXhhmk6FqHse6IL9qVciYxB/wLcDyr/r/WEWh4hkHhQaTLDEH85JM5Kwvr7f2kOrMzsKA6l/hX
v32Q33jIz25ckjlP9KIDkx0hkiERbT5uHzlGoOHlhbf+hq/nhE/HDk4+UfrhBXoomSXQUgSUxWgs
2jxRZFBwwPXv3HtYBKMLouxo1nvIrSpwRIiwvXCJCZ19AHFyqsUKkhB+eZAWQ6n0jJdRarNry2an
PwTppeD1vV6IBPc9VOCs6U+L+FhkJ8/Ff/qMa3I+PLUKLA6YlqaiGZJT/8I4B6d9FPYbYcxFSkJf
XOz4CYOZ1AzVdFpvhhIAssCUPMYKyAjvuee4mOhcCWIma/s1+u9YBwDkqoJQ5ZDqRI+3mvbwx8pd
YkmlJe0V5L8yQPMnL+IlFXIdwXL8H4y3AgMBAAGjggFJMIIBRTAdBgNVHQ4EFgQUWQfAagMnllsQ
SK7wqy2K6ypqjNAwHwYDVR0jBBgwFoAUn6cVXQBeYl2D9OXSZacbUzUZ6XIwXwYDVR0fBFgwVjBU
oFKgUIZOaHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jcmwvTWljcm9zb2Z0JTIwVGlt
ZS1TdGFtcCUyMFBDQSUyMDIwMTAoMSkuY3JsMGwGCCsGAQUFBwEBBGAwXjBcBggrBgEFBQcwAoZQ
aHR0cDovL3d3dy5taWNyb3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBUaW1lLVN0
YW1wJTIwUENBJTIwMjAxMCgxKS5jcnQwDAYDVR0TAQH/BAIwADAWBgNVHSUBAf8EDDAKBggrBgEF
BQcDCDAOBgNVHQ8BAf8EBAMCB4AwDQYJKoZIhvcNAQELBQADggIBAGIAz6equnAbb23FJe/jaj4K
xN7YLhuhpF8WO70lpaQtMfCrumSc040vef5QbfH8HTzcQpeIVisCa6XsFMcIZdTrf/FGxnbCPdmZ
HQDh32d/2xoIlWbiO49UUFqL+iS045gfaP7X7MzvTCg3mieAH+m/LtfwB9jokHhc+9vzRDPt9jl5
11ufCPODWxmFQ8VttzB5Z4AIg2vOoUrraYx5cqaG258ytqiiAl4ld9ZjfHj+lu5uAQ1Pf6ldPrnb
TcI8X2R90oTsYoAhFjLfGQFMO8V3x25+M6kKffycrqoyVW2cGMOFZAbQ8zcT+jEGzlQGsjqkFiSY
ge1uOJ8Oq4dP5OFpVXvEdzoiehJzdo3Nfj0kdSBCa68N0yMuRthd4DT/WrkjFKDZT7JxkE68CLe5
1k8qEDlXM4ON/+5y7+8W1ethxGSYYo3eO6Norf/IxmLYm7k0QvchJaivCntGN5mD4kwgrR+iy5WP
5gKbmvrgsf8P1AkMCP5d9lo14V2/3QrkDRBFEY/+mgH3JMhWMReP+4nOnwvgN3jiwCq6oM6Id2Qu
DF8ryc+qkJJY9n0b5EI+bzmj1wB/EQ22tK47BynIrPGxEJgIv48rj73yiuK30RUn8sugJ4b6MuWP
QpoPhDLqxl7itYyvVutAuixMFk3AWdfE2MicJYF3SLuKzXJNL/ipMIIHcTCCBVmgAwIBAgITMwAA
ABXF52ueAptJmQAAAAAAFTANBgkqhkiG9w0BAQsFADCBiDELMAkGA1UEBhMCVVMxEzARBgNVBAgT
Cldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3Jh
dGlvbjEyMDAGA1UEAxMpTWljcm9zb2Z0IFJvb3QgQ2VydGlmaWNhdGUgQXV0aG9yaXR5IDIwMTAw
HhcNMjEwOTMwMTgyMjI1WhcNMzAwOTMwMTgzMjI1WjB8MQswCQYDVQQGEwJVUzETMBEGA1UECBMK
V2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0
aW9uMSYwJAYDVQQDEx1NaWNyb3NvZnQgVGltZS1TdGFtcCBQQ0EgMjAxMDCCAiIwDQYJKoZIhvcN
AQEBBQADggIPADCCAgoCggIBAOThpkzntHIhC3miy9ckeb0O1YLT/e6cBwfSqWxOdcjKNVf2AX9s
SuDivbk+F2Az/1xPx2b3lVNxWuJ+Slr+uDZnhUYjDLWNE893MsAQGOhgfWpSg0S3po5GawcU88V2
9YZQ3MFEyHFcUTE3oAo4bo3t1w/YJlN8OWECesSq/XJprx2rrPY2vjUmZNqYO7oaezOtgFt+jBAc
nVL+tuhiJdxqD89d9P6OU8/W7IVWTe/dvI2k45GPsjksUZzpcGkNyjYtcI4xyDUoveO0hyTD4MmP
frVUj9z6BVWYbWg7mka97aSueik3rMvrg0XnRm7KMtXAhjBcTyziYrLNueKNiOSWrAFKu75xqRdb
Z2De+JKRHh09/SDPc31BmkZ1zcRfNN0Sidb9pSB9fvzZnkXftnIv231fgLrbqn427DZM9ituqBJR
6L8FA6PRc6ZNN3SUHDSCD/AQ8rdHGO2n6Jl8P0zbr17C89XYcz1DTsEzOUyOArxCaC4Q6oRRRuLR
vWoYWmEBc8pnol7XKHYC4jMYctenIPDC+hIK12NvDMk2ZItboKaDIV1fMHSRlJTYuVD5C4lh8zYG
NRiER9vcG9H9stQcxWv2XFJRXRLbJbqvUAV6bMURHXLvjflSxIUXk8A8FdsaN8cIFRg/eKtFtvUe
h17aj54WcmnGrnu3tz5q4i6tAgMBAAGjggHdMIIB2TASBgkrBgEEAYI3FQEEBQIDAQABMCMGCSsG
AQQBgjcVAgQWBBQqp1L+ZMSavoKRPEY1Kc8Q/y8E7jAdBgNVHQ4EFgQUn6cVXQBeYl2D9OXSZacb
UzUZ6XIwXAYDVR0gBFUwUzBRBgwrBgEEAYI3TIN9AQEwQTA/BggrBgEFBQcCARYzaHR0cDovL3d3
dy5taWNyb3NvZnQuY29tL3BraW9wcy9Eb2NzL1JlcG9zaXRvcnkuaHRtMBMGA1UdJQQMMAoGCCsG
AQUFBwMIMBkGCSsGAQQBgjcUAgQMHgoAUwB1AGIAQwBBMAsGA1UdDwQEAwIBhjAPBgNVHRMBAf8E
BTADAQH/MB8GA1UdIwQYMBaAFNX2VsuP6KJcYmjRPZSQW9fOmhjEMFYGA1UdHwRPME0wS6BJoEeG
RWh0dHA6Ly9jcmwubWljcm9zb2Z0LmNvbS9wa2kvY3JsL3Byb2R1Y3RzL01pY1Jvb0NlckF1dF8y
MDEwLTA2LTIzLmNybDBaBggrBgEFBQcBAQROMEwwSgYIKwYBBQUHMAKGPmh0dHA6Ly93d3cubWlj
cm9zb2Z0LmNvbS9wa2kvY2VydHMvTWljUm9vQ2VyQXV0XzIwMTAtMDYtMjMuY3J0MA0GCSqGSIb3
DQEBCwUAA4ICAQCdVX38Kq3hLB9nATEkW+Geckv8qW/qXBS2Pk5HZHixBpOXPTEztTnXwnE2P9pk
bHzQdTltuw8x5MKP+2zRoZQYIu7pZmc6U03dmLq2HnjYNi6cqYJWAAOwBb6J6Gngugnue99qb74p
y27YP0h1AdkY3m2CDPVtI1TkeFN1JFe53Z/zjj3G82jfZfakVqr3lbYoVSfQJL1AoL8ZthISEV09
J+BAljis9/kpicO8F7BUhUKz/AyeixmJ5/ALaoHCgRlCGVJ1ijbCHcNhcy4sa3tuPywJeBTpkbKp
W99Jo3QMvOyRgNI95ko+ZjtPu4b6MhrZlvSP9pEB9s7GdP32THJvEKt1MMU0sHrYUP4KWN1APMdU
bZ1jdEgssU5HLcEUBHG/ZPkkvnNtyo4JvbMBV0lUZNlz138eW0QBjloZkWsNn6Qo3GcZKCS6OEua
bvshVGtqRRFHqfG3rsjoiV5PndLQTHa1V1QJsWkBRH58oWFsc/4Ku+xBZj1p/cvBQUl+fpO+y/g7
5LcVv7TOPqUxUYS8vwLBgqJ7Fx0ViY1w/ue10CgaiQuPNtq6TPmb/wrpNPgkNWcr4A245oyZ1uEi
6vAnQj0llOZ0dFtq0Z4+7X6gMTN9vMvpe784cETRkPHIqzqKOghif9lwY1NNje6CbaUFEMFxBmoQ
tB1VM1izoXBm8qGCA1AwggI4AgEBMIH5oYHRpIHOMIHLMQswCQYDVQQGEwJVUzETMBEGA1UECBMK
V2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0
aW9uMSUwIwYDVQQLExxNaWNyb3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScwJQYDVQQLEx5uU2hp
ZWxkIFRTUyBFU046ODkwMC0wNUUwLUQ5NDcxJTAjBgNVBAMTHE1pY3Jvc29mdCBUaW1lLVN0YW1w
IFNlcnZpY2WiIwoBATAHBgUrDgMCGgMVALvJxdVnHduwOkmSvtW5yCmSyjO4oIGDMIGApH4wfDEL
MAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAcBgNV
BAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEmMCQGA1UEAxMdTWljcm9zb2Z0IFRpbWUtU3RhbXAg
UENBIDIwMTAwDQYJKoZIhvcNAQELBQACBQDuCz9kMCIYDzIwMjYwNzIyMTMwODUyWhgPMjAyNjA3
MjMxMzA4NTJaMHcwPQYKKwYBBAGEWQoEATEvMC0wCgIFAO4LP2QCAQAwCgIBAAICB0UCAf8wBwIB
AAICErUwCgIFAO4MkOQCAQAwNgYKKwYBBAGEWQoEAjEoMCYwDAYKKwYBBAGEWQoDAqAKMAgCAQAC
AwehIKEKMAgCAQACAwGGoDANBgkqhkiG9w0BAQsFAAOCAQEAL7HyomxARwPNydCLe0c/DZYPOh5g
1M40Sqm0Aa6OwQdyHnRrUwOqEFc0YMJcDhk6QvEfQuHIaAoBOVHuSuvK0Rk3W+RvhThwPZ5oGPQK
cGDzL1Z9WXrCMUmT41brNRC6ZkBfxTSqEJeHf0ApJiKfq3zl17EiFfR61Sl+cSNyaNsmK+kfplHW
FhwkFjJYDKnmpyPrqb8O91TpGxyCwGT/hXitVFzaQDbmomYypQRJePmoE91S19hTedNTzh9TkZHK
BwFqXLu8al8e8BMPgjw3LTQod3xDPmmFf+dDbTDMJat0ztXRHnv+2wrb75KMVS8kEqXHFV/v+r0G
8IBzMDWkCDGCBA0wggQJAgEBMIGTMHwxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9u
MRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJjAkBgNV
BAMTHU1pY3Jvc29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwAhMzAAACIkHS9qr/yLX/AAEAAAIiMA0G
CWCGSAFlAwQCAQUAoIIBSjAaBgkqhkiG9w0BCQMxDQYLKoZIhvcNAQkQAQQwLwYJKoZIhvcNAQkE
MSIEIJ33mheU8XXfcp1HpOT7Svu8FHdr6D9cZ17cUBYwFVLyMIH6BgsqhkiG9w0BCRACLzGB6jCB
5zCB5DCBvQQgBWBdAQoE58aCM2ySYM6ZtwQg6ccY3AD5BxG58NHkCRMwgZgwgYCkfjB8MQswCQYD
VQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMV
TWljcm9zb2Z0IENvcnBvcmF0aW9uMSYwJAYDVQQDEx1NaWNyb3NvZnQgVGltZS1TdGFtcCBQQ0Eg
MjAxMAITMwAAAiJB0vaq/8i1/wABAAACIjAiBCB7eyQ1EWYMyt6w1KNqm1P3RkGTA65uKfFEVexp
LzHRyzANBgkqhkiG9w0BAQsFAASCAgB+7+6RwrgM9UVIHnYWwqFoHclx0PcmdW2TwguzflLi3ndk
QrwnLPtbT/ZxwIXUbg7o4FUWx6LJqNJI1Y/Kbd5NBDGKdjsVuUaqrzAX9IAJU9fRBJQNE6m7+P8W
HHoHcEj0d/7dcWhGZW8OW88UfgCG/LjI2h+LHHaT64kdDlbWU3rb+XJ7WSo58Dem2estSZObK+r0
8j902h05PHUqncvkDV2wXp0G8c4BvK/aKTyZFClvhT21VOkKc3ZmrGHOyYpmj8zkSfLOKB9uv2+q
vB1yOrCIi/55D8amDT0DtNgi3KwnQm5rLLDlQ3PkQB9EYYnH75wzN+Z7YR4+29fYAH1mkNIwmsEp
RuuLOvyCwMm7K+LFyjfOoXMRYXZ3gquhfqvEy9MV/lR+IfIOawTPpO/xBEqNz1N8Yl/aygzA3zIX
5FZCYGATVU9hdC42sIENHdEOw2wYLQ9sZvFxzWD4ZcsAFhDVlMY/Hqsx9J4w7ePTQ5/CbJq31Jm5
jKwUWEMNLlwzsWRdd1Dp3sEgiYOUy62EaERZdg3hfbxSTUh2OzuJErqRflpjI7352GzN7ex2jaG/
cQFhYaw3FSw46eAlPfO/3gfzBIvDjUjiSK75PyVMi9dSOMUAhe1+jZ2zfT9USG0yDP1w6j7/6gJ0
DySxKgue+5VcBxka9AtUe3bXsjgUJAA=
VIOSYS_EOF
    base64 -d > "$EXTRAS_DIR/virtio/viostor.cat" <<'VIOCAT_EOF'
MIIvJgYJKoZIhvcNAQcCoIIvFzCCLxMCAQExDzANBglghkgBZQMEAgEFADCCBvUGCSsGAQQBgjcK
AaCCBuYwggbiMAwGCisGAQQBgjcMAQEEEGD72pEcV5ZLiuwPGeizJqkXDTI2MDcyMjEzMzY0Mlow
DgYKKwYBBAGCNwwBAwUAMIIDUDCBnQQUTFpBN4Rs7FzAvh4pwEKRk76ih2AxgYQwEAYKKwYBBAGC
NwwCAzECggAwNAYKKwYBBAGCNwwCATEmMCQeDABPAFMAQQB0AHQAcgIEEAEAAQQOMgA6ADEAMAAu
ADAAAAAwOgYKKwYBBAGCNwwCATEsMCoeCABGAGkAbABlAgQQAQABBBh2AGkAbwBzAHQAbwByAC4A
aQBuAGYAAAAwgZ0EFIRE9T+Gj24S0s5U56FZN4YOIqDIMYGEMBAGCisGAQQBgjcMAgMxAoAAMDQG
CisGAQQBgjcMAgExJjAkHgwATwBTAEEAdAB0AHICBBABAAEEDjIAOgAxADAALgAwAAAAMDoGCisG
AQQBgjcMAgExLDAqHggARgBpAGwAZQIEEAEAAQQYdgBpAG8AcwB0AG8AcgAuAHMAeQBzAAAAMIIB
AAQg3PhET+/lel3/dMyBq0XyjqX3hLtjbWmKaqBk//1veYIxgdswEAYKKwYBBAGCNwwCAzECggAw
NAYKKwYBBAGCNwwCATEmMCQeDABPAFMAQQB0AHQAcgIEEAEAAQQOMgA6ADEAMAAuADAAAAAwOgYK
KwYBBAGCNwwCATEsMCoeCABGAGkAbABlAgQQAQABBBh2AGkAbwBzAHQAbwByAC4AaQBuAGYAAAAw
VQYKKwYBBAGCNwIBBDFHMEUwEAYKKwYBBAGCNwIBGaICgAAwMTANBglghkgBZQMEAgEFAAQg3PhE
T+/lel3/dMyBq0XyjqX3hLtjbWmKaqBk//1veYIwggEIBCDgdJ5jrI/fxL9L9Ighlul31Dcv4o/h
qbkedITLvzaKvjGB4zAQBgorBgEEAYI3DAIDMQKAADA0BgorBgEEAYI3DAIBMSYwJB4MAE8AUwBB
AHQAdAByAgQQAQABBA4yADoAMQAwAC4AMAAAADA6BgorBgEEAYI3DAIBMSwwKh4IAEYAaQBsAGUC
BBABAAEEGHYAaQBvAHMAdABvAHIALgBzAHkAcwAAADBdBgorBgEEAYI3AgEEMU8wTTAYBgorBgEE
AYI3AgEPMAoDAgWgoASiAoAAMDEwDQYJYIZIAWUDBAIBBQAEIOB0nmOsj9/Ev0v0iCGW6XfUNy/i
j+GpuR50hMu/Noq+oIIDSzCCA0cwgZQGCisGAQQBgjcMAgEEgYUwgYIeGgBTAHUAYgBtAGkAcwBz
AGkAbwBuACAASQBEAgQQAQABBF4zADAAMAA5ADcANwA3ADAAXwAxADMANwAyADkAMAAxADkAOQAy
ADAAMQA5ADQAMAA1ADAAXwAxADEANQAyADkAMgAxADUAMAA1ADcAMAAxADQANgA5ADkAMgAzAAAA
MDoGCisGAQQBgjcMAgEELDAqHhAAQgB1AG4AZABsAGUASQBEAgQQAQABBBB2AGkAbwBzAHQAbwBy
AAAAMDYGCisGAQQBgjcMAgEEKDAmHhIAVQBuAGkAdgBlAHIAcwBhAGwCBBABAAEEClQAcgB1AGUA
AAAwOgYKKwYBBAGCNwwCAQQsMCoeFgBEAGUAYwBsAGEAcgBhAHQAaQB2AGUCBBABAAEEClQAcgB1
AGUAAAAwWgYKKwYBBAGCNwwCAQRMMEoeBABPAFMCBBABAAEEPF8AdgAxADAAMABfAFgANgA0AF8A
MgAyAEgAMgAsAF8AdgAxADAAMABfAFgANgA0AF8AMgA0AEgAMgAAADBQBgorBgEEAYI3DAIBBEIw
QB4KAEgAVwBJAEQANAIEEAEAAQQscABjAGkAXAB2AGUAbgBfADEAYQBmADQAJgBkAGUAdgBfADEA
MAA0ADIAAAAwfgYKKwYBBAGCNwwCAQRwMG4eCgBIAFcASQBEADMCBBABAAEEWnAAYwBpAFwAdgBl
AG4AXwAxAGEAZgA0ACYAZABlAHYAXwAxADAANAAyACYAcwB1AGIAcwB5AHMAXwAxADEAMAAwADEA
YQBmADQAJgByAGUAdgBfADAAMQAAADBQBgorBgEEAYI3DAIBBEIwQB4KAEgAVwBJAEQAMgIEEAEA
AQQscABjAGkAXAB2AGUAbgBfADEAYQBmADQAJgBkAGUAdgBfADEAMAAwADEAAAAwfgYKKwYBBAGC
NwwCAQRwMG4eCgBIAFcASQBEADECBBABAAEEWnAAYwBpAFwAdgBlAG4AXwAxAGEAZgA0ACYAZABl
AHYAXwAxADAAMAAxACYAcwB1AGIAcwB5AHMAXwAwADAAMAAyADEAYQBmADQAJgByAGUAdgBfADAA
MAAAAKCCDckwggZxMIIEWaADAgECAhMzAAAAhQLgxm8LZak4AAAAAACFMA0GCSqGSIb3DQEBCwUA
MIGOMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEe
MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTgwNgYDVQQDEy9NaWNyb3NvZnQgV2luZG93
cyBUaGlyZCBQYXJ0eSBDb21wb25lbnQgQ0EgMjAxNDAeFw0yNjA1MTMxODE3MzVaFw0yNzA1MTEx
ODE3MzVaMIGRMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVk
bW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTswOQYDVQQDEzJNaWNyb3NvZnQg
V2luZG93cyBIYXJkd2FyZSBDb21wYXRpYmlsaXR5IFB1Ymxpc2hlcjCCASIwDQYJKoZIhvcNAQEB
BQADggEPADCCAQoCggEBAKwqEKNIH0eWQ0onTsc6+p8+5DdNoYsYLVDHiVIstEnV06EFJCo2f51R
zkog8zle0gT62bOSj6KQh4gbi0cZ++dmLNhZ/AQNCHDQNOunMQLd/px4JqIxDv5yznl2UQ+R8k9/
RCh1/w5e/MY2SgisbfboYgiy50VmUijis4tPrXG7ZqGSh1k3QHDDsHphCRBADBj5JHPTUbLvofvU
zTZy+nUHbYVlEe/6ws0tc/f2flUOM25M+KDbIWq9kX4/tKiWWlbnSnlkbXw0DZDjukELatLg6hed
wfgZLLUQu0LkMa9154p3f8iNGJc9VPVoAqXlPd+MOOs4ybOWKO0FoGnDlHsCAwEAAaOCAcEwggG9
MCwGA1UdJQQlMCMGCisGAQQBgjcKAwUGCysGAQQBgjcKAwUBBggrBgEFBQcDAzAdBgNVHQ4EFgQU
ai+Di22MAw1Vc/KGV7ebzyoMHEQwRQYDVR0RBD4wPKQ6MDgxHjAcBgNVBAsTFU1pY3Jvc29mdCBD
b3Jwb3JhdGlvbjEWMBQGA1UEBRMNMjMyMTQ3KzUwODEwMzAfBgNVHSMEGDAWgBTIOpynSsMj8iV+
udqrKVMOVADDoTB0BgNVHR8EbTBrMGmgZ6BlhmNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtp
b3BzL2NybC9NaWNyb3NvZnQlMjBXaW5kb3dzJTIwVGhpcmQlMjBQYXJ0eSUyMENvbXBvbmVudCUy
MENBJTIwMjAxNC5jcmwwgYEGCCsGAQUFBwEBBHUwczBxBggrBgEFBQcwAoZlaHR0cDovL3d3dy5t
aWNyb3NvZnQuY29tL3BraW9wcy9jZXJ0cy9NaWNyb3NvZnQlMjBXaW5kb3dzJTIwVGhpcmQlMjBQ
YXJ0eSUyMENvbXBvbmVudCUyMENBJTIwMjAxNC5jcnQwDAYDVR0TAQH/BAIwADANBgkqhkiG9w0B
AQsFAAOCAgEAExnJ24353lXACo1LwN+gUU4g0V9qJxja/i/yo3f37xzaRaMxwQJdb8o6+wFTwIym
pMUWjEIEypYIGEXfVJqJr0L/wZ4aXm7Y/HOAyThpmEMsXfxNREMniBcgkzGPMSa9WUD6PqK7PnjU
+NQrGLyOAR8qdfGw7v3DPWdK4E8Tx9+mo+KMkgudLlgWqELm7NQPvTzH92wQFlJCyoaCQLjgD4rS
IzENAptxAV9xphWGunIalKiYYnXoiN9hir0EHZu9U/hRe/aL4+dpUpaM6Qyy3yEGgvweqZis6gwY
QVuLIcqtRZo3jag4BRMqx+Wrz3gXqUNjhORev5CwzcJF360RuD2rIt/4RzP1/2RYeLpcslaevixm
cVn62qrd13dT3bL5V2SlDSkZJvZI9s92YUN+c2ncLEyeWaqcp/VKUU8VUDWltNIjOMW0OWOmo6T8
R19HI7JiIfY/PBXzatGjdcdvhQytamXpjjStmiDO1dQcMEfjOhu8fvh2AQFUAN91PDaXBq2Z1mcJ
LSEx9nSiu03vsJEyoQxi55kelGLWdwBRre5we0X4vtPuGUiCuCEV4h3FLYZF5D2M7JE4fiGMEugZ
EtAMVAoqxTrxLYR4l8OMUYWPGWNr38j4YwrUsYwiE3mQcXsA0vtfXwnRpAYHa23cIouYZ4BHny24
6xmQmtVGsM4wggdQMIIFOKADAgECAhMzAAAADWkNXXiT0HbfAAAAAAANMA0GCSqGSIb3DQEBCwUA
MIGIMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEe
MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTIwMAYDVQQDEylNaWNyb3NvZnQgUm9vdCBD
ZXJ0aWZpY2F0ZSBBdXRob3JpdHkgMjAxMDAeFw0xNDEwMTUyMDMxMjdaFw0yOTEwMTUyMDQxMjda
MIGOMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEe
MBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMTgwNgYDVQQDEy9NaWNyb3NvZnQgV2luZG93
cyBUaGlyZCBQYXJ0eSBDb21wb25lbnQgQ0EgMjAxNDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCC
AgoCggIBAMtfHqtR9NN9YS3SGZq9Jf2XXHXNzCOwmVXyuYADNmpvgMYMtbo8J0UEBhVrrQ7efkeu
OANzaz0oEw0kLC85GEinRl4IqcRTYMmMMKPGfWMhRuAIky+4lZdvKf952I6XOcgzo1ceMHIU7rd6
f/9Z2zXQdenJsnKdVsHLtyy3x5seL2ud4Ek6G/Q5072oC6dpmVsTHE5nCTeuoKgmZVq6f627ScqJ
BmcixeiSGxmPAnEfW8F0JAas6HooqWiDpEK8LyR+gfF/J2SPcGdow3L7adfl8A4sIjPkG8cb1yVN
L/x2+zF88pifjh9qmWCrv/EyD8r9M0idWVxYreI9KXgoMHTINU7y75YYWttgqL7n/Zqs+cA9431O
Ss8LZd8hpHHkIiKD8lNgUo5RgTo1oOrp/MF14IXCBkMskw7Tt2KvUic1cz/bEaRJ+bvj3z+V2fnU
k+hw2axbCAxJMXNfxlMsmwl1SEQzSZl3MCIRgdQQVlYuJNyMxJu0FaNhitjE7+XNRPutdOgDom1p
wJOndr8W2XlRsqgQkAHchzY+Uatx2dFOlY7m2FvzqTVwhwk7jFXw1XM1cRT+aw5WFbNrNL90Be6g
O234bjES4kf0S+e3SQ3rZcuhI4Ske1vx4v1kac6zHxtbn2jwdSJ4b6g5y/D+5KZnuQtGcf56fnUT
PlfhVlCdAgMBAAGjggGpMIIBpTAQBgkrBgEEAYI3FQEEAwIBADAdBgNVHQ4EFgQUyDqcp0rDI/Il
frnaqylTDlQAw6EwZAYDVR0gBF0wWzAGBgRVHSAAMFEGDCsGAQQBgjdMg30BATBBMD8GCCsGAQUF
BwIBFjNodHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpb3BzL0RvY3MvUmVwb3NpdG9yeS5odG0w
GQYJKwYBBAGCNxQCBAweCgBTAHUAYgBDAEEwCwYDVR0PBAQDAgGGMA8GA1UdEwEB/wQFMAMBAf8w
HwYDVR0jBBgwFoAU1fZWy4/oolxiaNE9lJBb186aGMQwVgYDVR0fBE8wTTBLoEmgR4ZFaHR0cDov
L2NybC5taWNyb3NvZnQuY29tL3BraS9jcmwvcHJvZHVjdHMvTWljUm9vQ2VyQXV0XzIwMTAtMDYt
MjMuY3JsMFoGCCsGAQUFBwEBBE4wTDBKBggrBgEFBQcwAoY+aHR0cDovL3d3dy5taWNyb3NvZnQu
Y29tL3BraS9jZXJ0cy9NaWNSb29DZXJBdXRfMjAxMC0wNi0yMy5jcnQwDQYJKoZIhvcNAQELBQAD
ggIBAJa1wzsx8ntroR9Z3XQsN2SxvKCT+fMzR+n5XfIdifRXnuM/EKNZUBgFOxQpQbanDluBosy9
hELBxL7RhMLEvQyMR7y9iIb7WgiWriwv37+TZqMrIMqEimlFJz9zIzKTaiPp//3ZGO3O/71rQXON
V5z4tG1JmAXmozWp8H5uhsBrqAhnJa/AmYzbpwZNQJMYi6lZ5pkUuRIXgUSsV8Oujq6Ue8s7jt16
tHFbuivDx9CFI0s3EnelSi9/GrdjuURZ7ZIwzOR8CZISER9S9R4CkaTX1+WPgEf/GJt/0ZwGcdzz
dhl3kNUqD7xsEsTFDCBm9Q4vUJPYyvt/5VbtCdinU7HHKml43PBf50sgtq9jteGxXIBOnHqpHU33
KEZ4IQaVTTLdYELkthrE8kY23jVzAsG15V+5K1lFepJD18TpY902j3bHKMqoRBvoMhpmzeVIXEoK
YCtGkgZglpjc2TPXIXd/iG2sR3LaokZuq2RoK9JOmPs1zH/sPxNtEeXbd+3Bw34fakoU+LSnIcZx
hmdwzdgZo10foJuafMVdTXKOdAd/p00A/N1oJBJ3KlV1J82pLB2OfBnuaSyfdCUzggjbOMx8x09s
OmvCNxF4cv5VWWRgMz4u38Qt5yzX+wqCJW+41wyEpeHEdG4qlTKeoP7NtBiP0zutMrKxmrhtBUP7
/w0PMYIaNTCCGjECAQEwgaYwgY4xCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAw
DgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xODA2BgNVBAMT
L01pY3Jvc29mdCBXaW5kb3dzIFRoaXJkIFBhcnR5IENvbXBvbmVudCBDQSAyMDE0AhMzAAAAhQLg
xm8LZak4AAAAAACFMA0GCWCGSAFlAwQCAQUAoIHFMBgGCSqGSIb3DQEJAzELBgkrBgEEAYI3CgEw
HAYKKwYBBAGCNwIBCzEOMAwGCisGAQQBgjcCARUwLwYJKoZIhvcNAQkEMSIEIK1ix7wgf6Yix/Xg
t0EDb0x6T6DfVZxsu4y1kcYB4orSMFoGCisGAQQBgjcCAQwxTDBKoByAGgBSAGUAZAAgAEgAYQB0
ACwAIABJAG4AYwAuoSqAKGh0dHBzOi8vd3d3Lm1pY3Jvc29mdC5jb20vZW4tdXMvd2luZG93cyAw
DQYJKoZIhvcNAQEBBQAEggEAq9bpxqtgx40sLJ5wYO/XWHVXOcjwaKtukqvycHiPM49X2vcXuWvj
nhQuXwybtZwQjyP30irUEOQGVfnyW6xAwWzOFXlJ9SbKH2sCWDxdLgIoIPu6FNAvSg9ZxAonMCHs
tsFWrnT4xlMgj0nJGTul4O3AC8NSlazWPWp+U+zk6aB11ybouUtT5xyKNuN97tGtG9b/vqHkvzaX
CQbqqi63dCAvhD9mFQEHarKE5pbannsBKoeWIx1MjK9oBux1k+cbsf9yQLih/3RfpoaXNh2hp88T
wzQS/9y7SO436ilumRZWb984Cbd1Y6VjkkAltAxQXCUx8wXM5jCPG6Br4FTNRKGCF5cwgheTBgor
BgEEAYI3AwMBMYIXgzCCF38GCSqGSIb3DQEHAqCCF3AwghdsAgEDMQ8wDQYJYIZIAWUDBAIBBQAw
ggFSBgsqhkiG9w0BCRABBKCCAUEEggE9MIIBOQIBAQYKKwYBBAGEWQoDATAxMA0GCWCGSAFlAwQC
AQUABCAhNrfI3QjuWrkANGdgCG+/ukCNc8De0eJZp2ecA96lLgIGaloqKfXaGBMyMDI2MDcyMjEz
Mzc0MC44OTJaMASAAgH0oIHRpIHOMIHLMQswCQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3Rv
bjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSUwIwYD
VQQLExxNaWNyb3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScwJQYDVQQLEx5uU2hpZWxkIFRTUyBF
U046ODkwMC0wNUUwLUQ5NDcxJTAjBgNVBAMTHE1pY3Jvc29mdCBUaW1lLVN0YW1wIFNlcnZpY2Wg
ghHtMIIHIDCCBQigAwIBAgITMwAAAiJB0vaq/8i1/wABAAACIjANBgkqhkiG9w0BAQsFADB8MQsw
CQYDVQQGEwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UE
ChMVTWljcm9zb2Z0IENvcnBvcmF0aW9uMSYwJAYDVQQDEx1NaWNyb3NvZnQgVGltZS1TdGFtcCBQ
Q0EgMjAxMDAeFw0yNjAyMTkxOTM5NTZaFw0yNzA1MTcxOTM5NTZaMIHLMQswCQYDVQQGEwJVUzET
MBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWljcm9zb2Z0
IENvcnBvcmF0aW9uMSUwIwYDVQQLExxNaWNyb3NvZnQgQW1lcmljYSBPcGVyYXRpb25zMScwJQYD
VQQLEx5uU2hpZWxkIFRTUyBFU046ODkwMC0wNUUwLUQ5NDcxJTAjBgNVBAMTHE1pY3Jvc29mdCBU
aW1lLVN0YW1wIFNlcnZpY2UwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQC1ueKJukIu
UsAAJo/AY5DZRqH7bhgv7CWGNlEdbRGoITrdE6Wsn57NaNu1BTdjBbFcv7Rfixte0x+HRvXSqsD+
WeSX/6/y9wE0Mz+xRPTGIY20K7aQDa68OyzVyUeUCypyZC/gW/3ytO/ZOnU9H2ri77kJP8ABrqyy
1UxX/OseEgvHsj8yikWT0ARtrjWbXMHFzSOo5hQcfUmMXKqWWz6+N0+UynhGy1n+doW4WZgpH8Y5
W7hpSokWj1M/Lu4wi3o6Dz9vVWukcgUFGjLAl4YZpOhah7HuiC/alXImMQf8C3A8q/6/1hFoeIZB
4UGkywxB/OSTOSsL6+39pDqzM7CgOpf4V799kN94yM9uXJI5T/SiA5MdIZIhEW0+bh85RqDh5YW3
/oav54RPxw5OPlH64QV6KJkl0FIElMVoLNo8UWRQcMD179x7WASjC6LsaNZ7yK0qcESIsL1wiQmd
fQBxcqrFCpIQfnmQFkOp9IyXUWqza8tmpz8E6aXg9b1eiAT3PVTgrOlPi/hYZCfPxX/6jGtyPjy1
CiwOmJamohmSU//COAenfRT2G2HMRUpCX1zs+AmDmdQM1XRab4YSALLAlDzGCsgI77nnuJjoXAli
Jmv7NfrvWAcA5KqCUOWQ6kSPt5r28MfKXWJJpSXtFeS/MkDzJy/iJRVyHcFy/B+MtwIDAQABo4IB
STCCAUUwHQYDVR0OBBYEFFkHwGoDJ5ZbEEiu8KstiusqaozQMB8GA1UdIwQYMBaAFJ+nFV0AXmJd
g/Tl0mWnG1M1GelyMF8GA1UdHwRYMFYwVKBSoFCGTmh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9w
a2lvcHMvY3JsL01pY3Jvc29mdCUyMFRpbWUtU3RhbXAlMjBQQ0ElMjAyMDEwKDEpLmNybDBsBggr
BgEFBQcBAQRgMF4wXAYIKwYBBQUHMAKGUGh0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMv
Y2VydHMvTWljcm9zb2Z0JTIwVGltZS1TdGFtcCUyMFBDQSUyMDIwMTAoMSkuY3J0MAwGA1UdEwEB
/wQCMAAwFgYDVR0lAQH/BAwwCgYIKwYBBQUHAwgwDgYDVR0PAQH/BAQDAgeAMA0GCSqGSIb3DQEB
CwUAA4ICAQBiAM+nqrpwG29txSXv42o+CsTe2C4boaRfFju9JaWkLTHwq7pknNONL3n+UG3x/B08
3EKXiFYrAmul7BTHCGXU63/xRsZ2wj3ZmR0A4d9nf9saCJVm4juPVFBai/oktOOYH2j+1+zM70wo
N5ongB/pvy7X8AfY6JB4XPvb80Qz7fY5eddbnwjzg1sZhUPFbbcweWeACINrzqFK62mMeXKmhtuf
MraoogJeJXfWY3x4/pbubgENT3+pXT65203CPF9kfdKE7GKAIRYy3xkBTDvFd8dufjOpCn38nK6q
MlVtnBjDhWQG0PM3E/oxBs5UBrI6pBYkmIHtbjifDquHT+ThaVV7xHc6InoSc3aNzX49JHUgQmuv
DdMjLkbYXeA0/1q5IxSg2U+ycZBOvAi3udZPKhA5VzODjf/ucu/vFtXrYcRkmGKN3jujaK3/yMZi
2Ju5NEL3ISWorwp7RjeZg+JMIK0fosuVj+YCm5r64LH/D9QJDAj+XfZaNeFdv90K5A0QRRGP/poB
9yTIVjEXj/uJzp8L4Dd44sAquqDOiHdkLgxfK8nPqpCSWPZ9G+RCPm85o9cAfxENtrSuOwcpyKzx
sRCYCL+PK4+98orit9EVJ/LLoCeG+jLlj0KaD4Qy6sZe4rWMr1brQLosTBZNwFnXxNjInCWBd0i7
is1yTS/4qTCCB3EwggVZoAMCAQICEzMAAAAVxedrngKbSZkAAAAAABUwDQYJKoZIhvcNAQELBQAw
gYgxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9uMRAwDgYDVQQHEwdSZWRtb25kMR4w
HAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xMjAwBgNVBAMTKU1pY3Jvc29mdCBSb290IENl
cnRpZmljYXRlIEF1dGhvcml0eSAyMDEwMB4XDTIxMDkzMDE4MjIyNVoXDTMwMDkzMDE4MzIyNVow
fDELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAc
BgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEmMCQGA1UEAxMdTWljcm9zb2Z0IFRpbWUtU3Rh
bXAgUENBIDIwMTAwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQDk4aZM57RyIQt5osvX
JHm9DtWC0/3unAcH0qlsTnXIyjVX9gF/bErg4r25PhdgM/9cT8dm95VTcVrifkpa/rg2Z4VGIwy1
jRPPdzLAEBjoYH1qUoNEt6aORmsHFPPFdvWGUNzBRMhxXFExN6AKOG6N7dcP2CZTfDlhAnrEqv1y
aa8dq6z2Nr41JmTamDu6GnszrYBbfowQHJ1S/rboYiXcag/PXfT+jlPP1uyFVk3v3byNpOORj7I5
LFGc6XBpDco2LXCOMcg1KL3jtIckw+DJj361VI/c+gVVmG1oO5pGve2krnopN6zL64NF50ZuyjLV
wIYwXE8s4mKyzbnijYjklqwBSru+cakXW2dg3viSkR4dPf0gz3N9QZpGdc3EXzTdEonW/aUgfX78
2Z5F37ZyL9t9X4C626p+Nuw2TPYrbqgSUei/BQOj0XOmTTd0lBw0gg/wEPK3Rxjtp+iZfD9M269e
wvPV2HM9Q07BMzlMjgK8QmguEOqEUUbi0b1qGFphAXPKZ6Je1yh2AuIzGHLXpyDwwvoSCtdjbwzJ
NmSLW6CmgyFdXzB0kZSU2LlQ+QuJYfM2BjUYhEfb3BvR/bLUHMVr9lxSUV0S2yW6r1AFemzFER1y
7435UsSFF5PAPBXbGjfHCBUYP3irRbb1Hode2o+eFnJpxq57t7c+auIurQIDAQABo4IB3TCCAdkw
EgYJKwYBBAGCNxUBBAUCAwEAATAjBgkrBgEEAYI3FQIEFgQUKqdS/mTEmr6CkTxGNSnPEP8vBO4w
HQYDVR0OBBYEFJ+nFV0AXmJdg/Tl0mWnG1M1GelyMFwGA1UdIARVMFMwUQYMKwYBBAGCN0yDfQEB
MEEwPwYIKwYBBQUHAgEWM2h0dHA6Ly93d3cubWljcm9zb2Z0LmNvbS9wa2lvcHMvRG9jcy9SZXBv
c2l0b3J5Lmh0bTATBgNVHSUEDDAKBggrBgEFBQcDCDAZBgkrBgEEAYI3FAIEDB4KAFMAdQBiAEMA
QTALBgNVHQ8EBAMCAYYwDwYDVR0TAQH/BAUwAwEB/zAfBgNVHSMEGDAWgBTV9lbLj+iiXGJo0T2U
kFvXzpoYxDBWBgNVHR8ETzBNMEugSaBHhkVodHRwOi8vY3JsLm1pY3Jvc29mdC5jb20vcGtpL2Ny
bC9wcm9kdWN0cy9NaWNSb29DZXJBdXRfMjAxMC0wNi0yMy5jcmwwWgYIKwYBBQUHAQEETjBMMEoG
CCsGAQUFBzAChj5odHRwOi8vd3d3Lm1pY3Jvc29mdC5jb20vcGtpL2NlcnRzL01pY1Jvb0NlckF1
dF8yMDEwLTA2LTIzLmNydDANBgkqhkiG9w0BAQsFAAOCAgEAnVV9/Cqt4SwfZwExJFvhnnJL/Klv
6lwUtj5OR2R4sQaTlz0xM7U518JxNj/aZGx80HU5bbsPMeTCj/ts0aGUGCLu6WZnOlNN3Zi6th54
2DYunKmCVgADsAW+iehp4LoJ7nvfam++Kctu2D9IdQHZGN5tggz1bSNU5HhTdSRXud2f8449xvNo
32X2pFaq95W2KFUn0CS9QKC/GbYSEhFdPSfgQJY4rPf5KYnDvBewVIVCs/wMnosZiefwC2qBwoEZ
QhlSdYo2wh3DYXMuLGt7bj8sCXgU6ZGyqVvfSaN0DLzskYDSPeZKPmY7T7uG+jIa2Zb0j/aRAfbO
xnT99kxybxCrdTDFNLB62FD+CljdQDzHVG2dY3RILLFORy3BFARxv2T5JL5zbcqOCb2zAVdJVGTZ
c9d/HltEAY5aGZFrDZ+kKNxnGSgkujhLmm77IVRrakURR6nxt67I6IleT53S0Ex2tVdUCbFpAUR+
fKFhbHP+CrvsQWY9af3LwUFJfn6Tvsv4O+S3Fb+0zj6lMVGEvL8CwYKiexcdFYmNcP7ntdAoGokL
jzbaukz5m/8K6TT4JDVnK+ANuOaMmdbhIurwJ0I9JZTmdHRbatGePu1+oDEzfbzL6Xu/OHBE0ZDx
yKs6ijoIYn/ZcGNTTY3ugm2lBRDBcQZqELQdVTNYs6FwZvKhggNQMIICOAIBATCB+aGB0aSBzjCB
yzELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAOBgNVBAcTB1JlZG1vbmQxHjAc
BgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjElMCMGA1UECxMcTWljcm9zb2Z0IEFtZXJpY2Eg
T3BlcmF0aW9uczEnMCUGA1UECxMeblNoaWVsZCBUU1MgRVNOOjg5MDAtMDVFMC1EOTQ3MSUwIwYD
VQQDExxNaWNyb3NvZnQgVGltZS1TdGFtcCBTZXJ2aWNloiMKAQEwBwYFKw4DAhoDFQC7ycXVZx3b
sDpJkr7VucgpksozuKCBgzCBgKR+MHwxCzAJBgNVBAYTAlVTMRMwEQYDVQQIEwpXYXNoaW5ndG9u
MRAwDgYDVQQHEwdSZWRtb25kMR4wHAYDVQQKExVNaWNyb3NvZnQgQ29ycG9yYXRpb24xJjAkBgNV
BAMTHU1pY3Jvc29mdCBUaW1lLVN0YW1wIFBDQSAyMDEwMA0GCSqGSIb3DQEBCwUAAgUA7gs/ZDAi
GA8yMDI2MDcyMjEzMDg1MloYDzIwMjYwNzIzMTMwODUyWjB3MD0GCisGAQQBhFkKBAExLzAtMAoC
BQDuCz9kAgEAMAoCAQACAgdFAgH/MAcCAQACAhK1MAoCBQDuDJDkAgEAMDYGCisGAQQBhFkKBAIx
KDAmMAwGCisGAQQBhFkKAwKgCjAIAgEAAgMHoSChCjAIAgEAAgMBhqAwDQYJKoZIhvcNAQELBQAD
ggEBAC+x8qJsQEcDzcnQi3tHPw2WDzoeYNTONEqptAGujsEHch50a1MDqhBXNGDCXA4ZOkLxH0Lh
yGgKATlR7krrytEZN1vkb4U4cD2eaBj0CnBg8y9WfVl6wjFJk+NW6zUQumZAX8U0qhCXh39AKSYi
n6t85dexIhX0etUpfnEjcmjbJivpH6ZR1hYcJBYyWAyp5qcj66m/DvdU6RscgsBk/4V4rVRc2kA2
5qJmMqUESXj5qBPdUtfYU3nTU84fU5GRygcBaly7vGpfHvATD4I8Ny00KHd8Qz5phX/nQ20wzCWr
dM7V0R57/tsK2++SjFUvJBKlxxVf7/q9BvCAczA1pAgxggQNMIIECQIBATCBkzB8MQswCQYDVQQG
EwJVUzETMBEGA1UECBMKV2FzaGluZ3RvbjEQMA4GA1UEBxMHUmVkbW9uZDEeMBwGA1UEChMVTWlj
cm9zb2Z0IENvcnBvcmF0aW9uMSYwJAYDVQQDEx1NaWNyb3NvZnQgVGltZS1TdGFtcCBQQ0EgMjAx
MAITMwAAAiJB0vaq/8i1/wABAAACIjANBglghkgBZQMEAgEFAKCCAUowGgYJKoZIhvcNAQkDMQ0G
CyqGSIb3DQEJEAEEMC8GCSqGSIb3DQEJBDEiBCD9KJLPPsfi24ZfqlEp6NYBcLWm8WtulwaUU5I8
4+FYpzCB+gYLKoZIhvcNAQkQAi8xgeowgecwgeQwgb0EIAVgXQEKBOfGgjNskmDOmbcEIOnHGNwA
+QcRufDR5AkTMIGYMIGApH4wfDELMAkGA1UEBhMCVVMxEzARBgNVBAgTCldhc2hpbmd0b24xEDAO
BgNVBAcTB1JlZG1vbmQxHjAcBgNVBAoTFU1pY3Jvc29mdCBDb3Jwb3JhdGlvbjEmMCQGA1UEAxMd
TWljcm9zb2Z0IFRpbWUtU3RhbXAgUENBIDIwMTACEzMAAAIiQdL2qv/Itf8AAQAAAiIwIgQge3sk
NRFmDMresNSjaptT90ZBkwOubinxRFXsaS8x0cswDQYJKoZIhvcNAQELBQAEggIADXY5X6fUr2mK
P5iVw2BK3rqUPHu1SEImt7ctDtPxFV62wLMdW50rOfggxOKGsHL/eB3G9dzls1JRs+z1coy3GpAC
E2t5lEcIe8ud7WjttCvsEmfCxbeloEr6fjDSVk0PRjxUrvEmoRBNJPiRzKodnn0aBVVENnGQQ4Gy
IjHwAhnJIFQQPpJLQxJ2Td0p9sRQK4EUR72N9nODLKyyeY8a91OXw2i4BcnmIkQDFQUAZ9M6l+Y/
VYeUDYm8uNFTXYHpFf7BKdQTveUnGhPif6BqV32/pTV8j0ZiTjmRDlVM25EJKoYbeGpbo+JQXgkP
Em/FcG2lYt+LUDMIwGmbNRYN11i5o6gWmzgZ0n4MiOFgsl0dVN6SxUtFU0WoMAVgFu9eY0efbT1y
rVrF+GIiBu8B1EJ6UixTTQ2fd4mK4///Gag9W+p3iB9V4go9ZETZmKYFvNVTq9TQgZHWtSAj0BxZ
7CcurKkHVGxmFC49UuD9crVYkr4UiQercynH96fnMwEcTfqiHlT1tICu6RVTTp+pIiAX+LG4iLkd
xfFwMxbjVwjbeah3RsLAjjtDvUH6qzg3igdoHpvMZ54FGPef49dAPiTlKb6Up0Ap2yrElWzkien/
Wxoob7v3HYF0u5vOLNr4vYzLzpIu4wCNqT5chV+1g7B73KbFzpNqUxMjAln5xSo=
VIOCAT_EOF
    if [ "$(sha256sum < "$EXTRAS_DIR/virtio/viostor.sys" | cut -d' ' -f1)" = "8820cc432207d7a8edb6f6097c6af0e42729671b973cd196d37c3d8a791d1749" ]; then
      cat > "$EXTRAS_DIR/virtio-system.reg" <<'VIOREG_EOF'
Windows Registry Editor Version 5.00

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\viostor]
"Type"=dword:00000001
"Start"=dword:00000000
"ErrorControl"=dword:00000001
"ImagePath"=hex(2):73,00,79,00,73,00,74,00,65,00,6d,00,33,00,32,00,5c,00,44,00,52,00,49,00,56,00,45,00,52,00,53,00,5c,00,76,00,69,00,6f,00,73,00,74,00,6f,00,72,00,2e,00,73,00,79,00,73,00,00,00
"Group"=hex(1):53,00,43,00,53,00,49,00,20,00,6d,00,69,00,6e,00,69,00,70,00,6f,00,72,00,74,00,00,00
"DisplayName"="viostor"

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\viostor\Parameters]
"BusType"=dword:00000001
"DmaRemappingCompatible"=dword:00000000

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\viostor\Parameters\PnpInterface]
"5"=dword:00000001

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Control\CriticalDeviceDatabase\pci#ven_1af4&dev_1001&subsys_00021af4]
"Service"="viostor"
"ClassGUID"="{4D36E97B-E325-11CE-BFC1-08002BE10318}"

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Control\CriticalDeviceDatabase\pci#ven_1af4&dev_1001]
"Service"="viostor"
"ClassGUID"="{4D36E97B-E325-11CE-BFC1-08002BE10318}"

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Control\CriticalDeviceDatabase\pci#ven_1af4&dev_1042&subsys_11001af4]
"Service"="viostor"
"ClassGUID"="{4D36E97B-E325-11CE-BFC1-08002BE10318}"

[HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Control\CriticalDeviceDatabase\pci#ven_1af4&dev_1042]
"Service"="viostor"
"ClassGUID"="{4D36E97B-E325-11CE-BFC1-08002BE10318}"
VIOREG_EOF
      sed 's/\r*$/\r/' "$EXTRAS_DIR/virtio-system.reg" > "$EXTRAS_DIR/virtio-system-win.reg"
    else
      echo ">> AVISO: sha256 do viostor.sys embutido nao confere; injecao offline do virtio pulada."
      rm -rf "$EXTRAS_DIR/virtio"
    fi
  fi

  # Windows espera CRLF em .bat/.cmd/.ps1 (idempotente: colapsa \r* p/ um \r só).
  sed -i 's/\r*$/\r/' "$EXTRAS_DIR"/*.bat "$EXTRAS_DIR"/*.cmd "$EXTRAS_DIR"/*.ps1
  echo ">> extras embutidos gerados (CRLF): $(ls "$EXTRAS_DIR" | paste -sd' ' -)"
}

# Baixa os instaladores offline p/ $PAYLOAD_DIR (cache compartilhado por nome de
# arquivo). Chrome = MSI enterprise. winget = bundle + license + deps (VCLibs /
# UI.Xaml / WindowsAppRuntime) extraídas do DesktopAppInstaller_Dependencies.zip da
# release oficial. Falhas são NÃO-fatais: apenas pula o app que não baixou.
fetch_payloads() {
  [ "$CHROME" = "1" ] || [ "$WINGET" = "1" ] || [ "$VIRTIO" = "1" ] || { echo ">> Chrome, winget e virtio desativados; sem payloads."; return 0; }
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

  if [ "$VIRTIO" = "1" ]; then
    _dl_cached "$VIRTIO_URL" "virtio-win-gt-x64.msi" "$PAYLOAD_DIR/virtio-win-gt-x64.msi" \
      || { echo ">> AVISO: falha ao baixar o virtio-win; seguindo SEM ele."; rm -f "$PAYLOAD_DIR/virtio-win-gt-x64.msi"; }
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
    [ -f "$__EX/virtio/viostor.sys" ] && echo "add \"$__EX/virtio/viostor.sys\" /Windows/System32/drivers/viostor.sys"
    [ -f "$__EX/virtio/viostor.sys" ] && echo "add \"$__EX/virtio/viostor.sys\" /Windows/Setup/Files/virtio/viostor.sys"
    [ -f "$__EX/virtio-system-win.reg" ] && echo "add \"$__EX/virtio-system-win.reg\" /Windows/Setup/Files/virtio-system.reg"
    [ -f "$__EX/virtio/viostor.cat" ] && echo "add \"$__EX/virtio/viostor.cat\" /Windows/System32/CatRoot/{F750E6C3-38EE-11D1-85E5-00C04FC295EE}/viostor.cat"
    [ -f "$__PL/virtio-win-gt-x64.msi" ] && echo "add \"$__PL/virtio-win-gt-x64.msi\" /Windows/Setup/Files/virtio-win-gt-x64.msi"
    # install_virtio/check_virtio em System32 (no PATH): o SetupComplete chama; da p/ rodar a mao (Shift+F10)
    [ -f "$__EX/install_virtio.cmd" ] && echo "add \"$__EX/install_virtio.cmd\" /Windows/System32/install_virtio.cmd"
    [ -f "$__EX/check_virtio.cmd" ] && echo "add \"$__EX/check_virtio.cmd\" /Windows/System32/check_virtio.cmd"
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
      echo "  [extra] SetupComplete.cmd (WinRE) + Chrome/winget/virtio -> install.$type (índice $__i)"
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
       && { if [ -f "$__EX/virtio-system.reg" ]; then
              if hivexregedit --merge --prefix 'HKEY_LOCAL_MACHINE\SYSTEM' "$__hd/SYSTEM" "$__EX/virtio-system.reg" 2>"$__hd/vio.err" >/dev/null; then
                echo "  [extra] viostor (boot-start + CriticalDeviceDatabase) gravado offline no SYSTEM (índice $__i)"
              else
                echo "  [extra] AVISO: falhou gravar o viostor no SYSTEM (índice $__i); segue sem ele (fica o MSI no 1o boot)"
                echo "  [extra] hivexregedit: $(head -c 600 "$__hd/vio.err")"
              fi
            fi; } \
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