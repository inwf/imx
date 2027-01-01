<div align="center">
  <img src="docs/assets/logo.svg" alt="imx 标志" width="80" height="80" />
  <h1>imx</h1>
  <p><strong>让终端会话持续运行。</strong></p>
  <p>面向 Linux 的轻量终端会话管理工具。<br />断开连接后程序继续运行，重新连接即可恢复屏幕和保留的历史。</p>
  <p>
    <a href="#快速开始"><strong>快速开始</strong></a> ·
    <a href="#工作方式">工作方式</a> ·
    <a href="#资源占用">资源占用</a> ·
    <a href="#文档">文档</a> ·
    <a href="README.md">English</a>
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-3b7c57?style=flat-square" alt="MIT 许可证" /></a>
    <a href="install.sh"><img src="https://img.shields.io/badge/Linux-x86__64%20%7C%20ARM64-FCC624?style=flat-square&logo=linux&logoColor=black" alt="Linux，支持 x86_64 和 ARM64" /></a>
    <a href=".zig-version"><img src="https://img.shields.io/badge/Zig-0.17.0-F7A41D?style=flat-square&logo=zig&logoColor=white" alt="Zig 0.17.0" /></a>
    <a href="https://github.com/inwf/imx/releases"><img src="https://img.shields.io/github/v/release/inwf/imx?style=flat-square" alt="最新版本" /></a>
  </p>
</div>


## 为断开连接后继续运行的会话准备

关闭终端窗口或断开 SSH 连接后，会话中的 shell 和程序继续在主机上运行。imx 在你回来时恢复屏幕和保留的历史。

每个会话拥有独立的后台进程，内部运行一个事件循环线程。后台在所属会话创建时启动，在该会话及其连接结束后退出。空闲时通过 `epoll` 等待内核事件。某个后台暂停或崩溃时，其他会话仍然可用。

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>保留会话</h3>
      关闭终端或断开 SSH 连接后，shell 和其中的程序继续运行。
    </td>
    <td width="33%" valign="top">
      <h3>恢复现场</h3>
      重新连接时恢复屏幕、颜色和保留的历史，Vim 等全屏程序保持离开时的状态。
    </td>
    <td width="33%" valign="top">
      <h3>查看输出</h3>
      在任意终端通过 <code>imx cat</code> 以纯文本读取会话保留的历史和当前屏幕。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>共享连接</h3>
      多个终端可以同时进入同一个会话。使用 <code>imx read</code> 只读查看输出和历史，保持程序输入和终端尺寸。
    </td>
    <td valign="top">
      <h3>会话提示符</h3>
      开启一个选项，新启动的 Bash、Zsh 和 Fish 会在原有提示符前显示 <code>[dev]</code>，保留原来的路径、颜色和主题。
    </td>
    <td valign="top">
      <h3>Tab 补全</h3>
      在 Bash、Zsh 和 Fish 中补全命令和当前会话的名称，补全文件由安装脚本放到位。
    </td>
  </tr>
  <tr>
    <td valign="top">
      <h3>一个配置文件</h3>
      首次使用时自动创建包含会话提示符、补全和 <code>CREATED</code> 时间格式的 TOML 文件。<a href="config.example.toml">完整配置模板</a>还说明了自定义快捷键，各项均有中英文注释。语法、选项名称和取值类型都会检查。
    </td>
    <td valign="top">
      <h3>会话隔离</h3>
      每个会话由独立后台进程管理，内部运行一个事件循环线程。某个后台暂停或崩溃时，其他会话仍然可用。
    </td>
    <td valign="top">
      <h3>直接安装</h3>
      发布文件是 x86_64 和 ARM64 的 musl 静态可执行文件，附带补全文件。安装脚本自动选择架构并校验 SHA256，<code>imx update</code> 升级现有安装。
    </td>
  </tr>
</table>

## 快速开始

### 1. 安装

要求 **Linux 5.9 或更新版本**，支持 **x86_64** 和 **ARM64**。安装脚本需要 Bash、curl、GNU tar、GNU coreutils 和 GNU findutils。

```bash
curl -fsSL https://github.com/inwf/imx/releases/latest/download/install.sh | bash
```

| 安装内容   | 位置                                                         |
| ---------- | ------------------------------------------------------------ |
| 可执行文件 | `/usr/local/bin/imx`                                         |
| 许可证     | `/usr/local/share/licenses/imx/`                             |
| 补全文件   | `/usr/local` 下的 `share/bash-completion/`、`share/zsh/` 和 `share/fish/` |

默认情况下，只要 `PATH` 包含 `/usr/local/bin`，脚本就安装到 `/usr/local`。当 `PATH` 缺少该目录且包含 `/usr/bin` 时，安装到 `/usr`。写入系统目录需要管理员权限时会调用 `sudo`。安装后执行 `imx -v` 确认版本。

安装和 `imx update` 会以英文显示获取版本、下载、校验、解压和安装阶段的状态。标准错误输出连接终端时，软件包下载会显示实际百分比的进度条，通过 `curl ... | bash` 安装也可以显示。将标准错误输出重定向到日志时，状态消息使用普通文本行。需要管理员权限时，会在运行 `sudo` 前显示提示。

