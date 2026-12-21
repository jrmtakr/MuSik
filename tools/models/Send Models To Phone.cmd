@echo off
title Send MuseJRM models to the phone
set "TRAINING=C:\Users\perso\.gemini\antigravity\scratch\whisper-turbo-finetune"
set "PYTHONDONTWRITEBYTECODE=1"
set "HF_TOKEN_PATH=%LOCALAPPDATA%\MuseJRM\hf_token"
if not exist "%LOCALAPPDATA%\MuseJRM" mkdir "%LOCALAPPDATA%\MuseJRM"
cd /d "%~dp0"
"%TRAINING%\.venv\Scripts\python.exe" "%~dp0upload_models.py" "%TRAINING%"
if errorlevel 1 echo Something went wrong. Send Claude a screenshot of this window.
pause
