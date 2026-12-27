@echo off
setlocal
if not defined RELAY_TOKEN (
  echo Set RELAY_TOKEN first.
  exit /b 1
)
python "%~dp0breeze_relay_server.py" --host 0.0.0.0 --port 7890 --breeze-url http://127.0.0.1:7860/v1/audio/speech --no-tunnel