安装后启动新的 shell 即可加载补全。Bash 4.4 或更新版本需要启用 `bash-completion`，Zsh 需要初始化 `compinit`，Fish 会自动加载。手动加载补全和自定义前缀的设置见[使用说明](docs/usage.md#tab-补全)。

<details>
<summary><strong>指定安装目录或版本</strong></summary>


通过 `IMX_PREFIX` 指定其他安装前缀。该前缀的 `bin/` 目录需要已经位于 `PATH` 中，也可以通过完整路径调用可执行文件：

```bash
curl -fsSL https://github.com/inwf/imx/releases/latest/download/install.sh | IMX_PREFIX="$HOME/apps/imx" bash
"$HOME/apps/imx/bin/imx" -v
```

安装指定版本时，在下载地址和安装参数中填写相同的版本号，例如 `v0.24.2`。

```bash
curl -fsSL https://github.com/inwf/imx/releases/download/v0.24.2/install.sh | bash -s -- v0.24.2
```

安装脚本把许可证和补全文件安装到相同前缀下，并在完成后删除下载和解压产生的临时文件。系统安装会同时在 `/usr/local` 和 `/usr` 下提供 Fish 补全文件。使用自定义前缀时，Bash 和 Fish 通过 `XDG_DATA_DIRS` 查找补全文件，Zsh 通过 `fpath` 查找。

</details>

<details>
<summary><strong>从源码编译</strong></summary>


需要 **Zig 0.17.0**、Bash、curl 和 GNU tar。构建准备脚本通过 HTTPS 源码归档获取固定版本的编译依赖，并校验 Zig 包哈希。Zig 会下载并校验 `build.zig.zon` 中固定版本的其余依赖。

```bash
git clone https://github.com/inwf/imx.git
cd imx
bash scripts/fetch-dependencies.sh
zig build
./zig-out/bin/imx attach dev
```

默认生成使用 musl 的静态可执行文件，并把补全文件写入 `zig-out/share/`。编译模式、交叉编译、测试和 GitHub Actions 见[开发说明](docs/development.md)。

</details>

### 2. 打开窗格或创建会话

在交互式终端中执行 `imx`，即可打开带边框的普通 shell 窗格，继承当前工作目录和环境变量。按 **Alt+D** 左右分屏，按 **Alt+Shift+D** 上下分屏。关闭普通窗格时，其中的程序也会终止。

如果需要让程序在断开连接后继续运行，可以在外层终端或普通 shell 窗格中创建命名会话。

```bash
imx attach dev
```

照常运行命令。关闭终端、断开 SSH 连接或按下默认快捷键 **`Alt+\`** 会分离当前连接，shell 和其中的程序继续运行。可以通过配置文件中的 `keybindings.detach` 修改快捷键。

应用启用 Kitty 键盘协议或 xterm 的 modifyOtherKeys 模式时，该快捷键同样有效。启用括号粘贴模式时，粘贴内容会原样传递，不会触发快捷键。

### 3. 返回会话

```bash
imx attach dev   # 重新连接，恢复屏幕和历史
imx ls           # 查看全部会话
imx select       # 实时预览并选择会话
imx cat dev      # 在任意终端读取保留的输出
imx kill dev     # 终止会话
```

重新连接会恢复屏幕、颜色和保留的历史，Vim 等全屏程序保持离开时的状态。

使用 `imx read dev` 可以只读连接已有会话。键盘输入、粘贴内容、鼠标事件和观察窗口的尺寸变化都不会影响会话中的程序。**PageUp/PageDown** 和 **方向键上下** 浏览保留的历史，**Home** 前往历史起点，**End** 跟随实时输出，**方向键左右** 水平移动视图。源终端大于观察窗口时，视图跟随程序光标。底部显示只读状态。按下 **q** 或 **Esc** 退出观察并保留会话；**Alt+W** 和分离快捷键也会保留会话。在会话内部执行时，当前连接切换为只读模式，目标名称与当前名称相同时同样有效。

退出或分离时会恢复正常的终端显示和输入模式，将原来的画面移入历史记录，并从左上角显示外层 shell 提示符。分屏时只影响退出会话的窗格；关闭最后一个窗格后，外层终端也从左上角显示提示符。

在 `dev1` 内执行 `imx attach dev2`，当前终端会切换到 `dev2`，两个会话的程序和历史继续保留。目标不存在时，使用当前目录、环境变量和 `$SHELL` 创建。执行 `imx attach dev1` 可以返回，其他连接到 `dev1` 的终端继续保持连接。连接选择、错误处理和版本要求见[切换会话](docs/usage.md#切换会话)。

`imx select` 打开会话列表、当前工作目录和实时预览。使用 **↑/↓** 或 **j/k** 移动选项，使用 **Enter** 或**空格**进入会话，使用 **Esc** 或 **q** 取消选择。设置 `panes.mouse = true` 后，可以单击会话进行选择和预览，双击进入会话，也可以在列表区域使用滚轮切换选项。在预览内容区域使用滚轮可以浏览保留的历史，每次移动三行。向上滚动时暂停实时跟随，滚回底部时恢复。各个预览连接独立保存历史位置，新增输出和窗口大小变化时保持正在查看的位置；切换会话后显示该会话的实时预览。历史滚动需要由支持此功能的版本启动会话后台。在会话内部确认选择会切换当前连接。仅预览选中的会话，每秒最多刷新 10 次，空闲画面停止刷新。预览保持会话尺寸和连接数量。目录过长时会在列表行内裁剪。详细行为见[交互选择会话](docs/usage.md#交互选择会话)。

打开或更新会话列表时查询各个目录，切换选择或预览更新时刷新选中会话的目录；空闲时停止查询。终端宽度不足 20 列时隐藏目录列。

> [!IMPORTANT]
> 会话和历史保存在内存中。后台进程退出会释放所属会话，主机重启会释放全部会话。

### 4. 分屏

执行 `imx` 会打开标题为 `0: shell` 的窗格。在任意窗格内再次执行 `imx`，效果与 `imx ls` 相同，列表中只显示命名会话。

按下 **Alt+D** 将当前窗格左右分屏，按下 **Alt+Shift+D** 将当前窗格上下分屏。Alt 对应 macOS 的 Option。新窗格在当前聚焦窗格的工作目录启动普通 shell。高亮边框表示当前聚焦窗格。

在普通 shell 窗格内执行 `imx attach <name>` 可以连接会话。窗格标题会显示会话名称，分离后返回该窗格的普通 shell。如果从外层终端通过 `imx attach <name>` 进入分屏界面，并且只剩下初始窗格，分离后会返回外层终端。

新窗格查询目录和启动 shell 时，标题显示 `starting`。其他窗格仍可操作，期间输入的内容会排队等待新 shell 启动。启动过程的总时限为两秒；失败时关闭这个新窗格并显示原因。按下 Alt+W 也可以取消正在启动的窗格。

使用 **Alt+方向键** 聚焦相邻窗格。窗格编号从 **0** 开始，**Alt+0** 至 **Alt+9** 对应窗格标题中的编号。关闭窗格后其他窗格的编号保持不变，新窗格复用最小的空闲编号。指定方向没有相邻窗格或编号不存在时保持当前焦点。普通 shell 窗格也可以通过这些快捷键聚焦；编号大于 9 时使用方向快捷键，开启鼠标模式后也可以点击聚焦。

使用 **Alt+Z** 将当前窗格临时放大到整个界面，边框显示双实线，标题显示 `[zoom]`；再次使用恢复单实线边框及原有布局、比例和焦点。其他窗格保留各自的终端尺寸并继续接收输出。放大期间缩放终端窗口会保持放大，恢复分屏时按照原比例重新计算布局。切换到其他窗格、继续分屏、使用窗格尺寸调整快捷键或关闭当前窗格时，会先恢复分屏布局。只有一个窗格时，该快捷键保持当前显示。

使用 **Alt+Shift+方向键** 向箭头方向扩大当前窗格；使用 **Alt+Ctrl+方向键** 将相反方向的边界沿箭头方向移动，缩小当前窗格。例如，Alt+Shift+上方向键将上边界向上移动，Alt+Ctrl+下方向键将上边界向下移动。每次将选中的分隔线移动一列或一行，关闭鼠标模式时同样有效，调整过程中保持焦点，并通知程序更新终端尺寸。

键盘和鼠标都根据窗格的当前位置确定调整范围，分屏顺序不影响操作。在 T 形交点处，共用一条连续边界的窗格一起调整，保持每个窗格为矩形。使用键盘调整时，遇到窗口外边界或达到最小尺寸后停止移动。每个窗格至少保留包含边框的 12 列、5 行。终端窗口缩放时保留调整后的比例，间距保持固定。

鼠标模式默认关闭（`panes.mouse = false`）。普通 shell 中可以直接拖动建立终端本地选区，再使用终端的复制快捷键，例如 iTerm2 的 Command+C。本地选区可能跨越多个窗格。设置 `panes.mouse = true` 后启用鼠标点击聚焦、滚轮浏览窗格历史、拖动分隔线和窗格内文字选择；修改后在当前界面执行 `imx reload` 生效。窗格内程序主动请求的鼠标输入仍然有效；关闭鼠标模式时，只向当前聚焦窗格传递鼠标事件。在 iTerm2 中，程序使用鼠标时可以通过 Option+拖动建立本地选区。

开启鼠标模式后，在分隔线两侧的边框上避开角落，或在中间的空白区域按住鼠标左键拖动，即可调整相邻窗格的大小。即使鼠标越过边框端点，也会继续调整原来的分隔线。窗格内的程序实时获得新的终端尺寸。调整范围取决于当前布局，与分屏顺序无关。

- **同时调整两排或两列**。四个窗格排成两行两列时，向右拖动竖向分隔线的下半段可以单独加宽左下窗格。按住 **Alt** 左右拖动十字交点可以同时调整两排的宽度，上下拖动可以同时调整两列的高度。终端需要将 Alt 加拖动的鼠标事件传递给 imx。
- **占满窗口一侧**。将角落窗格的内边框拖到对面的窗口边缘。例如，把左下窗格的上边框拖到窗口顶部，窗格就会占满左侧。

拖动窗格的**任意一个角**即可移动窗格。可以从角点开始拖动，也可以从沿水平边框延伸的 2 列或沿垂直边框延伸的 1 行开始拖动。原窗格显示青色双线边框，目标窗格中的高亮区域默认为蓝紫色，范围会随鼠标位置变化。

- 拖到目标窗格的中央区域或正好停在角点上，整个内容区高亮并显示 `↔ Swap`。松开鼠标后，两个窗格交换位置。
- 拖到目标窗格的边缘附近，对应的半个内容区高亮。例如，目标窗格为 50 列、15 行时，左右各 5 列、上下各 2 行都可以触发方向预览，范围包含边框。边框显示 `← Move left`、`→ Move right`、`↑ Move above` 或 `↓ Move below`。松开鼠标后，两个窗格均分可用空间。空间不足时显示红色的 `NO ROOM`，布局保持原状。

需要取消时，将鼠标移回原窗格或移到窗格之间的空白区域，松开鼠标左键即可。每个窗格保留原有编号、shell、会话和历史记录。

使用鼠标左键双击分隔线的任意一侧边框或中间的空白区域，可以让点击位置两侧的窗格等宽或等高。例如，三个窗格分别占 60、30、30 列，双击第一条分隔线后会变为 45、45、30 列。多个窗格共用同一条分隔线时，共用的边框会一起移动，同时保留各窗格的最小尺寸。

`panes.horizontal_gap` 设置左右相邻窗格边框之间的空白列数，`panes.vertical_gap` 设置上下相邻窗格边框之间的空白行数。默认均为 `0`，接受 `0` 至 `255` 的整数。终端缩放时保持固定间距，开启鼠标模式后可以拖动间距区域调整大小。执行 `imx reload` 后应用到已有和新建分屏。

开启鼠标模式后，在文字上拖动鼠标可以高亮选择当前窗格内的文字。双击选择单词，三击选择整行，拖动到窗格顶部或底部之外可以滚动选择历史内容。程序接管鼠标时仍然接收鼠标事件，按住 Shift 拖动可以选择文字。键盘上报模式跟随当前聚焦的程序，普通 shell 保持正常的输入法文本输入。

按下 **Alt+C** 复制当前聚焦窗格的选中文字，并保留高亮。复制保留中文、组合字符、缩进和实际换行，合并屏幕自动折行，省略窗格边框和文字样式。外层终端需要支持并允许 OSC 52 写入剪贴板，通过 SSH 连接时同样有效。单纯鼠标选择保持剪贴板内容，没有选中文字时复制快捷键也保持剪贴板内容。

在分屏界面中按下 **Alt+A**，全选当前聚焦窗格保留的历史和屏幕内容，随后按 **Alt+C** 复制。关闭鼠标模式、临时全屏时同样有效。全屏程序选择其当前屏幕；只读窗格选择源内容及保留的历史，保持源会话尺寸和输入不变。全选操作只建立选区，剪贴板保持原内容。

每个窗格都可以继续分屏。开启鼠标模式且程序没有接管鼠标时，滚轮用于查看该窗格的历史。按下 **Alt+W** 关闭当前聚焦的窗格。对于可写会话，底边框默认会显示会话名称并请求确认。按下 **Enter** 会终止该会话及其中的程序，并断开其他客户端。按下 **Esc** 可以取消。设置 `panes.confirm_session_close = false` 后，按下 **Alt+W** 会立即终止会话。需要保留会话时，使用分离快捷键（默认 `Alt+\`）。关闭只读窗格会保留会话。关闭普通 shell 窗格时，其中的程序也会终止。在普通 shell 提示符下输入 `exit`，或者在命令行为空时按下 `Ctrl+D`，同样可以关闭窗格。最后一个窗格关闭后退出分屏界面。

普通模式下，关闭终端会丢弃布局并终止窗格中的普通 shell，命名会话继续运行。可以通过 `keybindings.split_right`、`keybindings.split_down` 和 `keybindings.close_pane` 修改快捷键。

### 5. 断开后恢复分屏布局

在外层终端运行 `imx ws dev`，底部边框正中会显示 `[dev]`。新工作区和 **Alt+D**、**Alt+Shift+D** 分出的窗格都启动普通 shell。它们不会出现在 `imx ls` 中。在同一界面切换工作区时，普通 shell 和其中的程序会继续运行。

要让程序在离开工作区或断开 SSH 后继续运行，先在对应窗格执行 `imx attach api`，再启动程序。下次运行 `imx ws dev` 时，imx 会恢复布局和焦点，重新连接仍在运行的会话，并在其余普通窗格启动新的 shell。

```bash
imx ws            # 列出已保存的工作区
imx ws dev        # 打开或返回 dev
imx ws leave      # 离开工作区，结束本地 shell，保留命名会话
```

按 **Alt+S** 打开工作区选择器，再按 **Tab** 可以选择已有会话，直接添加到新窗格。其他终端同时进入同一工作区时默认只读，普通窗格显示 `Local shell`。在选择器中选中工作区并按 **t** 可接管，原编辑客户端会离开该工作区，接管端会启动新的普通 shell。

同一会话可以出现在多个工作区。**Alt+W** 默认需要确认，确认后会终止可写会话，影响所有连接。仅分离当前连接请用 **`Alt+\`**。

工作区文件保存布局和会话引用。主机重启后布局仍在，之前的进程已经结束。共享、只读连接和异常恢复见[命名工作区](docs/usage.md#命名工作区)。

### 6. 按需配置

执行 `imx`、`imx ls`、`imx list`、`imx attach <name>`、`imx read <name>` 或 `imx ws <name>` 时，如果 `~/.config/imx/config.toml` 不存在，程序会自动创建配置文件。文件包含会话名称提示、补全、`CREATED` 格式和窗格设置，并提供中英文注释。设置了非空的 `XDG_CONFIG_HOME` 时，文件创建在 `$XDG_CONFIG_HOME/imx/config.toml`。已有文件保留原有内容和权限。

自动生成的配置文件包含以下默认设置：

```toml
[prompt]
show_session = true

[list]
created_format = "%m-%d %H:%M:%S"

[completion]
enabled = true

[workspace]
show_name = true
name_color = "#969CD5"

[panes]
mouse = false
confirm_session_close = true
focused_border_color = "#969CD5"
move_source_color = "#54E1CE"
move_target_color = "#969CD5"
move_blocked_color = "#FF8987"
move_preview_opacity = 25
```

[完整配置模板](config.example.toml)列出全部选项并提供简短的中英文注释，已启用的配置项采用内置默认值。需要自定义快捷键时，把对应的 `[keybindings]` 配置加入自己的文件即可。详细行为和生效时机见下文及[使用说明](docs/usage.md#配置文件与会话提示符)。

修改窗格设置或快捷键后，在当前界面的会话或普通 shell 窗格中执行：

```bash
imx reload
```

该命令重新加载当前界面的全部快捷键、工作区名称显示和窗格设置，包括移动预览的配色和不透明度。只读窗格也会应用新设置。配置路径沿用界面启动时的设置，保留会话、历史、焦点、临时全屏状态和布局比例。配置错误或文件缺失时保留当前设置并报告错误，其他界面保持各自的设置。界面及其中的客户端需要支持重新加载。在会话内部执行时，还需要后台支持。详细行为见[重新加载配置](docs/usage.md#重新加载配置)。

- **`prompt.show_session`**：会话中新启动的 Bash、Zsh 和 Fish 在原有提示符前显示 `[dev] `，保留提示符原来的路径、颜色和主题。下一次执行 `imx attach` 时，程序把集成代码写入 shell 初始化文件，以 `# BEGIN imx shell integration` 和 `# END imx shell integration` 标记。改为 `false` 后再次进入会话即可移除。默认值为 `true`，省略该选项时也会启用。
- **`list.created_format`**：用 `strftime` 字段设置 `CREATED` 列的格式。默认显示为 `10-30 14:05:09`，`%Y-%m-%d %H:%M:%S` 会带上年份。
- **`completion.enabled`** 控制命令、会话名和工作区名称的 Tab 补全。默认值为 `true`。
- **`workspace.show_name`** 控制底部边框是否显示工作区名称，默认开启。**`workspace.name_color`** 设置名称颜色，默认 `"#969CD5"`。
- **`keybindings.workspace_select`**、**`workspace_previous`** 和 **`workspace_next`** 分别打开选择器、切换到上一个和下一个工作区，默认使用 Alt+S、`Alt+[` 和 `Alt+]`。
- **`panes.mouse`**：开启 imx 的鼠标聚焦、拖动分隔线、滚轮浏览历史、窗格内文字选择，以及 `imx select` 中的会话选择和预览历史滚动。默认值为 `false`，省略时也关闭；普通 shell 中的选择和复制交给终端处理。新打开的 `imx select` 会读取当前设置。
- **`panes.focused_border_color`**：使用 `"#RRGGBB"` 字符串设置聚焦窗格的边框和标题颜色，默认值为 `"#969CD5"`，省略时也使用此颜色。会话窗格和普通 shell 窗格均适用。
- **`panes.move_source_color`**、**`panes.move_target_color`** 和 **`panes.move_blocked_color`** 分别设置拖动角落时原窗格、目标预览和空间不足提示的颜色，格式均为 `"#RRGGBB"`。提示文字会根据背景颜色自动选择黑色或白色。
- **`panes.move_preview_opacity`** 设置目标颜色与原有背景混合时的不透明度，接受 `0` 至 `100` 的整数，默认值为 `25`。设为 `0` 时仅显示边框和提示，设为 `100` 时高亮区域的背景完全使用目标颜色。
- **`panes.horizontal_gap` / `panes.vertical_gap`**：分别设置相邻窗格边框之间的空白列数、空白行数。默认均为 `0`，接受 `0` 至 `255` 的整数。
- **`keybindings.split_right`**、**`keybindings.split_down`** 分别将当前窗格左右分屏、上下分屏，默认使用 Alt+D、Alt+Shift+D。macOS 使用 Option 键。新窗格继承当前目录并启动普通 shell。
- **`panes.confirm_session_close`** 控制关闭窗格并终止可写会话时的确认提示。按下 **Enter** 确认，默认值为 `true`。
- **`keybindings.close_pane`**：关闭当前聚焦的窗格，默认使用 Alt+W。关闭只读连接会保留会话。
- **`keybindings.zoom_pane`**：临时放大当前窗格，再次使用恢复原有布局，默认 Alt+Z。
- **`keybindings.select_all`**：全选当前聚焦窗格的内容，默认 Alt+A。修改后执行 `imx reload` 生效。iTerm2 需要把 Option 设置为发送 Esc+，才能向 imx 传递 Alt 快捷键。
- **`keybindings.copy_selection`**：复制窗格的选中文字，默认 Alt+C。例如 `copy_selection = { key = 'y', alt = true }` 使用 Alt+Y。Command+C 等由终端处理的快捷键，需要同时在终端配置中设置为向 imx 发送按键序列。
- **`keybindings.focus_left`**、**`focus_right`**、**`focus_up`**、**`focus_down`**：默认使用 Alt+方向键聚焦相邻窗格。**`keybindings.focus_0`** 至 **`focus_9`**：默认使用 Alt+0 至 Alt+9 聚焦编号 0 至 9 的窗格。
- **`keybindings.resize_left`**、**`resize_right`**、**`resize_up`**、**`resize_down`**：默认使用 Alt+Shift+方向键向箭头方向扩大当前窗格，将同侧边界移动一列或一行。
- **`keybindings.shrink_left`**、**`shrink_right`**、**`shrink_up`**、**`shrink_down`**：默认使用 Alt+Ctrl+方向键缩小当前窗格，将相反方向的边界沿箭头方向移动一列或一行。
- **`keybindings.detach`**：设置分离当前连接的快捷键。例如，`{ key = 'x', ctrl = true }` 表示 `Ctrl+x`，`{ key = 'F12' }` 表示 F12。`key` 接受单个字符或支持的按键名称；`ctrl`、`alt`、`shift`、`super` 使用布尔值，在显式配置的快捷键中默认为 `false`。ASCII 字母名称不区分大小写，需要 Shift 时设置 `shift = true`。同一连接切换会话时保留当前设置；重新加载后，同一界面中的新连接也会使用重新加载的快捷键。支持的按键名称及终端编码行为见[快捷键配置](docs/usage.md#快捷键配置)。

语法错误、未知选项和取值类型错误会在进入会话或查看列表时报告。错误信息包含配置文件路径；选项错误还会说明完整配置项名称及其要求。初始化文件的位置和修改方式见使用说明的[配置部分](docs/usage.md#配置文件与会话提示符)。

## 工作方式

`imx` 命令通过私有运行目录中各个会话的 Unix socket 与对应后台进程通信。每个后台持有所属会话的 PTY，并使用 Ghostty 的 `ghostty-vt` 库维护实时的终端状态，包括屏幕内容、颜色和历史。重新连接时把这份状态恢复到终端，`imx cat` 则把同一份状态转换为纯文本。

交互客户端为每个窗格管理一个 PTY 和一份终端状态。libvaxis 绘制窗格及其边框，Ghostty 按照各个窗格启用的终端模式编码键盘和鼠标输入。普通 shell 随该客户端结束。命名工作区会自动保存布局，每个会话后台各自独立运行。

| 命令                        | 功能                                     |
| --------------------------- | ---------------------------------------- |
| `imx`                       | 打开普通 shell 窗格。在 imx 内部执行或重定向输入、输出时，查看全部会话 |
| `imx attach dev`            | 创建或进入 `dev`；在会话内部执行时，将当前终端切换到 `dev` |
| `imx read dev`              | 只读连接已有 `dev`，在本地浏览历史，保持程序输入和终端尺寸 |
| `imx list`、`imx ls`        | 查看全部会话                             |
| `imx ws`                    | 列出已保存的工作区 |
| `imx ws dev`                | 创建、恢复或切换到工作区 `dev` |
| `imx ws leave`              | 离开当前工作区，保留其中的会话 |
| `imx ws takeover dev`       | 接管 `dev`，省略名称时接管当前工作区 |
| `imx ws rename dev work`    | 重命名无人连接的工作区 |
| `imx ws rm dev`             | 删除无人连接的工作区布局，保留会话 |
| `imx select`               | 交互选择会话并实时预览                   |
| `imx cat dev`               | 输出保留的历史和当前屏幕文字             |
| `imx detach`                | 在会话内部执行，分离该会话的全部连接     |
| `imx kill dev`              | 终止会话，包括 shell、前台作业和后台作业 |
| `imx rename work`           | 将当前会话重命名为 `work`               |
| `imx rename dev work`       | 将指定会话 `dev` 重命名为 `work`        |
| `imx update`                | 检查并在当前安装目录安装更新的发布版本   |
| `imx uninstall`             | 终止当前用户的会话并卸载                 |
| `imx -v`、`imx --version`    | 查看版本                                 |
| `imx help`、`imx --help`     | 查看帮助，也支持 `imx -h`                 |

每个命令都支持 `-h` 和 `--help`，例如 `imx attach --help`、`imx update --help`；`imx help attach` 显示相同的命令帮助。帮助和版本查询可以在非交互环境使用，并且不会读取配置或启动会话。以连字符开头的会话名称需要放在 `--` 后面，例如 `imx attach -- -dash`、`imx cat -- -dash` 和 `imx kill -- -dash`。Tab 补全支持帮助、版本选项以及 `--` 后面的会话名称。

会话的生命周期：

1. **进入。** 使用 `imx attach dev` 创建 `dev` 时，启动该会话的后台进程，并使用当前工作目录、环境变量和 `$SHELL` 运行 shell。进入已有会话时保留其状态。
2. **分离。** 关闭终端、连接断开、按下配置的快捷键（默认 `Alt+\`），或在会话内部执行 `imx detach`，会话都继续运行。
3. **返回或结束。** `imx attach dev` 恢复屏幕和历史；shell 退出或执行 `imx kill dev` 会结束会话。

会话列表依次包含 `NAME`、`PID`、`CLIENTS`、`CREATED`、`STATUS` 和 `DIRECTORY`。`CLIENTS` 同时统计可写连接和只读连接。终端输出根据标题和会话内容计算列宽，管道和重定向输出使用制表符分隔。`DIRECTORY` 显示会话 shell 当前的实际目录，随 `cd` 和目录重命名更新。特殊字符采用转义形式，以保持输出结构，详细规则见[会话列表](docs/usage.md#会话列表)。

`CREATED` 按后台进程的本地时区显示创建时间，默认格式为 `MM-DD HH:mm:ss`，例如 `10-30 14:05:09`。每次查看列表都会读取 `list.created_format`，修改后在下一次查询时应用到已有会话。重新进入会话时保留原来的创建时间。

列表并发查询后台，共享一秒查询期限。`STATUS` 显示 `running`、`unresponsive` 或 `error:<错误名称>`，无法获取的字段显示 `-`。连接后台和等待命令响应使用两秒超时。

`imx rename work` 修改当前会话名称，`imx rename dev work` 修改指定会话名称。程序、历史、目录、创建时间和连接继续保留，已连接的分屏立即更新标题。启用提示符集成时，Bash、Zsh、Fish 在下一次显示提示符时更新名称和 `IMX_SESSION`。目标名称已被使用时报告错误。详细行为和后台版本要求见[重命名会话](docs/usage.md#重命名会话)。

### 限制

| 项目     | 行为                                                         |
| -------- | ------------------------------------------------------------ |
| 会话名称 | 1–64 个 ASCII 字母、数字、句点、下划线和连字符；`.` 和 `..` 为保留名称 |
| 历史     | 10,000 行目标及 2 MiB 容量限制，按完整终端页面修剪           |
| 终端尺寸 | 最近进入的可写连接决定终端大小，最多 512 列、256 行。运行中遇到零尺寸或超出上限的尺寸时，工作区保留上次有效尺寸。 |
| 会话输入队列 | 每个会话最多 256 KiB。粘贴大段内容时，如果前台程序读取较慢，后台会暂停接收，等程序读走数据后继续。 |
| 后台输出队列 | 每个连接的容量上限至少为 256 KiB，按每个屏幕单元 128 字节计算，最多 16 MiB；内存按需分配。超过上限的连接会断开，会话继续运行 |
| 分屏绘制队列 | 最多 16 MiB，用于容纳完整屏幕更新；发送完成后继续绘制    |

分屏绘制按发生变化的行更新，复用 UTF-8 和帧输出缓冲。上一个画面发送完成后，焦点切换和当前窗格在按键后的首次输出可以立即刷新。后台连续输出按 16 毫秒的间隔合并。客户端空闲时等待事件。

外层终端支持超链接时，分屏、放大窗格、保留的历史和会话预览中的 OSC 8 超链接均可继续点击。

### Shell 集成

| Shell | 提示符集成位置                                               | 安装前缀下的补全文件                                         |
| ----- | ------------------------------------------------------------ | ------------------------------------------------------------ |
| Bash  | `~/.bashrc`，以及 `.bash_profile`、`.bash_login`、`.profile` 中首个可读的登录文件 | `share/bash-completion/completions/imx`                      |
| Zsh   | `$ZDOTDIR` 中的 `.zshrc` 和 `.zlogin`；未设置时使用 `$HOME`  | `share/zsh/site-functions/_imx` 和 `share/zsh/vendor-completions/_imx` |
| Fish  | `$XDG_CONFIG_HOME/fish/config.fish`，或 `~/.config/fish/config.fish` | `share/fish/vendor_completions.d/imx.fish`                   |

集成脚本和修改记录保存在 `~/.local/state/imx/shell/`。`imx attach` 只添加或移除每个初始化文件中带标记的片段，其他内容保持原样；手动修改过的片段会被报告，程序会停止处理。每次按下 Tab 补全会话名称时，客户端检查各个会话后台持有的文件锁。后台暂停期间仍可补全名称，后台退出时内核会自动释放文件锁。客户端使用原有协议查询旧版后台。

### 运行目录

运行目录按以下顺序选择：`$IMX_DIR`、`$XDG_RUNTIME_DIR/imx`、`~/.local/state/imx/run`。该目录仅属于当前用户（权限 `0700`），各个后台使用 `SO_PEERCRED` 检查连接用户。每个会话在该目录中拥有套接字 `session-<name>.sock`、启动锁文件 `session-<name>.lock` 和后台错误日志 `session-<name>.log`。会话运行期间，后台在独立文件 `session-<name>.live` 上持有记录锁。

| 变量              | 用途                                                         |
| ----------------- | ------------------------------------------------------------ |
| `HOME`            | 需要为绝对路径；保存运行目录记录，并提供默认的运行目录和配置目录 |
| `SHELL`           | 创建新会话时运行的 shell；未设置时使用 `/bin/sh`             |
| `IMX_SESSION`     | 当前会话名称，提示符集成会在重命名后更新此变量               |
| `IMX_SESSION_ID`  | imx 自动设置的内部会话标识，供命令在重命名后定位当前会话     |
| `IMX_WORKSPACE`   | 内部界面地址，供重载配置和工作区命令使用 |
| `IMX_DIR`         | 指定绝对路径的运行目录，优先于 `XDG_RUNTIME_DIR`             |
| `XDG_RUNTIME_DIR` | 未设置 `IMX_DIR` 时，使用该目录下的 `imx/`                   |
| `XDG_STATE_HOME`  | 将命名布局保存在该目录下的 `imx/workspaces/`，默认使用 `~/.local/state` |
| `XDG_CONFIG_HOME` | 存放 `imx/config.toml`，并决定 Fish 的配置目录               |
| `XDG_DATA_DIRS`   | Bash 和 Fish 在自定义前缀下查找补全文件                      |
| `ZDOTDIR`         | 选择 Zsh 提示符集成使用的初始化文件                          |
| `IMX_PREFIX`      | 安装脚本使用的安装前缀                                       |

## 更新和卸载

```bash
imx update
imx update --check
imx update --force
imx uninstall
```

`imx update` 检查最新发布版本，有更新时执行安装。版本相同时显示 `Already up to date`；本地版本更新时保留现有安装。`imx update --check` 只报告检查结果，不下载软件包、不创建配置和运行文件，也不请求管理员权限。检查成功返回状态码 0，包括发现可用更新的情况。`imx update --force` 强制安装最新发布版本，本地版本相同或更新时也会执行。`--check` 和 `--force` 不能同时使用。

安装使用当前安装前缀，自动选择架构并校验 SHA256，并固定使用版本检查得到的发布标签。可以在会话内部或外部执行更新。已有后台继续使用启动时的版本，保留程序和历史；新建的独立后台使用更新后的可执行文件。

从 v0.4.1 升级时，已有共享后台继续管理所在运行目录，直到其中的全部会话结束，后续创建的会话使用独立后台。过渡行为见[更新说明](docs/usage.md#更新)，客户端和后台的版本要求见[切换会话](docs/usage.md#切换会话)。

`imx uninstall` 终止当前用户的全部 imx 会话，删除可执行文件、安装的许可证和补全文件、配置文件、记录中的 shell 集成以及记录过的运行文件。工作区只清理当前状态目录中可识别且无人连接的布局。工作目录中的用户文件保留。

<details>
<summary><strong>更新和卸载涉及的内容</strong></summary>


- 更新保留当前安装前缀，系统目录、自定义 `IMX_PREFIX` 和通过符号链接运行的安装都可以识别。下载失败、取消下载、校验不一致或取消 `sudo` 授权时，安装和全部会话保持原状。安装结束或收到 SIGINT、SIGHUP、SIGTERM 时，程序清理下载和解压目录。
- 卸载使用 Linux session ID 和 pidfd 终止会话，随后清理 socket、锁文件、许可证和补全文件、配置文件、记录中写入 shell 初始化文件的集成片段，以及记录过的全部运行目录。通过符号链接运行时，实际可执行文件和调用使用的链接一并删除。手动修改过的集成片段会让卸载停止，并报告对应路径。
- 两个命令只处理当前用户。其他用户的会话和运行文件不受影响；系统安装的可执行文件、许可证和补全文件为共享文件。

</details>

## 资源占用

2026-11-01 在 x86_64 WSL2 Linux 上，使用支持独立会话后台及分屏的开发版本、默认编译模式和 80×24 终端测量：

| 空闲会话数量 | 后台内存（PSS） | 后台进程数量 | 后台线程数量 |
| ------------ | --------------- | ------------ | ------------ |
| 1            | 2.26 MiB        | 1            | 1            |
| 10           | 4.86 MiB        | 10           | 10           |
| 100          | 30.96 MiB       | 100          | 100          |

表中合计全部 imx 后台进程，shell 和会话程序单独占用内存。此次测量中，单个窗格的管理进程与连接进程合计约占 2.19 MiB PSS；100×30 终端中的两个窗格分别连接不同会话时，三个客户端进程合计约占 4.07 MiB。静态可执行文件约为 2.67 MiB。生成并处理 500,000 行输出（约 3.89 MB）耗时约 0.55 秒，占用后台 CPU 时间约 0.24 秒。上表各场景的 5 秒空闲采样中，后台 CPU 时间增量均为零；两个窗格的客户端空闲采样也没有记录到 CPU 时间增加。

另一个会话持续输出时，健康会话的 100 次命令响应中位数为 1.00 毫秒，最大值为 2.10 毫秒。存在暂停后台时，列表查询约耗时 1,003 毫秒。另在两个会话中分别测量 31 次名称补全。两个后台都正常运行时，中位数从 1.30 毫秒降至 1.15 毫秒；暂停其中一个后台时，从 251.88 毫秒降至 1.20 毫秒。

测量环境、容量限制和复测方法见[性能说明](docs/performance.md)。

2026-11-02 在 240×60 终端中，分别创建 2、4、8 个窗格，让其中一个窗格更新同一行文字 2,000 次，每次更新后等待 1 毫秒。每种布局测量三次，客户端 CPU 时间中位数分别为 0.21、0.21、0.23 秒，客户端 PSS 分别为 8.54、9.49、9.43 MiB。使用测试环境运行 `tests/benchmark_panes.py` 可以复测。

2026-11-03 在 240×60 终端的两个窗格之间切换焦点 200 次，三次测量的分屏管理进程 CPU 时间中位数为 0.18 秒。焦点切换复用窗格内容缓存，可见区域变化时重新绘制。使用 `tests/benchmark_focus.py` 可以复测。

同一环境下，对彩色终端画面的 238×50 实时预览进行 30 次更新，三次测量的传输数据中位数为 133,307 字节，后台 CPU 时间中位数为 0.01 秒。预览发送发生变化的行，并复用绘制缓冲区。使用 `tests/benchmark_select.py` 可以复测。

## 文档

| 内容                                                   | 文档                            |
| ------------------------------------------------------ | ------------------------------- |
| 英文介绍与快速开始                                     | [English README](README.md)     |
| 会话行为、配置、shell 集成、补全、历史、环境变量和卸载 | [使用说明](docs/usage.md)       |
| 资源限制、性能测量和复测方法                           | [性能说明](docs/performance.md) |
| 编译、测试、贡献和版本发布                             | [开发说明](docs/development.md) |

## 开发

```bash
bash scripts/fetch-dependencies.sh   # 准备编译依赖
zig fmt --check build.zig src   # 格式检查
zig build                       # 生成 zig-out/bin/imx 和补全文件
zig build test                  # 单元测试
mkdir -p work/runtime
TMPDIR="$PWD/work/runtime" uv run --frozen --project tests pytest -q tests   # 集成测试：真实 PTY、Bash、Zsh、Fish 和 Vim
```

集成测试启动真实 PTY、Bash、Zsh、Fish 和 Vim，并通过各个 shell 自身的加载机制测试补全。完整的测试环境要求、shell 脚本检查以及使用 `sudo` 的系统安装测试见[开发说明](docs/development.md)。

| 部分  | 使用的技术                                                   |
| ----- | ------------------------------------------------------------ |
| 核心  | Zig 0.17.0 · Ghostty `ghostty-vt` · tomlc17 · musl 静态编译 · `epoll`、`signalfd`、pidfd 和 PTY |
| Shell | Bash · Zsh · Fish · bash-completion                          |
| 测试  | Python 3.12+ · pytest · pexpect · pyte · uv                  |
| 发布  | GitHub Actions · SHA256 校验、附带补全文件的安装包 · `imx update` 复用的安装脚本 |

## 许可证

imx 使用 [MIT 许可证](LICENSE)。

imx 用到的第三方项目：

- [zmx](https://github.com/neurosnap/zmx)：终端历史格式化和状态恢复参考其实现，MIT 许可证。
- [Ghostty](https://github.com/ghostty-org/ghostty)：终端处理使用其 `ghostty-vt` 库，MIT 许可证。
- [tomlc17](https://github.com/cktan/tomlc17)：解析配置文件，MIT 许可证。
- [zig-clap](https://github.com/Hejsil/zig-clap)：解析命令行参数，MIT 许可证。

版权声明和全部第三方许可证见 [NOTICE](NOTICE) 和 [licenses/](licenses/)，其中包括 `ghostty-vt` 附带的库。

<p align="center"><sub>如果 imx 让你的会话持续运行，欢迎在 <a href="https://github.com/inwf/imx">GitHub</a> 上点亮 Star，让更多人发现它。</sub></p>
