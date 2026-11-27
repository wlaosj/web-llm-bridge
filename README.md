# Web LLM Bridge

将本机已登录的 **Gemini 网页版**通过 Chrome MV3 扩展桥接为本地 **OpenAI 兼容 `/v1` API**（默认端口 `8799`），并附带可选的原生 macOS 菜单栏状态管理客户端。

## 核心特性

- **标准 OpenAI 协议兼容**：提供 `/v1/chat/completions`（支持 SSE 流式与非流式输出）及 `/v1/models`。
- **免开网页标签页**：Chrome MV3 扩展后台直调已登录会话，支持 `gemini-web`（复用滚动会话）与 `gemini-web-fresh`（每次新建会话）。
- **工具调用协议桥接**：内置 `<<<TOOL_CALL>>>` 结构化工具调用解析与透传，可直接配合 Hermes Agent、OpenAI SDK 等客户端使用。
- **200K 上下文元数据声明**：`/v1/models` 返回 `context_length: 200000` 与 `max_model_len: 200000`，兼容客户端前置校验。
- **macOS 菜单栏客户端（可选）**：原生 SwiftUI 菜单栏应用，支持一键启停服务、查看连接状态、复制扩展路径与开机自启。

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

- **仅支持文本与工具调用**：多模态图片内容目前尚未适配转发。
- **单用户串行**：服务内部通过请求锁串行调度，仅供个人本地开发测试，请勿用于高并发或自动化批量抓取场景。
- **合规声明**：本项目仅用于个人本地学习与接口协议适配研究，请遵守对应平台的使用条款与相关法律法规。

## License

[MIT](LICENSE)
