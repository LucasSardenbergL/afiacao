#!/usr/bin/env bash
# shellcheck disable=SC2016  # as sabotagens são regex do perl: $ é do perl, não do shell
# publicar_test.sh — prova o publicar.sh contra um Storage SIMULADO (python, porta efêmera), sem tocar
# a produção. O mock imita o que importa do Supabase: login por senha, upload com x-upsert, objeto
# ausente = HTTP 400 {"statusCode":"404"}, e a policy estreita (INSERT só manifest/exe X.Y.Z, upsert
# só no manifest — db/2026-12-04-releases-escrita-estreita.sql).
#
# Cenários: publica · idempotente · retoma · exe divergente · downgrade · salto · mesma versão com outro
# sha · senha errada · manifest ilegível (fail-closed) · conferir não escreve · token nunca no log ·
# fase 3: dist sem sig / sig inválida / sig de outra url (nada sobe) · sha servido com injeção (não
# imprime) · JA_PUBLICADO exige o .exe · releitura divergente (erro) × defasada (pendente).
# FALSIFICA na mesma invocação: controle verde, depois cada sabotagem do publicar.sh tem de dar vermelho.
#
# Rode: bash connector/sayersync/publicar_test.sh > /tmp/t.log 2>&1; echo $?
set -euo pipefail
export LC_ALL=C LANG=C

AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORIGINAL="$AQUI/publicar.sh"
TMP="$(mktemp -d)"
MOCK_PID=""
cleanup() { [[ -n "$MOCK_PID" ]] && kill "$MOCK_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

SENHA="senha-de-teste-NAO-real"
TOKEN="TOKEN-SECRETO-$RANDOM$RANDOM"
CHAVE="CHAVE-ASSINATURA-$RANDOM$RANDOM"

# Assinador SIMULADO: quem ASSINA é o passo "Assinar" do workflow (aqui, o dist() do teste); o
# publicar.sh só CONFERE (dist antes de subir, servido, relido) e nunca recebe a chave. A criptografia
# Ed25519 de verdade é provada nos testes Go (assinatura/, cmd/).
# "sig" = marcador derivado dos 3 campos e da chave — trocar qualquer campo invalida.
cat > "$TMP/assinador" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
cmd="$1"; f="$2"
python3 -I - "$cmd" "$f" "${SAYERSYNC_ASSINATURA_CHAVE:-}" "$CHAVE_ESPERADA" <<'PY2'
import json, sys, hashlib
cmd, f, chave, esperada = sys.argv[1:5]
m = json.load(open(f))
def sig(m): return hashlib.sha256((esperada + "|" + m["version"] + "|" + m["sha256"] + "|" + m["url"]).encode()).hexdigest()
if cmd == "assinar":
    if chave != esperada: print("chave não confiável", file=sys.stderr); sys.exit(1)
    m["sig"] = sig(m); json.dump(m, open(f, "w"), indent=2); print("ASSINADO", m["version"])
elif cmd == "verificar":
    sys.exit(0 if m.get("sig") == sig(m) else 1)
else:
    sys.exit(2)
PY2
SH
chmod +x "$TMP/assinador"

cat > "$TMP/mock.py" <<'PY'
import http.server, json, os, re, sys, urllib.parse
STATE = sys.argv[1]; TOKEN = sys.argv[2]; SENHA = sys.argv[3]
PREF_PUB = "/storage/v1/object/public/releases/sayersync/"
PREF_UP = "/storage/v1/object/releases/sayersync/"
EXE_RE = re.compile(r"^sayersync-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.exe$")
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, body, ctype="application/json"):
        b = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code); self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if not path.startswith(PREF_PUB): return self._send(400, {"statusCode": "400"})
        nome = path[len(PREF_PUB):]
        if nome == "manifest.json" and os.path.exists(os.path.join(STATE, "QUEBRA_MANIFEST")):
            return self._send(500, {"statusCode": "500"})
        f = os.path.join(STATE, nome)
        corrida = os.path.join(STATE, "CORRIDA")
        if nome != "manifest.json" and os.path.exists(corrida):
            os.remove(corrida)  # 1ª leitura do exe: "ausente"; ele "aparece" antes do upload
            return self._send(400, {"statusCode": "404", "error": "not_found", "code": "NoSuchKey"})
        if "/" in nome or not os.path.isfile(f):
            return self._send(400, {"statusCode": "404", "error": "not_found", "code": "NoSuchKey"})
        self._send(200, open(f, "rb").read(), "application/octet-stream")
    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        n = int(self.headers.get("content-length", "0")); corpo = self.rfile.read(n)
        if u.path == "/auth/v1/token":
            d = json.loads(corpo or b"{}")
            if self.headers.get("apikey") == "anon-teste" and d.get("email") == "robo@teste" and d.get("password") == SENHA:
                return self._send(200, {"access_token": TOKEN, "refresh_token": "R-" + TOKEN})
            return self._send(400, {"error": "invalid_grant", "eco": TOKEN})  # eco: o script não pode imprimir corpo
        if not u.path.startswith(PREF_UP): return self._send(404, {})
        if self.headers.get("authorization") != "Bearer " + TOKEN: return self._send(403, {"statusCode": "403"})
        nome = u.path[len(PREF_UP):]
        upsert = self.headers.get("x-upsert") == "true"
        if nome != "manifest.json" and not EXE_RE.match(nome):
            return self._send(403, {"statusCode": "403", "error": "policy INSERT"})
        f = os.path.join(STATE, nome)
        forcada = os.path.join(STATE, "RELEITURA_FORCADA")
        if nome == "manifest.json" and os.path.exists(forcada):
            corpo = open(forcada, "rb").read()  # simula outro escritor gravando logo depois de nós
        if os.path.exists(f):
            if not upsert: return self._send(400, {"statusCode": "409", "error": "Duplicate"})
            aberta = os.path.exists(os.path.join(STATE, "POLICY_ABERTA"))
            if nome != "manifest.json" and not aberta: return self._send(403, {"statusCode": "403", "error": "policy UPDATE"})
        open(f, "wb").write(corpo)
        self._send(200, {"Key": "releases/sayersync/" + nome})
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(STATE, "..", "porta"), "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY

