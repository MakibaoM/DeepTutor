# 桌面端开发

[中文主 README](../../assets/README/README_CN.md) 介绍产品、安装和使用方式。
本文记录在 Apple Silicon Mac 上测试桌面端代码修改的完整本地流程。
Apple Silicon 构建目标是 `macos-arm64`，Intel 构建目标是 `macos-x64`。

## 环境要求

- Apple Silicon Mac。
- Node.js 22 LTS 和 npm。
- `uv` 已加入 `PATH`。
- 已安装 DeepTutor 正常开发所需的源码依赖。
- 足够的磁盘空间，用于目标 Python/Node 运行时、生产版 Web 构建和桌面应用。

除非命令块另有说明，以下命令都从 `apps/desktop` 目录执行：

```bash
cd apps/desktop
npm ci
```

## 一键脚本

从仓库根目录运行：

```bash
# 启动 Web 后端 + 前端开发环境
./scripts/start-web-dev.sh

# 关闭由上面脚本启动的 Web 后端 + 前端
./scripts/stop-web-dev.sh

# 关闭该项目所有本地开发前后端实例
./scripts/stop-web-dev.sh --all

# 清理 Web/macOS 开发脚本生成的 home、缓存、构建树和镜像
./scripts/clean-dev.sh

# 构建当前修改并启动 macOS Electron 开发 GUI
./scripts/build-macos-dev-gui.sh

# 从干净提交构建可离线分发的 macOS DMG/ZIP
./scripts/build-macos-release.sh --target macos-arm64

# 本地开发，无正式签名密钥，构建本地可分发包
./scripts/build-macos-release.sh --local
```

各脚本的行为：

- `start-web-dev.sh` 默认使用 `data/web-dev`，只绑定 `127.0.0.1`，启动后自动打开浏览器。
- `stop-web-dev.sh` 根据启动脚本写入的 PID 记录精确关闭对应的前后端进程；`--all`
  会关闭该项目所有不同 home 启动的实例，并关闭项目常驻的 `3000` Next.js 和
  配置端口后端。端口进程会先校验项目路径和命令，不会影响其他项目的开发服务器。
- `clean-dev.sh` 先停止开发服务，再清理 Web/macOS 开发 home、Next.js 临时文件、
  临时源码快照、桌面目标构建树、`apps/desktop/out` 和 `apps/desktop/dist` 镜像。使用 `--dry-run` 预览，
  `--keep-homes` 或 `--keep-builds` 保留对应内容；正式的 `data/user`、`node_modules`
  和 `.local/signing-private.pem` 默认保留。
- `build-macos-dev-gui.sh` 会把当前已提交和未提交修改复制到临时源码快照，使用一次性签名密钥和临时桌面 home，执行 runtime 构建、smoke test，然后启动 Electron GUI。
- `build-macos-release.sh` 要求 Git 工作区干净，不使用 `--new-key`，要求运行时私钥和 `APPLE_SIGNING_IDENTITY`，校验 `.app` 与 DMG，并生成包含 DMG、安装说明、构建信息、许可证和 SHA-256 的离线分发目录及 ZIP。脚本不会自动上传 GitHub。

脚本会自动安装缺失的项目级依赖：Web 脚本安装 Python requirements、editable
包、开发 extras 和 Web npm 包；桌面脚本安装 Electron npm 包，runtime 构建会
下载并安装目标 Python/Node 运行时及其库。`uv`、Node/npm、Apple 签名工具仍需
预先安装在系统中。三个脚本都支持 `--no-install-deps`，用于只检查、不安装。

生产脚本可以追加 `--notarize`，提交 Apple 公证并安装公证票据；用
`--output-dir PATH` 指定离线包输出目录，用 `--no-archive` 只生成目录、不生成 ZIP。
没有正式签名密钥时，可使用 `--local` 从当前工作区生成一次性核心签名的本地离线包；
它不会修改主工作区的正式公钥，也不要求 Developer ID，但不用于正式更新分发。
开发 GUI 脚本可以用
`--skip-tests` 跳过桌面 Electron 测试，用 `--keep-snapshot` 保留临时源码快照，
用 `--keep-home` 保留默认创建的临时桌面 home。未指定 `--home` 时，退出后会自动
删除临时桌面 home。

## 选择最快的开发循环

| 修改内容 | 需要执行的流程 |
| --- | --- |
| `apps/desktop/src` 中的 Electron Shell 或窗口行为 | `npm test`，然后 `npm start` |
| 桌面测试夹具或构建脚本 | 运行对应的 `node --test`，再执行所属的 build 或 smoke 命令 |
| Python 后端 | `build:runtime`，然后 `npm start` 或 `smoke` |
| Web 前端 | Web 检查、`build:runtime`，然后 `npm start` 或 `smoke` |
| Python/Node 版本或目标元数据 | `build:runtime`、`smoke`、`package` |
| `.app`、DMG 打包或签名 | `package` |

`npm start` 会启动 Electron Shell，并使用
`.local/macos-arm64/seed/runtime.json` 中的本地运行时。生成这个 seed 后，
`npm start` 是测试原生菜单、窗口和缩放最快的方式。只有测试实际 `.app`
或 DMG 时才需要执行 `package`。

## 构建本地运行时

