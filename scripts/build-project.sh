#!/usr/bin/env bash
# Universal BuildBox · adaptador de build (usado pelo workflow universal-build.yml, versão 0.3.0).
#
# Variáveis obrigatórias (definidas pelo workflow):
#   ENGINE        flutter | godot | cmake | xcode | reactnative
#   TARGET        ios | android | windows | linux
#   BUILD_CONFIG  release | debug (padrão: release)
#
# Opcionais (variáveis do repositório no GitHub):
#   GODOT_ANDROID_PRESET, GODOT_IOS_PRESET, GODOT_WINDOWS_PRESET, GODOT_LINUX_PRESET
#   GODOT_IOS_OUTPUT   caminho do projeto Xcode exportado pelo Godot
#   XCODE_SCHEME       scheme do Xcode (se vazio, o primeiro scheme encontrado é usado)
set -euo pipefail

: "${ENGINE:?ENGINE é obrigatório}"
: "${TARGET:?TARGET é obrigatório}"
BUILD_CONFIG="${BUILD_CONFIG:-release}"

case "$BUILD_CONFIG" in
  release) FLUTTER_MODE="release"; FLUTTER_DIR="release"; CONFIG_DIR="Release"; CMAKE_CONFIG="Release" ;;
  debug)   FLUTTER_MODE="debug";   FLUTTER_DIR="debug";   CONFIG_DIR="Debug";   CMAKE_CONFIG="Debug" ;;
  *) echo "BUILD_CONFIG inválido: $BUILD_CONFIG"; exit 2 ;;
esac

mkdir -p build-output
echo "==> ${ENGINE} / ${TARGET} / ${BUILD_CONFIG}"

# Gera build-output/<nome>.ipa a partir de um bundle .app compilado para iPhone (sem assinatura).
package_ipa() {
  local app="${1:-}"
  if [[ -z "$app" || ! -d "$app" ]]; then
    echo "Bundle .app não encontrado: '${app:-vazio}'"
    exit 7
  fi
  local name out stage
  name="$(basename "$app" .app)"
  out="$PWD/build-output/${name}.ipa"
  stage="$(mktemp -d)"
  mkdir -p "$stage/Payload"
  cp -R "$app" "$stage/Payload/"
  (cd "$stage" && zip -qr "$out" Payload)
  rm -rf "$stage"
  echo "IPA sem assinatura: build-output/${name}.ipa"
}

# Procura o workspace (preferido) ou o projeto Xcode, ignorando pastas de build.
find_xcode_container() {
  local dir="$1" found
  found="$(find "$dir" -maxdepth 2 -name '*.xcworkspace' \
             -not -path '*.xcodeproj/*' -not -path './build*' | head -n 1 || true)"
  if [[ -z "$found" ]]; then
    found="$(find "$dir" -maxdepth 2 -name '*.xcodeproj' -not -path './build*' | head -n 1 || true)"
  fi
  echo "$found"
}

# Compila um projeto/workspace Xcode para iPhone sem assinatura e empacota em IPA.
xcode_build_ios() {
  local container="$1" scheme="${2:-}" kind derived="build/DerivedData" app
  case "$container" in
    *.xcworkspace) kind="-workspace" ;;
    *)             kind="-project" ;;
  esac

  if [[ -z "$scheme" ]]; then
    # Prefere o scheme com o mesmo nome do projeto (ex.: SnakeGame.xcworkspace -> SnakeGame).
    # Sem isso, pode sair uma biblioteca dos pods (ex.: boost) em vez do app.
    local base
    base="$(basename "$container")"
    base="${base%.*}"
    scheme="$(xcodebuild -list "$kind" "$container" -json 2>/dev/null \
      | python3 -c 'import json,sys
name = sys.argv[1]
j = json.load(sys.stdin)
schemes = (j.get("project") or j.get("workspace"))["schemes"]
print(name if name in schemes else schemes[0])' "$base" 2>/dev/null || true)"
  fi
  if [[ -z "$scheme" ]]; then
    echo "Nenhum scheme encontrado em ${container}. Defina XCODE_SCHEME nas variáveis do repositório."
    exit 6
  fi

  local log="${RUNNER_TEMP:-/tmp}/xcodebuild.log" status=0
  echo "==> xcodebuild ${kind} ${container} -scheme ${scheme} -configuration ${CONFIG_DIR}"
  set +e
  xcodebuild "$kind" "$container" -scheme "$scheme" -configuration "$CONFIG_DIR" -sdk iphoneos \
    -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    build 2>&1 | tee "$log"
  status=$?
  set -e
  if [[ "$status" -ne 0 ]]; then
    # Repete os erros no fim do log, para ficarem visíveis sem rolar a tela inteira.
    echo "===== Resumo dos erros do xcodebuild ====="
    grep -E "error:" "$log" | sort -u | head -n 60 || true
    echo "===== Fim do resumo ====="
    exit "$status"
  fi

  app="$(find "$derived/Build/Products/${CONFIG_DIR}-iphoneos" -maxdepth 1 -name '*.app' | head -n 1 || true)"
  package_ipa "$app"
}

# Instala as dependências JavaScript de um projeto React Native.
rn_install_js() {
  test -f package.json || { echo "package.json não encontrado na raiz do projeto."; exit 2; }
  if [[ -f yarn.lock ]]; then
    yarn install --frozen-lockfile
  elif [[ -f package-lock.json ]]; then
    npm ci
  else
    npm install
  fi
}

