# Web LLM Bridge

> [!WARNING]
> **免责声明与风险提示（使用前必读）**
> - 本项目仅供个人本地学习、开发测试与 OpenAI 接口协议适配研究使用，**严禁用于商业服务、对外转售、高并发刷量或任何自动化批量抓取场景**。
> - 本项目基于本机浏览器已登录的网页会话运行，**使用第三方自动化或非官方桥接方式可能违反目标平台的服务条款（ToS），存在账号限流、风控甚至封号风险**。
> - 请严格控制请求频率（建议仅单人低频串行使用），并自行承担使用本项目所产生的一切账号风险与法律责任，作者不对任何账号异常或直接/间接损失承担责任。

将本机已登录的 **Gemini 网页版**通过 Chrome MV3 扩展桥接为本地 **OpenAI 兼容 `/v1` API**（默认端口 `8799`），并附带可选的原生 macOS 菜单栏状态管理客户端。

## 核心特性

- **标准 OpenAI 与 Anthropic 协议兼容**：同时提供 OpenAI `/v1/chat/completions`、`/v1/models` 以及 Anthropic `/v1/messages`（支持直接配置给 Claude Code CLI，无需额外转换网关）。
- **免开网页标签页**：Chrome MV3 扩展后台直调已登录会话，统一暴露标准模型 `gemini-web`（会话复用与强制轮换完全由浏览器扩展控制）。
- **多模态图片与工具调用**：支持 OpenAI `image_url`（base64 / HTTP 图片 URL）以及 `<<<TOOL_CALL>>>` 结构化工具调用解析与透传，可直接配合 Hermes Agent、OpenAI SDK 等客户端使用。
- **200K 上下文元数据声明**：`/v1/models` 返回 `context_length: 200000` 与 `max_model_len: 200000`，兼容客户端前置校验。
- **macOS 菜单栏客户端（可选）**：原生 SwiftUI 菜单栏应用，支持一键启停服务、查看连接状态、复制扩展路径与开机自启。

## 运行截图

<table>
  <tr>
    <td align="center"><b>macOS 菜单栏客户端</b></td>
    <td align="center"><b>Chrome MV3 扩展弹窗</b></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/macos-menubar.jpg" width="320" alt="macOS 菜单栏客户端" /></td>
    <td align="center"><img src="docs/screenshots/chrome-extension.png" width="320" alt="Chrome MV3 扩展弹窗" /></td>
  </tr>
</table>

## 目录结构

```text
web-llm-bridge/
├── server.py              # 本地 FastAPI 网关（默认监听 127.0.0.1:8799）
├── requirements.txt       # Python 依赖
├── extension/             # Chrome MV3 扩展
│   ├── manifest.json
│   ├── background.js
│   ├── popup.html
│   ├── popup.js
│   └── rules.json
└── macos/                 # 可选 macOS 原生菜单栏应用
    ├── main.swift
    ├── build_mac_app.sh
    ├── AppIcon.icns
    └── AppIcon_1024.png
```

## 快速开始

### 1. 启动本地网关

建议使用独立的 Python 虚拟环境：

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
python server.py
```

服务默认监听 `http://127.0.0.1:8799`。

### 2. 加载 Chrome 扩展

1. 打开 Chrome 浏览器，访问 `chrome://extensions/`。
2. 开启右上角 **开发者模式（Developer mode）**。
3. 点击 **加载已解压的扩展程序（Load unpacked）**，选择本项目的 `extension/` 目录。
4. 确保已在当前浏览器登录 [gemini.google.com](https://gemini.google.com/)，点击扩展图标确认连接状态为就绪。

### 3. 调用测试

```bash
curl http://127.0.0.1:8799/v1/models
```

```bash
curl http://127.0.0.1:8799/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gemini-web",
    "messages": [{"role": "user", "content": "你好"}],
    "stream": false
  }'
```

### 4. 构建 macOS 菜单栏应用（可选）

```bash
cd macos
./build_mac_app.sh
```

> 如本机存在可用的 Apple 开发者证书，脚本会自动检测并签名；也可通过 `SIGN_ID="Your Certificate" ./build_mac_app.sh` 手动指定。运行时支持通过 `WEB_LLM_BRIDGE_PYTHON` 环境变量指定虚拟环境中的 Python 解释器路径。

## 当前限制与注意事项

- **支持文本、图片与工具调用**：支持标准 `image_url`（每次提取最新用户消息中的最多 4 张图片）与工具调用；视频、音频等其他附件暂未适配。
- **单用户串行**：服务内部通过请求锁串行调度，仅供个人本地低频开发测试。

## License

[MIT](LICENSE)
