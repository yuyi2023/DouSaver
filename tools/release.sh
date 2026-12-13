#!/usr/bin/env bash
# 抖存本地发布脚本
#
# 用法：
#   tools/release.sh            仅本地构建并归档（签名包 + 未签名包）
#   tools/release.sh --github   额外创建/更新 GitHub Release，只上传未签名包
#
# 约定：
#   - 签名包只保存在本地 releases/（被 .gitignore 忽略），绝不提交或上传
#   - GitHub Releases 永远只上传未签名包
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/.*"versionName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' AppScope/app.json5 | head -1)"
CODE="$(sed -n 's/.*"versionCode"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' AppScope/app.json5 | head -1)"
if [[ -z "$VERSION" || -z "$CODE" ]]; then
  echo "无法从 AppScope/app.json5 读取版本号" >&2
  exit 1
fi

OUT="releases/v${VERSION}"
SIGNED="DouSaver-v${VERSION}-signed.hap"
UNSIGNED="DouSaver-v${VERSION}-unsigned.hap"
LOCAL_SIGN=".sign/build-profile.local.json5"

export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-/Applications/DevEco-Studio.app/Contents/sdk}"
HVIGOR="${HVIGOR:-/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw}"
BUILD=("$HVIGOR" assembleHap --mode module -p product=default -p module=entry@default -p buildMode=debug --no-daemon)

restore_build_profile() {
  git checkout -- build-profile.json5 >/dev/null 2>&1 || true
}
trap restore_build_profile EXIT

mkdir -p "$OUT"

if [[ ! -f "$LOCAL_SIGN" ]]; then
  echo "缺少 $LOCAL_SIGN（本机签名配置，不入库）" >&2
  exit 1
fi

echo "==> 构建签名包（仅本地归档）"
cp "$LOCAL_SIGN" build-profile.json5
"${BUILD[@]}"
cp entry/build/default/outputs/default/entry-default-signed.hap "$OUT/$SIGNED"

echo "==> 构建未签名包"
restore_build_profile
"${BUILD[@]}"
cp entry/build/default/outputs/default/entry-default-unsigned.hap "$OUT/$UNSIGNED"

echo "==> 写入 release.json"
python3 - "$OUT" "$VERSION" "$CODE" "$SIGNED" "$UNSIGNED" <<'PY'
import datetime
import hashlib
import json
import os
import subprocess
import sys

out, version, code, signed, unsigned = sys.argv[1:6]


def info(name):
    path = os.path.join(out, name)
    data = open(path, 'rb').read()
    return {
        "file": name,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest()
    }


try:
    commit = subprocess.check_output(
        ['git', 'rev-parse', '--short', 'HEAD'], text=True).strip()
except Exception:
    commit = ''

meta = {
    "app": "抖存 (DouSaver)",
    "bundleName": "com.cengceng.dousaver",
    "versionName": version,
    "versionCode": int(code),
    "buildTime": datetime.datetime.now().astimezone().isoformat(timespec='seconds'),
    "buildType": "debug（本地归档签名包；GitHub Releases 仅上传未签名包）",
    "sdk": {"compile": "26.0.1", "target": "26.0.0", "compatible": "5.0.0(12)"},
    "signedHap": info(signed),
    "unsignedHap": info(unsigned),
    "gitTag": f"v{version}",
    "builtFromCommit": commit
}
with open(os.path.join(out, 'release.json'), 'w', encoding='utf-8') as f:
    json.dump(meta, f, ensure_ascii=False, indent=2)
    f.write('\n')
print(json.dumps(meta, ensure_ascii=False, indent=2))
PY

echo
echo "本地版本库：$OUT"
ls -la "$OUT"

if [[ "${1:-}" == "--github" ]]; then
  echo "==> 上传 GitHub Release（只上传未签名包）"
  if ! git rev-parse "v${VERSION}" >/dev/null 2>&1; then
    git tag -a "v${VERSION}" -m "抖存 DouSaver v${VERSION}"
  fi
  git push origin "v${VERSION}"
  NOTES_FILE="$OUT/notes.md"
  if gh release view "v${VERSION}" >/dev/null 2>&1; then
    gh release upload "v${VERSION}" "$OUT/$UNSIGNED" --clobber
  elif [[ -f "$NOTES_FILE" ]]; then
    gh release create "v${VERSION}" "$OUT/$UNSIGNED" \
      --title "抖存 DouSaver v${VERSION}" --notes-file "$NOTES_FILE"
  else
    gh release create "v${VERSION}" "$OUT/$UNSIGNED" \
      --title "抖存 DouSaver v${VERSION}" \
      --notes "抖存 DouSaver v${VERSION}（${CODE}）

注意：Release 附件为未签名 HAP，需要自行使用 DevEco Studio 或签名工具签名后安装。"
  fi
  echo "GitHub Release: $(gh release view "v${VERSION}" --json url --jq .url)"
fi
