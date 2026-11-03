# virtgpu-kit — llama.cpp を Linux コンテナから Apple GPU フルスピードで動かす(Mac mini M4 Pro / macOS 26)

llama.cpp の **GGML-VirtGPU(API Remoting)バックエンド**を、macOS 26 + Apple Silicon の Podman machine(libkrun / krunkit)上で動かすための「ラストワンマイル」キットです。
コア技術はすべて upstream(llama.cpp / virglrenderer / libkrun)にあります。このキットがやるのは、バージョンを固定し、ホストとゲストを同じコミットでビルドし、環境変数と dylib 差し替えを一か所にまとめ、ベンチで検証できるようにすることだけです。

```
[手元PC] --ssh -L 8080--> [Mac mini: macOS 26.7.2 / M4 Pro / 64GB]
                             │
                             ├─ krunkit (wrapper → real krunkit)          ← host/40, ~/.virtgpu-kit/bin/krunkit
                             │    └─ libkrun-efi
                             │         └─ libvirglrenderer.1.dylib (APIR 入り、brew を symlink で差し替え) ← host/20, host/30
                             │              └─ libggml-virtgpu-backend.dylib                            ← host/10
                             │                   └─ libggml-metal.dylib → Apple GPU
                             │
                             └─ Podman machine "virtgpu" (Fedora CoreOS, RAM 8GB, vCPU 4)
                                  └─ container: llama-server (GGML_VIRTGPU=ON, ggml-virtgpu デバイス) ← guest/
                                       ├─ /dev/dri  (virtio-gpu → 上のホストスタックへ hypercall + 共有メモリ)
                                       └─ /models   (virtiofs、ホストの ~/models)
```

モデルの重みは **ホスト・ゲスト共有メモリ**に置かれ、ホストの Metal が直接読みます。ゲストの RAM に重みは乗りません(だから machine の RAM は 8GB で足ります)。

## 状態(2026-11-03 時点)

