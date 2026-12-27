# 自建 Windows Breeze 中转

先安装 Python 3 和 Breeze 推理环境。在第一个终端启动本地推理服务。

    python -m breeze_infer.api BreezeBlue/breeze-tts-2 --host 127.0.0.1 --port 7860

在 WindowsBreezeRelay 目录另开 PowerShell，生成随机访问令牌并启动中转。

    $env:RELAY_TOKEN = python -c "import secrets; print(secrets.token_urlsafe(32))"
    $env:RELAY_TOKEN
    .\start_relay.bat

将显示的令牌仅填入自己手机的 AI 配音工作台。每次执行生成命令都会更换令牌。请勿分享终端截图或提交配置文件。只允许受信任网络访问 TCP 7890。外网访问请使用私有网络或配置自己的 HTTPS 反向代理。启动脚本默认关闭临时隧道。

可选的信标与 SSH 配置模板均为空白。按需填写并去掉文件名中的 .example，私钥请保存在仓库外。启用信标会向指定 Gist 写入网络地址。请仅使用自己控制的端点及信标。
