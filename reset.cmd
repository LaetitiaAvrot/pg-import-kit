@echo off
rem Deletes the database and its data. The dump file itself is NOT touched.
cd /d "%~dp0"

echo This deletes the imported database from Docker. Your dump file stays in the dump folder.
echo Close this window to cancel.
pause

docker compose down -v
echo.
echo Done. Run import.cmd to start again.
pause
