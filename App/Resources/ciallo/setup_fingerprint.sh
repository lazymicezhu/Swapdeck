#!/bin/sh
# 给指纹检测建独立环境：本文件夹下的 .venv（Python 3.12 + lmfpd），不影响系统 Python。
# 用法：sh setup_fingerprint.sh
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
UV="$(command -v uv || true)"
[ -z "$UV" ] && [ -x "$HOME/.local/bin/uv" ] && UV="$HOME/.local/bin/uv"
if [ -z "$UV" ]; then
  echo "先安装 uv：curl -LsSf https://astral.sh/uv/install.sh | sh"
  exit 1
fi
"$UV" venv "$HERE/.venv" --python 3.12 --allow-existing
"$UV" pip install --python "$HERE/.venv/bin/python" -U lmfpd
"$HERE/.venv/bin/python" -c "import lmfpd; print('参考库', lmfpd.load().built_at[:10])"
echo "指纹检测环境就绪。"
