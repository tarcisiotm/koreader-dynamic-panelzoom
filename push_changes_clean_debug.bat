@echo off
setlocal

:: ============================================================================
:: Same as push_changes.bat, but first cleans up debug output on the device:
::   - empties KOReader's crash.log
::   - deletes everything in the plugin's Debug folder (saved analysis images)
::
:: CONFIGURATION:
:: Change the letter inside the quotes below if your e-Reader / Kobo uses a
:: different drive letter (e.g., set "DRIVE_LETTER=F:").
:: ============================================================================
set "DRIVE_LETTER=E:"


:: Validate drive letter formatting
if "%DRIVE_LETTER:~-1%" neq ":" set "DRIVE_LETTER=%DRIVE_LETTER%:"

:: Verify target drive exists
if not exist "%DRIVE_LETTER%\" (
    echo.
    echo [ERROR] Drive %DRIVE_LETTER% was not found or is not connected.
    echo Please check the connection or update the DRIVE_LETTER variable in this script.
    echo.
    pause
    exit /b 1
)

:: Set source and destination paths
set "SRC=%~dp0dynamic_panelzoom.koplugin"
set "KOREADER=%DRIVE_LETTER%\.adds\koreader"
set "DEST=%KOREADER%\plugins\dynamic_panelzoom.koplugin"
set "CRASHLOG=%KOREADER%\crash.log"
set "DEBUGDIR=%DEST%\Debug"

echo.
echo ==========================================
echo   Dynamic PanelZoom Plugin Installer
echo   (with debug cleanup)
echo ==========================================
echo.
echo Target Drive: %DRIVE_LETTER%
echo Source:      "%SRC%"
echo Destination: "%DEST%"
echo.

:: ---- Cleanup ---------------------------------------------------------------
:: Only prints when something was actually cleaned.

:: crash.log: empty it if it has content
set "LOGSIZE=0"
if exist "%CRASHLOG%" (
    for %%A in ("%CRASHLOG%") do set "LOGSIZE=%%~zA"
    call :empty_log
)

:: Debug folder: delete every file and subfolder
set "DELETED=0"
if exist "%DEBUGDIR%\" (
    for %%F in ("%DEBUGDIR%\*") do call :delete_file "%%F" "Debug\%%~nxF"
    for /d %%D in ("%DEBUGDIR%\*") do call :delete_dir "%%D" "Debug\%%~nxD"
)

:: Old location of the analysis images (before the Debug folder existed)
for %%F in ("%DEST%\debug_page_*.png") do call :delete_file "%%F" "%%~nxF (old location)"

if not "%DELETED%"=="0" echo Deleted %DELETED% debug file^(s^)
echo.

:: ---- Copy ------------------------------------------------------------------
echo Copying files...
echo.

robocopy "%SRC%" "%DEST%" /E /NJH /NJS /NDL /NC /NS
set "RC=%ERRORLEVEL%"

echo.

if %RC% LEQ 7 (
    echo [SUCCESS] All files were copied successfully!
    echo Robocopy exit code: %RC%

    echo.
    echo Ejecting drive %DRIVE_LETTER%...
    timeout /t 2 /nobreak >nul
    powershell -Command "$drive = Get-WmiObject Win32_Volume -Filter \"DriveLetter='%DRIVE_LETTER%'\"; $drive.DriveLetter = $null; $drive.Put()" 2>nul || powershell -Command "(New-Object -ComObject Shell.Application).NameSpace(17).ParseName('%DRIVE_LETTER%').InvokeVerb('Eject')"
) else (
    echo [ERROR] Copy failed!
    echo Robocopy exit code: %RC%
    echo.
    echo Please check if drive %DRIVE_LETTER% is connected.
)

echo.
echo ==========================================
echo   Copy operation finished.
echo ==========================================
echo.
echo Press any key to close this window...
pause >nul

exit

:: ---- Helpers (called above; never reached by falling through) ---------------
:empty_log
if not "%LOGSIZE%"=="0" (
    type nul > "%CRASHLOG%"
    echo Emptied crash.log ^(%LOGSIZE% bytes^)
)
goto :eof

:delete_file
del /q "%~1" 2>nul
if exist "%~1" (
    echo [WARN] could not delete %~2
) else (
    set /a DELETED+=1
)
goto :eof

:delete_dir
rmdir /s /q "%~1" 2>nul
if exist "%~1\" (
    echo [WARN] could not delete folder %~2
) else (
    set /a DELETED+=1
)
goto :eof
