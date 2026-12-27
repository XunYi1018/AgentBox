$ErrorActionPreference = "Stop"
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$NativeDir = $PSScriptRoot
$OutJni = Join-Path $RepoRoot "runtime\out-native\jniLibs\arm64-v8a"
$OutGuest = Join-Path $RepoRoot "runtime\out-native\guest-bin\arm64-v8a"
New-Item -ItemType Directory -Force -Path $OutJni, $OutGuest | Out-Null

$NdkRoot = if ($env:ANDROID_NDK_HOME) {
    $env:ANDROID_NDK_HOME
} elseif ($env:ANDROID_HOME -and (Test-Path (Join-Path $env:ANDROID_HOME "ndk"))) {
    $latest = Get-ChildItem (Join-Path $env:ANDROID_HOME "ndk") -Directory | Sort-Object Name -Descending | Select-Object -First 1
    if ($latest) { $latest.FullName } else { $null }
} else {
    $null
}
if (-not $NdkRoot) { throw "Android NDK not found. Set ANDROID_NDK_HOME or install an NDK under `$env:ANDROID_HOME\ndk." }
$Clang = Join-Path $NdkRoot "toolchains\llvm\prebuilt\windows-x86_64\bin\aarch64-linux-android29-clang.cmd"
$Strip = Join-Path $NdkRoot "toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-strip.exe"

if (!(Test-Path $Clang)) { throw "NDK clang not found: $Clang" }

$CommonFlags = @("-O2", "-Wall", "-Wextra", "-Wl,-z,max-page-size=16384", "-Wl,-z,noexecstack")

Write-Host "[native] Building librootlaunch.so ..."
& $Clang @CommonFlags -fPIE -pie (Join-Path $NativeDir "rootlaunch.c") -o (Join-Path $OutJni "librootlaunch.so")
if ($LASTEXITCODE -ne 0) { throw "rootlaunch build failed" }
& $Strip (Join-Path $OutJni "librootlaunch.so")

Write-Host "[native] Building libhostbridge.so (host daemon) ..."
& $Clang @CommonFlags -fPIE -pie (Join-Path $NativeDir "hostbridge.c") -o (Join-Path $OutJni "libhostbridge.so")
if ($LASTEXITCODE -ne 0) { throw "hostbridge daemon build failed" }
& $Strip (Join-Path $OutJni "libhostbridge.so")

Write-Host "[native] Building host-exec (static guest client) ..."
& $Clang @CommonFlags -static (Join-Path $NativeDir "hostbridge.c") -o (Join-Path $OutGuest "host-exec")
if ($LASTEXITCODE -ne 0) { throw "host-exec static build failed" }
& $Strip (Join-Path $OutGuest "host-exec")

Write-Host "[native] Building pty-helper (static guest PTY) ..."
& $Clang @CommonFlags -static (Join-Path $NativeDir "ptyhelper.c") -o (Join-Path $OutGuest "pty-helper")
if ($LASTEXITCODE -ne 0) { throw "pty-helper static build failed" }
& $Strip (Join-Path $OutGuest "pty-helper")

Get-ChildItem $OutJni, $OutGuest | Select-Object FullName, Length | Format-Table -AutoSize
