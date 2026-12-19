@echo off
setlocal EnableExtensions DisableDelayedExpansion
chcp 65001 >nul

set "SCRIPT_DIR=%~dp0"
set "POWERSHELL=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "SCRIPT=%SCRIPT_DIR%Start-GoldFrite.ps1"
set "CONFIG=%SCRIPT_DIR%config.cfg"

if not exist "%POWERSHELL%" (
    echo [ERROR] Windows PowerShell 5.1 was not found.
    goto FAILED
)
if not exist "%SCRIPT%" (
    echo [ERROR] Start-GoldFrite.ps1 was not found next to this BAT file.
    goto FAILED
)
if not exist "%CONFIG%" (
    echo [ERROR] config.cfg was not found next to this BAT file.
    goto FAILED
)

rem Keep the linked-mod cache visible, including when no preparation is needed.
if exist "%SCRIPT_DIR%Mods\.download-cache\" attrib -h "%SCRIPT_DIR%Mods\.download-cache" >nul 2>nul

rem The checker is embedded and does not start Start-GoldFrite.ps1.
set "CHECK_CMD=$b=[Convert]::FromBase64String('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');$m=New-Object IO.MemoryStream(,$b);$g=New-Object IO.Compression.GZipStream($m,[IO.Compression.CompressionMode]::Decompress);$r=New-Object IO.StreamReader($g);$code=$r.ReadToEnd();Invoke-Expression $code"

echo [EMC Launch Bypass] Checking local configuration and prepared mods...
call :CHECK_STATE
if errorlevel 1 goto FAILED
if /i "%CHECK_STATUS%"=="READY" goto LAUNCH
if /i "%CHECK_STATUS%"=="PREPARE_ONLINE" goto PREPARE_ONLINE
if /i "%CHECK_STATUS%"=="PREPARE_OFFLINE" goto PREPARE_OFFLINE
if /i "%CHECK_STATUS%"=="COOLDOWN_BLOCKED" goto COOLDOWN_BLOCKED
echo [ERROR] Unknown checker status: "%CHECK_STATUS%"
goto FAILED

:PREPARE_ONLINE
echo [INFO] Update-check cooldown expired. Preparing mods and checking linked versions online...
"%POWERSHELL%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "PREPARE_EXIT=%ERRORLEVEL%"
if not "%PREPARE_EXIT%"=="0" goto PREPARE_FAILED
goto VERIFY_AFTER_PREPARE

:PREPARE_OFFLINE
echo [INFO] Cooldown is active. Preparing mods from the verified local cache...
"%POWERSHELL%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Offline
set "PREPARE_EXIT=%ERRORLEVEL%"
if not "%PREPARE_EXIT%"=="0" goto PREPARE_FAILED
goto VERIFY_AFTER_PREPARE

:VERIFY_AFTER_PREPARE
echo [INFO] Verifying the prepared mods folder...
call :CHECK_STATE
if errorlevel 1 goto FAILED
if /i "%CHECK_STATUS%"=="READY" goto LAUNCH
echo [ERROR] Preparation finished, but the local verification status is "%CHECK_STATUS%".
goto FAILED

:COOLDOWN_BLOCKED
echo [ERROR] Update-check cooldown is active, but the verified local cache cannot satisfy the configured mod versions.
echo [INFO] Wait until the cooldown expires or set UpdateCheckCooldown = 0 in config.cfg.
goto FAILED

:LAUNCH
if /i "%LAUNCHER%"=="-" call :PICK_LAUNCHER
if errorlevel 1 goto CANCELLED
if not exist "%LAUNCHER%" (
    echo [ERROR] Launcher executable was not found: "%LAUNCHER%"
    goto FAILED
)

if /i "%SHOW_RECOMMENDATIONS%"=="true" (
    echo.
    echo --- Recommendations ---
    for /f "tokens=1,* delims==" %%A in ('findstr /r "^[0-9][0-9]*[ ]*=" "%CONFIG%"') do echo   -%%B
)
echo.
choice /C YN /N /M "Start EMC Launcher now? [Y/N] "
if errorlevel 2 goto CANCELLED

echo [INFO] Launcher: %LAUNCHER%
echo [INFO] Fabric mods folder: "%TARGET_MODS%"
set "ELB_LAUNCHER=%LAUNCHER%"
set "ELB_TARGET_MODS=%TARGET_MODS%"
"%POWERSHELL%" -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $exitCode=0; $had=Test-Path Env:JAVA_TOOL_OPTIONS; $old=$env:JAVA_TOOL_OPTIONS; try { $launcher=[IO.Path]::GetFullPath($env:ELB_LAUNCHER); $mods=[IO.Path]::GetFullPath($env:ELB_TARGET_MODS); if (!(Test-Path -LiteralPath $launcher -PathType Leaf)) { throw ('Launcher not found: '+$launcher) }; if (!(Test-Path -LiteralPath $mods -PathType Container)) { throw ('Prepared mods folder not found: '+$mods) }; $running=@(Get-Process -ErrorAction SilentlyContinue | Where-Object { try { $p=$_.Path; if ([string]::IsNullOrWhiteSpace($p)) { $false } else { [IO.Path]::GetFullPath($p) -ieq $launcher } } catch { $false } }); if ($running.Count -gt 0) { throw 'GoldFrite is already running. Close it completely, including the system tray icon, and retry.' }; $q=[char]34; $pattern='(?<!\S)-Dfabric\.modsFolder=(?:'+$q+'[^'+$q+']*'+$q+'|\S+)'; $base=([string]$old -replace $pattern, '').Trim(); $prop='-Dfabric.modsFolder=' + $q + $mods + $q; if ($base) { $env:JAVA_TOOL_OPTIONS=$base+' '+$prop } else { $env:JAVA_TOOL_OPTIONS=$prop }; $p=Start-Process -FilePath $launcher -WorkingDirectory (Split-Path -Parent $launcher) -PassThru -ErrorAction Stop; Write-Output ('GoldFrite started. PID: '+$p.Id) } catch { [Console]::Error.WriteLine($_.Exception.Message); $exitCode=1 } finally { if ($had) { $env:JAVA_TOOL_OPTIONS=$old } else { Remove-Item Env:JAVA_TOOL_OPTIONS -ErrorAction SilentlyContinue } }; exit $exitCode"
set "LAUNCH_EXIT=%ERRORLEVEL%"
if not "%LAUNCH_EXIT%"=="0" goto LAUNCH_FAILED
echo [OK] GoldFrite launcher started.
echo [INFO] JAVA_TOOL_OPTIONS was passed only to the launcher process and its children.
endlocal & exit /b 0

