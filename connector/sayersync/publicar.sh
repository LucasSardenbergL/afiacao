#!/usr/bin/env bash
# publicar.sh — confere (dry-run) ou publica a release do sayersync no bucket `releases`.
#
# Roda no workflow .github/workflows/sayersync-release.yml (runbook: docs/runbooks/sayersync-release.md):
#   ./publicar.sh conferir <dist>   só LEITURA pública: decide o que a publicação faria (o dry-run)
#   ./publicar.sh publicar <dist>   login do robô → .exe (sem sobrescrever) → confere o servido →
#                                   manifest → relê. Precisa das envs do robô (abaixo).
#
# <dist> é a saída do release.sh (sayersync-<versao>.exe + manifest.json). O manifest que vai pro ar
# é MONTADO AQUI a partir da versão validada e do sha calculado do .exe; do dist só vem a `sig`.
# Em `publicar`, o manifest do dist tem de chegar JÁ ASSINADO (fase 3) pelo passo "Assinar" do
# workflow — o único que vê a chave. Este script NUNCA vê a chave: só confere a assinatura contra os
# campos canônicos, antes de qualquer upload.
#
# Envs:
#   SAYERSYNC_SUPABASE_URL    default https://fzvklzpomgnyikkfkzai.supabase.co (testes apontam p/ um mock)
#   SAYERSYNC_SUPABASE_ANON   anon key (pública — é a do app). Só `publicar`.
#   SAYERSYNC_ROBO_EMAIL      e-mail do usuário-robô publicador. Só `publicar`.
#   SAYERSYNC_ROBO_SENHA      senha do robô (secret do Environment). Só `publicar`. NUNCA é impressa.
#   SAYERSYNC_ASSINADOR       caminho do binário assinar-manifest (fase 3; o CI o compila no build).
#                             Obrigatório nos dois modos; aqui só o subcomando `verificar` é usado.
#
# Decisão (a mesma nos dois modos), contra o manifest SERVIDO agora:
#   servido == o que vamos publicar        → JA_PUBLICADO (sucesso idempotente, nada a fazer) — só
#                                            com a ASSINATURA do servido conferindo E o .exe servido
#                                            com o sha certo; sem assinatura (manifest de antes da
#                                            fase 3), RETOMA e regrava o manifest assinado
#   servido com a MESMA versão e outro sha → ERRO (versão já usada — suba o VERSION)
#   versão <= servida                      → ERRO (o conector recusa downgrade; nunca publicar)
#   versão não é o PRÓXIMO passo           → ERRO (só X.Y.Z+1, X.Y+1.0 ou X+1.0.0 — trava digitação
#                                            como 3.0.0 no lugar de 0.3.0, que travaria a linha)
#   .exe já no bucket com o mesmo sha      → RETOMA (publicação anterior caiu entre os 2 uploads)
#   .exe já no bucket com outro sha        → ERRO
# Saída: linhas ESTADO=<...>; exit 0 só com a decisão tomada e (em publicar) conferida por fora.
set -euo pipefail

MODO="${1:-}"
DIST="${2:-}"
SUPA_URL="${SAYERSYNC_SUPABASE_URL:-https://fzvklzpomgnyikkfkzai.supabase.co}"
PASTA="sayersync"
PUB="${SUPA_URL}/storage/v1/object/public/releases/${PASTA}"
SEMVER_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

die() { echo "ERRO: $*" >&2; exit 1; }
info() { echo "$*"; [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && echo "- $*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

[[ "$MODO" == "conferir" || "$MODO" == "publicar" ]] || die "uso: $0 conferir|publicar <dist>"
[[ -n "$DIST" && -d "$DIST" ]] || die "diretório dist ausente: '$DIST'"
command -v python3 >/dev/null || die "python3 ausente"
command -v curl >/dev/null || die "curl ausente"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

sha_de() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# json_campo <arquivo> <campo> — lê um campo string de um JSON (python -I: não importa nada do cwd).
json_campo() {
  python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2]); print(v if isinstance(v,str) else "")' "$1" "$2"
}