桌面运行时构建脚本使用 `git archive HEAD` 获取源码，因此**不会**打包未提交
或未跟踪的修改。构建前先提交需要测试的代码：

```bash
git add -A
git commit -m "test: local desktop build"
cd apps/desktop
npm run check
npm test
npm run build:runtime -- --target macos-arm64
```

第一次构建完成后，可以使用隔离数据目录快速启动 GUI：

```bash
export OPEN_DEEPTUTOR_TEST_HOME="$(mktemp -d /tmp/deeptutor-desktop-test.XXXXXX)"
npm start
```

UI 测试应使用全新的临时 home，不要指向已有学习者的数据。应用不会读取仓库
根目录下的 `.env` 文件。

测试本地重复构建时要注意同版本更新规则：只有内置运行时的 `coreVersion`
高于当前活动运行时，Shell 才会自动试用新运行时。因此，同一个 DeepTutor
版本换一个新 commit 重新构建时，新包可能已经安装，但应用仍继续使用旧的
活动核心。使用全新的 `OPEN_DEEPTUTOR_TEST_HOME` 可以避开这个歧义。

## Smoke Test 和打包

在 `PATH` 中没有开发工具的情况下，启动真实捆绑运行时：

```bash
npm run smoke -- --target macos-arm64
```

然后生成 Apple Silicon 应用和 DMG：

```bash
npm run package -- --target macos-arm64
```

原始构建产物写入 `apps/desktop/out`：

```text
out/Open DeepTutor.app
out/Open-DeepTutor-MacOS-Apple-Silicon-v<version>.dmg
```

生产脚本还会在 `apps/desktop/dist` 生成可直接分发的离线包：

```text
apps/desktop/dist/Open-DeepTutor-MacOS-Apple-Silicon-v<version>/
apps/desktop/dist/Open-DeepTutor-MacOS-Apple-Silicon-v<version>-offline.zip
apps/desktop/dist/Open-DeepTutor-MacOS-Apple-Silicon-v<version>-offline.zip.sha256
```

使用 `--local` 时，目录和 ZIP 名称会带 `-local` 后缀，并在 `BUILD_INFO.json`
中标记 `signingMode: local-throwaway-core`。

离线目录包含 DMG、`INSTALL.txt`、`BUILD_INFO.json`、`SHA256SUMS`、许可证和第三方声明。
生成后由你自行决定是否上传 GitHub、网关或其他分发渠道。

直接启动打包后的应用：

```bash
open "out/Open DeepTutor.app"
```

如果要在隔离数据目录中测试打包后的 GUI，应直接启动可执行文件，确保
`OPEN_DEEPTUTOR_TEST_HOME` 能传递进 Electron 进程：

```bash
export OPEN_DEEPTUTOR_TEST_HOME="$(mktemp -d /tmp/deeptutor-desktop-test.XXXXXX)"
"out/Open DeepTutor.app/Contents/MacOS/Open DeepTutor"
```

## 本地签名

正式核心包使用 `assets/runtime-public.pem` 对应的私钥签名。将私钥放在：

```text
.local/signing-private.pem
```

也可以通过 `OPEN_DEEPTUTOR_SIGNING_KEY` 提供私钥。

`--new-key` 会创建一次性签名身份：

```bash
npm run build:runtime -- --target macos-arm64 --new-key
```

只能在一次性的源码副本中使用 `--new-key`。在主工作区执行它会轮换已跟踪的
`assets/runtime-public.pem`，导致已经安装的运行时和已发布应用互相拒绝对方
的核心包。除非设置了 `APPLE_SIGNING_IDENTITY`，本地应用使用 ad-hoc 签名，
不是经过 Apple 公证的发布产物。

## 验证

开发过程中先运行针对性测试：

```bash
npm test
node --test test/content-zoom-native.test.mjs
```

原生 Electron 缩放测试会在 macOS 和 Windows 上启动临时 Electron 窗口，
覆盖答题卡片顺序、viewport 和 DPR 缩放、刷新、键盘/滚轮缩放以及冷启动。

从仓库根目录运行 Python 针对性测试：

```bash
python -m pytest tests/services/session/test_turn_runtime.py
```

从仓库根目录运行 Web 检查：

```bash
cd web
npm run typecheck
npm run test:node
npm run test:unit
npm run lint
```

打包前最后运行：

```bash
npm run smoke -- --target macos-arm64
```

然后启动打包后的应用。只有 `package` 成功并不能证明捆绑运行时可以启动、
提供 UI/API 流量并正常退出；这些行为需要由 smoke test 和实际启动共同确认。

## 构建目录职责

- `src/`：Electron Shell、原生菜单、进程管理和平台无关行为。
- `platforms/macos-arm64/`：目标运行时版本和 DMG 打包。
- `scripts/`：运行时组装、封存、smoke test 和打包编排。
- `test/`：Shell/构建单元测试和原生 Electron 测试夹具。
- `.local/<target>/`：下载的运行时、构建目录和封存后的 seed。
- `out/`：打包后的应用和可下载归档。

不要提交 `.local`、`out`、运行时日志和测试 home。仓库级检查见
[测试文档](../docs-for-dev/TESTING.md)，产品安装和使用方式见
[中文主 README](../../assets/README/README_CN.md)。
