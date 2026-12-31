warp-auto 服务（先运行warpscout.exe注册账号）
同一文件夹中需要warpscout.exe和nssm.exe
管理员身份打开 PowerShell 安装脚本
切换目录
cd D:\nssm

Set-ExecutionPolicy -Scope Process Bypass -Force

.\install-warp-service.ps1
.\uninstall-warp-service.ps1

运行状态说明

查看状态
.\nssm.exe status WarpAuto
停止服务
.\nssm.exe stop WarpAuto
开始服务
.\nssm.exe start WarpAuto

PS D:\nssm> Get-Service WarpAuto

Status   Name               DisplayName
------   ----               -----------
Running  WarpAuto           Cloudflare WARP Auto Failover

PS D:\nssm> Get-NetTCPConnection -LocalPort 1080 -State Listen -ErrorAction SilentlyContinue

LocalAddress                        LocalPort RemoteAddress                       RemotePort State       AppliedSetting OwningProcess
------------                        --------- -------------                       ---------- -----       -------------- -------------
::                                  1080      ::                                  0          Listen                     9608