# semver_cmp a b → imprime -1/0/1. Só chamar com versões já validadas pelo SEMVER_RE.
semver_cmp() {
  python3 -I -c '
import sys
a=[int(x) for x in sys.argv[1].split(".")]; b=[int(x) for x in sys.argv[2].split(".")]
print((a>b)-(a<b))' "$1" "$2"
}

# proximo_passo servida nova → 0 se nova ∈ {X.Y.Z+1, X.Y+1.0, X+1.0.0}.
proximo_passo() {
  python3 -I -c '
import sys
x,y,z=[int(v) for v in sys.argv[1].split(".")]
ok={(x,y,z+1),(x,y+1,0),(x+1,0,0)}
sys.exit(0 if tuple(int(v) for v in sys.argv[2].split(".")) in ok else 1)' "$1" "$2"
}

# baixar <url> <destino> → imprime o HTTP code. Objeto ausente no Storage = HTTP 400 com
# {"statusCode":"404"} (medido); vira "404" aqui. Qualquer outro não-200 é falha de LEITURA (fail-closed).
baixar() {
  local url="$1" dest="$2" code
  code="$(curl -sS -L --proto '=https,http' --max-time 120 -o "$dest" -w '%{http_code}' "$url")" || { echo "000"; return 0; }
  if [[ "$code" == "400" || "$code" == "404" ]] && grep -q '"statusCode":"404"\|"code":"NoSuchKey"\|not_found' "$dest" 2>/dev/null; then
    echo "404"; return 0
  fi
  echo "$code"
}

ASSINADOR="${SAYERSYNC_ASSINADOR:-}"
[[ -n "$ASSINADOR" && -x "$ASSINADOR" ]] || die "SAYERSYNC_ASSINADOR ausente ou não executável (o assinar-manifest do build)"

# ─── 1. o que vamos publicar (do dist, validado) ───
[[ -f "$DIST/manifest.json" ]] || die "$DIST/manifest.json ausente"
VERSAO="$(json_campo "$DIST/manifest.json" version)"
[[ "$VERSAO" =~ $SEMVER_RE ]] || die "versão do dist '$VERSAO' fora do semver estrito"
EXE_NOME="sayersync-${VERSAO}.exe"
EXE="$DIST/$EXE_NOME"
[[ -f "$EXE" ]] || die "$EXE ausente"
SHA="$(sha_de "$EXE")"
URL="${PUB}/${EXE_NOME}"
[[ "$(json_campo "$DIST/manifest.json" sha256)" == "$SHA" ]] || die "sha do manifest do dist não bate com o .exe"
SIG=""
if [[ "$MODO" == "publicar" ]]; then
  SIG="$(json_campo "$DIST/manifest.json" sig)"
  [[ -n "$SIG" ]] || die "manifest do dist sem assinatura (o passo 'Assinar' do workflow não rodou) — nada foi gravado"
fi
python3 -I -c '
import json,sys
m={"version":sys.argv[1],"sha256":sys.argv[2],"url":sys.argv[3]}
if sys.argv[4]: m["sig"]=sys.argv[4]
json.dump(m, open(sys.argv[5],"w"), indent=2)' "$VERSAO" "$SHA" "$URL" "$SIG" "$TMP/manifest.json"
# A sig do dist tem de valer para os campos CANÔNICOS (versão validada, sha recalculado, url montada
# aqui) — conferido ANTES de qualquer leitura/escrita no bucket.
if [[ "$MODO" == "publicar" ]]; then
  "$ASSINADOR" verificar "$TMP/manifest.json" >/dev/null 2>&1 \
    || die "a assinatura do manifest do dist não confere com versão/sha/url canônicos — nada foi gravado"
  info "assinatura do manifest conferida (Ed25519)"
fi
BYTES="$(wc -c < "$EXE" | tr -d ' ')"
info "candidata: versão ${VERSAO} · sha256 ${SHA} · ${BYTES} bytes"

