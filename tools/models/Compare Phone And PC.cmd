@echo off
title Compare MuseJRM on the phone and the PC
set "TRAINING=C:\Users\perso\.gemini\antigravity\scratch\whisper-turbo-finetune"
set "PYTHONDONTWRITEBYTECODE=1"
cd /d "%~dp0"
"%TRAINING%\.venv\Scripts\python.exe" "%~dp0compare_phone.py" "%TRAINING%"
if errorlevel 1 echo Something went wrong. Send Claude a screenshot of this window.
pause
