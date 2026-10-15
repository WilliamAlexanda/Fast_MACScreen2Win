@echo off
rem Builds receiver.exe. Works from any cmd window: it switches to the x64 toolchain itself.
setlocal
cd /d "%~dp0"

if /i "%VSCMD_ARG_TGT_ARCH%"=="x64" goto :haveenv
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
if not exist "%VSWHERE%" goto :novs
set "VSDIR="
for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSDIR=%%i"
if not defined VSDIR goto :novs
echo Setting up x64 build environment: %VSDIR%
call "%VSDIR%\VC\Auxiliary\Build\vcvarsall.bat" x64 >nul || goto :novs
:haveenv

set FF=ffmpeg-master-latest-win64-lgpl-shared
set SDLVER=2.30.9

if not exist deps mkdir deps
if exist deps\%FF% goto :haveff
echo Downloading FFmpeg...
powershell -NoProfile -Command "Invoke-WebRequest https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/%FF%.zip -OutFile deps\ff.zip; Expand-Archive deps\ff.zip deps -Force" || exit /b 1
:haveff
if exist deps\SDL2-%SDLVER% goto :havesdl
echo Downloading SDL2...
powershell -NoProfile -Command "Invoke-WebRequest https://github.com/libsdl-org/SDL/releases/download/release-%SDLVER%/SDL2-devel-%SDLVER%-VC.zip -OutFile deps\sdl.zip; Expand-Archive deps\sdl.zip deps -Force" || exit /b 1
:havesdl

cl /nologo /O2 /EHsc /std:c++17 /utf-8 receiver.cpp ^
  /I deps\%FF%\include /I deps\SDL2-%SDLVER%\include ^
  /link /MACHINE:X64 /SUBSYSTEM:CONSOLE ^
  /LIBPATH:deps\%FF%\lib /LIBPATH:deps\SDL2-%SDLVER%\lib\x64 ^
  avcodec.lib avutil.lib SDL2.lib ws2_32.lib d3d11.lib dxgi.lib d3dcompiler.lib user32.lib || exit /b 1

if not exist out mkdir out
copy /y receiver.exe out\ >nul
copy /y deps\%FF%\bin\*.dll out\ >nul
copy /y deps\SDL2-%SDLVER%\lib\x64\SDL2.dll out\ >nul
echo.
echo Done: out\receiver.exe  (copy the whole out folder anywhere)
exit /b 0

:novs
echo ERROR: Visual Studio C++ x64 build tools not found.
echo Install "Desktop development with C++" in Visual Studio Build Tools.
exit /b 1
