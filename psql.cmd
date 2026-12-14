@echo off
rem Opens a SQL prompt on the imported database. Optional: psql.cmd databasename
cd /d "%~dp0"

docker compose exec db bash -c "tr -d '\r' < /kit/psql.sh > /tmp/psql.sh && bash /tmp/psql.sh %*"

echo.
pause
