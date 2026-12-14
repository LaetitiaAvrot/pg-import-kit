@echo off
rem Starts Postgres in Docker and imports the file found in the "dump" folder.
cd /d "%~dp0"

docker version >nul 2>&1
if errorlevel 1 (
  echo Docker is not running. Start Docker Desktop, wait until it says "Engine running", then try again.
  pause
  exit /b 1
)

if not exist dump mkdir dump
if not exist logs mkdir logs

echo Starting Postgres (the first time this downloads the image, please wait)...
docker compose up -d --wait
if errorlevel 1 (
  echo.
  echo Postgres did not start. See TROUBLESHOOTING.txt, section "Docker problems".
  pause
  exit /b 1
)

rem tr removes Windows line endings from the script, in case the zip tool added them
docker compose exec -T db bash -c "tr -d '\r' < /kit/import.sh > /tmp/import.sh && bash /tmp/import.sh"

echo.
pause
