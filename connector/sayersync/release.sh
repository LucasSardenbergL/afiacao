#!/usr/bin/env bash
# release.sh — cross-compila o sayersync para Windows, calcula o sha256 e gera o manifest.json de
# auto-update. Saída em ./dist. NÃO faz upload.
#
# Caminho normal de publicação: GitHub Actions `sayersync-release` (workflow_dispatch na main, com
# aprovação do founder no Environment `sayersync-release`), que roda ESTE script e depois
# publicar.sh. Runbook: docs/runbooks/sayersync-release.md. A aba "Releases do conector" do app
# (Tintométrico → Integração) segue como caminho manual de exceção.
#
# Uso:  ./release.sh              usa a versão do arquivo VERSION (o que o CI faz)
#       ./release.sh 0.3.1        versão explícita (tem de bater com VERSION, se ele existir)
# Env:  BUCKET_BASE_URL   base pública do bucket (default: prod Colacor)
#       SAYERSYNC_DIST    diretório de saída (default: dist)
#       SAYERSYNC_GOOS    alvo (default: windows). O CI compila um linux com o MESMO script e roda
#                         `version` para provar que o -X main.Version pegou (smoke da versão embutida).
#
# Build reproduzível: -trimpath (sem caminho da máquina no binário) e -buildvcs=false (sem hash/sujeira
# do git embutidos), CGO off, stripped. Com o MESMO toolchain Go, o mesmo commit dá o mesmo sha256 —
# o CI fixa o patch do Go (ver o workflow); um build local com outro patch dá outro sha, e é por isso
# que o binário publicado é o artefato do CI, não um build de laptop.
#
# Gera (para publicar em releases/sayersync/ no Supabase Storage, NESTA ORDEM):
#   - sayersync-<versao>.exe   binário IMUTÁVEL e versionado (a policy do bucket impede sobrescrever)
#   - manifest.json            ponteiro MUTÁVEL: {version, sha256, url}
set -euo pipefail

cd "$(dirname "$0")" || exit 1

ARQ_VERSAO="VERSION"
VERSAO_ARQ=""
if [[ -f "$ARQ_VERSAO" ]]; then
  VERSAO_ARQ="$(tr -d '[:space:]' < "$ARQ_VERSAO")"
fi
VERSION="${1:-$VERSAO_ARQ}"
BUCKET_BASE_URL="${BUCKET_BASE_URL:-https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync}"

if [[ -z "$VERSION" ]]; then
  echo "uso: $0 [versao-semver]   (sem argumento, lê $ARQ_VERSAO)" >&2
  exit 1
fi
# Semver estrito X.Y.Z sem zero à esquerda — o MESMO contrato do update.go (semverEstrito), da aba
# (src/lib/tint/release-sayersync.ts) e da policy do bucket (db/2026-12-04-releases-escrita-estreita.sql).
if [[ ! "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "ERRO: versao '$VERSION' nao e semver X.Y.Z estrito (ex.: 0.3.1)" >&2
  exit 1
fi
if [[ -n "$VERSAO_ARQ" && "$VERSION" != "$VERSAO_ARQ" ]]; then
  echo "ERRO: versao '$VERSION' difere do $ARQ_VERSAO ('$VERSAO_ARQ') — mude o arquivo por PR" >&2
  exit 1
fi

# Fase 3: um binário com a lista de chaves confiáveis vazia ou quebrada recusaria TODO update — e só
# se descobriria na loja. Confere antes de compilar (no CI o `go test ./...` também cobre).
echo "-> conferindo as chaves públicas embutidas (assinatura/chaves.go)"
go test -count=1 -run '^TestChavesProducao_validas$' . >/dev/null \
  || { echo "ERRO: chaves de assinatura embutidas inválidas — rode: go test -run TestChavesProducao_validas ." >&2; exit 1; }

DIST="${SAYERSYNC_DIST:-dist}"
ALVO_GOOS="${SAYERSYNC_GOOS:-windows}"
EXE="sayersync-${VERSION}.exe"
mkdir -p "$DIST"

echo "-> cross-compile ${ALVO_GOOS}/amd64 (CGO off, stripped, trimpath) v${VERSION} com $(go version)"
CGO_ENABLED=0 GOOS="$ALVO_GOOS" GOARCH=amd64 \
  go build -trimpath -buildvcs=false -ldflags "-s -w -X main.Version=${VERSION}" \
  -o "${DIST}/${EXE}" .

# sha256 portavel: sha256sum no Linux, shasum no macOS.
if command -v sha256sum >/dev/null 2>&1; then
  SHA="$(sha256sum "${DIST}/${EXE}" | cut -d' ' -f1)"
else
  SHA="$(shasum -a 256 "${DIST}/${EXE}" | cut -d' ' -f1)"
fi

URL="${BUCKET_BASE_URL}/${EXE}"
cat > "${DIST}/manifest.json" <<EOF
{
  "version": "${VERSION}",
  "sha256": "${SHA}",
  "url": "${URL}"
}
EOF

BYTES="$(wc -c < "${DIST}/${EXE}" | tr -d ' ')"
echo "OK ${DIST}/${EXE}  (${BYTES} bytes)"
echo "OK ${DIST}/manifest.json"
echo
echo "sha256: ${SHA}"
echo
echo "Publicar: workflow 'sayersync-release' (docs/runbooks/sayersync-release.md). Manual, só em"
echo "exceção: assine o manifest com a chave de RECUPERAÇÃO (go run ./cmd/assinar-manifest assinar"
echo "--chave-arquivo <arquivo> dist/manifest.json) e suba pela aba do app, que exige manifest assinado."