# ─── 2. decisão contra o que está servido (preenche ESTADO) ───
decidir() {
  local code sv ss su ec manifest_ok=""
  code="$(baixar "${PUB}/manifest.json?nocache=$(date +%s)$$" "$TMP/servido.json")"
  case "$code" in
    200)
      sv="$(json_campo "$TMP/servido.json" version)"; ss="$(json_campo "$TMP/servido.json" sha256)"; su="$(json_campo "$TMP/servido.json" url)"
      # Texto do bucket só é impresso DEPOIS de validado (vai para log e summary do Actions).
      [[ "$sv" =~ $SEMVER_RE ]] || die "manifest servido com versão inválida — conferir à mão"
      [[ "$ss" =~ ^[0-9a-f]{64}$ ]] || die "manifest servido com sha256 inválido — conferir à mão"
      info "servido: versão ${sv} · sha256 ${ss}"
      if [[ "$sv" == "$VERSAO" ]]; then
        [[ "$ss" == "$SHA" && "$su" == "$URL" ]] || die "versão ${VERSAO} já publicada com OUTRO conteúdo — suba o VERSION"
        if "$ASSINADOR" verificar "$TMP/servido.json" >/dev/null 2>&1; then
          manifest_ok=1
        else
          info "servido: ${VERSAO} sem assinatura válida — o manifest será regravado assinado"
        fi
      else
        [[ "$(semver_cmp "$VERSAO" "$sv")" == "1" ]] || die "VERSION ${VERSAO} não é maior que a servida ${sv} (o conector recusa downgrade)"
        proximo_passo "$sv" "$VERSAO" || die "VERSION ${VERSAO} não é o próximo passo de ${sv} (só patch+1, minor+1 ou major+1)"
      fi
      ;;
    404) info "servido: nenhum manifest (primeira publicação)" ;;
    *) die "não consegui ler o manifest servido (HTTP ${code}) — sem leitura, sem decisão" ;;
  esac

  ec="$(baixar "$URL" "$TMP/exe-servido")"
  case "$ec" in
    404)
      [[ -n "$manifest_ok" ]] && info "servido: manifest ${VERSAO} assinado, mas o .exe sumiu do bucket — republica o .exe"
      ESTADO=PUBLICAR
      ;;
    200)
      [[ "$(sha_de "$TMP/exe-servido")" == "$SHA" ]] || die "${EXE_NOME} já existe no bucket com OUTRO sha — não sobrescrevo (suba o VERSION)"
      # JA_PUBLICADO exige as DUAS pontas: manifest assinado E o .exe servido com o sha dele.
      if [[ -n "$manifest_ok" ]]; then ESTADO=JA_PUBLICADO; else ESTADO=RETOMAR; fi
      ;;
    *) die "não consegui conferir ${EXE_NOME} no bucket (HTTP ${ec})" ;;
  esac
}

# Chamada direta (sem $(...)): die aborta o script e o info chega ao log/summary.
ESTADO=""
decidir
[[ -n "$ESTADO" ]] || die "decisão vazia"
info "decisão: ${ESTADO}"

if [[ "$MODO" == "conferir" || "$ESTADO" == "JA_PUBLICADO" ]]; then
  echo "ESTADO=${ESTADO}"
  exit 0
fi

# ─── 3. publicar ───
: "${SAYERSYNC_SUPABASE_ANON:?SAYERSYNC_SUPABASE_ANON ausente}"
: "${SAYERSYNC_ROBO_EMAIL:?SAYERSYNC_ROBO_EMAIL ausente}"
: "${SAYERSYNC_ROBO_SENHA:?SAYERSYNC_ROBO_SENHA ausente}"

# Corpo do login montado pelo python a partir das ENVS: a senha não passa por argv (visível em ps).
python3 -I -c 'import json,os; print(json.dumps({"email":os.environ["SAYERSYNC_ROBO_EMAIL"],"password":os.environ["SAYERSYNC_ROBO_SENHA"]}))' > "$TMP/login.json"
LCODE="$(curl -sS --max-time 30 -o "$TMP/token.json" -w '%{http_code}' \
  -X POST "${SUPA_URL}/auth/v1/token?grant_type=password" \
  -H "apikey: ${SAYERSYNC_SUPABASE_ANON}" -H "content-type: application/json" \
  --data-binary "@$TMP/login.json")" || LCODE="000"
