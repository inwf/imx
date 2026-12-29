# 开发说明

## 编译

在 Linux 5.9 或更新版本上安装[项目指定的 Zig](../.zig-version)、Bash、curl 和 GNU tar。以下命令在仓库根目录运行。

```bash
bash scripts/fetch-dependencies.sh
zig build
./zig-out/bin/imx -v
```

调试时使用 `zig build -Doptimize=debug`。交叉编译 ARM64 时，将输出放在独立目录，以便继续运行本机测试。

```bash
zig build -Dtarget=aarch64-linux-musl -Dcpu=baseline --prefix zig-out/aarch64
```

从源码安装到系统目录时，Fish 还需要在系统搜索路径中找到补全文件。其他 shell 的加载方法见[补全设置](usage.md#tab-补全)。

```bash
sudo zig build --prefix /usr/local
sudo install -D -m 644 src/completions/fish.fish /usr/share/fish/vendor_completions.d/imx.fish
```

## 测试与贡献

本机测试需要 uv、Python 3.12 或更新版本、bash-completion、Zsh、Fish、Vim、GNU coreutils、GNU findutils、sudo 和 util-linux。系统安装测试在独立挂载环境中使用真实的普通用户，需要允许挂载文件系统。完整检查还需要 ShellCheck 和 actionlint。

```bash
ARCH="$(uname -m)" bash scripts/ci-check.sh
```

单独复测窗格退出或从 v0.4.1 升级时，可以运行对应命令。升级测试需要先将旧版本的安装包解压到 `work/compat-v0.4.1/`。

```bash
mkdir -p work/runtime
export TMPDIR="$PWD/work/runtime"
uv run --frozen --project tests pytest -q tests/test_panes.py -k exiting_pane
uv run --frozen --project tests python tests/legacy_upgrade.py --legacy-prefix work/compat-v0.4.1
```

报告问题时，请附上 `imx -v`、系统和终端信息、复现命令及相关的 `session-<name>.log`。测量方法见[性能说明](performance.md)。

## 版本发布

发布前检查[更新说明](../CHANGELOG.md)是否覆盖上次发布以来的用户可见变化。使用[通过检查的主分支提交](../.github/workflows/release.yml)创建版本标签。上传中断后，可以在 GitHub Actions 中重新执行失败的任务，继续填写已有草稿。
