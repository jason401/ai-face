#!/bin/zsh
# AI Face "Transcribe": installs what AI Face Listener needs to turn speech into text on this Mac,
# for the model chosen in Settings → AI → Transcribe → Model (or the first argument: whisper | cohere).
#   whisper (default):
#   - whisper.cpp (Homebrew formula whisper-cpp): whisper-server, which keeps the model loaded
#   - the Whisper large-v3-turbo model (q5_0, about 550 MB) and the Silero VAD model (about 1 MB),
#     into ~/Library/Application Support/AI Face/Listener/models
#   cohere (Apple silicon):
#   - CrispASR (MIT), a pinned release checked by SHA-256, into …/Listener/crispasr
#   - Cohere Transcribe 2 (Apache 2.0) as Q8_0 GGUF (about 2.3 GB), checked by SHA-256, into …/models
#   - and an empty glossary.txt: names and terms Whisper should spell right, one per line
# Nothing here needs your password, and transcribing never sends audio anywhere.
SUPPORT="$HOME/Library/Application Support/AI Face/Listener"
MODELS="$SUPPORT/models"
HF=https://huggingface.co
CRISP_VERSION=0.8.57
CRISP_URL="https://github.com/CrispStrobe/CrispASR/releases/download/v$CRISP_VERSION/crispasr-macos-arm64.tar.gz"
CRISP_SHA=b66466005a270ed7b1a2cb43c98e8815d6de74fbe0e9f4b735dc7a102494e02a
COHERE_MODEL=cohere-transcribe-2-q8_0.gguf
COHERE_URL="$HF/cstr/cohere-transcribe-2.0-GGUF/resolve/2965d8452a2b9f951439f66bc287ec469a4118af/$COHERE_MODEL"
COHERE_SHA=4f9e7fa9b5af1f4f993d6984f2218ffa38502a8578dc821f99aecefbea561820
ENGINE="${1:-$(defaults read local.aiface transcribeEngine 2>/dev/null)}"
[ "$ENGINE" = cohere ] || ENGINE=whisper
if defaults read -g AppleLanguages 2>/dev/null | sed -n 2p | grep -q '"\{0,1\}ko'; then KO=1; else KO=; fi
msg() { if [ -n "$KO" ]; then echo "$1"; else echo "$2"; fi }
bye() { if [ -n "$KO" ]; then read "?엔터를 누르면 창이 닫힙니다."; else read "?Press Return to close."; fi; exit $1; }

mkdir -p "$MODELS"
# One setup at a time (two would write the same .part files); a lock left by a closed window is taken over.
LOCK="$SUPPORT/.setup.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    msg "다른 창에서 이미 설정 중이에요." "Setup is already running in another window."
    bye 1
  fi
  rm -rf "$LOCK"; mkdir "$LOCK" || bye 1
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT
sha() { /usr/bin/shasum -a 256 "$1" | cut -d' ' -f1; }
fetch() {   # name, URL[, SHA-256]: download to name.part, check it, then move it into place
  if [ -s "$MODELS/$1" ] && [ -n "$3" ] && [ "$(sha "$MODELS/$1")" != "$3" ]; then
    msg "$1 파일이 손상돼서 다시 받아요." "$1 is damaged; downloading it again."
    rm -f "$MODELS/$1"
  fi
  if [ -s "$MODELS/$1" ]; then return 0; fi
  msg "$1 받는 중…" "Downloading $1…"
  /usr/bin/curl -fL -C - --progress-bar -o "$MODELS/$1.part" "$2" || return 1
  if [ -n "$3" ] && [ "$(sha "$MODELS/$1.part")" != "$3" ]; then
    rm -f "$MODELS/$1.part"
    msg "$1 파일이 손상됐어요. 다시 실행하세요." "$1 did not match its checksum. Run this again."
    return 1
  fi
  mv "$MODELS/$1.part" "$MODELS/$1"
}

if [ "$ENGINE" = cohere ]; then
  if [ "$(uname -m)" != arm64 ]; then
    msg "Cohere Transcribe 2는 Apple silicon Mac에서만 설정할 수 있어요. 설정에서 Whisper를 고르세요." \
        "Cohere Transcribe 2 needs an Apple silicon Mac. Choose Whisper in Settings."
    bye 1
  fi
  CRISP="$SUPPORT/crispasr"
  if ! "$CRISP/crispasr" --version 2>/dev/null | grep -q "version *: $CRISP_VERSION\$"; then
    msg "CrispASR $CRISP_VERSION 받는 중…" "Downloading CrispASR $CRISP_VERSION…"
    TMP="$(mktemp -d)"
    /usr/bin/curl -fL --progress-bar -o "$TMP/crispasr.tar.gz" "$CRISP_URL" || { rm -rf "$TMP"; bye 1; }
    if [ "$(sha "$TMP/crispasr.tar.gz")" != "$CRISP_SHA" ]; then
      rm -rf "$TMP"
      msg "CrispASR 파일이 예상과 달라요. 설치하지 않았어요." "CrispASR did not match its checksum; nothing was installed."
      bye 1
    fi
    /usr/bin/tar -xzf "$TMP/crispasr.tar.gz" -C "$TMP" || { rm -rf "$TMP"; bye 1; }
    rm -rf "$CRISP" && mv "$TMP/crispasr-macos-arm64" "$CRISP" && rm -rf "$TMP" || bye 1
  fi
  "$CRISP/crispasr" --version >/dev/null 2>&1 || {
    msg "CrispASR가 실행되지 않아요." "CrispASR does not run on this Mac."
    bye 1
  }
  fetch "$COHERE_MODEL" "$COHERE_URL" "$COHERE_SHA" || bye 1
else
  BREW=""
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && BREW="$b" && break; done
  if [ -z "$BREW" ]; then
    msg "Homebrew가 없어요. https://brew.sh 에서 설치한 뒤 다시 실행하세요." \
        "Homebrew is missing. Install it from https://brew.sh, then run this again."
    bye 1
  fi
  if [ ! -x /opt/homebrew/bin/whisper-server ] && [ ! -x /usr/local/bin/whisper-server ]; then
    msg "whisper.cpp 설치 중…" "Installing whisper.cpp…"
    "$BREW" install whisper-cpp || bye 1
  fi
  fetch ggml-large-v3-turbo-q5_0.bin "$HF/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin" || bye 1
  fetch ggml-silero-v5.1.2.bin "$HF/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin" || bye 1
fi

if [ ! -f "$SUPPORT/glossary.txt" ]; then
  printf '%s\n' '# Names and terms Whisper should spell right, one per line (lines starting with # are ignored).' \
    '# Example:' '# LiNbO3' '# hydrophone' > "$SUPPORT/glossary.txt"
fi
msg "준비 끝. AI Face 패널 → 받아쓰기 → 받아쓰기 시작." "Done. AI Face panel → Transcribe → Start transcribing."
msg "용어 사전: $SUPPORT/glossary.txt" "Glossary: $SUPPORT/glossary.txt"
bye 0