rm -f "$TMP/login.json"
[[ "$LCODE" == "200" ]] || die "login do robô falhou (HTTP ${LCODE}) — corpo não exibido de propósito"
TOKEN="$(json_campo "$TMP/token.json" access_token)"
rm -f "$TMP/token.json"
[[ -n "$TOKEN" ]] || die "login sem access_token"
[[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::add-mask::${TOKEN}"

# subir <nome> <arquivo> <content-type> <x-upsert> <cache-seg> → HTTP code (corpo em $TMP/up.json)
subir() {
  curl -sS --max-time 300 -o "$TMP/up.json" -w '%{http_code}' \
    -X POST "${SUPA_URL}/storage/v1/object/releases/${PASTA}/$1" \
    -H "Authorization: Bearer ${TOKEN}" -H "apikey: ${SAYERSYNC_SUPABASE_ANON}" \
    -H "content-type: $3" -H "x-upsert: $4" -H "cache-control: max-age=$5" \
    --data-binary "@$2" || echo "000"
}

if [[ "$ESTADO" == "PUBLICAR" ]]; then
  UCODE="$(subir "$EXE_NOME" "$EXE" application/octet-stream false 3600)"
  if [[ "$UCODE" != "200" ]]; then
    # Duplicado (corrida ou retomada não vista): só segue se o que está lá é o MESMO binário.
    [[ "$(baixar "$URL" "$TMP/exe-servido")" == "200" && "$(sha_de "$TMP/exe-servido")" == "$SHA" ]] \
      || die "upload do .exe falhou (HTTP ${UCODE}): $(head -c 300 "$TMP/up.json")"
    info "upload do .exe: HTTP ${UCODE}, mas o binário idêntico já está no bucket — segue"
  fi
fi

# O .exe servido publicamente tem de ser ESTE, antes de apontar a loja para ele.
ok=""
for _ in 1 2 3 4 5 6; do
  if [[ "$(baixar "$URL" "$TMP/exe-servido")" == "200" && "$(sha_de "$TMP/exe-servido")" == "$SHA" ]]; then ok=1; break; fi
  sleep "${SAYERSYNC_ESPERA_SEG:-10}"
done
[[ -n "$ok" ]] || die "o .exe servido em ${URL} não bate com o sha ${SHA} — manifest NÃO foi gravado"
info "exe servido conferido (sha256 ${SHA})"

MCODE="$(subir manifest.json "$TMP/manifest.json" application/json true 60)"
[[ "$MCODE" == "200" ]] || die "upload do manifest falhou (HTTP ${MCODE}): $(head -c 300 "$TMP/up.json")"

# Releitura pela rota PÚBLICA (a que o conector usa). Ainda mostrando o manifest ANTERIOR = aviso, não
# falha: o .exe já está conferido e o manifest foi aceito (HTTP 200). Mas a versão NOVA com outro
# conteúdo/assinatura não é "propagação": alguém gravou por cima — ERRO, conferir à mão.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  if [[ "$(baixar "${PUB}/manifest.json?nocache=$(date +%s)$$" "$TMP/relido.json")" == "200" ]] \
     && [[ "$(json_campo "$TMP/relido.json" version)" == "$VERSAO" ]]; then
    rs="$(json_campo "$TMP/relido.json" sha256)"; ru="$(json_campo "$TMP/relido.json" url)"
    rg="$(json_campo "$TMP/relido.json" sig)"
    if [[ "$rs" == "$SHA" && "$ru" == "$URL" && "$rg" == "$SIG" ]] \
       && "$ASSINADOR" verificar "$TMP/relido.json" >/dev/null 2>&1; then
      info "manifest servido = ${VERSAO}, assinatura conferida (rota pública)"
      echo "ESTADO=PUBLICADO"
      exit 0
    fi
    # Única "mesma versão" tolerada: o manifest de antes da fase 3 (mesmo conteúdo, sem sig) em cache.
    [[ "$rs" == "$SHA" && "$ru" == "$URL" && -z "$rg" ]] \
      || die "o manifest servido em ${VERSAO} DIVERGE do gravado (sha/url/assinatura) — conferir à mão"
  fi
  sleep "${SAYERSYNC_ESPERA_SEG:-10}"
done
info "AVISO: manifest gravado (HTTP 200) mas a rota pública ainda não mostra ${VERSAO} — reconfira em alguns minutos"
echo "ESTADO=GRAVADO_PROPAGACAO_PENDENTE"