| 要素 | 状態 | 出典 |
|---|---|---|
| llama.cpp `ggml-virtgpu/` | **master にマージ済み**(PR #18718 → b7858、以後 #19204 スレッドセーフ化、#19846 信頼性改善、2026-10-29 にも更新) | `git log -- ggml/src/ggml-virtgpu` |
| virglrenderer APIR | **upstream 未マージ**(MR !1590)。kpouget fork の `main-macos` ブランチを使う | `docs/backend/VirtGPU/development.md` |
| libkrun の APIR capset ルーティング | **未実装**(2026-10-30 main)。移行モードで動かす(下記) | libkrun `src/devices/src/virtio/gpu/` |
| macOS 26 | llama.cpp のサポート表では **Not tested** | `docs/backend/VirtGPU.md` |
| M4 Pro + libkrun | **Issue #689**: vCPU≥2 で起動ハングの報告(macOS 26.5、kernel 6.19 ゲスト)。修正未確認 | containers/libkrun#689 |

**移行モード**とは: ゲストの frontend は `GGML_REMOTING_USE_APIR_CAPSET` を**未設定**にして Venus capset で通信し、ホストの virglrenderer に `VIRGL_ROUTE_VENUS_TO_APIR=1` を与えて APIR に転送させる。副作用として **この machine では通常の Vulkan/Venus が使えません**。VirtGPU 専用 machine と割り切ります。

## 前提

- Mac mini M4 Pro、macOS 26.x、ユニファイドメモリ 64GB(32GB でも Q4 なら動く)
- Homebrew、Xcode Command Line Tools
- ネットワーク: GitHub、gitlab.freedesktop.org(virglrenderer と `venus_hw.h` の取得)、quay.io、Hugging Face
- SSH で操作する前提。`DYLD_LIBRARY_PATH` に依存しない構成にしてあります

## 手順

全部で 6 ステップ、初回は 1 時間弱(ビルド待ちが大半)。各スクリプトは冪等で、途中からやり直せます。

```bash
git clone <this repo> virtgpu-kit && cd virtgpu-kit
chmod +x host/*.sh guest/*.sh run/*.sh models/*.sh

# 0. 前提ツール(brew tap slp/krunkit → podman krunkit meson ninja cmake)。--record で VERSIONS に実バージョンを追記
host/00-prereqs.sh --record

# 1. ホスト側 llama.cpp: libggml-virtgpu-backend + libggml-metal + ネイティブ llama-bench(基準値用)
host/10-build-llama-host.sh              # ~5 分

# 2. virglrenderer(APIR 入り)を kpouget/main-macos からビルド
host/20-build-virglrenderer.sh           # ~2 分

# 3. brew の libvirglrenderer.1.dylib を 2 の成果物への symlink に差し替え(--restore で元に戻る)
host/30-install-virgl-override.sh

# 4. krunkit ラッパー生成 → containers.conf(provider=libkrun, helper_binaries_dir)→ machine 作成・起動 → 検証
host/40-podman-machine.sh                # ハングしたら: MACHINE_CPUS=1 host/40-podman-machine.sh --recreate

# 5. ゲストイメージ(同一コミットの llama.cpp、GGML_VIRTGPU=ON)を machine 内でビルド
guest/build-image.sh                     # 4 vCPU で ~15 分。最後に --list-devices で ggml-virtgpu デバイスが出れば成功

# 6. モデル取得 → ベンチ → 起動
python3 -m pip install -U huggingface_hub
models/get-qwen3.8-27b.sh                # Q6_K 既定(~22GB)。QUANT=Q8_0 / Q4_K_M
run/bench.sh                             # ネイティブ Metal vs VirtGPU を同条件で比較、ratio を出す
run/serve.sh                             # :8080 に OpenAI 互換 API。VISION=1 で mmproj も載せる
```

手元から:

```bash
ssh -N -L 8080:127.0.0.1:8080 mac-mini
curl http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"qwen3.8-27b","messages":[{"role":"user","content":"自己紹介して"}]}'
```

## 成功の判定

1. `host/40` の最後: `lsof -c krunkit | grep virglrenderer` が **`~/.virtgpu-kit/build/virglrenderer/src/libvirglrenderer.1.dylib`** を指している(brew のパスなら差し替えが効いていない)
2. `guest/build-image.sh` の最後: `llama-bench --list-devices` に **`ggml-virtgpu`** 系のデバイスが出る(CPU だけなら frontend が /dev/dri を掴めていない)
3. `run/bench.sh` の `backend(vm)` が `ggml-virtgpu`、`ratio` が **0.9 前後**。upstream の計測では llama 3B Q4 で pp512 ≈ 991 t/s / tg128 ≈ 86 t/s(VM 内)。27B なら M4 Pro ネイティブで tg 10〜15 t/s 程度が見込みなので、VM 内で 9〜13 t/s が出れば成功
4. ホスト側ログ `~/.virtgpu-kit/log/apir-virgl.log` / `apir-ggml.log` に HANDSHAKE と Metal の初期化(`ggml_metal_init`)が記録される

## トラブルシューティング

**`podman machine start` が返ってこない / 180 秒でタイムアウト**
libkrun #689 の可能性。`MACHINE_CPUS=1 host/40-podman-machine.sh --recreate`。1 vCPU でも gvproxy 側の別バグで起動完了しない報告もあるので、その場合は `host/lima-fallback.yaml`(Lima + krunkit、Fedora 42 の古いカーネル)に切り替える。`limactl start --name virtgpu host/lima-fallback.yaml` の前に `export PATH="$HOME/.virtgpu-kit/bin:$PATH"` を忘れずに(Lima が起動する krunkit をラッパーにするため)。

**`lsof` に brew の virglrenderer が出る**
`host/30` をやり直す。`otool -L $(brew --prefix libkrun-efi)/lib/libkrun-efi.dylib | grep virgl` で libkrun-efi が参照しているパスを確認し、`30` が差し替えた `$TARGET` と一致しているか見る。パスが `@rpath/...` なら `brew --prefix virglrenderer` の実体ディレクトリを辿る。

**`brew upgrade` のあと急に GPU が使えなくなった**
brew が virglrenderer / libkrun-efi / krunkit を更新すると symlink が上書きされる。`host/30-install-virgl-override.sh` を再実行(libkrun-efi が更新された場合は ABI 互換のため `host/20` からやり直すのが安全)。`brew pin virglrenderer libkrun-efi krunkit` で固定しておくと事故が減る。

**ゲストで `ggml-virtgpu` デバイスが見えない**
- コンテナに `--device /dev/dri` を渡しているか(`run/*.sh` は渡している)
- `podman machine ssh virtgpu ls -l /dev/dri` で `renderD128` があるか。無ければ krunkit に GPU デバイスが付いていない → ラッパー経由で起動されているか `pgrep -fl krunkit` で確認
- `apir-virgl.log` に `cannot open the GGML library` が出ていれば `APIR_LLAMA_CPP_GGML_LIBRARY_PATH` のパスが違う(ラッパーを `cat ~/.virtgpu-kit/bin/krunkit` で確認)

**ホスト側 `libggml-metal.dylib` のロードに失敗 / Metal 初期化で落ちる**
- `codesign -dv` で ad-hoc 署名されているか(`host/10` が付ける)
- `GGML_METAL_EMBED_LIBRARY=ON` でビルドされているか: krunkit プロセスの隣に `default.metallib` は無いので埋め込み必須。`strings libggml-metal.dylib | grep -c kernel_` が 0 なら埋め込まれていない
- macOS 26 固有の Metal API 変更で落ちる場合は、`host/10` のビルドログと `apir-ggml.log` を添えて llama.cpp に Issue を立てる価値がある(macOS 26 は公式に未テスト)

**`unknown model architecture: 'qwen35'`**
古い llama.cpp。`VERSIONS` の `LLAMA_CPP_COMMIT` は 2026-11-02 の master なので通常出ない。出たらホストとゲストのコミットがズレている(`guest/build-image.sh` の最後の 2 行を比較)。

**HANDSHAKE でプロトコル不一致**
ホストとゲストの llama.cpp コミットが違う。両方を `VERSIONS` のコミットで再ビルドする。API 表面は `ggmlremoting_functions.yaml` から生成されるので、コミットをまたぐ互換性は期待しない。

**メモリ不足(GPU 側)**
libkrun の制約で `ゲスト RAM + GPU 共有メモリ ≤ 64GB`。machine の RAM を増やすと GPU に回せる分が減る。8GB のままにして、モデル量子化を下げる(Q8_0 → Q6_K)。

**Venus/Vulkan も使いたい**
この machine では不可(`VIRGL_ROUTE_VENUS_TO_APIR=1` のため)。別の machine を素の krunkit で作る。libkrun が APIR capset を実装したら、ラッパーから `VIRGL_ROUTE_VENUS_TO_APIR` を外し、ゲストに `GGML_REMOTING_USE_APIR_CAPSET=1` を入れることで共存できるようになる。

## アンインストール

```bash
run/serve.sh --stop
podman machine rm -f virtgpu
host/30-install-virgl-override.sh --restore          # brew の dylib を戻す
mv ~/.config/containers/containers.conf.virtgpu-kit.bak ~/.config/containers/containers.conf 2>/dev/null
rm -rf ~/.virtgpu-kit
```

ホストに残るのは brew で入れた podman / krunkit / meson / ninja / cmake だけです。

## 公開するときに記録してほしいこと

このキットの価値は「M4 Pro + macOS 26 で再現した」という事実そのものです。動いたら以下を `VERSIONS` と README に残してください。

- `host/00-prereqs.sh --record` の出力(macOS / krunkit / libkrun-efi / podman の実バージョン)
- virglrenderer `main-macos` の動いたコミット(`VIRGL_COMMIT` に固定)
- `run/bench.sh` の表(native / virtgpu / ratio)と、使った量子化・コンテキスト長
- 起動に使えた vCPU 数(#689 を踏んだか)
- ハマった点と回避策

これだけで、llama.cpp の `docs/backend/VirtGPU.md` の「macOS 26: Not tested」を埋める PR が書けます。

## ファイル

```
VERSIONS                        固定バージョン(全スクリプトが source する)
host/env.sh                     共通変数・関数
host/00-prereqs.sh              brew 依存、entitlements 確認、バージョン記録
host/10-build-llama-host.sh     ホスト側 llama.cpp(virtgpu-backend + metal + bench/server)
host/20-build-virglrenderer.sh  APIR 入り virglrenderer
host/30-install-virgl-override.sh  brew dylib を差し替え / --restore
host/40-podman-machine.sh       krunkit ラッパー、containers.conf、machine 作成・起動・検証
host/lima-fallback.yaml         #689 を踏んだとき用(Lima + krunkit + Fedora 42)
guest/Containerfile             ゲストイメージ(GGML_VIRTGPU=ON、同一コミット)
guest/build-image.sh            machine 内でイメージをビルド、--list-devices で確認
models/get-qwen3.8-27b.sh       GGUF + mmproj 取得、kit.env 生成
run/serve.sh                    llama-server 起動(detached / --fg / --stop / --logs / VISION=1)
run/bench.sh                    ネイティブ vs VirtGPU の llama-bench 比較
```

## 参照

- llama.cpp `docs/backend/VirtGPU.md`, `VirtGPU/development.md`, `VirtGPU/configuration.md`(本キットの手順の原典)
- virglrenderer APIR MR: https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1590
- kpouget/virglrenderer `main-macos`: https://gitlab.freedesktop.org/kpouget/virglrenderer/-/tree/main-macos
- containers/krunkit, containers/libkrun(Issue #689)
- FOSDEM 2026 "API Remoting for llama.cpp: Near-Native GPU Speed in macOS Containers"