case "${ENGINE}:${TARGET}" in
  flutter:android)
    flutter pub get
    flutter build apk --"$FLUTTER_MODE" --split-per-abi
    cp -R build/app/outputs/flutter-apk/. build-output/
    ;;

  flutter:ios)
    flutter pub get
    flutter build ios --"$FLUTTER_MODE" --no-codesign
    package_ipa "$(find build/ios/iphoneos -maxdepth 1 -name '*.app' | head -n 1 || true)"
    ;;

  flutter:windows)
    flutter config --enable-windows-desktop
    flutter pub get
    flutter build windows --"$FLUTTER_MODE"
    cp -R "build/windows/x64/runner/${CONFIG_DIR}/." build-output/
    ;;

  flutter:linux)
    flutter config --enable-linux-desktop
    flutter pub get
    flutter build linux --"$FLUTTER_MODE"
    cp -R "build/linux/x64/${FLUTTER_DIR}/bundle/." build-output/
    ;;

  godot:*)
    test -f project.godot || { echo "project.godot não encontrado na raiz do projeto"; exit 2; }
    case "$TARGET" in
      android) PRESET="${GODOT_ANDROID_PRESET:-Android}";         OUT="build-output/game.apk" ;;
      ios)     PRESET="${GODOT_IOS_PRESET:-iOS}";                 OUT="${GODOT_IOS_OUTPUT:-build-output/ios/game.xcodeproj}" ;;
      windows) PRESET="${GODOT_WINDOWS_PRESET:-Windows Desktop}"; OUT="build-output/game.exe" ;;
      linux)   PRESET="${GODOT_LINUX_PRESET:-Linux/X11}";         OUT="build-output/game.x86_64" ;;
      *) echo "Alvo não suportado para Godot: $TARGET"; exit 4 ;;
    esac
    if [[ "$BUILD_CONFIG" == "release" ]]; then MODE="--export-release"; else MODE="--export-debug"; fi
    mkdir -p "$(dirname "$OUT")"
    godot --headless --path . "$MODE" "$PRESET" "$OUT"

    if [[ "$TARGET" == "ios" ]]; then
      # O export do Godot para iOS é um projeto Xcode; aqui ele vira IPA sem assinatura.
      container="$(find_xcode_container "$(dirname "$OUT")")"
      [[ -n "$container" ]] || { echo "Projeto Xcode exportado pelo Godot não encontrado em $(dirname "$OUT")."; exit 2; }
      xcode_build_ios "$container" "${XCODE_SCHEME:-}"
    fi
    ;;

  xcode:ios)
    container="$(find_xcode_container .)"
    [[ -n "$container" ]] || { echo "Nenhum .xcodeproj ou .xcworkspace encontrado na raiz do projeto."; exit 2; }
    xcode_build_ios "$container" "${XCODE_SCHEME:-}"
    ;;

  reactnative:android)
    rn_install_js
    test -d android || { echo "Pasta android/ não encontrada. O projeto precisa ter a parte Android."; exit 2; }
    chmod +x android/gradlew
    if [[ "$BUILD_CONFIG" == "release" ]]; then GRADLE_TASK="assembleRelease"; else GRADLE_TASK="assembleDebug"; fi
    (cd android && ./gradlew "$GRADLE_TASK" --no-daemon)
    find android -path '*/build/outputs/apk/*' -name '*.apk' -exec cp {} build-output/ \;
    ;;

  reactnative:ios)
    rn_install_js
    test -d ios || { echo "Pasta ios/ não encontrada. O projeto precisa ter a parte iOS."; exit 2; }
    (cd ios && pod install)
    container="$(find ios -maxdepth 1 -name '*.xcworkspace' | head -n 1 || true)"
    if [[ -z "$container" ]]; then
      container="$(find ios -maxdepth 1 -name '*.xcodeproj' | head -n 1 || true)"
    fi
    [[ -n "$container" ]] || { echo "Nenhum workspace ou projeto Xcode em ios/."; exit 2; }
    xcode_build_ios "$container" "${XCODE_SCHEME:-}"
    ;;

  cmake:windows|cmake:linux)
    cmake -S . -B build -DCMAKE_BUILD_TYPE="$CMAKE_CONFIG"
    cmake --build build --config "$CMAKE_CONFIG" --parallel
    if [[ "${RUNNER_OS:-}" == "Windows" ]]; then
      find build -type f \( -name '*.exe' -o -name '*.dll' \) -not -path '*/CMakeFiles/*' -exec cp {} build-output/ \;
    else
      find build -type f -perm -u+x -not -path '*/CMakeFiles/*' -exec cp {} build-output/ \;
    fi
    ;;

  cmake:ios|cmake:android)
    echo "O adaptador CMake genérico não configura toolchains de iOS/Android."
    echo "Adicione o toolchain e a assinatura do seu projeto para usar este alvo."
    exit 3
    ;;

  *)
    echo "Combinação não suportada: ${ENGINE}:${TARGET}"
    exit 4
    ;;
esac

if [[ -z "$(ls -A build-output 2>/dev/null)" ]]; then
  echo "Nenhuma saída foi gerada em build-output/."
  exit 5
fi

echo "==> Saídas geradas:"
find build-output -maxdepth 3 -type f -print

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### Universal BuildBox · ${ENGINE} → ${TARGET} (${BUILD_CONFIG})"
    echo
    echo '```'
    find build-output -maxdepth 3 -type f -exec ls -lh {} +
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
fi