mkdir -p "$TMP/state"
python3 -I "$TMP/mock.py" "$TMP/state" "$TOKEN" "$SENHA" &
MOCK_PID=$!
for _ in $(seq 50); do [[ -s "$TMP/porta" ]] && break; sleep 0.1; done
[[ -s "$TMP/porta" ]] || { echo "mock não subiu"; exit 1; }
BASE="http://127.0.0.1:$(cat "$TMP/porta")"
PUB="$BASE/storage/v1/object/public/releases/sayersync"

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# dist <dir> <versao> <conteudo> [assina] — o que o release.sh geraria + o passo "Assinar" do workflow.
#   assina: ok (default, chave confiável) · sem (dist cru, como no job build) · ruim (sig lixo) ·
#           url-outra (assinado com chave confiável, mas para OUTRA url)
dist() {
  local modo="${4:-ok}" url
  rm -rf "$1"; mkdir -p "$1"; printf '%s' "$3" > "$1/sayersync-$2.exe"
  url="$PUB/sayersync-$2.exe"; [[ "$modo" == url-outra ]] && url="$PUB/outro.exe"
  printf '{"version":"%s","sha256":"%s","url":"%s"}' "$2" "$(sha "$1/sayersync-$2.exe")" "$url" > "$1/manifest.json"
  case "$modo" in
    ok|url-outra) SAYERSYNC_ASSINATURA_CHAVE="$CHAVE" CHAVE_ESPERADA="$CHAVE" "$TMP/assinador" assinar "$1/manifest.json" >/dev/null ;;
    ruim) python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); m["sig"]="ruim"; json.dump(m,open(sys.argv[1],"w"))' "$1/manifest.json" ;;
    sem) ;;
  esac
}
# servido <versao> <conteudo> — estado do bucket: exe + manifest apontando para ele.
servido() {
  rm -rf "$TMP/state"/*; printf '%s' "$2" > "$TMP/state/sayersync-$1.exe"
  printf '{"version":"%s","sha256":"%s","url":"%s/sayersync-%s.exe"}' "$1" "$(sha "$TMP/state/sayersync-$1.exe")" "$PUB" "$1" > "$TMP/state/manifest.json"
}
roda() { # script modo dist [senha] → saída em $TMP/out, rc em $RC. SEM a chave: o publicar.sh não a usa.
  local s="$1" m="$2" d="$3" pw="${4:-$SENHA}"
  set +e
  env -u SAYERSYNC_ASSINATURA_CHAVE \
    SAYERSYNC_SUPABASE_URL="$BASE" SAYERSYNC_SUPABASE_ANON=anon-teste SAYERSYNC_ROBO_EMAIL=robo@teste \
    SAYERSYNC_ROBO_SENHA="$pw" SAYERSYNC_ESPERA_SEG=0 GITHUB_ACTIONS="" GITHUB_STEP_SUMMARY="" \
    SAYERSYNC_ASSINADOR="$TMP/assinador" CHAVE_ESPERADA="$CHAVE" \
    bash "$s" "$m" "$d" > "$TMP/out" 2>&1
  RC=$?
  set -e
  if grep -q "$TOKEN" "$TMP/out" || grep -q "$SENHA" "$TMP/out" || grep -q "$CHAVE" "$TMP/out"; then
    echo "FALHA: token/senha/chave apareceu no log"; return 1
  fi
}
manifest_assinado() { "$TMP/assinador" verificar "$TMP/state/manifest.json" 2>/dev/null; }
falha() { echo "FALHA [$1]: $2"; sed 's/^/    | /' "$TMP/out" | tail -6; return 1; }
espera_ok() {
  if [[ "$RC" == 0 ]] && grep -q "^ESTADO=$2\$" "$TMP/out"; then return 0; fi
  falha "$1" "esperava exit 0 e ESTADO=$2 (rc=$RC)"
}
espera_erro() {
  if [[ "$RC" != 0 ]] && grep -q "$2" "$TMP/out"; then return 0; fi
  falha "$1" "esperava erro contendo '$2' (rc=$RC)"
}
manifest_versao() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$TMP/state/manifest.json"; }

suite() {
  local S="$1" D="$TMP/dist"
  # 1. publica 0.3.0 → 0.3.1: exe com os bytes do dist, manifest canônico.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  roda "$S" publicar "$D" || return 1; espera_ok publica PUBLICADO || return 1
  cmp -s "$TMP/state/sayersync-0.3.1.exe" "$D/sayersync-0.3.1.exe" || falha publica "exe no bucket difere do dist" || return 1
  [[ "$(manifest_versao)" == 0.3.1 ]] || falha publica "manifest não foi para 0.3.1" || return 1
  CHAVE_ESPERADA="$CHAVE" manifest_assinado || falha publica "manifest gravado sem assinatura válida" || return 1
  # 2. de novo: idempotente.
  roda "$S" publicar "$D" || return 1; espera_ok idempotente JA_PUBLICADO || return 1
  # 3. retoma: exe idêntico já lá, manifest ainda 0.3.0.
  servido 0.3.0 "BIN-030"; cp "$D/sayersync-0.3.1.exe" "$TMP/state/"
  roda "$S" publicar "$D" || return 1; espera_ok retoma PUBLICADO || return 1
  # 4. exe divergente já lá: não sobrescreve, manifest intacto.
  servido 0.3.0 "BIN-030"; printf 'OUTRO' > "$TMP/state/sayersync-0.3.1.exe"
  roda "$S" publicar "$D" || return 1; espera_erro exe-divergente "OUTRO sha" || return 1
  [[ "$(manifest_versao)" == 0.3.0 && "$(cat "$TMP/state/sayersync-0.3.1.exe")" == OUTRO ]] || falha exe-divergente "bucket mexido" || return 1
  # 5. downgrade.
  servido 0.3.1 "BIN-031"; dist "$D" 0.3.0 "BIN-030b"
  roda "$S" publicar "$D" || return 1; espera_erro downgrade "não é maior" || return 1
  # 6. salto (3.0.0 digitado no lugar de 0.3.1).
  servido 0.3.0 "BIN-030"; dist "$D" 3.0.0 "BIN-300"
  roda "$S" publicar "$D" || return 1; espera_erro salto "próximo passo" || return 1
  [[ ! -e "$TMP/state/sayersync-3.0.0.exe" ]] || falha salto "subiu o exe do salto" || return 1
  # 7. mesma versão, outro conteúdo.
  servido 0.3.1 "BIN-031"; dist "$D" 0.3.1 "BIN-031-diferente"
  roda "$S" publicar "$D" || return 1; espera_erro mesma-versao "OUTRO conteúdo" || return 1
  # 8. senha errada: falha sem imprimir o corpo (que ecoa o token no mock).
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  roda "$S" publicar "$D" "senha-errada" || return 1; espera_erro senha-errada "login do robô falhou" || return 1
  [[ ! -e "$TMP/state/sayersync-0.3.1.exe" && "$(manifest_versao)" == 0.3.0 ]] || falha senha-errada "bucket mexido" || return 1
  # 9. manifest ilegível (HTTP 500): sem leitura, sem decisão.
  servido 0.3.0 "BIN-030"; touch "$TMP/state/QUEBRA_MANIFEST"
  roda "$S" publicar "$D" || return 1; espera_erro manifest-500 "não consegui ler o manifest" || return 1
  rm -f "$TMP/state/QUEBRA_MANIFEST"
  [[ ! -e "$TMP/state/sayersync-0.3.1.exe" ]] || falha manifest-500 "subiu exe sem decisão" || return 1
  # 10. conferir nunca escreve (mesmo com credencial válida no ambiente) e aceita o dist CRU (sem sig),
  #     que é o que o job build tem.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031" sem
  roda "$S" conferir "$D" || return 1; espera_ok conferir PUBLICAR || return 1
  [[ ! -e "$TMP/state/sayersync-0.3.1.exe" && "$(manifest_versao)" == 0.3.0 ]] || falha conferir "conferir escreveu no bucket" || return 1
  # 11. corrida com a policy do bucket ABERTA (defesa em profundidade): o exe "aparece" com outro
  #     conteúdo entre a checagem e o upload. x-upsert:false → 409 → confere o que está lá → recusa.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"; printf 'INTRUSO' > "$TMP/state/sayersync-0.3.1.exe"
  touch "$TMP/state/CORRIDA" "$TMP/state/POLICY_ABERTA"
  roda "$S" publicar "$D" || return 1; espera_erro corrida "upload do .exe falhou" || return 1
  [[ "$(cat "$TMP/state/sayersync-0.3.1.exe")" == INTRUSO && "$(manifest_versao)" == 0.3.0 ]] || falha corrida "sobrescreveu o exe ou gravou o manifest" || return 1
  rm -f "$TMP/state/POLICY_ABERTA"
  # 12. mesma versão já servida com o MESMO conteúdo mas SEM assinatura (manifest de antes da fase 3):
  #     não é JA_PUBLICADO — regrava o manifest assinado.
  servido 0.3.1 "BIN-031"; dist "$D" 0.3.1 "BIN-031"
  roda "$S" publicar "$D" || return 1; espera_ok regrava-assinado PUBLICADO || return 1
  CHAVE_ESPERADA="$CHAVE" manifest_assinado || falha regrava-assinado "manifest continuou sem assinatura" || return 1
  # 13-15. dist sem sig / sig inválida / sig válida para OUTRA url: recusa ANTES de qualquer upload.
  local caso
  for caso in "sem:sem assinatura" "ruim:não confere" "url-outra:não confere"; do
    servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031" "${caso%%:*}"
    roda "$S" publicar "$D" || return 1; espera_erro "dist-${caso%%:*}" "${caso#*:}" || return 1
    [[ ! -e "$TMP/state/sayersync-0.3.1.exe" && "$(manifest_versao)" == 0.3.0 ]] || falha "dist-${caso%%:*}" "subiu algo sem assinatura válida" || return 1
  done
  # 16. sha servido com texto de injeção (comando do Actions): recusa SEM imprimir o valor.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  printf '{"version":"0.3.0","sha256":"::error::INJETADO","url":"%s/sayersync-0.3.0.exe"}' "$PUB" > "$TMP/state/manifest.json"
  roda "$S" publicar "$D" || return 1; espera_erro sha-injetado "sha256 inválido" || return 1
  ! grep -q INJETADO "$TMP/out" || falha sha-injetado "imprimiu o texto do bucket" || return 1
  # 17. manifest 0.3.1 assinado servido, mas o .exe sumiu: NÃO é JA_PUBLICADO — republica o .exe.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  roda "$S" publicar "$D" || return 1; espera_ok exe-sumiu-prep PUBLICADO || return 1
  rm -f "$TMP/state/sayersync-0.3.1.exe"
  roda "$S" publicar "$D" || return 1; espera_ok exe-sumiu PUBLICADO || return 1
  cmp -s "$TMP/state/sayersync-0.3.1.exe" "$D/sayersync-0.3.1.exe" || falha exe-sumiu "não republicou o exe" || return 1
  # 18. releitura: a versão NOVA aparece com OUTRA assinatura (escritor concorrente) → erro.
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  printf '{"version":"0.3.1","sha256":"%s","url":"%s/sayersync-0.3.1.exe","sig":"outra"}' "$(sha "$D/sayersync-0.3.1.exe")" "$PUB" > "$TMP/state/RELEITURA_FORCADA"
  roda "$S" publicar "$D" || return 1; espera_erro releitura-divergente "DIVERGE" || return 1
  # 19. releitura: ainda o manifest ANTERIOR (cache) → aviso, exit 0 (controle do 18: o erro não é amplo).
  servido 0.3.0 "BIN-030"; dist "$D" 0.3.1 "BIN-031"
  cp "$TMP/state/manifest.json" "$TMP/state/RELEITURA_FORCADA"
  roda "$S" publicar "$D" || return 1; espera_ok releitura-defasada GRAVADO_PROPAGACAO_PENDENTE || return 1
  echo "SUITE_PUBLICAR_OK"
}

echo "→ CONTROLE: publicar.sh intacto tem de passar…"
SAIDA="$(suite "$ORIGINAL" 2>&1)" || true
grep -q SUITE_PUBLICAR_OK <<<"$SAIDA" || { echo "$SAIDA"; echo "❌ CONTROLE vermelho — a suíte não prova nada"; exit 1; }
echo "  ✅ controle verde"

falsifica() {
  local nome="$1" expr="$2" alvo="$TMP/sab-$1.sh"
  perl -0pe "$expr" "$ORIGINAL" > "$alvo"
  cmp -s "$ORIGINAL" "$alvo" && { echo "❌ sabotagem '$nome' não alterou nada"; exit 1; }
  SAIDA="$(suite "$alvo" 2>&1)" || true
  if grep -q SUITE_PUBLICAR_OK <<<"$SAIDA"; then echo "❌ sabotagem '$nome' ficou VERDE"; exit 1; fi
  echo "  ✅ sabotagem '$nome' → vermelho ($(grep -o 'FALHA[^:]*' <<<"$SAIDA" | head -1))"
}
echo "→ FALSIFICAÇÃO (mesma invocação do controle)…"
falsifica sem-proximo-passo 's/proximo_passo "\$sv" "\$VERSAO" \|\| die/true || die/'
falsifica sem-checar-exe-divergente 's/\|\| die "\$\{EXE_NOME\} já existe no bucket com OUTRO sha/|| true "/'
falsifica upsert-no-exe 's/application\/octet-stream false 3600/application\/octet-stream true 3600/'
falsifica imprime-corpo-do-login 's/die "login do robô falhou \(HTTP \$\{LCODE\}\) — corpo não exibido de propósito"/die "login do robô falhou: \$(cat "\$TMP\/token.json")"/'
falsifica conferir-publica 's/if \[\[ "\$MODO" == "conferir" \|\| "\$ESTADO" == "JA_PUBLICADO" \]\]; then/if [[ "\$ESTADO" == "JA_PUBLICADO" ]]; then/'
falsifica manifest-sem-leitura-segue 's/\*\) die "não consegui ler o manifest servido/*) true "/'
# fase 3 — uma camada por vez:
falsifica ja-publicado-sem-assinatura 's/if "\$ASSINADOR" verificar "\$TMP\/servido.json" >\/dev\/null 2>&1; then/if true; then/'
falsifica ja-publicado-sem-exe 's/          manifest_ok=1\n/          ESTADO=JA_PUBLICADO; return 0\n/'
falsifica dist-sem-verificar 's/"\$ASSINADOR" verificar "\$TMP\/manifest.json"/true/'
falsifica sha-servido-sem-validar 's/\[\[ "\$ss" =~ \^\[0-9a-f\]\{64\}\$ \]\] \|\| die/true || die/'
falsifica releitura-divergente-tolerada 's/\|\| die "o manifest servido em/|| true "/'
echo "✅ TEST_PUBLICAR_OK"
