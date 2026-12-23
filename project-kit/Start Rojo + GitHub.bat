@echo off
rem Double-click: runs Rojo and uploads this folder to GitHub at the same time.
rem Leave the window open while you work.
cd /d "%~dp0"
node tools\team-sync\team-sync.mjs --yes
pause