:CHECK_STATE
set "STATE_FILE=%TEMP%\EMC-LB-state-%RANDOM%-%RANDOM%.txt"
set "CHECK_LOG=%TEMP%\EMC-LB-check-%RANDOM%-%RANDOM%.log"
set "ELB_ROOT=%SCRIPT_DIR%"
set "ELB_RESULT=%STATE_FILE%"
set "CHECK_STATUS="
set "TARGET_MODS="
set "LAUNCHER="
set "SHOW_RECOMMENDATIONS=false"
set "CHECK_MESSAGE="
set "CHECK_EXIT="
"%POWERSHELL%" -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "%CHECK_CMD%" > "%CHECK_LOG%" 2>&1
set "CHECK_EXIT=%ERRORLEVEL%"
if not exist "%STATE_FILE%" (
    echo [ERROR] Local checker did not create its result file.
    echo [ERROR] PowerShell exit code: %CHECK_EXIT%
    if exist "%CHECK_LOG%" (
        echo [ERROR] Checker output:
        type "%CHECK_LOG%"
        echo [INFO] Diagnostic log: "%CHECK_LOG%"
    )
    exit /b 1
)
for /f "usebackq tokens=1-5 delims=|" %%A in ("%STATE_FILE%") do (
    set "CHECK_STATUS=%%A"
    set "TARGET_MODS=%%B"
    set "LAUNCHER=%%C"
    set "SHOW_RECOMMENDATIONS=%%D"
    set "CHECK_MESSAGE=%%E"
)
del /q "%STATE_FILE%" >nul 2>nul
if /i "%CHECK_STATUS%"=="ERROR" (
    echo [ERROR] Local checker reported an error.
    if exist "%CHECK_LOG%" type "%CHECK_LOG%"
    if exist "%CHECK_LOG%" echo [INFO] Diagnostic log: "%CHECK_LOG%"
    exit /b 1
)
if not "%CHECK_EXIT%"=="0" (
    echo [ERROR] Local checker exited with code %CHECK_EXIT% and status "%CHECK_STATUS%".
    if exist "%CHECK_LOG%" (
        type "%CHECK_LOG%"
        echo [INFO] Diagnostic log: "%CHECK_LOG%"
    )
    exit /b 1
)
if exist "%CHECK_LOG%" del /q "%CHECK_LOG%" >nul 2>nul
exit /b 0

:PICK_LAUNCHER
set "PICKER_FILE=%TEMP%\EMC-LB-launcher-%RANDOM%-%RANDOM%.txt"
set "ELB_PICKER_RESULT=%PICKER_FILE%"
"%POWERSHELL%" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -Command "Add-Type -AssemblyName System.Windows.Forms; $dialog=New-Object System.Windows.Forms.OpenFileDialog; $dialog.Title='Выбери файл EMC Launcher.exe'; $dialog.Filter='Исполняемые файлы (*.exe)|*.exe|Все файлы (*.*)|*.*'; $dialog.CheckFileExists=$true; $dialog.Multiselect=$false; try { if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [IO.File]::WriteAllText($env:ELB_PICKER_RESULT,$dialog.FileName,[Text.UTF8Encoding]::new($false)) } } finally { $dialog.Dispose() }"
set "PICKER_EXIT=%ERRORLEVEL%"
if not "%PICKER_EXIT%"=="0" (
    echo [ERROR] Failed to open the launcher file picker.
    if exist "%PICKER_FILE%" del /q "%PICKER_FILE%" >nul 2>nul
    exit /b 1
)
if not exist "%PICKER_FILE%" (
    echo [INFO] Launcher selection was cancelled.
    exit /b 1
)
for /f "usebackq delims=" %%A in ("%PICKER_FILE%") do set "LAUNCHER=%%A"
del /q "%PICKER_FILE%" >nul 2>nul
if not defined LAUNCHER exit /b 1
if not exist "%LAUNCHER%" (
    echo [ERROR] Selected file does not exist: "%LAUNCHER%"
    exit /b 1
)
exit /b 0

:PREPARE_FAILED
echo.
echo [ERROR] Mod preparation failed with exit code %PREPARE_EXIT%.
goto FAILED

:LAUNCH_FAILED
echo.
echo [ERROR] Failed to start EMC Launcher. Exit code: %LAUNCH_EXIT%.
goto FAILED

:CANCELLED
echo [INFO] Launch cancelled. GoldFrite was not started.
endlocal & exit /b 0

:FAILED
echo.
echo [ERROR] EMC Launch Bypass stopped. GoldFrite was not started.
pause
endlocal & exit /b 1
